import Foundation

/// Result produced by a foreground download session.
enum ForegroundCoordinatorResult: Sendable {
    case completed(DownloadTaskSnapshot, finalFileURL: URL)
    case paused(DownloadTaskSnapshot)
    case waitingForNetwork(DownloadTaskSnapshot, reason: DownloadError)
    case cancelled(DownloadTaskSnapshot)
    case failed(DownloadTaskSnapshot, DownloadError)
}

/// Orchestrates multi-connection foreground downloading for one task:
/// probing, disk-space checks, adaptive concurrency, dynamic work-stealing, retries,
/// validator consistency checks, streaming SHA256, and atomic file finalization.
final class ForegroundDownloadCoordinator: @unchecked Sendable {
    private enum ControlSignal: Sendable {
        case none
        case pause
        case waitingForNetwork(DownloadError)
        case cancel
    }

    private enum LoopEvent: Sendable {
        case workerFinished(segmentID: UUID, outcome: SegmentWorkerOutcome)
        case telemetryTick
        case retryReady
        case controlSignal(ControlSignal)
    }

    private let initialSnapshot: DownloadTaskSnapshot
    private let partialDirectory: URL
    private let downloadsDirectory: URL
    private let configuration: DownloadEngineConfiguration
    private let networkMonitor: NetworkPathMonitor
    private let logger: DiagnosticLogger
    private let onUpdate: @Sendable (DownloadTaskSnapshot, Bool) -> Void

    private let controlLock = NSLock()
    private var controlSignal: ControlSignal = .none
    private var eventContinuation: AsyncStream<LoopEvent>.Continuation?
    private var activeWorkers: [UUID: ForegroundSegmentWorker] = [:]
    private var activeWorkerTasks: [UUID: Task<Void, Never>] = [:]
    private var session: URLSession?
    private var bytesWrittenCounter: Int64 = 0

    init(
        snapshot: DownloadTaskSnapshot,
        partialDirectory: URL,
        downloadsDirectory: URL,
        configuration: DownloadEngineConfiguration,
        networkMonitor: NetworkPathMonitor,
        logger: DiagnosticLogger,
        onUpdate: @escaping @Sendable (DownloadTaskSnapshot, Bool) -> Void
    ) {
        self.initialSnapshot = snapshot
        self.partialDirectory = partialDirectory
        self.downloadsDirectory = downloadsDirectory
        self.configuration = configuration
        self.networkMonitor = networkMonitor
        self.logger = logger
        self.onUpdate = onUpdate
    }

    func requestPause() {
        sendControl(.pause)
    }

    func requestWaitForNetwork(_ reason: DownloadError) {
        sendControl(.waitingForNetwork(reason))
    }

    func requestCancel() {
        sendControl(.cancel)
    }

    private func sendControl(_ signal: ControlSignal) {
        controlLock.lock()
        controlSignal = signal
        let workers = Array(activeWorkers.values)
        let cont = eventContinuation
        controlLock.unlock()

        for worker in workers {
            worker.cancel()
        }
        cont?.yield(.controlSignal(signal))
    }

    private func currentControlSignal() -> ControlSignal {
        controlLock.lock()
        defer { controlLock.unlock() }
        return controlSignal
    }

    private func addBytesWritten(_ delta: Int64) {
        controlLock.lock()
        bytesWrittenCounter += delta
        controlLock.unlock()
    }

    private func consumeBytesWritten() -> Int64 {
        controlLock.lock()
        let v = bytesWrittenCounter
        bytesWrittenCounter = 0
        controlLock.unlock()
        return v
    }

