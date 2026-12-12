import SwiftUI
import UIKit
import LotusDownloadEngine

struct SettingsView: View {
    @EnvironmentObject private var appState: AppState
    @State private var downloadsSizeBytes: Int64 = 0
    @State private var partialsSizeBytes: Int64 = 0
    @State private var freeDiskBytes: Int64 = 0
    @State private var showingLogsSheet = false
    @State private var showingBackgroundInfo = false

    var body: some View {
        let s = appState.strings
        NavigationStack {
            Form {
                Section(s.t("Download Engine", "下载引擎")) {
                    Picker(s.t("Default Connections", "默认并发连接数"), selection: configBinding(\.defaultConcurrency)) {
                        ForEach(ConcurrencyPreset.allCases) { preset in
                            Text("\(preset.rawValue)").tag(preset)
                        }
                    }

                    Toggle(s.t("Adaptive Concurrency", "自适应并发调度"), isOn: configBinding(\.adaptiveConcurrency))

                    Stepper(
                        s.t("Max Simultaneous Tasks: \(appState.configuration.maxConcurrentTasks)",
                            "同时下载任务数：\(appState.configuration.maxConcurrentTasks)"),
                        value: configBinding(\.maxConcurrentTasks),
                        in: 1...6
                    )

                    Toggle(
                        s.t("Auto-Restart on File Change", "源文件变化时自动重下"),
                        isOn: configBinding(\.autoRestartOnRemoteFileChange)
                    )

                    VStack(alignment: .leading, spacing: 4) {
                        Text(s.t("Default User-Agent", "默认 User-Agent"))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        TextField("User-Agent", text: configBinding(\.defaultUserAgent))
                            .font(.caption.monospaced())
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                    }
                }

                Section(s.t("Network Policy", "网络策略")) {
                    Toggle(s.t("Wi-Fi Only Mode", "仅 Wi-Fi 下载模式"), isOn: configBinding(\.wifiOnly))

                    Toggle(s.t("Allow Cellular Downloads", "允许蜂窝网络下载"), isOn: configBinding(\.allowCellular))
                        .disabled(appState.configuration.wifiOnly)

                    LabeledContent(s.t("Current Network", "当前网络状态")) {
                        Text(appState.networkSnapshot.interfaceDescription)
                            .foregroundStyle(.secondary)
                    }
                }

                Section {
                    Toggle(
                        s.t("Background URLSession Handoff", "后台下载接管 (Background URLSession)"),
                        isOn: configBinding(\.enableBackgroundTransfers)
                    )

                    if appState.configuration.enableBackgroundTransfers {
                        Stepper(
                            s.t("Background Slices per Task: \(appState.configuration.maxBackgroundSegmentsPerTask)",
                                "后台并发分片数：\(appState.configuration.maxBackgroundSegmentsPerTask)"),
                            value: configBinding(\.maxBackgroundSegmentsPerTask),
                            in: 1...4
                        )
                    }

                    Button {
                        showingBackgroundInfo = true
                    } label: {
                        Label(
                            s.t("How iOS Background Downloads Work", "了解 iOS 后台下载机制与系统限制"),
                            systemImage: "info.circle"
                        )
                    }
                } header: {
                    Text(s.t("Background Execution", "后台下载"))
                } footer: {
                    Text(s.t(
                        "Uses Apple's official Background URLSession (nsurlsessiond). No fake audio/location keep-alive hacks.",
                        "严格基于 Apple 官方 Background URLSession 实现，不使用无声播放或定位等违规保活手段。"
                    ))
                }

                Section(s.t("Appearance & Language", "界面与语言")) {
                    Picker(s.t("Language", "语言"), selection: $appState.languageRaw) {
                        ForEach(AppLanguage.allCases) { lang in
                            Text(lang.displayName).tag(lang.rawValue)
                        }
                    }

                    Picker(s.t("Theme", "外观主题"), selection: $appState.themeRaw) {
                        Text(s.t("System", "跟随系统")).tag(AppTheme.system.rawValue)
                        Text(s.t("Light", "浅色")).tag(AppTheme.light.rawValue)
                        Text(s.t("Dark", "深色")).tag(AppTheme.dark.rawValue)
                    }
                }

                Section(s.t("Storage & Diagnostics", "存储与诊断")) {
                    LabeledContent(s.t("Downloaded Files", "已下载文件占用")) {
                        Text(ByteFormatting.formatBytes(downloadsSizeBytes))
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                    }
                    LabeledContent(s.t("Partial Cache (.lotuspart)", "未完成分片缓存")) {
                        Text(ByteFormatting.formatBytes(partialsSizeBytes))
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                    }
                    LabeledContent(s.t("Available Device Storage", "设备可用空间")) {
                        Text(ByteFormatting.formatBytes(freeDiskBytes))
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                    }

                    Button {
                        showingLogsSheet = true
                    } label: {
                        Label(s.t("View & Export Diagnostic Logs", "查看与导出诊断日志"), systemImage: "doc.text.magnifyingglass")
                    }
                }

                Section(s.t("About Lotus Download", "关于 Lotus Download")) {
                    LabeledContent(s.t("Version", "版本")) {
                        Text(Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "1.0.0")
                            .foregroundStyle(.secondary)
                    }
                    LabeledContent(s.t("Privacy & Pricing", "隐私与原则")) {
                        Text(s.t("Free · No Ads · Zero Telemetry", "免费 · 无广告 · 零数据收集"))
                            .font(.caption)
                            .foregroundStyle(.green)
                    }
                }
            }
            .navigationTitle(s.tabSettings)
            .onAppear { computeStorageUsage() }
            .sheet(isPresented: $showingLogsSheet) {
                DiagnosticLogsSheet()
            }
            .sheet(isPresented: $showingBackgroundInfo) {
                backgroundLimitationsSheet(strings: s)
            }
        }
    }

