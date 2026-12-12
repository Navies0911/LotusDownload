import SwiftUI
import QuickLook
import UIKit
import LotusDownloadEngine

struct LocalFileItem: Identifiable, Equatable {
    let id: String
    let url: URL
    let name: String
    let isDirectory: Bool
    let sizeBytes: Int64
    let modifiedAt: Date
}

struct QuickLookPreviewSheet: UIViewControllerRepresentable {
    let url: URL

    func makeCoordinator() -> Coordinator {
        Coordinator(url: url)
    }

    func makeUIViewController(context: Context) -> QLPreviewController {
        let controller = QLPreviewController()
        controller.dataSource = context.coordinator
        return controller
    }

    func updateUIViewController(_ uiViewController: QLPreviewController, context: Context) {}

    final class Coordinator: NSObject, QLPreviewControllerDataSource {
        let url: URL
        init(url: URL) { self.url = url }
        func numberOfPreviewItems(in controller: QLPreviewController) -> Int { 1 }
        func previewController(_ controller: QLPreviewController, previewItemAt index: Int) -> QLPreviewItem {
            url as NSURL
        }
    }
}

struct FilesView: View {
    enum SortMode: Int, CaseIterable {
        case dateDesc, nameAsc, sizeDesc
    }

    @EnvironmentObject private var appState: AppState
    @State private var currentDirectory: URL?
    @State private var items: [LocalFileItem] = []
    @State private var searchText: String = ""
    @State private var sortMode: SortMode = .dateDesc
    @State private var freeSpaceBytes: Int64 = 0

    @State private var previewItem: LocalFileItem?
    @State private var itemToRename: LocalFileItem?
    @State private var renameText: String = ""
    @State private var itemToMove: LocalFileItem?
    @State private var showingNewFolderAlert = false
    @State private var newFolderName = ""
    @State private var computedHashResult: (name: String, hash: String)?
    @State private var isComputingHash = false

    private var rootDirectory: URL {
        appState.downloadsDirectory
    }

    private var activeDirectory: URL {
        currentDirectory ?? rootDirectory
    }

    private var isAtRoot: Bool {
        activeDirectory.standardizedFileURL == rootDirectory.standardizedFileURL
    }

