import Foundation

/// Outcome of a single segment HTTP transfer attempt.
enum SegmentWorkerOutcome: Sendable {
    case completed(httpStatusCode: Int, finalURL: URL)
    case paused
    case failed(DownloadError, httpStatusCode: Int?)
}

/// Transfers one byte-range segment (or full single stream) directly to `RandomAccessFileWriter`
/// using bounded write buffering and real-time dynamic split-boundary enforcement.
final class ForegroundSegmentWorker: @unchecked Sendable {
    private let taskID: UUID
    private let segment: SegmentSnapshot
    private let resolvedURL: URL
    private let supportsRange: Bool
    private let expectedETag: String?
    private let expectedLastModified: String?
    private let expectedTotalBytes: Int64?
    private let options: DownloadRequestOptions
    private let configuration: DownloadEngineConfiguration
    private let fileWriter: RandomAccessFileWriter
    private let scheduler: SegmentScheduler
    private let session: URLSession
    private let sessionDelegate: StreamingSessionDelegate
    private let onBytesWritten: @Sendable (Int64) -> Void
    private let logger: DiagnosticLogger

    private let stateLock = NSLock()
    private var dataTask: URLSessionDataTask?
    private var isCancelledExternally = false

    init(
        taskID: UUID,
        segment: SegmentSnapshot,
        resolvedURL: URL,
        supportsRange: Bool,
        expectedETag: String?,
        expectedLastModified: String?,
        expectedTotalBytes: Int64?,
        options: DownloadRequestOptions,
        configuration: DownloadEngineConfiguration,
        fileWriter: RandomAccessFileWriter,
        scheduler: SegmentScheduler,
        session: URLSession,
        sessionDelegate: StreamingSessionDelegate,
        onBytesWritten: @escaping @Sendable (Int64) -> Void,
        logger: DiagnosticLogger
    ) {
        self.taskID = taskID
        self.segment = segment
        self.resolvedURL = resolvedURL
        self.supportsRange = supportsRange
        self.expectedETag = expectedETag
        self.expectedLastModified = expectedLastModified
        self.expectedTotalBytes = expectedTotalBytes
        self.options = options
        self.configuration = configuration
        self.fileWriter = fileWriter
        self.scheduler = scheduler
        self.session = session
        self.sessionDelegate = sessionDelegate
        self.onBytesWritten = onBytesWritten
        self.logger = logger
    }

    func cancel() {
        stateLock.lock()
        isCancelledExternally = true
        let task = dataTask
        stateLock.unlock()
        task?.cancel()
    }

    func run() async -> SegmentWorkerOutcome {
        let initialOffset = segment.currentOffset
        let isBounded = (segment.endOffset >= segment.startOffset)
        if isBounded && initialOffset > segment.endOffset {
            return .completed(httpStatusCode: 206, finalURL: resolvedURL)
        }

        var request = URLRequest(
            url: resolvedURL,
            cachePolicy: .reloadIgnoringLocalCacheData,
            timeoutInterval: configuration.requestTimeoutSeconds
        )
        request.httpMethod = "GET"

        let headers = options.resolvedHeaders(defaultUserAgent: configuration.defaultUserAgent)
        for (key, value) in headers {
            request.setValue(value, forHTTPHeaderField: key)
        }
        if request.value(forHTTPHeaderField: "Accept-Encoding") == nil {
            request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        }

        var rangeHeaderValue: String?
        var ifRangeHeaderValue: String?
        if supportsRange && isBounded {
            let liveEnd = scheduler.currentEndOffset(for: segment.id) ?? segment.endOffset
            if initialOffset > liveEnd {
                return .completed(httpStatusCode: 206, finalURL: resolvedURL)
            }
            rangeHeaderValue = "bytes=\(initialOffset)-\(liveEnd)"
            request.setValue(rangeHeaderValue, forHTTPHeaderField: "Range")

            if let validator = HTTPHeaderParser.ifRangeValidator(etag: expectedETag, lastModified: expectedLastModified) {
                ifRangeHeaderValue = validator
                request.setValue(validator, forHTTPHeaderField: "If-Range")
            }
        }

        let bufferThreshold = configuration.writeBufferSizeBytes
        let transferState = TransferRuntimeState(
            segmentID: segment.id,
            startWriteOffset: initialOffset,
            isBounded: isBounded,
            bufferCapacity: bufferThreshold
        )

        return await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<SegmentWorkerOutcome, Never>) in
                let dataTask = self.session.dataTask(with: request)
                let taskIdentifier = dataTask.taskIdentifier

