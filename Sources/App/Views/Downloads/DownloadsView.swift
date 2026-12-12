import SwiftUI
import LotusDownloadEngine

struct DownloadsView: View {
    enum FilterMode: Int, CaseIterable {
        case all, active, completed, failed
    }

    @EnvironmentObject private var appState: AppState
    @State private var filter: FilterMode = .all
    @State private var searchText: String = ""
    @State private var showingAddSheet = false

    private var filteredTasks: [DownloadTaskSnapshot] {
        appState.tasks.filter { task in
            let matchesFilter: Bool
            switch filter {
            case .all:
                matchesFilter = true
            case .active:
                matchesFilter = task.status.isActive || task.status == .queued || task.status == .paused || task.status == .waitingForNetwork
            case .completed:
                matchesFilter = task.status == .completed
            case .failed:
                matchesFilter = task.status == .failed || task.status == .cancelled
            }
            guard matchesFilter else { return false }
            if searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return true
            }
            let q = searchText.lowercased()
            return task.fileName.lowercased().contains(q) || task.originalURL.absoluteString.lowercased().contains(q)
        }
    }

    var body: some View {
        let s = appState.strings
        NavigationStack {
            VStack(spacing: 0) {
                statusBanner(strings: s)

                Picker("", selection: $filter) {
                    Text(s.filterAll).tag(FilterMode.all)
                    Text(s.filterActive).tag(FilterMode.active)
                    Text(s.filterCompleted).tag(FilterMode.completed)
                    Text(s.filterFailed).tag(FilterMode.failed)
                }
                .pickerStyle(.segmented)
                .padding(.horizontal)
                .padding(.vertical, 8)

                if filteredTasks.isEmpty {
                    ContentUnavailableView {
                        Label(
                            s.t("No Downloads", "暂无下载任务"),
                            systemImage: "arrow.down.doc"
                        )
                    } description: {
                        Text(s.t(
                            "Tap + to add a single or batch download, paste a link, or share from Safari.",
                            "点击右上角 + 添加单个或批量下载链接，粘贴剪贴板链接，或通过 Safari 分享菜单添加。"
                        ))
                    } actions: {
                        HStack(spacing: 12) {
                            Button {
                                Task { await appState.pasteAndDownloadFromClipboard() }
                            } label: {
                                Label(s.pasteURL, systemImage: "doc.on.clipboard")
                            }
                            .buttonStyle(.bordered)

                            Button {
                                showingAddSheet = true
                            } label: {
                                Label(s.addDownload, systemImage: "plus")
                            }
                            .buttonStyle(.borderedProminent)
                        }
                    }
                } else {
                    List {
                        ForEach(filteredTasks) { task in
                            NavigationLink {
                                TaskDetailView(taskID: task.id)
                            } label: {
                                TaskRowView(task: task)
                            }
                            .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                                Button(role: .destructive) {
                                    appState.delete(taskID: task.id, deleteLocalFile: false)
                                } label: {
                                    Label(s.delete, systemImage: "trash")
                                }

                                if task.status == .downloading || task.status == .probing || task.status == .queued {
                                    Button {
                                        appState.pause(taskID: task.id)
                                    } label: {
                                        Label(s.pause, systemImage: "pause.fill")
                                    }
                                    .tint(.orange)
                                } else if !task.status.isTerminal || task.status == .failed || task.status == .cancelled {
                                    Button {
                                        appState.resume(taskID: task.id)
                                    } label: {
                                        Label(s.resume, systemImage: "play.fill")
                                    }
                                    .tint(.green)
                                }
                            }
                            .contextMenu {
                                taskContextMenu(for: task, strings: s)
                            }
                        }
                    }
                    .listStyle(.insetGrouped)
                }
            }
            .navigationTitle(s.tabDownloads)
            .searchable(text: $searchText, prompt: s.t("Search downloads", "搜索下载任务"))
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Menu {
                        Button {
                            appState.resumeAll()
                        } label: {
                            Label(s.resumeAll, systemImage: "play.circle")
                        }
                        Button {
                            appState.pauseAll()
                        } label: {
                            Label(s.pauseAll, systemImage: "pause.circle")
                        }
                        Divider()
                        Button(role: .destructive) {
                            appState.clearCompletedTasks()
                        } label: {
                            Label(s.t("Clear Completed", "清理已完成记录"), systemImage: "checkmark.circle")
                        }
                    } label: {
                        Image(systemName: "ellipsis.circle")
                    }
                }

                ToolbarItemGroup(placement: .topBarTrailing) {
                    Button {
                        Task { await appState.pasteAndDownloadFromClipboard() }
                    } label: {
                        Image(systemName: "doc.on.clipboard")
                    }
                    .accessibilityLabel(s.pasteURL)

                    Button {
                        showingAddSheet = true
                    } label: {
                        Image(systemName: "plus")
                    }
                    .accessibilityLabel(s.addDownload)
                }
            }
            .sheet(isPresented: $showingAddSheet) {
                AddDownloadSheet()
            }
        }
    }

    @ViewBuilder
    private func statusBanner(strings s: AppStrings) -> some View {
        HStack(spacing: 12) {
            Label(
                appState.networkSnapshot.interfaceDescription,
                systemImage: appState.networkSnapshot.isConnected
                    ? (appState.networkSnapshot.isWiFi ? "wifi" : "antenna.radiowaves.left.and.right")
                    : "wifi.slash"
            )
            .font(.caption.weight(.medium))
            .foregroundStyle(appState.networkSnapshot.isConnected ? .secondary : Color.red)

            if appState.configuration.wifiOnly {
                Text(s.t("Wi-Fi Only", "仅 Wi-Fi"))
                    .font(.caption2.weight(.semibold))
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(Color.accentColor.opacity(0.14), in: Capsule())
                    .foregroundStyle(Color.accentColor)
            }

            Spacer()

            if appState.totalLiveSpeedBytesPerSecond > 0 {
                HStack(spacing: 4) {
                    Image(systemName: "arrow.down")
                    Text(ByteFormatting.formatSpeed(appState.totalLiveSpeedBytesPerSecond))
                }
                .font(.caption.monospacedDigit().weight(.semibold))
                .foregroundStyle(Color.accentColor)
            }
        }
        .padding(.horizontal)
        .padding(.top, 4)
        .padding(.bottom, 2)
    }

    @ViewBuilder
    private func taskContextMenu(for task: DownloadTaskSnapshot, strings s: AppStrings) -> some View {
        if task.status == .downloading || task.status == .probing || task.status == .queued || task.status == .backgroundDownloading {
            Button {
                appState.pause(taskID: task.id)
            } label: {
                Label(s.pause, systemImage: "pause.fill")
            }
        } else if task.status != .completed {
            Button {
                appState.resume(taskID: task.id)
            } label: {
                Label(s.resume, systemImage: "play.fill")
            }
        }

        Menu(s.t("Priority", "优先级")) {
            ForEach([DownloadPriority.high, .normal, .low], id: \.rawValue) { pri in
                Button {
                    appState.setPriority(pri, for: task.id)
                } label: {
                    HStack {
                        Text(s.priorityLabel(pri.rawValue))
                        if task.priority == pri {
                            Image(systemName: "checkmark")
                        }
                    }
                }
            }
        }

        Button {
            appState.restart(taskID: task.id)
        } label: {
            Label(s.restart, systemImage: "arrow.clockwise")
        }

        if !task.status.isTerminal {
            Button(role: .destructive) {
                appState.cancel(taskID: task.id)
            } label: {
                Label(s.cancel, systemImage: "xmark.circle")
            }
        }

        Divider()

        Button(role: .destructive) {
            appState.delete(taskID: task.id, deleteLocalFile: false)
        } label: {
            Label(s.delete, systemImage: "trash")
        }

        if task.status == .completed {
            Button(role: .destructive) {
                appState.delete(taskID: task.id, deleteLocalFile: true)
            } label: {
                Label(s.deleteWithFile, systemImage: "trash.fill")
            }
        }
    }
}