    private var availableSubfolders: [URL] {
        var folders: [URL] = [rootDirectory]
        if let enumerator = FileManager.default.enumerator(
            at: rootDirectory,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        ) {
            for case let url as URL in enumerator {
                if (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true {
                    folders.append(url)
                }
            }
        }
        return folders
    }

    private var filteredItems: [LocalFileItem] {
        let base = searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? items
            : items.filter { $0.name.lowercased().contains(searchText.lowercased()) }

        return base.sorted { lhs, rhs in
            if lhs.isDirectory != rhs.isDirectory {
                return lhs.isDirectory && !rhs.isDirectory
            }
            switch sortMode {
            case .dateDesc:
                return lhs.modifiedAt > rhs.modifiedAt
            case .nameAsc:
                return lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
            case .sizeDesc:
                return lhs.sizeBytes > rhs.sizeBytes
            }
        }
    }

    var body: some View {
        let s = appState.strings
        NavigationStack {
            List {
                Section {
                    HStack {
                        Label(
                            s.t("Files App Accessible", "可在 iOS「文件」App 中直接访问"),
                            systemImage: "folder.badge.person.crop"
                        )
                        .font(.caption.weight(.medium))
                        .foregroundStyle(Color.accentColor)
                        Spacer()
                        Text(s.t("Free: ", "可用: ") + ByteFormatting.formatBytes(freeSpaceBytes))
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                    Text(s.t(
                        "Path: On My iPhone → Lotus Download → Downloads",
                        "路径：我的 iPhone → Lotus Download → Downloads"
                    ))
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                }

                if !isAtRoot {
                    Section {
                        Button {
                            currentDirectory = activeDirectory.deletingLastPathComponent()
                            reloadDirectory()
                        } label: {
                            Label(s.t("Up to Parent Folder", "返回上级目录"), systemImage: "arrow.up.left.square")
                        }
                    }
                }

                Section(header: Text(isAtRoot ? s.t("Downloaded Files", "已下载文件") : activeDirectory.lastPathComponent)) {
                    if filteredItems.isEmpty {
                        ContentUnavailableView(
                            s.t("No Files", "暂无文件"),
                            systemImage: "folder",
                            description: Text(s.t("Completed downloads appear here automatically.", "下载完成的文件会自动显示在这里。"))
                        )
                        .listRowBackground(Color.clear)
                    } else {
                        ForEach(filteredItems) { item in
                            fileRow(item: item, strings: s)
                        }
                    }
                }
            }
            .listStyle(.insetGrouped)
            .navigationTitle(s.tabFiles)
            .searchable(text: $searchText, prompt: s.t("Search files", "搜索本地文件"))
            .refreshable { reloadDirectory() }
            .toolbar {
                ToolbarItemGroup(placement: .topBarTrailing) {
                    Menu {
                        Picker(s.t("Sort By", "排序方式"), selection: $sortMode) {
                            Text(s.t("Date Modified", "按修改时间")).tag(SortMode.dateDesc)
                            Text(s.t("Name", "按名称")).tag(SortMode.nameAsc)
                            Text(s.t("Size", "按大小")).tag(SortMode.sizeDesc)
                        }
                    } label: {
                        Image(systemName: "arrow.up.arrow.down")
                    }

                    Button {
                        newFolderName = ""
                        showingNewFolderAlert = true
                    } label: {
                        Image(systemName: "folder.badge.plus")
                    }
                }
            }
            .onAppear { reloadDirectory() }
            .onChange(of: appState.tasks.filter { $0.status == .completed }.count) { _, _ in
                reloadDirectory()
            }
            .sheet(item: $previewItem) { item in
                QuickLookPreviewSheet(url: item.url)
            }
            .sheet(item: $itemToMove) { item in
                moveFileSheet(item: item, strings: s)
            }
            .alert(s.t("New Folder", "新建文件夹"), isPresented: $showingNewFolderAlert) {
                TextField(s.t("Folder Name", "文件夹名称"), text: $newFolderName)
                Button(s.cancel, role: .cancel) {}
                Button(s.save) { createFolder() }
            }
            .alert(
                s.rename,
                isPresented: Binding(
                    get: { itemToRename != nil },
                    set: { if !$0 { itemToRename = nil } }
                )
            ) {
                TextField(s.t("New Name", "新名称"), text: $renameText)
                Button(s.cancel, role: .cancel) { itemToRename = nil }
                Button(s.save) { commitRename() }
            }
            .alert(
                "SHA256",
                isPresented: Binding(
                    get: { computedHashResult != nil },
                    set: { if !$0 { computedHashResult = nil } }
                )
            ) {
                Button(s.copy) {
                    if let hash = computedHashResult?.hash {
                        UIPasteboard.general.string = hash
                    }
                }
                Button(s.done, role: .cancel) { computedHashResult = nil }
            } message: {
                if let res = computedHashResult {
                    Text("\(res.name)\n\n\(res.hash)")
                }
            }
        }
    }

    @ViewBuilder
    private func fileRow(item: LocalFileItem, strings s: AppStrings) -> some View {
        Button {
            if item.isDirectory {
                currentDirectory = item.url
                reloadDirectory()
            } else {
                previewItem = item
            }
        } label: {
            HStack(spacing: 12) {
                Image(systemName: item.isDirectory ? "folder.fill" : "doc.fill")
                    .font(.title3)
                    .foregroundStyle(item.isDirectory ? Color.accentColor : Color.secondary)
                    .frame(width: 26)

                VStack(alignment: .leading, spacing: 3) {
                    Text(item.name)
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                        .truncationMode(.middle)

                    HStack(spacing: 8) {
                        if !item.isDirectory {
                            Text(ByteFormatting.formatBytes(item.sizeBytes))
                                .font(.caption.monospacedDigit())
                        }
                        Text(item.modifiedAt, style: .date)
                            .font(.caption)
                    }
                    .foregroundStyle(.secondary)
                }

                Spacer()

                if !item.isDirectory {
                    ShareLink(item: item.url) {
                        Image(systemName: "square.and.arrow.up")
                            .foregroundStyle(Color.accentColor)
                    }
                    .buttonStyle(.borderless)
                } else {
                    Image(systemName: "chevron.right")
                        .font(.caption)
                        .foregroundStyle(.tertiary)
                }
            }
        }
        .buttonStyle(.plain)
        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
            Button(role: .destructive) {
                deleteItem(item)
            } label: {
                Label(s.delete, systemImage: "trash")
            }

            Button {
                renameText = item.name
                itemToRename = item
            } label: {
                Label(s.rename, systemImage: "pencil")
            }
            .tint(.orange)
        }
        .contextMenu {
            if !item.isDirectory {
                Button {
                    previewItem = item
                } label: {
                    Label(s.t("Quick Look", "快速预览"), systemImage: "eye")
                }

                ShareLink(item: item.url) {
                    Label(s.t("Share / Export", "分享与导出"), systemImage: "square.and.arrow.up")
                }

                Button {
                    computeSHA256(for: item)
                } label: {
                    Label(s.verifySHA256, systemImage: "checkmark.shield")
                }
            }

            Button {
                renameText = item.name
                itemToRename = item
            } label: {
                Label(s.rename, systemImage: "pencil")
            }

            Button {
                itemToMove = item
            } label: {
                Label(s.move, systemImage: "folder")
            }

            Divider()

            Button(role: .destructive) {
                deleteItem(item)
            } label: {
                Label(s.delete, systemImage: "trash")
            }
        }
    }

    @ViewBuilder
    private func moveFileSheet(item: LocalFileItem, strings s: AppStrings) -> some View {
        NavigationStack {
            List {
                ForEach(availableSubfolders, id: \.path) { folder in
                    let isSelfOrParent = (folder.standardizedFileURL == item.url.standardizedFileURL)
                        || (folder.standardizedFileURL == item.url.deletingLastPathComponent().standardizedFileURL)
                    Button {
                        move(item: item, to: folder)
                        itemToMove = nil
                    } label: {
                        HStack {
                            Image(systemName: "folder.fill")
                                .foregroundStyle(Color.accentColor)
                            Text(folderDisplayName(folder))
                            Spacer()
                            if isSelfOrParent {
                                Text(s.t("Current", "当前"))
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                    .disabled(isSelfOrParent)
                }
            }
            .navigationTitle(s.t("Move to Folder", "移动到文件夹"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(s.cancel) { itemToMove = nil }
                }
            }
        }
    }

    private func folderDisplayName(_ folder: URL) -> String {
        if folder.standardizedFileURL == rootDirectory.standardizedFileURL {
            return "Downloads"
        }
        let base = rootDirectory.standardizedFileURL.path
        let path = folder.standardizedFileURL.path
        if path.hasPrefix(base + "/") {
            return "Downloads/" + String(path.dropFirst(base.count + 1))
        }
        return folder.lastPathComponent
    }

    private func reloadDirectory() {
        let fm = FileManager.default
        try? fm.createDirectory(at: activeDirectory, withIntermediateDirectories: true)
        freeSpaceBytes = DiskSpaceGuard.availableBytes(at: rootDirectory) ?? 0

        guard let urls = try? fm.contentsOfDirectory(
            at: activeDirectory,
            includingPropertiesForKeys: [.isDirectoryKey, .fileSizeKey, .contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) else {
            items = []
            return
        }

        items = urls.compactMap { url in
            let vals = try? url.resourceValues(forKeys: [.isDirectoryKey, .fileSizeKey, .contentModificationDateKey])
            return LocalFileItem(
                id: url.path,
                url: url,
                name: url.lastPathComponent,
                isDirectory: vals?.isDirectory ?? false,
                sizeBytes: Int64(vals?.fileSize ?? 0),
                modifiedAt: vals?.contentModificationDate ?? Date.distantPast
            )
        }
    }

    private func createFolder() {
        let safe = HTTPHeaderParser.sanitizeFilename(newFolderName)
        guard !safe.isEmpty else { return }
        let target = activeDirectory.appendingPathComponent(safe, isDirectory: true)
        try? FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
        reloadDirectory()
    }

    private func commitRename() {
        guard let item = itemToRename else { return }
        let safe = HTTPHeaderParser.sanitizeFilename(renameText)
        guard !safe.isEmpty, safe != item.name else {
            itemToRename = nil
            return
        }
        let target = DiskSpaceGuard.uniqueDestinationURL(in: item.url.deletingLastPathComponent(), preferredFilename: safe)
        do {
            try FileManager.default.moveItem(at: item.url, to: target)
        } catch {
            appState.alertMessage = error.localizedDescription
        }
        itemToRename = nil
        reloadDirectory()
    }

    private func move(item: LocalFileItem, to destinationFolder: URL) {
        let target = DiskSpaceGuard.uniqueDestinationURL(in: destinationFolder, preferredFilename: item.name)
        do {
            try FileManager.default.moveItem(at: item.url, to: target)
        } catch {
            appState.alertMessage = error.localizedDescription
        }
        reloadDirectory()
    }

    private func deleteItem(_ item: LocalFileItem) {
        do {
            try FileManager.default.removeItem(at: item.url)
        } catch {
            appState.alertMessage = error.localizedDescription
        }
        reloadDirectory()
    }

    private func computeSHA256(for item: LocalFileItem) {
        guard !isComputingHash else { return }
        isComputingHash = true
        Task {
            do {
                let hash = try await ChecksumVerifier.computeSHA256(for: item.url)
                computedHashResult = (item.name, hash)
            } catch {
                appState.alertMessage = error.localizedDescription
            }
            isComputingHash = false
        }
    }
}
