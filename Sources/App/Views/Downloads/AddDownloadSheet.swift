import SwiftUI
import UIKit
import LotusDownloadEngine

struct AddDownloadSheet: View {
    enum Mode: Int, CaseIterable {
        case single, batch
    }

    @EnvironmentObject private var appState: AppState
    @Environment(\.dismiss) private var dismiss

    @State private var mode: Mode = .single
    @State private var urlText: String = ""
    @State private var batchText: String = ""
    @State private var customFileName: String = ""
    @State private var expectedSHA256: String = ""
    @State private var referer: String = ""
    @State private var userAgent: String = ""
    @State private var cookies: String = ""
    @State private var customHeadersText: String = ""
    @State private var priority: DownloadPriority = .normal
    @State private var concurrency: ConcurrencyPreset = .eight
    @State private var adaptiveConcurrency: Bool = true
    @State private var showAdvanced: Bool = false

    let prefilledURL: String?
    let prefilledReferer: String?
    let prefilledCookies: String?
    let prefilledUserAgent: String?
    let prefilledFilename: String?

    init(
        prefilledURL: String? = nil,
        prefilledReferer: String? = nil,
        prefilledCookies: String? = nil,
        prefilledUserAgent: String? = nil,
        prefilledFilename: String? = nil
    ) {
        self.prefilledURL = prefilledURL
        self.prefilledReferer = prefilledReferer
        self.prefilledCookies = prefilledCookies
        self.prefilledUserAgent = prefilledUserAgent
        self.prefilledFilename = prefilledFilename
    }

    var body: some View {
        let s = appState.strings
        NavigationStack {
            Form {
                Section {
                    Picker("", selection: $mode) {
                        Text(s.t("Single URL", "单个链接")).tag(Mode.single)
                        Text(s.t("Batch URLs", "批量链接")).tag(Mode.batch)
                    }
                    .pickerStyle(.segmented)
                    .listRowBackground(Color.clear)
                    .listRowInsets(EdgeInsets(top: 4, leading: 0, bottom: 4, trailing: 0))
                }

                if mode == .single {
                    Section(s.t("Download Link", "下载链接")) {
                        HStack {
                            TextField("https://example.com/file.bin", text: $urlText, axis: .vertical)
                                .textInputAutocapitalization(.never)
                                .autocorrectionDisabled()
                                .keyboardType(.URL)
                                .lineLimit(1...4)

                            Button {
                                if let str = UIPasteboard.general.string {
                                    urlText = str.trimmingCharacters(in: .whitespacesAndNewlines)
                                }
                            } label: {
                                Image(systemName: "doc.on.clipboard")
                            }
                            .buttonStyle(.borderless)
                        }

                        TextField(s.t("Custom File Name (optional)", "自定义文件名（可选）"), text: $customFileName)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()

                        TextField(s.t("Expected SHA256 (optional)", "预期 SHA256 校验值（可选）"), text: $expectedSHA256)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .font(.footnote.monospaced())
                    }
                } else {
                    Section(s.t("One URL Per Line", "每行一个下载链接")) {
                        TextEditor(text: $batchText)
                            .frame(minHeight: 140)
                            .font(.footnote.monospaced())
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()

                        Button {
                            if let str = UIPasteboard.general.string {
                                batchText = str
                            }
                        } label: {
                            Label(s.t("Paste From Clipboard", "从剪贴板粘贴"), systemImage: "doc.on.clipboard")
                        }
                    }
                }

                Section(s.t("Performance & Queue", "性能与队列")) {
                    Picker(s.t("Max Connections", "最大并发数"), selection: $concurrency) {
                        ForEach(ConcurrencyPreset.allCases) { preset in
                            Text("\(preset.rawValue)").tag(preset)
                        }
                    }

                    Toggle(s.t("Adaptive Concurrency", "自适应并发调度"), isOn: $adaptiveConcurrency)

                    Picker(s.t("Priority", "任务优先级"), selection: $priority) {
                        Text(s.priorityLabel(DownloadPriority.high.rawValue)).tag(DownloadPriority.high)
                        Text(s.priorityLabel(DownloadPriority.normal.rawValue)).tag(DownloadPriority.normal)
                        Text(s.priorityLabel(DownloadPriority.low.rawValue)).tag(DownloadPriority.low)
                    }
                }

                Section {
                    DisclosureGroup(s.t("HTTP Headers & Auth", "高级请求头 (Referer / Cookie / UA)"), isExpanded: $showAdvanced) {
                        TextField("Referer", text: $referer)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                        TextField("User-Agent", text: $userAgent)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                        TextField("Cookie", text: $cookies)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()

                        VStack(alignment: .leading, spacing: 4) {
                            Text(s.t("Custom Headers (Key: Value per line)", "自定义请求头（每行 Key: Value）"))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            TextEditor(text: $customHeadersText)
                                .frame(minHeight: 72)
                                .font(.caption.monospaced())
                                .textInputAutocapitalization(.never)
                                .autocorrectionDisabled()
                        }
                    }
                }
            }
            .navigationTitle(s.addDownload)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(s.cancel) { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(s.start) {
                        submit()
                    }
                    .disabled(mode == .single ? urlText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty : batchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
            .onAppear {
                concurrency = appState.configuration.defaultConcurrency
                adaptiveConcurrency = appState.configuration.adaptiveConcurrency
                if let prefilledURL { urlText = prefilledURL }
                if let prefilledReferer { referer = prefilledReferer; showAdvanced = true }
                if let prefilledCookies { cookies = prefilledCookies; showAdvanced = true }
                if let prefilledUserAgent { userAgent = prefilledUserAgent }
                if let prefilledFilename { customFileName = prefilledFilename }
            }
        }
    }

    private func buildOptions() -> DownloadRequestOptions {
        var customHeaders: [String: String] = [:]
        for line in customHeadersText.components(separatedBy: .newlines) {
            let parts = line.split(separator: ":", maxSplits: 1)
            if parts.count == 2 {
                let k = String(parts[0]).trimmingCharacters(in: .whitespacesAndNewlines)
                let v = String(parts[1]).trimmingCharacters(in: .whitespacesAndNewlines)
                if !k.isEmpty {
                    customHeaders[k] = v
                }
            }
        }
        return DownloadRequestOptions(
            customHeaders: customHeaders,
            cookies: cookies.isEmpty ? nil : cookies,
            referer: referer.isEmpty ? nil : referer,
            userAgent: userAgent.isEmpty ? nil : userAgent,
            suggestedFileName: customFileName.isEmpty ? nil : customFileName,
            concurrencyPreset: concurrency,
            adaptiveConcurrency: adaptiveConcurrency,
            priority: priority,
            expectedSHA256: expectedSHA256.isEmpty ? nil : expectedSHA256
        )
    }

    private func submit() {
        let options = buildOptions()
        Task {
            if mode == .single {
                await appState.addDownload(urlString: urlText, options: options)
            } else {
                _ = await appState.addBatchDownloads(rawText: batchText, baseOptions: options)
            }
            dismiss()
        }
    }
}