    func run() async -> ForegroundCoordinatorResult {
        var snapshot = initialSnapshot
        let retryPolicy = RetryPolicy(maxAttempts: configuration.maxRetryAttempts)

        // Outer loop supports clean restart when remote file ETag/Last-Modified changes mid-download.
        while true {
            if let earlyResult = checkControlEarly(snapshot: snapshot) {
                return earlyResult
            }

            // Verify network policy before starting or probing.
            let netSnap = networkMonitor.snapshot
            snapshot.lastNetworkInfo = netSnap.interfaceDescription
            if let policyError = checkNetworkPolicy(netSnap) {
                snapshot.status = .waitingForNetwork
                snapshot.error = policyError
                snapshot.currentSpeedBytesPerSecond = 0
                snapshot.activeConnectionCount = 0
                snapshot.updatedAt = Date()
                onUpdate(snapshot, true)
                return .waitingForNetwork(snapshot, reason: policyError)
            }

            let partialURL = partialDirectory.appendingPathComponent(snapshot.partialFileName)
            let needsProbe = snapshot.segments.isEmpty || snapshot.totalBytes == nil

            if needsProbe {
                snapshot.status = .probing
                snapshot.error = nil
                snapshot.updatedAt = Date()
                onUpdate(snapshot, true)

                let probeResult: ProbeResult
                do {
                    probeResult = try await probeWithRetry(
                        url: snapshot.originalURL,
                        options: snapshot.options,
                        retryPolicy: retryPolicy,
                        taskID: snapshot.id
                    )
                } catch let err as DownloadError {
                    if let ctrl = checkControlEarly(snapshot: snapshot) {
                        return ctrl
                    }
                    snapshot.status = .failed
                    snapshot.error = err
                    snapshot.currentSpeedBytesPerSecond = 0
                    snapshot.activeConnectionCount = 0
                    snapshot.updatedAt = Date()
                    onUpdate(snapshot, true)
                    return .failed(snapshot, err)
                } catch {
                    let err = DownloadError.unknown(error.localizedDescription)
                    snapshot.status = .failed
                    snapshot.error = err
                    snapshot.updatedAt = Date()
                    onUpdate(snapshot, true)
                    return .failed(snapshot, err)
                }

                snapshot.resolvedURL = probeResult.finalURL
                snapshot.supportsRange = probeResult.supportsRange
                snapshot.totalBytes = probeResult.totalBytes
                snapshot.etag = probeResult.etag
                snapshot.lastModified = probeResult.lastModified
                snapshot.mimeType = probeResult.mimeType
                snapshot.lastHTTPStatusCode = probeResult.statusCode
                if snapshot.options.suggestedFileName == nil || snapshot.options.suggestedFileName?.isEmpty == true {
                    snapshot.fileName = probeResult.suggestedFilename
                }

                // Handle legitimate 0-byte empty file cleanly.
                if probeResult.isEmptyFile {
                    do {
                        try FileManager.default.createDirectory(at: partialDirectory, withIntermediateDirectories: true)
                        try Data().write(to: partialURL, options: [.atomic])
                        return try await finalizeCompletedDownload(snapshot: snapshot, partialURL: partialURL)
                    } catch let err as DownloadError {
                        snapshot.status = .failed
                        snapshot.error = err
                        onUpdate(snapshot, true)
                        return .failed(snapshot, err)
                    } catch {
                        let err = DownloadError.fileSystemError(error.localizedDescription)
                        snapshot.status = .failed
                        snapshot.error = err
                        onUpdate(snapshot, true)
                        return .failed(snapshot, err)
                    }
                }
            }

            // Guard free disk space before creating/writing partial file.
            if let total = snapshot.totalBytes, total > 0 {
                let remainingNeeded = max(0, total - snapshot.downloadedBytes)
                do {
                    try DiskSpaceGuard.ensureSpaceAvailable(
                        requiredBytes: remainingNeeded,
                        at: downloadsDirectory,
                        safetyMarginBytes: configuration.diskSpaceSafetyMarginBytes
                    )
                } catch let err as DownloadError {
                    logger.log(.error, category: "Storage", err.localizedDescription, taskID: snapshot.id)
                    snapshot.status = .failed
                    snapshot.error = err
                    snapshot.updatedAt = Date()
                    onUpdate(snapshot, true)
                    return .failed(snapshot, err)
                } catch {
                    let err = DownloadError.fileSystemError(error.localizedDescription)
                    snapshot.status = .failed
                    snapshot.error = err
                    onUpdate(snapshot, true)
                    return .failed(snapshot, err)
                }
            }

            let effectiveMaxConnections: Int
            if snapshot.supportsRange {
                effectiveMaxConnections = (snapshot.options.concurrencyPreset ?? configuration.defaultConcurrency).rawValue
            } else {
                effectiveMaxConnections = 1
            }
            let isAdaptive = snapshot.supportsRange && (snapshot.options.adaptiveConcurrency ?? configuration.adaptiveConcurrency)

            snapshot.maxConnectionCount = effectiveMaxConnections
            snapshot.isAdaptiveConcurrency = isAdaptive

            let adaptiveController = AdaptiveConcurrencyController(
                maxConnections: effectiveMaxConnections,
                isAdaptive: isAdaptive,
                initialFileSize: snapshot.totalBytes
            )
            let initialTarget = snapshot.supportsRange ? adaptiveController.targetConnections : 1
            snapshot.targetConnectionCount = initialTarget

            let scheduler = SegmentScheduler(
                totalBytes: snapshot.totalBytes,
                supportsRange: snapshot.supportsRange,
                initialConcurrency: initialTarget,
                minSegmentSize: configuration.minSegmentSizeBytes,
                existingSegments: snapshot.segments
            )
            snapshot.segments = scheduler.snapshots()
            snapshot.downloadedBytes = scheduler.totalDownloadedBytes

            // If all segments were already completed (e.g., finished by Background URLSession before resume), finalize now.
            if scheduler.isAllCompleted && FileManager.default.fileExists(atPath: partialURL.path) {
                do {
                    return try await finalizeCompletedDownload(snapshot: snapshot, partialURL: partialURL)
                } catch let err as DownloadError {
                    snapshot.status = .failed
                    snapshot.error = err
                    onUpdate(snapshot, true)
                    return .failed(snapshot, err)
                } catch {
                    let err = DownloadError.fileSystemError(error.localizedDescription)
                    snapshot.status = .failed
                    snapshot.error = err
                    onUpdate(snapshot, true)
                    return .failed(snapshot, err)
                }
            }

            // Open 64-bit random-access partial file writer.
            let fileWriter: RandomAccessFileWriter
            do {
                try FileManager.default.createDirectory(at: partialDirectory, withIntermediateDirectories: true)
                fileWriter = try RandomAccessFileWriter(url: partialURL)
            } catch let err as DownloadError {
                snapshot.status = .failed
                snapshot.error = err
                onUpdate(snapshot, true)
                return .failed(snapshot, err)
            } catch {
                let err = DownloadError.fileSystemError(error.localizedDescription)
                snapshot.status = .failed
                snapshot.error = err
                onUpdate(snapshot, true)
                return .failed(snapshot, err)
            }

            let transferResult = await executeTransferLoop(
                snapshot: &snapshot,
                scheduler: scheduler,
                adaptiveController: adaptiveController,
                retryPolicy: retryPolicy,
                fileWriter: fileWriter
            )

            try? fileWriter.synchronize()
            fileWriter.close()

            switch transferResult {
            case .completed:
                do {
                    return try await finalizeCompletedDownload(snapshot: snapshot, partialURL: partialURL)
                } catch let err as DownloadError {
                    snapshot.status = .failed
                    snapshot.error = err
                    snapshot.currentSpeedBytesPerSecond = 0
                    snapshot.activeConnectionCount = 0
                    snapshot.updatedAt = Date()
                    onUpdate(snapshot, true)
                    return .failed(snapshot, err)
                } catch {
                    let err = DownloadError.fileSystemError(error.localizedDescription)
                    snapshot.status = .failed
                    snapshot.error = err
                    onUpdate(snapshot, true)
                    return .failed(snapshot, err)
                }

            case .remoteFileChanged(let reason):
                logger.log(.warning, category: "Integrity", "Remote file changed: \(reason)", taskID: snapshot.id)
                if configuration.autoRestartOnRemoteFileChange && snapshot.restartCount < 2 {
                    logger.log(.info, category: "Integrity", "Discarding old partial file and restarting clean from byte 0 (attempt \(snapshot.restartCount + 1)).", taskID: snapshot.id)
                    _ = try? FileManager.default.removeItem(at: partialURL)
                    snapshot.restartCount += 1
                    snapshot.segments = []
                    snapshot.downloadedBytes = 0
                    snapshot.totalBytes = nil
                    snapshot.etag = nil
                    snapshot.lastModified = nil
                    snapshot.error = nil
                    snapshot.currentSpeedBytesPerSecond = 0
                    snapshot.activeConnectionCount = 0
                    snapshot.updatedAt = Date()
                    onUpdate(snapshot, true)
                    continue
                } else {
                    let err = DownloadError.remoteFileChanged(reason: reason)
                    snapshot.status = .failed
                    snapshot.error = err
                    snapshot.currentSpeedBytesPerSecond = 0
                    snapshot.activeConnectionCount = 0
                    snapshot.updatedAt = Date()
                    onUpdate(snapshot, true)
                    return .failed(snapshot, err)
                }

            case .paused:
                snapshot.status = .paused
                snapshot.currentSpeedBytesPerSecond = 0
                snapshot.activeConnectionCount = 0
                snapshot.estimatedRemainingSeconds = nil
                snapshot.updatedAt = Date()
                onUpdate(snapshot, true)
                return .paused(snapshot)

            case .waitingForNetwork(let reason):
                snapshot.status = .waitingForNetwork
                snapshot.error = reason
                snapshot.currentSpeedBytesPerSecond = 0
                snapshot.activeConnectionCount = 0
                snapshot.estimatedRemainingSeconds = nil
                snapshot.updatedAt = Date()
                onUpdate(snapshot, true)
                return .waitingForNetwork(snapshot, reason: reason)

            case .cancelled:
                _ = try? FileManager.default.removeItem(at: partialURL)
                snapshot.status = .cancelled
                snapshot.currentSpeedBytesPerSecond = 0
                snapshot.activeConnectionCount = 0
                snapshot.estimatedRemainingSeconds = nil
                snapshot.updatedAt = Date()
                onUpdate(snapshot, true)
                return .cancelled(snapshot)

            case .failed(let error):
                snapshot.status = .failed
                snapshot.error = error
                snapshot.currentSpeedBytesPerSecond = 0
                snapshot.activeConnectionCount = 0
                snapshot.estimatedRemainingSeconds = nil
                snapshot.updatedAt = Date()
                onUpdate(snapshot, true)
                return .failed(snapshot, error)
            }
        }
    }