    private func configBinding<Value>(_ keyPath: WritableKeyPath<DownloadEngineConfiguration, Value>) -> Binding<Value> {
        Binding(
            get: { appState.configuration[keyPath: keyPath] },
            set: { newVal in
                var copy = appState.configuration
                copy[keyPath: keyPath] = newVal
                appState.updateConfiguration(copy)
            }
        )
    }

    private func computeStorageUsage() {
        freeDiskBytes = DiskSpaceGuard.availableBytes(at: appState.downloadsDirectory) ?? 0
        let downloadsDir = appState.downloadsDirectory
        let partialsDir = appState.downloadManager.partialDirectory
        Task.detached(priority: .utility) {
            let dSize = Self.directorySize(at: downloadsDir)
            let pSize = Self.directorySize(at: partialsDir)
            await MainActor.run {
                downloadsSizeBytes = dSize
                partialsSizeBytes = pSize
            }
        }
    }

    private nonisolated static func directorySize(at url: URL) -> Int64 {
        let fm = FileManager.default
        guard let enumerator = fm.enumerator(at: url, includingPropertiesForKeys: [.fileSizeKey], options: []) else {
            return 0
        }
        var total: Int64 = 0
        for case let fileURL as URL in enumerator {
            if let size = try? fileURL.resourceValues(forKeys: [.fileSizeKey]).fileSize {
                total += Int64(size)
            }
        }
        return total
    }

    @ViewBuilder
    private func backgroundLimitationsSheet(strings s: AppStrings) -> some View {
        NavigationStack {
            List {
                Section(s.t("Foreground Mode", "前台高速模式")) {
                    Text(s.t(
                        "Runs up to 32 adaptive multi-connection streams with dynamic work-stealing and direct 64-bit POSIX pwrite to maximize full bandwidth.",
                        "前台运行最高 32 路自适应并发下载与动态慢速分片负载均衡，直接流式写入 64 位偏移文件，最大化利用网络带宽。"
                    ))
                    .font(.subheadline)
                }
                Section(s.t("Lock Screen & Background Mode", "锁屏与系统后台模式")) {
                    Text(s.t(
                        "When the app enters background or the screen locks, active downloads cleanly checkpoint exact byte offsets and hand off to Apple's official Background URLSession (nsurlsessiond). Even if iOS suspends or terminates the app due to memory pressure, nsurlsessiond continues transfers and relaunches Lotus Download to merge completed segments and notify you.",
                        "当锁屏或切换后台时，引擎会原子持久化当前各分片精确偏移，并将任务平滑移交至 Apple 官方 Background URLSession (nsurlsessiond)。即使 App 被系统挂起或因内存回收终止，系统仍会在后台继续传输并在完成后唤醒 App 合并分片及发送通知。"
                    ))
                    .font(.subheadline)
                }
                Section(s.t("System Force-Quit Boundary", "手动强退限制说明")) {
                    Text(s.t(
                        "Per iOS design, manually swiping the app away from the App Switcher stops background transfers until you reopen the app. Lotus Download preserves all completed bytes on disk so resuming continues from the exact breakpoint without re-downloading.",
                        "根据 iOS 系统机制，若您在多任务界面手动上滑强制退出 App，系统会中止后台传输。由于所有分片偏移已落盘保存，重新打开 App 即可从精确断点继续下载，无需重新开始。"
                    ))
                    .font(.subheadline)
                }
            }
            .navigationTitle(s.t("Background Architecture", "后台下载机制"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button(s.done) { showingBackgroundInfo = false }
                }
            }
        }
    }
}

struct DiagnosticLogsSheet: View {
    @EnvironmentObject private var appState: AppState
    @Environment(\.dismiss) private var dismiss
    @State private var minLevel: LogLevel = .info

    private var filteredLogs: [DiagnosticLogEntry] {
        appState.logs.filter { $0.level >= minLevel }.reversed()
    }

    var body: some View {
        let s = appState.strings
        NavigationStack {
            VStack(spacing: 0) {
                Picker("", selection: $minLevel) {
                    Text("Debug").tag(LogLevel.debug)
                    Text("Info").tag(LogLevel.info)
                    Text("Warn").tag(LogLevel.warning)
                    Text("Error").tag(LogLevel.error)
                }
                .pickerStyle(.segmented)
                .padding()

                List(filteredLogs) { entry in
                    VStack(alignment: .leading, spacing: 3) {
                        HStack {
                            Text("[\(entry.category)]")
                                .font(.caption.weight(.semibold))
                            Spacer()
                            Text(entry.timestamp, style: .time)
                                .font(.caption2.monospacedDigit())
                                .foregroundStyle(.secondary)
                        }
                        Text(entry.message)
                            .font(.caption2.monospaced())
                            .textSelection(.enabled)
                    }
                    .padding(.vertical, 2)
                }
                .listStyle(.plain)
            }
            .navigationTitle(s.t("Diagnostic Logs", "引擎诊断日志"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(s.done) { dismiss() }
                }
                ToolbarItemGroup(placement: .topBarTrailing) {
                    Button {
                        UIPasteboard.general.string = appState.downloadManager.logger.exportText()
                    } label: {
                        Image(systemName: "doc.on.doc")
                    }
                    Button(role: .destructive) {
                        appState.downloadManager.logger.clear()
                        appState.logs.removeAll()
                    } label: {
                        Image(systemName: "trash")
                    }
                }
            }
        }
    }
}