                let handler = StreamingTaskHandler(
                    originalHeaders: headers,
                    rangeHeader: rangeHeaderValue,
                    ifRangeHeader: ifRangeHeaderValue,
                    onResponse: { [weak self] httpResponse, finalURL in
                        guard let self else { return .cancel }
                        return self.handleResponse(
                            httpResponse: httpResponse,
                            finalURL: finalURL,
                            expectedStartOffset: initialOffset,
                            transferState: transferState
                        )
                    },
                    onData: { [weak self] chunk in
                        guard let self else { return false }
                        return self.handleChunk(chunk, transferState: transferState)
                    },
                    onComplete: { [weak self] error in
                        guard let self else {
                            continuation.resume(returning: .paused)
                            return
                        }
                        let outcome = self.handleCompletion(error: error, transferState: transferState)
                        continuation.resume(returning: outcome)
                    }
                )

                self.stateLock.lock()
                let alreadyCancelled = self.isCancelledExternally
                if !alreadyCancelled {
                    self.dataTask = dataTask
                }
                self.stateLock.unlock()

                if alreadyCancelled {
                    continuation.resume(returning: .paused)
                    return
                }

                self.sessionDelegate.register(taskIdentifier: taskIdentifier, handler: handler)
                dataTask.resume()
            }
        } onCancel: {
            self.cancel()
        }
    }

    private func handleResponse(
        httpResponse: HTTPURLResponse,
        finalURL: URL,
        expectedStartOffset: Int64,
        transferState: TransferRuntimeState
    ) -> URLSession.ResponseDisposition {
        let status = httpResponse.statusCode
        transferState.lock.lock()
        transferState.httpStatusCode = status
        transferState.finalURL = finalURL
        transferState.lock.unlock()

        let actualETag = HTTPHeaderParser.headerValue("ETag", in: httpResponse)
        let actualLastModified = HTTPHeaderParser.headerValue("Last-Modified", in: httpResponse)
        let retryAfter = HTTPHeaderParser.parseRetryAfter(HTTPHeaderParser.headerValue("Retry-After", in: httpResponse))

        if supportsRange && transferState.isBounded {
            switch status {
            case 206:
                let crRaw = HTTPHeaderParser.headerValue("Content-Range", in: httpResponse)
                guard let cr = HTTPHeaderParser.parseContentRange(crRaw),
                      let start = cr.start else {
                    transferState.setError(.invalidContentRange(crRaw ?? "missing"))
                    return .cancel
                }
                guard start == expectedStartOffset else {
                    transferState.setError(.invalidContentRange("Expected start \(expectedStartOffset), received \(start) (\(crRaw ?? ""))"))
                    return .cancel
                }
                if let mismatch = HTTPHeaderParser.validateConsistency(
                    expectedETag: expectedETag,
                    expectedLastModified: expectedLastModified,
                    expectedTotalBytes: expectedTotalBytes,
                    actualETag: actualETag,
                    actualLastModified: actualLastModified,
                    actualTotalBytes: cr.totalLength
                ) {
                    transferState.setError(.remoteFileChanged(reason: mismatch))
                    return .cancel
                }
                return .allow

            case 200:
                // RFC 9110 §13.1.5: 200 OK in response to Range + If-Range indicates resource changed
                // or server dropped Range capability. Never splice bytes from offset 0 into non-zero offset!
                let actualLength = HTTPHeaderParser.parseContentLength(
                    HTTPHeaderParser.headerValue("Content-Length", in: httpResponse)
                )
                if let mismatch = HTTPHeaderParser.validateConsistency(
                    expectedETag: expectedETag,
                    expectedLastModified: expectedLastModified,
                    expectedTotalBytes: expectedTotalBytes,
                    actualETag: actualETag,
                    actualLastModified: actualLastModified,
                    actualTotalBytes: actualLength
                ) {
                    transferState.setError(.remoteFileChanged(reason: mismatch))
                    return .cancel
                }
                if expectedStartOffset > 0 {
                    transferState.setError(.remoteFileChanged(reason: "Server returned 200 OK instead of 206 Partial Content for offset \(expectedStartOffset)"))
                    return .cancel
                }
                // Even at offset 0 in multi-segment mode, a 200 when we expected 206 means resource or server behavior changed.
                transferState.setError(.remoteFileChanged(reason: "Server returned 200 OK instead of 206 Partial Content (If-Range mismatch or Range dropped)"))
                return .cancel

            case 416:
                let crRaw = HTTPHeaderParser.headerValue("Content-Range", in: httpResponse)
                if let cr = HTTPHeaderParser.parseContentRange(crRaw),
                   let expectedTotal = expectedTotalBytes,
                   let actualTotal = cr.totalLength,
                   actualTotal != expectedTotal {
                    transferState.setError(.remoteFileChanged(reason: "HTTP 416 total size changed \(expectedTotal) -> \(actualTotal)"))
                    return .cancel
                }
                transferState.setError(.rangeNotSatisfiable(contentRange: crRaw))
                return .cancel

            default:
                transferState.setError(.httpStatusError(
                    statusCode: status,
                    retryAfterSeconds: retryAfter,
                    message: HTTPURLResponse.localizedString(forStatusCode: status)
                ))
                return .cancel
            }
        } else {
            // Single-connection non-Range download
            guard status == 200 || status == 206 else {
                transferState.setError(.httpStatusError(
                    statusCode: status,
                    retryAfterSeconds: retryAfter,
                    message: HTTPURLResponse.localizedString(forStatusCode: status)
                ))
                return .cancel
            }
            let actualLength = HTTPHeaderParser.parseContentLength(
                HTTPHeaderParser.headerValue("Content-Length", in: httpResponse)
            )
            if let mismatch = HTTPHeaderParser.validateConsistency(
                expectedETag: expectedETag,
                expectedLastModified: expectedLastModified,
                expectedTotalBytes: expectedTotalBytes,
                actualETag: actualETag,
                actualLastModified: actualLastModified,
                actualTotalBytes: actualLength
            ) {
                transferState.setError(.remoteFileChanged(reason: mismatch))
                return .cancel
            }
            return .allow
        }
    }

    private func handleChunk(_ chunk: Data, transferState: TransferRuntimeState) -> Bool {
        if isCancelled() {
            return false
        }
        if chunk.isEmpty {
            return true
        }

        transferState.lock.lock()
        if transferState.explicitError != nil {
            transferState.lock.unlock()
            return false
        }

        var bytesToAppend = chunk
        var hitBoundary = false

        if transferState.isBounded {
            let liveEnd = scheduler.currentEndOffset(for: segment.id) ?? segment.endOffset
            let pendingCursor = transferState.flushedWriteOffset + Int64(transferState.writeBuffer.count)
            let remainingAllowed = (liveEnd - pendingCursor) + 1
            if remainingAllowed <= 0 {
                transferState.reachedSegmentEnd = true
                transferState.lock.unlock()
                _ = flushBuffer(transferState: transferState)
                return false
            }
            if Int64(bytesToAppend.count) >= remainingAllowed {
                bytesToAppend = bytesToAppend.prefix(Int(remainingAllowed))
                hitBoundary = true
                transferState.reachedSegmentEnd = true
            }
        }

        transferState.writeBuffer.append(bytesToAppend)
        let shouldFlush = transferState.writeBuffer.count >= transferState.bufferCapacity || hitBoundary
        transferState.lock.unlock()

        if shouldFlush {
            if !flushBuffer(transferState: transferState) {
                return false
            }
        }

        return !hitBoundary
    }

    private func flushBuffer(transferState: TransferRuntimeState) -> Bool {
        transferState.lock.lock()
        guard !transferState.writeBuffer.isEmpty else {
            transferState.lock.unlock()
            return true
        }
        let dataToWrite = transferState.writeBuffer
        let offset = transferState.flushedWriteOffset
        transferState.writeBuffer = Data()
        transferState.writeBuffer.reserveCapacity(transferState.bufferCapacity)
        transferState.lock.unlock()

        do {
            try fileWriter.write(dataToWrite, at: offset)
            let count = Int64(dataToWrite.count)

            let now = CFAbsoluteTimeGetCurrent()
            transferState.lock.lock()
            transferState.flushedWriteOffset += count
            transferState.bytesSinceLastSpeedTick += count
            let elapsed = now - transferState.lastSpeedTickTime
            if elapsed >= 0.25 {
                let instant = Double(transferState.bytesSinceLastSpeedTick) / elapsed
                transferState.ewmaSpeed = transferState.ewmaSpeed <= 0
                    ? instant
                    : (0.4 * instant + 0.6 * transferState.ewmaSpeed)
                transferState.bytesSinceLastSpeedTick = 0
                transferState.lastSpeedTickTime = now
            }
            let currentSpeed = transferState.ewmaSpeed
            transferState.lock.unlock()

            scheduler.recordProgress(segmentID: segment.id, addedBytes: count, speedBytesPerSecond: currentSpeed)
            onBytesWritten(count)
            return true
        } catch let err as DownloadError {
            transferState.setError(err)
            return false
        } catch {
            transferState.setError(.fileSystemError(error.localizedDescription))
            return false
        }
    }

    private func handleCompletion(error: Error?, transferState: TransferRuntimeState) -> SegmentWorkerOutcome {
        // Always flush any remaining bytes before evaluating completion.
        _ = flushBuffer(transferState: transferState)

        transferState.lock.lock()
        let explicitErr = transferState.explicitError
        let reachedEnd = transferState.reachedSegmentEnd
        let statusCode = transferState.httpStatusCode
        let finalURL = transferState.finalURL ?? resolvedURL
        let flushedOffset = transferState.flushedWriteOffset
        transferState.lock.unlock()

        if let explicitErr {
            return .failed(explicitErr, httpStatusCode: statusCode)
        }

        if isCancelled() && !reachedEnd {
            return .paused
        }

        if let error {
            let nsError = error as NSError
            if nsError.domain == NSURLErrorDomain && nsError.code == NSURLErrorCancelled {
                if reachedEnd {
                    // Expected cancellation because we reached a dynamically split endOffset!
                    return .completed(httpStatusCode: statusCode ?? 206, finalURL: finalURL)
                }
                return .paused
            }
            if nsError.domain == NSURLErrorDomain && nsError.code == NSURLErrorTimedOut {
                return .failed(.timeout(error.localizedDescription), httpStatusCode: statusCode)
            }
            if nsError.domain == NSURLErrorDomain &&
                (nsError.code == NSURLErrorNotConnectedToInternet ||
                 nsError.code == NSURLErrorNetworkConnectionLost ||
                 nsError.code == NSURLErrorCannotConnectToHost ||
                 nsError.code == NSURLErrorDNSLookupFailed) {
                return .failed(.networkUnavailable, httpStatusCode: statusCode)
            }
            return .failed(.unknown(error.localizedDescription), httpStatusCode: statusCode)
        }

        // Verify byte completeness for bounded segments (detect premature server EOF!).
        if transferState.isBounded {
            let liveEnd = scheduler.currentEndOffset(for: segment.id) ?? segment.endOffset
            let expectedNextOffset = liveEnd + 1
            if flushedOffset < expectedNextOffset {
                let missing = expectedNextOffset - flushedOffset
                return .failed(.timeout("Premature EOF on segment #\(segment.index) (\(missing) bytes remaining)"), httpStatusCode: statusCode)
            }
        }

        return .completed(httpStatusCode: statusCode ?? 200, finalURL: finalURL)
    }

    private func isCancelled() -> Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return isCancelledExternally
    }

    private final class TransferRuntimeState: @unchecked Sendable {
        let lock = NSLock()
        let segmentID: UUID
        let isBounded: Bool
        let bufferCapacity: Int
        var flushedWriteOffset: Int64
        var writeBuffer: Data
        var reachedSegmentEnd: Bool = false
        var httpStatusCode: Int?
        var finalURL: URL?
        var explicitError: DownloadError?
        var lastSpeedTickTime: CFAbsoluteTime = CFAbsoluteTimeGetCurrent()
        var bytesSinceLastSpeedTick: Int64 = 0
        var ewmaSpeed: Double = 0

        init(segmentID: UUID, startWriteOffset: Int64, isBounded: Bool, bufferCapacity: Int) {
            self.segmentID = segmentID
            self.flushedWriteOffset = startWriteOffset
            self.isBounded = isBounded
            self.bufferCapacity = bufferCapacity
            self.writeBuffer = Data()
            self.writeBuffer.reserveCapacity(bufferCapacity)
        }

        func setError(_ error: DownloadError) {
            lock.lock()
            if explicitError == nil {
                explicitError = error
            }
            lock.unlock()
        }
    }
}