    private enum LoopOutcome {
        case completed
        case remoteFileChanged(String)
        case paused
        case waitingForNetwork(DownloadError)
        case cancelled
        case failed(DownloadError)
    }

    private func executeTransferLoop(
        snapshot: inout DownloadTaskSnapshot,
        scheduler: SegmentScheduler,
        adaptiveController: AdaptiveConcurrencyController,
        retryPolicy: RetryPolicy,
        fileWriter: RandomAccessFileWriter
    ) async -> LoopOutcome {
        snapshot.status = .downloading
        snapshot.error = nil
        snapshot.updatedAt = Date()
        onUpdate(snapshot, true)

        let sessionDelegate = StreamingSessionDelegate()
        let opQueue = OperationQueue()
        opQueue.name = "com.lotusdownload.stream.\(snapshot.id.uuidString.prefix(8))"
        opQueue.qualityOfService = .userInitiated
        opQueue.maxConcurrentOperationCount = max(4, min(32, snapshot.maxConnectionCount))

        let sessionConfig = URLSessionConfiguration.ephemeral
        sessionConfig.httpMaximumConnectionsPerHost = max(8, snapshot.maxConnectionCount)
        sessionConfig.timeoutIntervalForRequest = configuration.requestTimeoutSeconds
        sessionConfig.timeoutIntervalForResource = 60 * 60 * 24 // 24 hours for huge files
        sessionConfig.requestCachePolicy = .reloadIgnoringLocalCacheData
        sessionConfig.urlCache = nil
        sessionConfig.allowsCellularAccess = configuration.allowCellular && !configuration.wifiOnly
        sessionConfig.allowsExpensiveNetworkAccess = configuration.allowCellular && !configuration.wifiOnly
        sessionConfig.httpShouldUsePipelining = false

        let urlSession = URLSession(configuration: sessionConfig, delegate: sessionDelegate, delegateQueue: opQueue)
        controlLock.lock()
        self.session = urlSession
        self.bytesWrittenCounter = 0
        controlLock.unlock()

        defer {
            cancelAllActiveWorkers()
            urlSession.invalidateAndCancel()
            controlLock.lock()
            self.session = nil
            self.eventContinuation = nil
            controlLock.unlock()
        }

        let stream = AsyncStream<LoopEvent> { continuation in
            self.controlLock.lock()
            self.eventContinuation = continuation
            self.controlLock.unlock()
        }

        let tickerTask = Task.detached(priority: .utility) { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 500_000_000) // 0.5s
                guard let self else { break }
                self.controlLock.lock()
                let cont = self.eventContinuation
                self.controlLock.unlock()
                cont?.yield(.telemetryTick)
            }
        }
        defer { tickerTask.cancel() }

        var pendingRetryDelays = 0
        var lastTickTime = CFAbsoluteTimeGetCurrent()
        var lastSampleTime = lastTickTime
        var lastPersistTime = lastTickTime
        let startTransferTime = lastTickTime
        let initialDownloadedAtStart = scheduler.totalDownloadedBytes
        var ewmaSpeed: Double = 0
        var terminalOutcome: LoopOutcome?

        let resolvedURL = snapshot.resolvedURL
        let supportsRange = snapshot.supportsRange
        let expectedETag = snapshot.etag
        let expectedLastModified = snapshot.lastModified
        let expectedTotalBytes = snapshot.totalBytes
        let taskOptions = snapshot.options
        let taskID = snapshot.id

        func spawnWorkersUpToTarget() {
            let target = supportsRange ? adaptiveController.targetConnections : 1
            while currentActiveWorkerCount() < target {
                guard let segment = scheduler.claimNextSegment(minSplitSize: configuration.minSegmentSizeBytes) else {
                    break
                }
                let worker = ForegroundSegmentWorker(
                    taskID: taskID,
                    segment: segment,
                    resolvedURL: resolvedURL,
                    supportsRange: supportsRange,
                    expectedETag: expectedETag,
                    expectedLastModified: expectedLastModified,
                    expectedTotalBytes: expectedTotalBytes,
                    options: taskOptions,
                    configuration: configuration,
                    fileWriter: fileWriter,
                    scheduler: scheduler,
                    session: urlSession,
                    sessionDelegate: sessionDelegate,
                    onBytesWritten: { [weak self] delta in
                        self?.addBytesWritten(delta)
                    },
                    logger: logger
                )

                controlLock.lock()
                activeWorkers[segment.id] = worker
                controlLock.unlock()

                let workerTask = Task.detached(priority: .userInitiated) { [weak self] in
                    let outcome = await worker.run()
                    guard let self else { return }
                    self.controlLock.lock()
                    self.activeWorkers.removeValue(forKey: segment.id)
                    self.activeWorkerTasks.removeValue(forKey: segment.id)
                    let cont = self.eventContinuation
                    self.controlLock.unlock()
                    cont?.yield(.workerFinished(segmentID: segment.id, outcome: outcome))
                }

                controlLock.lock()
                activeWorkerTasks[segment.id] = workerTask
                controlLock.unlock()
            }
        }

        // Launch initial batch of workers immediately.
        spawnWorkersUpToTarget()

        if currentActiveWorkerCount() == 0 && scheduler.isAllCompleted {
            return .completed
        }

        for await event in stream {
            switch event {
            case .controlSignal(let sig):
                switch sig {
                case .pause:
                    terminalOutcome = .paused
                case .waitingForNetwork(let err):
                    terminalOutcome = .waitingForNetwork(err)
                case .cancel:
                    terminalOutcome = .cancelled
                case .none:
                    break
                }
                if terminalOutcome != nil {
                    cancelAllActiveWorkers()
                }

            case .telemetryTick:
                if terminalOutcome != nil { break }

                let now = CFAbsoluteTimeGetCurrent()
                let dt = max(0.05, now - lastTickTime)
                lastTickTime = now

                let writtenSinceTick = consumeBytesWritten()
                let instantSpeed = Double(writtenSinceTick) / dt
                if ewmaSpeed <= 0 {
                    ewmaSpeed = instantSpeed
                } else {
                    ewmaSpeed = 0.45 * instantSpeed + 0.55 * ewmaSpeed
                }

                let downloadedNow = scheduler.totalDownloadedBytes
                let totalElapsed = max(0.1, now - startTransferTime)
                let avgSpeed = Double(max(0, downloadedNow - initialDownloadedAtStart)) / totalElapsed

                let activeCount = currentActiveWorkerCount()
                let eval = adaptiveController.evaluate(
                    instantThroughputBytesPerSec: instantSpeed,
                    activeWorkers: activeCount,
                    remainingBytes: scheduler.remainingBytes,
                    minSplitSize: configuration.minSegmentSizeBytes
                )
                if eval.changed {
                    logger.log(
                        .info,
                        category: "Adaptive",
                        "Concurrency adjusted to \(eval.targetConnections) (\(eval.reason.rawValue)), speed=\(ByteFormatting.formatSpeed(ewmaSpeed))",
                        taskID: taskID
                    )
                }

                // Scale up dynamically (including slow-segment work stealing) if allowed.
                spawnWorkersUpToTarget()

                snapshot.segments = scheduler.snapshots()
                snapshot.downloadedBytes = downloadedNow
                snapshot.currentSpeedBytesPerSecond = ewmaSpeed
                snapshot.averageSpeedBytesPerSecond = avgSpeed
                snapshot.peakSpeedBytesPerSecond = max(snapshot.peakSpeedBytesPerSecond, instantSpeed)
                snapshot.activeConnectionCount = currentActiveWorkerCount()
                snapshot.targetConnectionCount = supportsRange ? adaptiveController.targetConnections : 1
                snapshot.lastNetworkInfo = networkMonitor.snapshot.interfaceDescription
                if let total = snapshot.totalBytes, total > downloadedNow, ewmaSpeed > 1 {
                    snapshot.estimatedRemainingSeconds = Double(total - downloadedNow) / ewmaSpeed
                } else {
                    snapshot.estimatedRemainingSeconds = nil
                }

                if now - lastSampleTime >= 1.0 {
                    lastSampleTime = now
                    snapshot.speedHistory.append(
                        SpeedSample(bytesPerSecond: instantSpeed, activeConnections: snapshot.activeConnectionCount)
                    )
                    if snapshot.speedHistory.count > 180 {
                        snapshot.speedHistory.removeFirst(snapshot.speedHistory.count - 180)
                    }
                }

                snapshot.updatedAt = Date()
                let shouldPersist = (now - lastPersistTime >= 2.5)
                if shouldPersist {
                    lastPersistTime = now
                }
                onUpdate(snapshot, shouldPersist)

            case .retryReady:
                pendingRetryDelays = max(0, pendingRetryDelays - 1)
                if terminalOutcome == nil {
                    spawnWorkersUpToTarget()
                }

            case .workerFinished(let segmentID, let outcome):
                switch outcome {
                case .completed(let statusCode, let finalURL):
                    snapshot.lastHTTPStatusCode = statusCode
                    snapshot.resolvedURL = finalURL
                    scheduler.markCompleted(segmentID: segmentID)

                    if terminalOutcome == nil {
                        if scheduler.isAllCompleted {
                            terminalOutcome = .completed
                        } else {
                            spawnWorkersUpToTarget()
                        }
                    }

                case .paused:
                    scheduler.requeuePending(segmentID: segmentID, incrementRetry: false, errorDescription: nil)

                case .failed(let error, let statusCode):
                    if let statusCode {
                        snapshot.lastHTTPStatusCode = statusCode
                    }

                    if case .remoteFileChanged(let reason) = error {
                        scheduler.markFailed(segmentID: segmentID, errorDescription: error.localizedDescription)
                        if terminalOutcome == nil {
                            terminalOutcome = .remoteFileChanged(reason)
                            cancelAllActiveWorkers()
                        }
                        break
                    }

                    if terminalOutcome != nil {
                        scheduler.requeuePending(segmentID: segmentID, incrementRetry: false, errorDescription: nil)
                        break
                    }

                    let currentSeg = scheduler.snapshots().first(where: { $0.id == segmentID })
                    let nextAttempt = (currentSeg?.retryCount ?? 0) + 1
                    let decision = retryPolicy.evaluate(error: error, attempt: nextAttempt)

                    if decision.shouldRetry {
                        scheduler.requeuePending(
                            segmentID: segmentID,
                            incrementRetry: true,
                            errorDescription: error.localizedDescription
                        )
                        if decision.isRateLimitOrOverload {
                            let retryAfter: TimeInterval?
                            if case .httpStatusError(_, let ra, _) = error {
                                retryAfter = ra
                            } else {
                                retryAfter = nil
                            }
                            let adj = adaptiveController.recordRateLimit(retryAfterSeconds: retryAfter)
                            logger.log(
                                .warning,
                                category: "Throttle",
                                "Segment retry #\(nextAttempt) after \(String(format: "%.2f", decision.delaySeconds))s (\(error.localizedDescription)); target concurrency -> \(adj.targetConnections)",
                                taskID: taskID
                            )
                        } else {
                            _ = adaptiveController.recordTransientError()
                            logger.log(
                                .warning,
                                category: "Retry",
                                "Segment retry #\(nextAttempt) after \(String(format: "%.2f", decision.delaySeconds))s: \(error.localizedDescription)",
                                taskID: taskID
                            )
                        }

                        pendingRetryDelays += 1
                        let delayNs = UInt64(max(0.05, decision.delaySeconds) * 1_000_000_000)
                        Task.detached { [weak self] in
                            try? await Task.sleep(nanoseconds: delayNs)
                            guard let self else { return }
                            self.controlLock.lock()
                            let cont = self.eventContinuation
                            self.controlLock.unlock()
                            cont?.yield(.retryReady)
                        }
                    } else {
                        scheduler.markFailed(segmentID: segmentID, errorDescription: error.localizedDescription)
                        logger.log(.error, category: "Worker", "Non-retryable segment error: \(error.localizedDescription)", taskID: taskID)
                        terminalOutcome = .failed(error)
                        cancelAllActiveWorkers()
                    }
                }

                // Update snapshot after every worker completion.
                snapshot.segments = scheduler.snapshots()
                snapshot.downloadedBytes = scheduler.totalDownloadedBytes
                snapshot.activeConnectionCount = currentActiveWorkerCount()
                snapshot.updatedAt = Date()
                onUpdate(snapshot, true)
            }

            if let final = terminalOutcome, currentActiveWorkerCount() == 0 {
                // Drain remaining bytes count cleanly and exit loop.
                _ = consumeBytesWritten()
                snapshot.segments = scheduler.snapshots()
                snapshot.downloadedBytes = scheduler.totalDownloadedBytes
                return final
            }

            // Safety check: if no workers are active, no retries are pending, and work isn't complete, resolve cleanly.
            if terminalOutcome == nil && currentActiveWorkerCount() == 0 && pendingRetryDelays == 0 {
                if scheduler.isAllCompleted {
                    return .completed
                } else {
                    spawnWorkersUpToTarget()
                    if currentActiveWorkerCount() == 0 {
                        return .failed(.unknown("Download stalled with no claimable segments."))
                    }
                }
            }
        }

        return terminalOutcome ?? .paused
    }

    private func probeWithRetry(
        url: URL,
        options: DownloadRequestOptions,
        retryPolicy: RetryPolicy,
        taskID: UUID
    ) async throws -> ProbeResult {
        let probeService = ProbeService(logger: logger)
        var attempt = 0
        while true {
            attempt += 1
            if case .cancel = currentControlSignal() {
                throw DownloadError.cancelled
            }
            if case .pause = currentControlSignal() {
                throw DownloadError.cancelled
            }
            do {
                return try await probeService.probe(
                    url: url,
                    options: options,
                    configuration: configuration,
                    taskID: taskID
                )
            } catch let err as DownloadError {
                let decision = retryPolicy.evaluate(error: err, attempt: attempt)
                if decision.shouldRetry {
                    logger.log(
                        .warning,
                        category: "Probe",
                        "Probe attempt #\(attempt) failed (\(err.localizedDescription)); retrying in \(String(format: "%.2f", decision.delaySeconds))s",
                        taskID: taskID
                    )
                    try? await Task.sleep(nanoseconds: UInt64(decision.delaySeconds * 1_000_000_000))
                    continue
                }
                throw err
            }
        }
    }

    private func finalizeCompletedDownload(
        snapshot initial: DownloadTaskSnapshot,
        partialURL: URL
    ) async throws -> ForegroundCoordinatorResult {
        var snapshot = initial

        // Verify exact final byte size when totalBytes is known.
        let attrs = try FileManager.default.attributesOfItem(atPath: partialURL.path)
        let actualSize = (attrs[.size] as? NSNumber)?.int64Value ?? 0
        if let expectedTotal = snapshot.totalBytes, expectedTotal >= 0, actualSize != expectedTotal {
            throw DownloadError.fileSystemError("Final partial file size mismatch: expected \(expectedTotal) bytes, got \(actualSize) bytes.")
        }
        snapshot.downloadedBytes = actualSize
        if snapshot.totalBytes == nil {
            snapshot.totalBytes = actualSize
        }

        // Optional automatic SHA256 verification when caller supplied an expected hash.
        if let expectedHash = snapshot.options.expectedSHA256, !expectedHash.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            snapshot.status = .verifying
            snapshot.currentSpeedBytesPerSecond = 0
            snapshot.activeConnectionCount = 0
            snapshot.updatedAt = Date()
            onUpdate(snapshot, true)

            let actualHash = try await ChecksumVerifier.computeSHA256(for: partialURL)
            snapshot.computedSHA256 = actualHash
            let matched = ChecksumVerifier.hashesMatch(expectedHash, actualHash)
            snapshot.sha256Matched = matched
            if !matched {
                logger.log(.error, category: "SHA256", "Checksum mismatch: expected \(expectedHash), got \(actualHash)", taskID: snapshot.id)
                throw DownloadError.checksumMismatch(expected: expectedHash, actual: actualHash)
            }
            logger.log(.info, category: "SHA256", "Checksum verified: \(actualHash)", taskID: snapshot.id)
        }

        // Prepare target directory (supports optional subdirectory) & resolve unique filename.
        let targetDir: URL
        if let subdir = snapshot.options.destinationSubdirectory, !subdir.isEmpty {
            targetDir = downloadsDirectory.appendingPathComponent(subdir, isDirectory: true)
        } else {
            targetDir = downloadsDirectory
        }
        try FileManager.default.createDirectory(at: targetDir, withIntermediateDirectories: true)

        let destinationURL = DiskSpaceGuard.uniqueDestinationURL(in: targetDir, preferredFilename: snapshot.fileName)
        try FileManager.default.moveItem(at: partialURL, to: destinationURL)

        snapshot.fileName = destinationURL.lastPathComponent
        let basePath = downloadsDirectory.standardizedFileURL.path
        let destPath = destinationURL.standardizedFileURL.path
        if destPath.hasPrefix(basePath + "/") {
            snapshot.relativeDestinationPath = String(destPath.dropFirst(basePath.count + 1))
        } else {
            snapshot.relativeDestinationPath = destinationURL.lastPathComponent
        }

        snapshot.status = .completed
        snapshot.error = nil
        snapshot.currentSpeedBytesPerSecond = 0
        snapshot.activeConnectionCount = 0
        snapshot.estimatedRemainingSeconds = 0
        snapshot.completedAt = Date()
        snapshot.updatedAt = Date()
        onUpdate(snapshot, true)

        logger.log(
            .info,
            category: "Download",
            "Completed \(snapshot.fileName) (\(ByteFormatting.formatBytes(actualSize))) avg=\(ByteFormatting.formatSpeed(snapshot.averageSpeedBytesPerSecond))",
            taskID: snapshot.id
        )

        return .completed(snapshot, finalFileURL: destinationURL)
    }

    private func checkNetworkPolicy(_ snap: NetworkSnapshot) -> DownloadError? {
        if !snap.isConnected {
            return .networkUnavailable
        }
        if configuration.wifiOnly && !snap.isWiFi && !snap.isWired {
            return .wifiOnlyPolicyBlocked
        }
        if !configuration.allowCellular && snap.isCellular && !snap.isWiFi && !snap.isWired {
            return .cellularBlocked
        }
        return nil
    }

    private func checkControlEarly(snapshot: DownloadTaskSnapshot) -> ForegroundCoordinatorResult? {
        var copy = snapshot
        copy.currentSpeedBytesPerSecond = 0
        copy.activeConnectionCount = 0
        copy.updatedAt = Date()
        switch currentControlSignal() {
        case .none:
            return nil
        case .pause:
            copy.status = .paused
            onUpdate(copy, true)
            return .paused(copy)
        case .waitingForNetwork(let err):
            copy.status = .waitingForNetwork
            copy.error = err
            onUpdate(copy, true)
            return .waitingForNetwork(copy, reason: err)
        case .cancel:
            copy.status = .cancelled
            onUpdate(copy, true)
            return .cancelled(copy)
        }
    }

    private func currentActiveWorkerCount() -> Int {
        controlLock.lock()
        defer { controlLock.unlock() }
        return activeWorkers.count
    }

    private func cancelAllActiveWorkers() {
        controlLock.lock()
        let workers = Array(activeWorkers.values)
        controlLock.unlock()
        for w in workers {
            w.cancel()
        }
    }
}
