import Foundation
import SwiftUI
import UIKit
import UserNotifications
import LotusDownloadEngine

/// Central UI state coordinator bridging `LotusDownloadEngine.DownloadManager` with SwiftUI views,
/// iOS app lifecycle transitions, Background URLSession events, local notifications, and Share Extension handoffs.
@MainActor
final class AppState: ObservableObject {
    static let shared = AppState()

    @Published var tasks: [DownloadTaskSnapshot] = []
    @Published var configuration: DownloadEngineConfiguration = .default
    @Published var networkSnapshot: NetworkSnapshot = NetworkSnapshot()
    @Published var logs: [DiagnosticLogEntry] = []
    @Published var selectedTab: Int = 0
    @Published var alertMessage: String?

    @AppStorage("lotus_language") var languageRaw: String = AppLanguage.system.rawValue {
        didSet { objectWillChange.send() }
    }
    @AppStorage("lotus_theme") var themeRaw: String = AppTheme.system.rawValue {
        didSet { objectWillChange.send() }
    }

    var language: AppLanguage {
        get { AppLanguage(rawValue: languageRaw) ?? .system }
        set { languageRaw = newValue.rawValue }
    }

    var theme: AppTheme {
        get { AppTheme(rawValue: themeRaw) ?? .system }
        set { themeRaw = newValue.rawValue }
    }

    var strings: AppStrings {
        AppStrings(language: language)
    }

    let downloadsDirectory: URL
    let stateDirectory: URL
    let downloadManager: DownloadManager

    private var didBootstrap = false

    private init() {
        let fm = FileManager.default
        let docs = fm.urls(for: .documentDirectory, in: .userDomainMask).first
            ?? fm.temporaryDirectory
        let appSupport = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? fm.temporaryDirectory

        self.downloadsDirectory = docs.appendingPathComponent("Downloads", isDirectory: true)
        self.stateDirectory = appSupport.appendingPathComponent("LotusDownloadState", isDirectory: true)

        do {
            try fm.createDirectory(at: downloadsDirectory, withIntermediateDirectories: true)
            try fm.createDirectory(at: stateDirectory, withIntermediateDirectories: true)
            self.downloadManager = try DownloadManager(
                downloadsDirectory: downloadsDirectory,
                stateDirectory: stateDirectory,
                enableBackgroundSession: true
            )
        } catch {
            fatalError("Failed to initialize LotusDownloadEngine storage: \(error)")
        }
    }

    var activeDownloadCount: Int {
        tasks.filter { $0.status.isActive || $0.status == .queued }.count
    }

    var totalLiveSpeedBytesPerSecond: Double {
        tasks
            .filter { $0.status == .downloading }
            .reduce(0) { $0 + $1.currentSpeedBytesPerSecond }
    }

    func bootstrapIfNeeded() async {
        guard !didBootstrap else { return }
        didBootstrap = true

        await downloadManager.start()
        self.configuration = await downloadManager.currentConfiguration()
        self.tasks = await downloadManager.allTasks()
        self.networkSnapshot = downloadManager.networkMonitor.snapshot
        self.logs = downloadManager.logger.allEntries()

        _ = await downloadManager.addStateObserver { [weak self] updatedTasks in
            Task { @MainActor in
                self?.tasks = updatedTasks
            }
        }

        _ = downloadManager.networkMonitor.addListener { [weak self] net in
            Task { @MainActor in
                self?.networkSnapshot = net
            }
        }

        _ = downloadManager.logger.addListener { [weak self] entry in
            Task { @MainActor in
                guard let self else { return }
                self.logs.append(entry)
                if self.logs.count > 1000 {
                    self.logs.removeFirst(self.logs.count - 1000)
                }
            }
        }

        await downloadManager.setCompletionHandler { [weak self] completedTask in
            Task { @MainActor in
                self?.postCompletionNotification(for: completedTask)
            }
        }

        requestNotificationPermission()
        await ingestPendingSharedItems()
    }

    // MARK: - Lifecycle & Background URLSession

    func handleScenePhaseChange(_ phase: ScenePhase) {
        switch phase {
        case .active:
            Task {
                await downloadManager.handleAppWillEnterForeground()
                await ingestPendingSharedItems()
            }
        case .background:
            var bgTaskID: UIBackgroundTaskIdentifier = .invalid
            bgTaskID = UIApplication.shared.beginBackgroundTask(withName: "LotusDownloadHandoff") {
                if bgTaskID != .invalid {
                    UIApplication.shared.endBackgroundTask(bgTaskID)
                    bgTaskID = .invalid
                }
            }
            Task {
                await downloadManager.handleAppDidEnterBackground()
                if bgTaskID != .invalid {
                    UIApplication.shared.endBackgroundTask(bgTaskID)
                    bgTaskID = .invalid
                }
            }
        default:
            break
        }
    }

    func handleBackgroundURLSessionEvents(identifier: String, completionHandler: @escaping @Sendable () -> Void) {
        Task {
            await bootstrapIfNeeded()
            await downloadManager.handleSystemBackgroundEvents(identifier: identifier, completionHandler: completionHandler)
        }
    }

