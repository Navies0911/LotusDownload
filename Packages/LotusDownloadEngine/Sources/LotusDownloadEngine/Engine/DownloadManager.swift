import Foundation

/// Public, production-grade download manager orchestrating the task queue,
/// priority scheduling, foreground multi-connection execution, official Apple Background URLSession handoff,
/// network path monitoring, crash-safe persistence, and streaming SHA256 verification.
public actor DownloadManager {
    public nonisolated let downloadsDirectory: URL
    public nonisolated let partialDirectory: URL
    public nonisolated let stateDirectory: URL
    public nonisolated let logger: DiagnosticLogger
    public nonisolated let networkMonitor: NetworkPathMonitor

    private let persistenceStore: TaskPersistenceStore
    private let backgroundBridge: BackgroundDownloadBridge?

    private var configuration: DownloadEngineConfiguration
    private var tasksByID: [UUID: DownloadTaskSnapshot] = [:]
    private var taskOrder: [UUID] = []
    private var activeCoordinators: [UUID: ForegroundDownloadCoordinator] = [:]
    private var isInBackgroundMode = false

    private var stateObservers: [UUID: @Sendable ([DownloadTaskSnapshot]) -> Void] = [:]
    private var completionObserver: (@Sendable (DownloadTaskSnapshot) -> Void)?
    private var networkListenerToken: UUID?

    public init(
        downloadsDirectory: URL,
        stateDirectory: URL,
        enableBackgroundSession: Bool = true,
        backgroundSessionIdentifier: String = BackgroundDownloadBridge.defaultSessionIdentifier,
        initialConfiguration: DownloadEngineConfiguration? = nil
    ) throws {
        self.downloadsDirectory = downloadsDirectory
        self.stateDirectory = stateDirectory
        self.partialDirectory = stateDirectory.appendingPathComponent("Partials", isDirectory: true)
        self.logger = DiagnosticLogger()
        self.networkMonitor = NetworkPathMonitor()

        try FileManager.default.createDirectory(at: downloadsDirectory, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: self.partialDirectory, withIntermediateDirectories: true)
        self.persistenceStore = try TaskPersistenceStore(storageDirectory: stateDirectory)

        if enableBackgroundSession {
            self.backgroundBridge = BackgroundDownloadBridge(
                sessionIdentifier: backgroundSessionIdentifier,
                partialDirectory: self.partialDirectory,
                logger: self.logger
            )
        } else {
            self.backgroundBridge = nil
        }

        self.configuration = initialConfiguration ?? .default
    }

    /// Loads persisted tasks and configuration from disk, starts network monitoring, and reconnects background transfers.
    public func start() async {
        let persisted = await persistenceStore.load()
        if let persisted, tasksByID.isEmpty {
            self.configuration = persisted.configuration
            for var snapshot in persisted.tasks {
                // Recover tasks that were running before process termination into resumable state.
                switch snapshot.status {
                case .downloading, .probing, .verifying:
                    snapshot.status = .paused
                    snapshot.currentSpeedBytesPerSecond = 0
                    snapshot.activeConnectionCount = 0
                case .backgroundDownloading:
                    // Keep marked backgroundDownloading if background mappings still exist, else paused.
                    let hasMapping = persisted.backgroundMappings.values.contains { $0.downloadTaskID == snapshot.id }
                    if !hasMapping {
                        snapshot.status = .paused
                    }
                    snapshot.currentSpeedBytesPerSecond = 0
                    snapshot.activeConnectionCount = 0
                default:
                    break
                }
                tasksByID[snapshot.id] = snapshot
                taskOrder.append(snapshot.id)
            }
        }

        networkMonitor.start()
        let token = networkMonitor.addListener { [weak self] netSnap in
            guard let self else { return }
            Task { await self.handleNetworkChange(netSnap) }
        }
        self.networkListenerToken = token

        if let bridge = backgroundBridge {
            let partialNames = Dictionary(uniqueKeysWithValues: tasksByID.values.map { ($0.id, $0.partialFileName) })
            bridge.activate(
                configuration: configuration,
                persistedMappings: persisted?.backgroundMappings ?? [:],
                partialFileNames: partialNames
            ) { [weak self] event in
                guard let self else { return }
                Task { await self.handleBackgroundEvent(event) }
            }
        }

        logger.log(.info, category: "Manager", "Initialized with \(tasksByID.count) persisted task(s).")
        notifyObservers()
        scheduleQueuedTasks()
    }

    public func stop() async {
        if let token = networkListenerToken {
            networkMonitor.removeListener(token)
            networkListenerToken = nil
        }
        networkMonitor.stop()
        for coordinator in activeCoordinators.values {
            coordinator.requestPause()
        }
        await persistState()
    }

    // MARK: - Observers & Queries

    public func setCompletionHandler(_ handler: (@Sendable (DownloadTaskSnapshot) -> Void)?) {
        self.completionObserver = handler
    }

    @discardableResult
    public func addStateObserver(_ observer: @escaping @Sendable ([DownloadTaskSnapshot]) -> Void) -> UUID {
        let id = UUID()
        stateObservers[id] = observer
        observer(allTasks())
        return id
    }

    public func removeStateObserver(_ id: UUID) {
        stateObservers.removeValue(forKey: id)
    }

    public func allTasks() -> [DownloadTaskSnapshot] {
        taskOrder.compactMap { tasksByID[$0] }
    }

    public func task(id: UUID) -> DownloadTaskSnapshot? {
        tasksByID[id]
    }

    public func currentConfiguration() -> DownloadEngineConfiguration {
        configuration
    }

    public func updateConfiguration(_ newConfig: DownloadEngineConfiguration) async {
        self.configuration = newConfig
        logger.log(
            .info,
            category: "Config",
            "Updated config: concurrency=\(newConfig.defaultConcurrency.rawValue), adaptive=\(newConfig.adaptiveConcurrency), wifiOnly=\(newConfig.wifiOnly), allowCellular=\(newConfig.allowCellular)"
        )
        await persistState()
        await handleNetworkChange(networkMonitor.snapshot)
        scheduleQueuedTasks()
    }

    // MARK: - Task Management

    @discardableResult
    public func enqueue(
        url: URL,
        options: DownloadRequestOptions = DownloadRequestOptions(),
        startImmediately: Bool = true
    ) async throws -> DownloadTaskSnapshot {
        guard let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https" else {
            throw DownloadError.invalidURL(url.absoluteString)
        }

        let initialName = HTTPHeaderParser.resolveFilename(
            suggested: options.suggestedFileName,
            contentDisposition: nil,
            finalURL: url
        )
        let maxConn = (options.concurrencyPreset ?? configuration.defaultConcurrency).rawValue
        let adaptive = options.adaptiveConcurrency ?? configuration.adaptiveConcurrency

        let snapshot = DownloadTaskSnapshot(
            originalURL: url,
            resolvedURL: url,
            fileName: initialName,
            options: options,
            status: startImmediately ? .queued : .paused,
            priority: options.priority,
            maxConnectionCount: maxConn,
            isAdaptiveConcurrency: adaptive
        )

        tasksByID[snapshot.id] = snapshot
        taskOrder.insert(snapshot.id, at: 0)
        logger.log(.info, category: "Queue", "Enqueued \(url.absoluteString) (priority=\(options.priority), maxConn=\(maxConn))", taskID: snapshot.id)

        await persistState()
        notifyObservers()
        if startImmediately {
            scheduleQueuedTasks()
        }
        return snapshot
    }

    @discardableResult
    public func enqueueBatch(
        urls: [URL],
        options: DownloadRequestOptions = DownloadRequestOptions()
    ) async -> [DownloadTaskSnapshot] {
        var added: [DownloadTaskSnapshot] = []
        for url in urls {
            if let task = try? await enqueue(url: url, options: options, startImmediately: true) {
                added.append(task)
            }
        }
        return added
    }

    public func pause(taskID: UUID) async {
        if let coordinator = activeCoordinators[taskID] {
            coordinator.requestPause()
            return
        }
        await backgroundBridge?.cancelBackgroundTasks(for: taskID)
        guard var task = tasksByID[taskID], !task.status.isTerminal else { return }
        task.status = .paused
        task.currentSpeedBytesPerSecond = 0
        task.activeConnectionCount = 0
        task.estimatedRemainingSeconds = nil
        task.updatedAt = Date()
        tasksByID[taskID] = task
        await persistState()
        notifyObservers()
        scheduleQueuedTasks()
    }

    public func resume(taskID: UUID) async {
        guard var task = tasksByID[taskID] else { return }
        guard task.status == .paused || task.status == .failed || task.status == .waitingForNetwork || task.status == .cancelled else {
            return
        }
        if task.status == .cancelled {
            task.segments = []
            task.downloadedBytes = 0
        }
        task.status = .queued
        task.error = nil
        task.updatedAt = Date()
        tasksByID[taskID] = task
        logger.log(.info, category: "Queue", "Resuming \(task.fileName)", taskID: taskID)
        await persistState()
        notifyObservers()
        scheduleQueuedTasks()
    }

    public func pauseAll() async {
        for id in taskOrder {
            if let status = tasksByID[id]?.status,
               status == .downloading || status == .probing || status == .queued || status == .backgroundDownloading {
                await pause(taskID: id)
            }
        }
    }

    public func resumeAll() async {
        for id in taskOrder.reversed() {
            if let status = tasksByID[id]?.status,
               status == .paused || status == .waitingForNetwork {
                await resume(taskID: id)
            }
        }
    }

    public func cancel(taskID: UUID) async {
        if let coordinator = activeCoordinators[taskID] {
            coordinator.requestCancel()
            return
        }
        await backgroundBridge?.cancelBackgroundTasks(for: taskID)
        guard var task = tasksByID[taskID] else { return }
        let partialURL = partialDirectory.appendingPathComponent(task.partialFileName)
        _ = try? FileManager.default.removeItem(at: partialURL)
        task.status = .cancelled
        task.segments = []
        task.downloadedBytes = 0
        task.currentSpeedBytesPerSecond = 0
        task.activeConnectionCount = 0
        task.updatedAt = Date()
        tasksByID[taskID] = task
        await persistState()
        notifyObservers()
        scheduleQueuedTasks()
    }

    public func restart(taskID: UUID) async {
        if let coordinator = activeCoordinators[taskID] {
            coordinator.requestPause()
            // Wait briefly for coordinator teardown before resetting state
            try? await Task.sleep(nanoseconds: 150_000_000)
        }
        await backgroundBridge?.cancelBackgroundTasks(for: taskID)
        guard var task = tasksByID[taskID] else { return }
        let partialURL = partialDirectory.appendingPathComponent(task.partialFileName)
        _ = try? FileManager.default.removeItem(at: partialURL)

        task.status = .queued
        task.resolvedURL = task.originalURL
        task.segments = []
        task.downloadedBytes = 0
        task.totalBytes = nil
        task.etag = nil
        task.lastModified = nil
        task.computedSHA256 = nil
        task.sha256Matched = nil
        task.speedHistory = []
        task.error = nil
        task.completedAt = nil
        task.currentSpeedBytesPerSecond = 0
        task.averageSpeedBytesPerSecond = 0
        task.peakSpeedBytesPerSecond = 0
        task.activeConnectionCount = 0
        task.updatedAt = Date()
        tasksByID[taskID] = task

        logger.log(.info, category: "Queue", "Restarting \(task.fileName) from byte 0", taskID: taskID)
        await persistState()
        notifyObservers()
        scheduleQueuedTasks()
    }

    public func delete(taskID: UUID, deleteLocalFile: Bool = false) async {
        if let coordinator = activeCoordinators[taskID] {
            coordinator.requestCancel()
        }
        await backgroundBridge?.cancelBackgroundTasks(for: taskID)
        if let task = tasksByID[taskID] {
            let partialURL = partialDirectory.appendingPathComponent(task.partialFileName)
            _ = try? FileManager.default.removeItem(at: partialURL)
            if deleteLocalFile, let rel = task.relativeDestinationPath {
                let fileURL = downloadsDirectory.appendingPathComponent(rel)
                _ = try? FileManager.default.removeItem(at: fileURL)
            }
        }
        tasksByID.removeValue(forKey: taskID)
        taskOrder.removeAll { $0 == taskID }
        await persistState()
        notifyObservers()
        scheduleQueuedTasks()
    }

    public func setPriority(_ priority: DownloadPriority, for taskID: UUID) async {
        guard var task = tasksByID[taskID] else { return }
        task.priority = priority
        task.options.priority = priority
        task.updatedAt = Date()
        tasksByID[taskID] = task
        await persistState()
        notifyObservers()
        scheduleQueuedTasks()
    }

    /// Computes streaming SHA256 for a completed file and updates the task snapshot.
    @discardableResult
    public func verifySHA256(taskID: UUID, expectedHash: String? = nil) async throws -> String {
        guard let task = tasksByID[taskID] else {
            throw DownloadError.unknown("Task not found.")
        }
        let targetURL: URL
        if task.status == .completed, let rel = task.relativeDestinationPath {
            targetURL = downloadsDirectory.appendingPathComponent(rel)
        } else {
            targetURL = partialDirectory.appendingPathComponent(task.partialFileName)
        }
        let hash = try await ChecksumVerifier.computeSHA256(for: targetURL)
        if var updated = tasksByID[taskID] {
            updated.computedSHA256 = hash
            let reference = expectedHash ?? updated.options.expectedSHA256
            if let reference, !reference.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                updated.options.expectedSHA256 = reference
                updated.sha256Matched = ChecksumVerifier.hashesMatch(reference, hash)
            }
            updated.updatedAt = Date()
            tasksByID[taskID] = updated
            await persistState()
            notifyObservers()
        }
        return hash
    }

    /// Returns the absolute local URL of a completed download if present on disk.
    public func localFileURL(for taskID: UUID) -> URL? {
        guard let task = tasksByID[taskID],
              let rel = task.relativeDestinationPath else { return nil }
        let url = downloadsDirectory.appendingPathComponent(rel)
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    /// Awaits completion (or terminal error/cancellation) of `taskID` — ideal for integration tests & CLI benchmarks.
    public func waitUntilFinished(taskID: UUID, timeoutSeconds: TimeInterval = 300) async throws -> DownloadTaskSnapshot {
        let deadline = Date().addingTimeInterval(timeoutSeconds)
        while Date() < deadline {
            if let task = tasksByID[taskID], task.status.isTerminal {
                return task
            }
            try await Task.sleep(nanoseconds: 50_000_000) // 50ms
        }
        throw DownloadError.timeout("Timed out waiting for task \(taskID.uuidString)")
    }

    // MARK: - Foreground <-> Apple Background URLSession Transitions

    /// Transitions active foreground downloads smoothly onto Apple's official Background URLSession.
    public func handleAppDidEnterBackground() async {
        guard configuration.enableBackgroundTransfers, let bridge = backgroundBridge else {
            return
        }
        isInBackgroundMode = true
        let activeIDs = Array(activeCoordinators.keys)
        guard !activeIDs.isEmpty else { return }

        logger.log(.info, category: "Lifecycle", "App entering background; checkpointing \(activeIDs.count) active task(s) for Background URLSession handoff.")

        for id in activeIDs {
            activeCoordinators[id]?.requestPause()
        }

        // Allow brief checkpoint grace so workers flush buffers & close descriptors cleanly.
        let deadline = Date().addingTimeInterval(2.5)
        while !activeCoordinators.isEmpty && Date() < deadline {
            try? await Task.sleep(nanoseconds: 50_000_000)
        }

        for id in activeIDs {
            guard var task = tasksByID[id], !task.status.isTerminal else { continue }
            let scheduled = bridge.scheduleBackgroundSegments(for: task, configuration: configuration)
            if !scheduled.isEmpty {
                task.status = .backgroundDownloading
                task.currentSpeedBytesPerSecond = 0
                task.activeConnectionCount = scheduled.count
                task.updatedAt = Date()
                for mapping in scheduled {
                    if let idx = task.segments.firstIndex(where: { $0.id == mapping.segmentID }) {
                        task.segments[idx].state = .backgroundActive
                    }
                }
                tasksByID[id] = task
            }
        }

        await persistState()
        notifyObservers()
    }

    /// Reclaims control when the app returns to foreground so full multi-connection acceleration resumes.
    public func handleAppWillEnterForeground() async {
        isInBackgroundMode = false
        guard let bridge = backgroundBridge else {
            scheduleQueuedTasks()
            return
        }

        let bgTaskIDs = tasksByID.values.filter { $0.status == .backgroundDownloading }.map(\.id)
        if !bgTaskIDs.isEmpty {
            logger.log(.info, category: "Lifecycle", "App returning to foreground; transitioning \(bgTaskIDs.count) background task(s) back to high-speed multi-connection engine.")
            await bridge.cancelAllBackgroundTasks()
            for id in bgTaskIDs {
                if var task = tasksByID[id], task.status == .backgroundDownloading {
                    for idx in task.segments.indices where task.segments[idx].state == .backgroundActive {
                        task.segments[idx].state = .pending
                    }
                    task.status = .queued
                    task.activeConnectionCount = 0
                    task.updatedAt = Date()
                    tasksByID[id] = task
                }
            }
            await persistState()
            notifyObservers()
        }
        scheduleQueuedTasks()
    }

    public func handleSystemBackgroundEvents(identifier: String, completionHandler: @escaping @Sendable () -> Void) {
        if let bridge = backgroundBridge {
            bridge.handleSystemBackgroundEvents(
                identifier: identifier,
                configuration: configuration,
                completionHandler: completionHandler
            )
        } else {
            DispatchQueue.main.async { completionHandler() }
        }
    }

    // MARK: - Internal Scheduling & Event Handling

    private func scheduleQueuedTasks() {
        guard !isInBackgroundMode else { return }

        let netSnap = networkMonitor.snapshot
        let policyOK = netSnap.satisfiesPolicy(wifiOnly: configuration.wifiOnly, allowCellular: configuration.allowCellular)

        let queuedTasks = tasksByID.values
            .filter { $0.status == .queued }
            .sorted { lhs, rhs in
                if lhs.priority != rhs.priority {
                    return lhs.priority > rhs.priority
                }
                return lhs.createdAt < rhs.createdAt
            }

        for task in queuedTasks {
            if activeCoordinators.count >= configuration.maxConcurrentTasks {
                break
            }
            if activeCoordinators[task.id] != nil {
                continue
            }
            if !policyOK {
                var waiting = task
                waiting.status = .waitingForNetwork
                waiting.error = !netSnap.isConnected ? .networkUnavailable : (configuration.wifiOnly ? .wifiOnlyPolicyBlocked : .cellularBlocked)
                waiting.updatedAt = Date()
                tasksByID[task.id] = waiting
                continue
            }
            startForegroundCoordinator(for: task)
        }

        notifyObservers()
    }

    private func startForegroundCoordinator(for snapshot: DownloadTaskSnapshot) {
        let coordinator = ForegroundDownloadCoordinator(
            snapshot: snapshot,
            partialDirectory: partialDirectory,
            downloadsDirectory: downloadsDirectory,
            configuration: configuration,
            networkMonitor: networkMonitor,
            logger: logger
        ) { [weak self] updated, shouldPersist in
            guard let self else { return }
            Task { await self.applyCoordinatorUpdate(updated, persist: shouldPersist) }
        }

        activeCoordinators[snapshot.id] = coordinator

        Task.detached(priority: .userInitiated) { [weak self] in
            let result = await coordinator.run()
            guard let self else { return }
            await self.handleCoordinatorFinished(taskID: snapshot.id, result: result)
        }
    }

    private func applyCoordinatorUpdate(_ snapshot: DownloadTaskSnapshot, persist: Bool) async {
        guard tasksByID[snapshot.id] != nil else { return }
        tasksByID[snapshot.id] = snapshot
        if persist {
            await persistState()
        }
        notifyObservers()
    }

    private func handleCoordinatorFinished(taskID: UUID, result: ForegroundCoordinatorResult) async {
        activeCoordinators.removeValue(forKey: taskID)

        guard tasksByID[taskID] != nil else {
            scheduleQueuedTasks()
            return
        }

        switch result {
        case .completed(let updated, _):
            tasksByID[taskID] = updated
            await persistState()
            notifyObservers()
            completionObserver?(updated)

        case .paused(let updated):
            tasksByID[taskID] = updated
            await persistState()
            notifyObservers()

        case .waitingForNetwork(let updated, _):
            tasksByID[taskID] = updated
            await persistState()
            notifyObservers()

        case .cancelled(let updated):
            tasksByID[taskID] = updated
            await persistState()
            notifyObservers()

        case .failed(let updated, _):
            tasksByID[taskID] = updated
            await persistState()
            notifyObservers()
        }

        scheduleQueuedTasks()
    }

    private func handleNetworkChange(_ netSnap: NetworkSnapshot) async {
        logger.log(.info, category: "Network", "Network path updated: \(netSnap.interfaceDescription)")
        let policyOK = netSnap.satisfiesPolicy(wifiOnly: configuration.wifiOnly, allowCellular: configuration.allowCellular)

        if !policyOK {
            let reason: DownloadError = !netSnap.isConnected
                ? .networkUnavailable
                : (configuration.wifiOnly ? .wifiOnlyPolicyBlocked : .cellularBlocked)

            for (_, coordinator) in activeCoordinators {
                coordinator.requestWaitForNetwork(reason)
            }
            for id in taskOrder {
                if var task = tasksByID[id], task.status == .queued {
                    task.status = .waitingForNetwork
                    task.error = reason
                    task.updatedAt = Date()
                    tasksByID[id] = task
                }
            }
            await persistState()
            notifyObservers()
        } else {
            var resumedAny = false
            for id in taskOrder {
                if var task = tasksByID[id], task.status == .waitingForNetwork {
                    task.status = .queued
                    task.error = nil
                    task.updatedAt = Date()
                    tasksByID[id] = task
                    resumedAny = true
                }
            }
            if resumedAny {
                await persistState()
                notifyObservers()
                scheduleQueuedTasks()
            }
        }
    }

    private func handleBackgroundEvent(_ event: BackgroundBridgeEvent) async {
        switch event {
        case .segmentProgress(let taskID, let segmentID, let requestStartOffset, let bytesWritten):
            guard var task = tasksByID[taskID] else { return }
            if let idx = task.segments.firstIndex(where: { $0.id == segmentID }) {
                let seg = task.segments[idx]
                let prior = max(0, requestStartOffset - seg.startOffset)
                let computed = prior + bytesWritten
                if let total = seg.totalBytes {
                    task.segments[idx].downloadedBytes = min(total, max(seg.downloadedBytes, computed))
                } else {
                    task.segments[idx].downloadedBytes = max(seg.downloadedBytes, computed)
                }
            }
            task.downloadedBytes = task.segments.reduce(into: Int64(0)) { $0 += $1.downloadedBytes }
            task.updatedAt = Date()
            tasksByID[taskID] = task
            notifyObservers()

        case .segmentMerged(let taskID, let segmentID, let requestStartOffset, let bytesWritten, let statusCode, let isFullFileFallback):
            guard var task = tasksByID[taskID] else { return }
            if let statusCode {
                task.lastHTTPStatusCode = statusCode
            }

            if isFullFileFallback {
                task.downloadedBytes = bytesWritten
                if task.totalBytes == nil {
                    task.totalBytes = bytesWritten
                }
                for idx in task.segments.indices {
                    task.segments[idx].state = .completed
                    task.segments[idx].downloadedBytes = bytesWritten
                }
            } else if let idx = task.segments.firstIndex(where: { $0.id == segmentID }) {
                let seg = task.segments[idx]
                let prior = max(0, requestStartOffset - seg.startOffset)
                let totalWrittenForSeg = prior + bytesWritten
                if let total = seg.totalBytes, totalWrittenForSeg >= total {
                    task.segments[idx].downloadedBytes = total
                    task.segments[idx].state = .completed
                } else {
                    task.segments[idx].downloadedBytes = max(seg.downloadedBytes, totalWrittenForSeg)
                    task.segments[idx].state = .pending
                }
                task.downloadedBytes = task.segments.reduce(into: Int64(0)) { $0 += $1.downloadedBytes }
            }

            task.updatedAt = Date()
            tasksByID[taskID] = task

            let allDone = isFullFileFallback || (!task.segments.isEmpty && task.segments.allSatisfy { $0.state == .completed })
            if allDone {
                await finalizeBackgroundCompletedTask(taskID: taskID)
            } else if isInBackgroundMode, let bridge = backgroundBridge {
                // Schedule next unstarted background slices if any remain while still in background!
                let activeBg = task.segments.filter { $0.state == .backgroundActive }.count
                if activeBg == 0 {
                    let nextMappings = bridge.scheduleBackgroundSegments(for: task, configuration: configuration)
                    for m in nextMappings {
                        if let idx = task.segments.firstIndex(where: { $0.id == m.segmentID }) {
                            task.segments[idx].state = .backgroundActive
                        }
                    }
                    tasksByID[taskID] = task
                }
            }

            await persistState()
            notifyObservers()

        case .segmentFailed(let taskID, let segmentID, let error):
            guard var task = tasksByID[taskID] else { return }
            if let idx = task.segments.firstIndex(where: { $0.id == segmentID }) {
                task.segments[idx].state = .pending
                task.segments[idx].lastError = error.localizedDescription
            }
            task.error = error
            task.status = .paused
            task.updatedAt = Date()
            tasksByID[taskID] = task
            await persistState()
            notifyObservers()

        case .remoteFileChanged(let taskID, let reason):
            await backgroundBridge?.cancelBackgroundTasks(for: taskID)
            guard var task = tasksByID[taskID] else { return }
            let partialURL = partialDirectory.appendingPathComponent(task.partialFileName)
            _ = try? FileManager.default.removeItem(at: partialURL)
            task.status = .failed
            task.error = .remoteFileChanged(reason: reason)
            task.segments = []
            task.downloadedBytes = 0
            task.updatedAt = Date()
            tasksByID[taskID] = task
            await persistState()
            notifyObservers()
        }
    }

    private func finalizeBackgroundCompletedTask(taskID: UUID) async {
        guard var task = tasksByID[taskID] else { return }
        let partialURL = partialDirectory.appendingPathComponent(task.partialFileName)
        guard FileManager.default.fileExists(atPath: partialURL.path) else { return }

        do {
            let targetDir: URL
            if let subdir = task.options.destinationSubdirectory, !subdir.isEmpty {
                targetDir = downloadsDirectory.appendingPathComponent(subdir, isDirectory: true)
            } else {
                targetDir = downloadsDirectory
            }
            try FileManager.default.createDirectory(at: targetDir, withIntermediateDirectories: true)
            let destURL = DiskSpaceGuard.uniqueDestinationURL(in: targetDir, preferredFilename: task.fileName)
            try FileManager.default.moveItem(at: partialURL, to: destURL)

            task.fileName = destURL.lastPathComponent
            let basePath = downloadsDirectory.standardizedFileURL.path
            let destPath = destURL.standardizedFileURL.path
            if destPath.hasPrefix(basePath + "/") {
                task.relativeDestinationPath = String(destPath.dropFirst(basePath.count + 1))
            } else {
                task.relativeDestinationPath = destURL.lastPathComponent
            }

            task.status = .completed
            task.error = nil
            task.activeConnectionCount = 0
            task.currentSpeedBytesPerSecond = 0
            task.estimatedRemainingSeconds = 0
            task.completedAt = Date()
            task.updatedAt = Date()
            tasksByID[taskID] = task

            logger.log(.info, category: "BackgroundSession", "Background download finalized: \(task.fileName)", taskID: taskID)
            await persistState()
            notifyObservers()
            completionObserver?(task)
        } catch {
            task.status = .failed
            task.error = .fileSystemError(error.localizedDescription)
            task.updatedAt = Date()
            tasksByID[taskID] = task
            await persistState()
            notifyObservers()
        }
    }

    private func persistState() async {
        let state = PersistedEngineState(
            schemaVersion: 1,
            configuration: configuration,
            tasks: allTasks(),
            backgroundMappings: backgroundBridge?.currentMappings() ?? [:]
        )
        do {
            try await persistenceStore.save(state)
        } catch {
            logger.log(.error, category: "Persistence", "Failed to save state: \(error.localizedDescription)")
        }
    }

    private func notifyObservers() {
        let snapshot = allTasks()
        for observer in stateObservers.values {
            observer(snapshot)
        }
    }
}
