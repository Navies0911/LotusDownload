import SwiftUI
import Charts
import UIKit
import LotusDownloadEngine

struct TaskDetailView: View {
    @EnvironmentObject private var appState: AppState
    let taskID: UUID

    @State private var expectedHashInput: String = ""
    @State private var isVerifyingSHA = false
    @State private var shaErrorText: String?

    private var task: DownloadTaskSnapshot? {
        appState.tasks.first(where: { $0.id == taskID })
    }

    private var taskLogs: [DiagnosticLogEntry] {
        appState.logs.filter { $0.taskID == taskID }.reversed()
    }

    var body: some View {
        let s = appState.strings
        Group {
            if let task {
                List {
                    overviewSection(task: task, strings: s)
                    speedChartSection(task: task, strings: s)
                    concurrencyAndNetworkSection(task: task, strings: s)
                    segmentsSection(task: task, strings: s)
                    integritySection(task: task, strings: s)
                    logsSection(task: task, strings: s)
                }
                .listStyle(.insetGrouped)
                .navigationTitle(task.fileName)
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItemGroup(placement: .topBarTrailing) {
                        if task.status == .completed, let fileURL = appState.localFileURL(for: task) {
                            ShareLink(item: fileURL) {
                                Image(systemName: "square.and.arrow.up")
                            }
                        }
                        if task.status == .downloading || task.status == .probing || task.status == .queued || task.status == .backgroundDownloading {
                            Button { appState.pause(taskID: task.id) } label: {
                                Image(systemName: "pause.fill")
                            }
                        } else if task.status != .completed {
                            Button { appState.resume(taskID: task.id) } label: {
                                Image(systemName: "play.fill")
                            }
                        }
                    }
                }
                .onAppear {
                    if expectedHashInput.isEmpty, let existing = task.options.expectedSHA256 {
                        expectedHashInput = existing
                    }
                }
            } else {
                ContentUnavailableView(
                    s.t("Task Removed", "任务已移除"),
                    systemImage: "doc.questionmark"
                )
            }
        }
    }

    @ViewBuilder
    private func overviewSection(task: DownloadTaskSnapshot, strings s: AppStrings) -> some View {
        Section(s.t("Overview", "任务概览")) {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Text(s.statusLabel(task.status.rawValue))
                        .font(.subheadline.weight(.semibold))
                    Spacer()
                    Text("\(Int((task.progress * 100).rounded()))%")
                        .font(.subheadline.monospacedDigit().weight(.semibold))
                        .foregroundStyle(Color.accentColor)
                }

                ProgressView(value: task.progress)

                HStack {
                    Text(ByteFormatting.formatBytes(task.downloadedBytes))
                    Text("/")
                        .foregroundStyle(.secondary)
                    Text(task.totalBytes.map(ByteFormatting.formatBytes) ?? s.t("Unknown", "未知"))
                    Spacer()
                    Text(s.t("ETA: ", "预计剩余: ") + ByteFormatting.formatETA(task.estimatedRemainingSeconds))
                        .foregroundStyle(.secondary)
                }
                .font(.caption.monospacedDigit())

                if let error = task.error {
                    Label(error.localizedDescription, systemImage: "exclamationmark.triangle.fill")
                        .font(.caption)
                        .foregroundStyle(.red)
                }

                HStack(spacing: 12) {
                    if task.status == .downloading || task.status == .probing || task.status == .queued {
                        Button { appState.pause(taskID: task.id) } label: {
                            Label(s.pause, systemImage: "pause.fill")
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.bordered)
                    } else if task.status != .completed {
                        Button { appState.resume(taskID: task.id) } label: {
                            Label(s.resume, systemImage: "play.fill")
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.borderedProminent)
                    }

                    Button { appState.restart(taskID: task.id) } label: {
                        Label(s.restart, systemImage: "arrow.clockwise")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.bordered)
                }
                .padding(.top, 4)
            }
            .padding(.vertical, 4)
        }
    }

    @ViewBuilder
    private func speedChartSection(task: DownloadTaskSnapshot, strings s: AppStrings) -> some View {
        Section(s.t("Live & Historical Speed", "实时与历史速度曲线")) {
            HStack {
                metricPill(title: s.t("Current", "当前"), value: ByteFormatting.formatSpeed(task.currentSpeedBytesPerSecond))
                Spacer()
                metricPill(title: s.t("Average", "平均"), value: ByteFormatting.formatSpeed(task.averageSpeedBytesPerSecond))
                Spacer()
                metricPill(title: s.t("Peak", "峰值"), value: ByteFormatting.formatSpeed(task.peakSpeedBytesPerSecond))
            }
            .padding(.vertical, 4)

            if task.speedHistory.isEmpty {
                Text(s.t("Waiting for transfer speed samples...", "等待采集传输速度样本..."))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .frame(height: 120, alignment: .center)
                    .frame(maxWidth: .infinity)
            } else {
                Chart(task.speedHistory) { sample in
                    let mbps = sample.bytesPerSecond / (1024.0 * 1024.0)
                    AreaMark(
                        x: .value("Time", sample.timestamp),
                        y: .value("MB/s", mbps)
                    )
                    .foregroundStyle(
                        LinearGradient(
                            colors: [Color.accentColor.opacity(0.32), Color.accentColor.opacity(0.02)],
                            startPoint: .top,
                            endPoint: .bottom
                        )
                    )
                    .interpolationMethod(.catmullRom)

                    LineMark(
                        x: .value("Time", sample.timestamp),
                        y: .value("MB/s", mbps)
                    )
                    .foregroundStyle(Color.accentColor)
                    .lineStyle(StrokeStyle(lineWidth: 2))
                    .interpolationMethod(.catmullRom)
                }
                .chartYAxisLabel("MB/s")
                .chartXAxis(.hidden)
                .frame(height: 150)
                .padding(.vertical, 4)
            }
        }
    }

    @ViewBuilder
    private func concurrencyAndNetworkSection(task: DownloadTaskSnapshot, strings s: AppStrings) -> some View {
        Section(s.t("Concurrency & Network", "并发调度与网络信息")) {
            LabeledContent(s.t("Active / Target / Max", "当前 / 目标 / 上限")) {
                Text("\(task.activeConnectionCount) / \(task.targetConnectionCount) / \(task.maxConnectionCount)")
                    .monospacedDigit()
            }
            LabeledContent(s.t("Scheduling Mode", "调度模式")) {
                Text(task.isAdaptiveConcurrency ? s.t("Adaptive", "自适应调度") : s.t("Fixed", "固定并发"))
            }
            LabeledContent(s.t("HTTP Range Support", "分片 Range 支持")) {
                Text(task.supportsRange ? s.t("Supported (206)", "支持 (206)") : s.t("Single Stream (200)", "单连接降级 (200)"))
                    .foregroundStyle(task.supportsRange ? .green : .orange)
            }
            if let status = task.lastHTTPStatusCode {
                LabeledContent(s.t("Last HTTP Status", "最近 HTTP 状态码")) {
                    Text("\(status)").monospacedDigit()
                }
            }
            LabeledContent(s.t("Network Interface", "当前网络")) {
                Text(task.lastNetworkInfo ?? appState.networkSnapshot.interfaceDescription)
            }
            VStack(alignment: .leading, spacing: 4) {
                Text(s.t("Resolved URL", "最终解析地址"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Text(task.resolvedURL.absoluteString)
                    .font(.caption2.monospaced())
                    .textSelection(.enabled)
            }
        }
    }

    @ViewBuilder
    private func segmentsSection(task: DownloadTaskSnapshot, strings s: AppStrings) -> some View {
        Section(s.t("Segments (\(task.segments.count))", "分片状态 (\(task.segments.count))")) {
            if task.segments.isEmpty {
                Text(s.t("No segments allocated yet.", "尚未分配分片。"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                SegmentMiniBar(segments: task.segments)
                    .frame(height: 10)
                    .padding(.vertical, 4)

                ForEach(task.segments.sorted(by: { $0.startOffset < $1.startOffset })) { seg in
                    VStack(alignment: .leading, spacing: 4) {
                        HStack {
                            Text("#\(seg.index)")
                                .font(.caption.monospaced().weight(.semibold))
                            Text(segmentRangeText(seg))
                                .font(.caption2.monospacedDigit())
                                .foregroundStyle(.secondary)
                            Spacer()
                            if seg.state == .active && seg.currentSpeedBytesPerSecond > 0 {
                                Text(ByteFormatting.formatSpeed(seg.currentSpeedBytesPerSecond))
                                    .font(.caption2.monospacedDigit())
                                    .foregroundStyle(Color.accentColor)
                            }
                            Text(seg.state.rawValue.uppercased())
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(segmentColor(seg.state))
                        }

                        ProgressView(value: seg.progress)
                            .tint(segmentColor(seg.state))

                        if seg.retryCount > 0 || seg.lastError != nil {
                            Text("Retries: \(seg.retryCount) \(seg.lastError.map { "· \($0)" } ?? "")")
                                .font(.caption2)
                                .foregroundStyle(.orange)
                                .lineLimit(2)
                        }
                    }
                    .padding(.vertical, 2)
                }
            }
        }
    }

    @ViewBuilder
    private func integritySection(task: DownloadTaskSnapshot, strings s: AppStrings) -> some View {
        Section(s.t("File Integrity & Validators", "文件完整性与校验")) {
            LabeledContent("ETag") {
                Text(task.etag ?? "--")
                    .font(.caption.monospaced())
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            LabeledContent("Last-Modified") {
                Text(task.lastModified ?? "--")
                    .font(.caption)
            }
            if task.restartCount > 0 {
                LabeledContent(s.t("Integrity Restarts", "文件变更重下次数")) {
                    Text("\(task.restartCount)")
                        .foregroundStyle(.orange)
                }
            }

            VStack(alignment: .leading, spacing: 8) {
                TextField(s.t("Paste expected SHA256 to compare", "粘贴预期 SHA256 进行比对"), text: $expectedHashInput)
                    .font(.caption.monospaced())
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .textFieldStyle(.roundedBorder)

                HStack {
                    Button {
                        runSHA256(for: task)
                    } label: {
                        if isVerifyingSHA {
                            ProgressView()
                                .controlSize(.small)
                        } else {
                            Label(s.verifySHA256, systemImage: "checkmark.shield")
                        }
                    }
                    .buttonStyle(.bordered)
                    .disabled(isVerifyingSHA)

                    if let hash = task.computedSHA256 {
                        Spacer()
                        Button {
                            UIPasteboard.general.string = hash
                        } label: {
                            Label(s.copy, systemImage: "doc.on.doc")
                        }
                        .buttonStyle(.borderless)
                        .font(.caption)
                    }
                }

                if let hash = task.computedSHA256 {
                    Text("SHA256: \(hash)")
                        .font(.caption2.monospaced())
                        .textSelection(.enabled)
                        .foregroundStyle(.secondary)
                }

                if let matched = task.sha256Matched {
                    Label(
                        matched ? s.t("SHA256 Verified (Exact Match)", "SHA256 校验通过（完全一致）") : s.t("SHA256 Mismatch!", "SHA256 校验不匹配！"),
                        systemImage: matched ? "checkmark.seal.fill" : "xmark.seal.fill"
                    )
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(matched ? .green : .red)
                }

                if let shaErrorText {
                    Text(shaErrorText)
                        .font(.caption)
                        .foregroundStyle(.red)
                }
            }
            .padding(.vertical, 4)
        }
    }

    @ViewBuilder
    private func logsSection(task: DownloadTaskSnapshot, strings s: AppStrings) -> some View {
        Section {
            if taskLogs.isEmpty {
                Text(s.t("No diagnostic events recorded yet.", "暂无诊断日志。"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                ForEach(taskLogs.prefix(60)) { entry in
                    VStack(alignment: .leading, spacing: 2) {
                        HStack {
                            Text(entry.category)
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(logColor(entry.level))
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
            }
        } header: {
            HStack {
                Text(s.t("Diagnostic Logs", "下载诊断日志"))
                Spacer()
                if !taskLogs.isEmpty {
                    Button(s.copy) {
                        UIPasteboard.general.string = appState.downloadManager.logger.exportText(for: task.id)
                    }
                    .font(.caption)
                }
            }
        }
    }

    private func runSHA256(for task: DownloadTaskSnapshot) {
        isVerifyingSHA = true
        shaErrorText = nil
        Task {
            do {
                _ = try await appState.verifySHA256(
                    taskID: task.id,
                    expectedHash: expectedHashInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : expectedHashInput
                )
            } catch {
                shaErrorText = error.localizedDescription
            }
            isVerifyingSHA = false
        }
    }

    private func metricPill(title: String, value: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title)
                .font(.caption2)
                .foregroundStyle(.secondary)
            Text(value)
                .font(.subheadline.monospacedDigit().weight(.semibold))
        }
    }

    private func segmentRangeText(_ seg: SegmentSnapshot) -> String {
        if seg.endOffset < seg.startOffset {
            return ByteFormatting.formatBytes(seg.downloadedBytes)
        }
        return "\(ByteFormatting.formatBytes(seg.startOffset)) – \(ByteFormatting.formatBytes(seg.endOffset + 1))"
    }

    private func segmentColor(_ state: SegmentState) -> Color {
        switch state {
        case .completed: return .green
        case .active: return .accentColor
        case .backgroundActive: return .indigo
        case .failed: return .red
        case .pending: return .orange
        }
    }

    private func logColor(_ level: LogLevel) -> Color {
        switch level {
        case .debug: return .secondary
        case .info: return .accentColor
        case .warning: return .orange
        case .error: return .red
        }
    }
}