    func handleIncomingURL(_ url: URL) {
        if let pending = SharedQueueBridge.parseCustomSchemeURL(url) {
            Task {
                await enqueuePendingSharedItem(pending)
                self.selectedTab = 0
            }
        }
    }

    func ingestPendingSharedItems() async {
        let items = SharedQueueBridge.drainPendingItems()
        for item in items {
            await enqueuePendingSharedItem(item)
        }
    }

    private func enqueuePendingSharedItem(_ item: PendingSharedDownload) async {
        guard let url = URL(string: item.urlString.trimmingCharacters(in: .whitespacesAndNewlines)) else {
            return
        }
        var opts = DownloadRequestOptions()
        opts.referer = item.referer
        opts.suggestedFileName = item.suggestedFileName
        do {
            _ = try await downloadManager.enqueue(url: url, options: opts)
        } catch {
            alertMessage = error.localizedDescription
        }
    }

    // MARK: - User Actions

    func addDownload(urlString: String, options: DownloadRequestOptions = DownloadRequestOptions()) async {
        let trimmed = urlString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: trimmed),
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https" else {
            alertMessage = strings.t("Please enter a valid HTTP or HTTPS URL.", "请输入有效的 HTTP 或 HTTPS 下载链接。")
            return
        }
        do {
            _ = try await downloadManager.enqueue(url: url, options: options)
        } catch {
            alertMessage = error.localizedDescription
        }
    }

    func addBatchDownloads(rawText: String, baseOptions: DownloadRequestOptions = DownloadRequestOptions()) async -> Int {
        let lines = rawText
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }

        var urls: [URL] = []
        for line in lines {
            if let url = URL(string: line),
               let scheme = url.scheme?.lowercased(),
               scheme == "http" || scheme == "https" {
                urls.append(url)
            }
        }
        guard !urls.isEmpty else {
            alertMessage = strings.t("No valid HTTP/HTTPS URLs found.", "未检测到有效的 HTTP/HTTPS 链接。")
            return 0
        }
        let added = await downloadManager.enqueueBatch(urls: urls, options: baseOptions)
        return added.count
    }

    func pasteAndDownloadFromClipboard() async {
        guard let raw = UIPasteboard.general.string?.trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty else {
            alertMessage = strings.t("Clipboard does not contain text.", "剪贴板中没有文本内容。")
            return
        }
        let lines = raw.components(separatedBy: .newlines).filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
        if lines.count > 1 {
            _ = await addBatchDownloads(rawText: raw)
        } else {
            await addDownload(urlString: raw)
        }
    }

    func updateConfiguration(_ updated: DownloadEngineConfiguration) {
        self.configuration = updated
        Task {
            await downloadManager.updateConfiguration(updated)
        }
    }

    func pause(taskID: UUID) {
        Task { await downloadManager.pause(taskID: taskID) }
    }

    func resume(taskID: UUID) {
        Task { await downloadManager.resume(taskID: taskID) }
    }

    func pauseAll() {
        Task { await downloadManager.pauseAll() }
    }

    func resumeAll() {
        Task { await downloadManager.resumeAll() }
    }

    func cancel(taskID: UUID) {
        Task { await downloadManager.cancel(taskID: taskID) }
    }

    func restart(taskID: UUID) {
        Task { await downloadManager.restart(taskID: taskID) }
    }

    func delete(taskID: UUID, deleteLocalFile: Bool = false) {
        Task { await downloadManager.delete(taskID: taskID, deleteLocalFile: deleteLocalFile) }
    }

    func setPriority(_ priority: DownloadPriority, for taskID: UUID) {
        Task { await downloadManager.setPriority(priority, for: taskID) }
    }

    func clearCompletedTasks() {
        let completedIDs = tasks.filter { $0.status == .completed || $0.status == .cancelled }.map(\.id)
        Task {
            for id in completedIDs {
                await downloadManager.delete(taskID: id, deleteLocalFile: false)
            }
        }
    }

    func localFileURL(for task: DownloadTaskSnapshot) -> URL? {
        guard let rel = task.relativeDestinationPath else { return nil }
        let url = downloadsDirectory.appendingPathComponent(rel)
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    func verifySHA256(taskID: UUID, expectedHash: String?) async throws -> String {
        try await downloadManager.verifySHA256(taskID: taskID, expectedHash: expectedHash)
    }

    // MARK: - Notifications

    private func requestNotificationPermission() {
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound, .badge]) { _, _ in }
    }

    private func postCompletionNotification(for task: DownloadTaskSnapshot) {
        let content = UNMutableNotificationContent()
        content.title = strings.t("Download Completed", "下载完成")
        let sizeText = ByteFormatting.formatBytes(task.totalBytes ?? task.downloadedBytes)
        content.body = "\(task.fileName) (\(sizeText))"
        content.sound = .default

        let request = UNNotificationRequest(
            identifier: "lotus.done.\(task.id.uuidString)",
            content: content,
            trigger: nil
        )
        UNUserNotificationCenter.current().add(request)
    }
}
