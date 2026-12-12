import Foundation

/// Events emitted by Apple's official Background URLSession to `DownloadManager`.
public enum BackgroundBridgeEvent: Sendable {
    case segmentMerged(
        taskID: UUID,
        segmentID: UUID,
        requestStartOffset: Int64,
        bytesWritten: Int64,
        httpStatusCode: Int?,
        isFullFileFallback: Bool
    )
    case segmentProgress(taskID: UUID, segmentID: UUID, requestStartOffset: Int64, bytesWritten: Int64)
    case segmentFailed(taskID: UUID, segmentID: UUID, error: DownloadError)
    case remoteFileChanged(taskID: UUID, reason: String)
}

/// Manages Apple's official `URLSessionConfiguration.background` (`nsurlsessiond`) for compliant
/// lock-screen, suspended, and OS-relaunched background downloads.
///
/// Key Apple system rules respected:
/// - Only uses `URLSessionDownloadTask` (out-of-process `nsurlsessiond`).
/// - Merges downloaded temp files via constant-memory streaming `pwrite` before `didFinishDownloadingTo` returns.
/// - Invokes the system `backgroundCompletionHandler` on the main queue inside `urlSessionDidFinishEvents`.
/// - Does NOT attempt private APIs or non-compliant keep-alive workarounds.
public final class BackgroundDownloadBridge: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    public static let defaultSessionIdentifier = "com.lotusdownload.bg.transfers"

    private let sessionIdentifier: String
    private let partialDirectory: URL
    private let logger: DiagnosticLogger

    private let lock = NSLock()
    private var backgroundSession: URLSession?
    private var mappings: [String: BackgroundSegmentMapping] = [:]
    private var partialFileNames: [UUID: String] = [:]
    private var systemCompletionHandler: (@Sendable () -> Void)?
    private var onEvent: (@Sendable (BackgroundBridgeEvent) -> Void)?

    public init(
        sessionIdentifier: String = BackgroundDownloadBridge.defaultSessionIdentifier,
        partialDirectory: URL,
        logger: DiagnosticLogger
    ) {
        self.sessionIdentifier = sessionIdentifier
        self.partialDirectory = partialDirectory
        self.logger = logger
        super.init()
    }

    /// Configures event handler and lazily binds to the system background URLSession.
    public func activate(
        configuration: DownloadEngineConfiguration,
        persistedMappings: [String: BackgroundSegmentMapping],
        partialFileNames: [UUID: String],
        onEvent: @escaping @Sendable (BackgroundBridgeEvent) -> Void
    ) {
        lock.lock()
        self.mappings = persistedMappings
        self.partialFileNames = partialFileNames
        self.onEvent = onEvent
        let needsCreate = (self.backgroundSession == nil)
        lock.unlock()

        if needsCreate {
            _ = ensureSession(configuration: configuration)
        }
    }

    /// Registers the system completion handler passed from `UIApplicationDelegate.application(_:handleEventsForBackgroundURLSession:completionHandler:)`.
    public func handleSystemBackgroundEvents(
        identifier: String,
        configuration: DownloadEngineConfiguration,
        completionHandler: @escaping @Sendable () -> Void
    ) {
        guard identifier == sessionIdentifier else {
            DispatchQueue.main.async { completionHandler() }
            return
        }
        lock.lock()
        self.systemCompletionHandler = completionHandler
        lock.unlock()
        _ = ensureSession(configuration: configuration)
        logger.log(.info, category: "BackgroundSession", "Reattached to system background URLSession: \(identifier)")
    }

    public func currentMappings() -> [String: BackgroundSegmentMapping] {
        lock.lock()
        defer { lock.unlock() }
        return mappings
    }

    /// Hands off incomplete segments of `task` to Apple's Background URLSession using conservative concurrency.
    @discardableResult
    public func scheduleBackgroundSegments(
        for task: DownloadTaskSnapshot,
        configuration: DownloadEngineConfiguration
    ) -> [BackgroundSegmentMapping] {
        let session = ensureSession(configuration: configuration)
        var createdMappings: [BackgroundSegmentMapping] = []

        lock.lock()
        partialFileNames[task.id] = task.partialFileName
        lock.unlock()

        let headers = task.options.resolvedHeaders(defaultUserAgent: configuration.defaultUserAgent)

        if task.supportsRange, let total = task.totalBytes, total > 0 {
            let pendingSegments = task.segments.filter {
                $0.state != .completed && ($0.remainingBytes ?? 0) > 0
            }
            let limited = Array(pendingSegments.prefix(configuration.maxBackgroundSegmentsPerTask))

            for segment in limited {
                let start = segment.currentOffset
                let end = segment.endOffset
                guard start <= end else { continue }

                let desc = "lotus.bg.\(task.id.uuidString).\(segment.id.uuidString)"
                let mapping = BackgroundSegmentMapping(
                    taskDescription: desc,
                    downloadTaskID: task.id,
                    segmentID: segment.id,
                    startOffset: start,
                    endOffset: end,
                    expectedETag: task.etag,
                    expectedLastModified: task.lastModified,
                    expectedTotalBytes: task.totalBytes,
                    isFullFileFallback: false
                )

                var request = URLRequest(url: task.resolvedURL)
                request.httpMethod = "GET"
                for (k, v) in headers {
                    request.setValue(v, forHTTPHeaderField: k)
                }
                if request.value(forHTTPHeaderField: "Accept-Encoding") == nil {
                    request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
                }
                request.setValue("bytes=\(start)-\(end)", forHTTPHeaderField: "Range")
                if let validator = HTTPHeaderParser.ifRangeValidator(etag: task.etag, lastModified: task.lastModified) {
                    request.setValue(validator, forHTTPHeaderField: "If-Range")
                }

                lock.lock()
                mappings[desc] = mapping
                lock.unlock()

                let bgTask = session.downloadTask(with: request)
                bgTask.taskDescription = desc
                bgTask.countOfBytesClientExpectsToReceive = (end - start) + 1
                bgTask.resume()
                createdMappings.append(mapping)
            }
        } else {
            // Non-Range source: single background URLSessionDownloadTask from byte 0.
            let segID = task.segments.first?.id ?? UUID()
            let desc = "lotus.bg.\(task.id.uuidString).full"
            let mapping = BackgroundSegmentMapping(
                taskDescription: desc,
                downloadTaskID: task.id,
                segmentID: segID,
                startOffset: 0,
                endOffset: (task.totalBytes ?? 0) - 1,
                expectedETag: task.etag,
                expectedLastModified: task.lastModified,
                expectedTotalBytes: task.totalBytes,
                isFullFileFallback: true
            )

            var request = URLRequest(url: task.resolvedURL)
            request.httpMethod = "GET"
            for (k, v) in headers {
                request.setValue(v, forHTTPHeaderField: k)
            }
            if request.value(forHTTPHeaderField: "Accept-Encoding") == nil {
                request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
            }

            lock.lock()
            mappings[desc] = mapping
            lock.unlock()

            let bgTask = session.downloadTask(with: request)
            bgTask.taskDescription = desc
            if let total = task.totalBytes, total > 0 {
                bgTask.countOfBytesClientExpectsToReceive = total
            }
            bgTask.resume()
            createdMappings.append(mapping)
        }

        logger.log(
            .info,
            category: "BackgroundSession",
            "Scheduled \(createdMappings.count) background URLSessionDownloadTask(s) for \(task.fileName)",
            taskID: task.id
        )
        return createdMappings
    }

    /// Cancels any still-running background tasks for `taskID` (e.g. when returning to foreground or pausing).
    public func cancelBackgroundTasks(for taskID: UUID) async {
        let session: URLSession? = lock.withLock {
            let matchingKeys = mappings.values
                .filter { $0.downloadTaskID == taskID }
                .map(\.taskDescription)
            for key in matchingKeys {
                mappings.removeValue(forKey: key)
            }
            return backgroundSession
        }

        guard let session else { return }
        let tasks = await session.allTasks
        let prefix = "lotus.bg.\(taskID.uuidString)."
        for t in tasks where t.taskDescription?.hasPrefix(prefix) == true {
            t.cancel()
        }
    }

    /// Cancels all active background tasks (used when returning to foreground to resume full multi-connection speed).
    public func cancelAllBackgroundTasks() async {
        let session: URLSession? = lock.withLock {
            mappings.removeAll()
            return backgroundSession
        }

        guard let session else { return }
        let tasks = await session.allTasks
        for t in tasks {
            t.cancel()
        }
    }

    private func ensureSession(configuration: DownloadEngineConfiguration) -> URLSession {
        lock.lock()
        if let existing = backgroundSession {
            lock.unlock()
            return existing
        }
        lock.unlock()

        let bgConfig = URLSessionConfiguration.background(withIdentifier: sessionIdentifier)
        bgConfig.sessionSendsLaunchEvents = true
        bgConfig.isDiscretionary = false
        bgConfig.allowsCellularAccess = configuration.allowCellular && !configuration.wifiOnly
        bgConfig.allowsExpensiveNetworkAccess = configuration.allowCellular && !configuration.wifiOnly
        bgConfig.httpMaximumConnectionsPerHost = max(2, configuration.maxBackgroundSegmentsPerTask)
        bgConfig.timeoutIntervalForResource = 60 * 60 * 24 * 3 // 3 days

        let delegateQueue = OperationQueue()
        delegateQueue.name = "com.lotusdownload.bg.delegate"
        delegateQueue.maxConcurrentOperationCount = 2

        let created = URLSession(configuration: bgConfig, delegate: self, delegateQueue: delegateQueue)

        lock.lock()
        if self.backgroundSession == nil {
            self.backgroundSession = created
            lock.unlock()
            return created
        } else {
            let existing = self.backgroundSession!
            lock.unlock()
            created.invalidateAndCancel()
            return existing
        }
    }

    // MARK: - URLSessionDownloadDelegate

    public func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didWriteData bytesWritten: Int64,
        totalBytesWritten: Int64,
        totalBytesExpectedToWrite: Int64
    ) {
        guard let desc = downloadTask.taskDescription else { return }
        lock.lock()
        let mapping = mappings[desc]
        let callback = onEvent
        lock.unlock()

        guard let mapping else { return }
        callback?(.segmentProgress(
            taskID: mapping.downloadTaskID,
            segmentID: mapping.segmentID,
            requestStartOffset: mapping.startOffset,
            bytesWritten: totalBytesWritten
        ))
    }

    public func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didFinishDownloadingTo location: URL
    ) {
        guard let desc = downloadTask.taskDescription else { return }

        lock.lock()
        let mapping = mappings.removeValue(forKey: desc)
        let partialName = mapping.flatMap { partialFileNames[$0.downloadTaskID] }
        let callback = onEvent
        lock.unlock()

        guard let mapping else { return }

        if let http = downloadTask.response as? HTTPURLResponse {
            let status = http.statusCode
            let actualETag = HTTPHeaderParser.headerValue("ETag", in: http)
            let actualLM = HTTPHeaderParser.headerValue("Last-Modified", in: http)

            if !mapping.isFullFileFallback {
                if status != 206 {
                    if status == 200 {
                        callback?(.remoteFileChanged(
                            taskID: mapping.downloadTaskID,
                            reason: "Background Range task received 200 OK instead of 206"
                        ))
                        return
                    }
                    let retryAfter = HTTPHeaderParser.parseRetryAfter(HTTPHeaderParser.headerValue("Retry-After", in: http))
                    callback?(.segmentFailed(
                        taskID: mapping.downloadTaskID,
                        segmentID: mapping.segmentID,
                        error: .httpStatusError(
                            statusCode: status,
                            retryAfterSeconds: retryAfter,
                            message: HTTPURLResponse.localizedString(forStatusCode: status)
                        )
                    ))
                    return
                }

                let crRaw = HTTPHeaderParser.headerValue("Content-Range", in: http)
                guard let cr = HTTPHeaderParser.parseContentRange(crRaw),
                      cr.start == mapping.startOffset else {
                    callback?(.segmentFailed(
                        taskID: mapping.downloadTaskID,
                        segmentID: mapping.segmentID,
                        error: .invalidContentRange(crRaw ?? "missing")
                    ))
                    return
                }

                if let mismatch = HTTPHeaderParser.validateConsistency(
                    expectedETag: mapping.expectedETag,
                    expectedLastModified: mapping.expectedLastModified,
                    expectedTotalBytes: mapping.expectedTotalBytes,
                    actualETag: actualETag,
                    actualLastModified: actualLM,
                    actualTotalBytes: cr.totalLength
                ) {
                    callback?(.remoteFileChanged(taskID: mapping.downloadTaskID, reason: mismatch))
                    return
                }
            } else if !(200..<300).contains(status) {
                let retryAfter = HTTPHeaderParser.parseRetryAfter(HTTPHeaderParser.headerValue("Retry-After", in: http))
                callback?(.segmentFailed(
                    taskID: mapping.downloadTaskID,
                    segmentID: mapping.segmentID,
                    error: .httpStatusError(
                        statusCode: status,
                        retryAfterSeconds: retryAfter,
                        message: HTTPURLResponse.localizedString(forStatusCode: status)
                    )
                ))
                return
            }
        }

        let resolvedPartialName = partialName ?? "\(mapping.downloadTaskID.uuidString).lotuspart"
        let partialURL = partialDirectory.appendingPathComponent(resolvedPartialName)

        // MUST synchronously stream temp file into `.lotuspart` BEFORE `didFinishDownloadingTo` returns!
        do {
            let writer = try RandomAccessFileWriter(url: partialURL)
            defer {
                try? writer.synchronize()
                writer.close()
            }
            let copied = try writer.copyStream(from: location, toOffset: mapping.startOffset)
            let statusCode = (downloadTask.response as? HTTPURLResponse)?.statusCode
            logger.log(
                .info,
                category: "BackgroundSession",
                "Merged background slice (\(ByteFormatting.formatBytes(copied))) at offset \(mapping.startOffset)",
                taskID: mapping.downloadTaskID
            )
            callback?(.segmentMerged(
                taskID: mapping.downloadTaskID,
                segmentID: mapping.segmentID,
                requestStartOffset: mapping.startOffset,
                bytesWritten: copied,
                httpStatusCode: statusCode,
                isFullFileFallback: mapping.isFullFileFallback
            ))
        } catch let err as DownloadError {
            callback?(.segmentFailed(taskID: mapping.downloadTaskID, segmentID: mapping.segmentID, error: err))
        } catch {
            callback?(.segmentFailed(
                taskID: mapping.downloadTaskID,
                segmentID: mapping.segmentID,
                error: .fileSystemError(error.localizedDescription)
            ))
        }
    }

    public func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard let error, let desc = task.taskDescription else { return }
        let nsError = error as NSError
        if nsError.domain == NSURLErrorDomain && nsError.code == NSURLErrorCancelled {
            return
        }

        lock.lock()
        let mapping = mappings.removeValue(forKey: desc)
        let callback = onEvent
        lock.unlock()

        guard let mapping else { return }
        logger.log(
            .warning,
            category: "BackgroundSession",
            "Background task failed: \(error.localizedDescription)",
            taskID: mapping.downloadTaskID
        )
        callback?(.segmentFailed(
            taskID: mapping.downloadTaskID,
            segmentID: mapping.segmentID,
            error: .unknown(error.localizedDescription)
        ))
    }

    public func urlSessionDidFinishEvents(forBackgroundURLSession session: URLSession) {
        lock.lock()
        let handler = systemCompletionHandler
        systemCompletionHandler = nil
        lock.unlock()

        logger.log(.info, category: "BackgroundSession", "Completed processing all background URLSession events.")
        if let handler {
            DispatchQueue.main.async {
                handler()
            }
        }
    }
}
