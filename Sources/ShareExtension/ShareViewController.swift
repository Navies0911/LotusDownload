import UIKit
import SwiftUI
import UniformTypeIdentifiers

/// Native Safari Share Sheet extension that extracts shared URLs (or URLs embedded in plain text)
/// and forwards them to Lotus Download via App Group shared queue + `lotusdownload://add` URL handoff.
final class ShareViewController: UIViewController {
    private static let appGroupID = "group.com.lotusdownload.shared"
    private static let queueFileName = "pending_shared_downloads.json"

    private struct SharedPayload: Codable {
        let urlString: String
        let referer: String?
        let suggestedFileName: String?
        let createdAt: Date
    }

    private var extractedURLs: [URL] = []

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .systemBackground
        extractSharedURLs { [weak self] urls in
            DispatchQueue.main.async {
                guard let self else { return }
                self.extractedURLs = urls
                self.presentSwiftUIHost(urls: urls)
            }
        }
    }

    private func presentSwiftUIHost(urls: [URL]) {
        let rootView = ShareExtensionSheetView(
            urls: urls,
            onConfirm: { [weak self] in self?.submitAndFinish() },
            onCancel: { [weak self] in self?.extensionContext?.completeRequest(returningItems: nil) }
        )
        let host = UIHostingController(rootView: rootView)
        addChild(host)
        host.view.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(host.view)
        NSLayoutConstraint.activate([
            host.view.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            host.view.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            host.view.topAnchor.constraint(equalTo: view.topAnchor),
            host.view.bottomAnchor.constraint(equalTo: view.bottomAnchor)
        ])
        host.didMove(toParent: self)
    }

    private func submitAndFinish() {
        guard !extractedURLs.isEmpty else {
            extensionContext?.completeRequest(returningItems: nil)
            return
        }

        // 1. Write to App Group shared queue when provisioned (works silently without switching apps).
        let wroteToAppGroup = enqueueIntoAppGroup(urls: extractedURLs)

        // 2. Fallback for free-cert sideloads without App Groups: invoke lotusdownload:// via NSExtensionContext.open
        //    and keep URLs ready in pasteboard if iOS blocks direct opening from Share Extension.
        if !wroteToAppGroup {
            UIPasteboard.general.string = extractedURLs.map(\.absoluteString).joined(separator: "\n")
            if let first = extractedURLs.first {
                var comps = URLComponents()
                comps.scheme = "lotusdownload"
                comps.host = "add"
                comps.queryItems = [URLQueryItem(name: "url", value: first.absoluteString)]
                if let schemeURL = comps.url {
                    extensionContext?.open(schemeURL, completionHandler: { [weak self] _ in
                        self?.extensionContext?.completeRequest(returningItems: nil)
                    })
                    return
                }
            }
        }

        extensionContext?.completeRequest(returningItems: nil)
    }

    private func enqueueIntoAppGroup(urls: [URL]) -> Bool {
        guard let container = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: Self.appGroupID) else {
            return false
        }
        let fileURL = container.appendingPathComponent(Self.queueFileName)
        var existing: [SharedPayload] = []
        if let data = try? Data(contentsOf: fileURL),
           let decoded = try? JSONDecoder().decode([SharedPayload].self, from: data) {
            existing = decoded
        }
        for url in urls {
            existing.append(SharedPayload(urlString: url.absoluteString, referer: nil, suggestedFileName: nil, createdAt: Date()))
        }
        guard let encoded = try? JSONEncoder().encode(existing) else { return false }
        do {
            try encoded.write(to: fileURL, options: [.atomic])
            return true
        } catch {
            return false
        }
    }

    private func extractSharedURLs(completion: @escaping ([URL]) -> Void) {
        guard let items = extensionContext?.inputItems as? [NSExtensionItem] else {
            completion([])
            return
        }

        let group = DispatchGroup()
        let lock = NSLock()
        var found: [URL] = []

        func record(_ url: URL) {
            guard let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https" else { return }
            lock.lock()
            if !found.contains(url) {
                found.append(url)
            }
            lock.unlock()
        }

        for item in items {
            for provider in item.attachments ?? [] {
                if provider.hasItemConformingToTypeIdentifier(UTType.url.identifier) {
                    group.enter()
                    provider.loadItem(forTypeIdentifier: UTType.url.identifier, options: nil) { data, _ in
                        defer { group.leave() }
                        if let url = data as? URL {
                            record(url)
                        } else if let str = data as? String, let url = URL(string: str) {
                            record(url)
                        }
                    }
                } else if provider.hasItemConformingToTypeIdentifier(UTType.plainText.identifier) {
                    group.enter()
                    provider.loadItem(forTypeIdentifier: UTType.plainText.identifier, options: nil) { data, _ in
                        defer { group.leave() }
                        if let text = data as? String {
                            let detector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue)
                            let range = NSRange(text.startIndex..., in: text)
                            detector?.enumerateMatches(in: text, options: [], range: range) { match, _, _ in
                                if let url = match?.url {
                                    record(url)
                                }
                            }
                        }
                    }
                }
            }
        }

        group.notify(queue: .main) {
            completion(found)
        }
    }
}

private struct ShareExtensionSheetView: View {
    let urls: [URL]
    let onConfirm: () -> Void
    let onCancel: () -> Void

    private var isChinese: Bool {
        Locale.preferredLanguages.first?.lowercased().hasPrefix("zh") == true
    }

    var body: some View {
        NavigationStack {
            List {
                if urls.isEmpty {
                    Text(isChinese ? "未在分享内容中找到有效的 HTTP/HTTPS 下载链接。" : "No valid HTTP/HTTPS URLs found in shared content.")
                        .foregroundStyle(.secondary)
                } else {
                    Section(isChinese ? "将添加到 Lotus Download (\(urls.count))" : "Add to Lotus Download (\(urls.count))") {
                        ForEach(urls, id: \.absoluteString) { url in
                            VStack(alignment: .leading, spacing: 4) {
                                Text(url.lastPathComponent.isEmpty ? (url.host ?? url.absoluteString) : url.lastPathComponent)
                                    .font(.subheadline.weight(.semibold))
                                    .lineLimit(1)
                                Text(url.absoluteString)
                                    .font(.caption2.monospaced())
                                    .foregroundStyle(.secondary)
                                    .lineLimit(2)
                            }
                            .padding(.vertical, 2)
                        }
                    }
                }
            }
            .navigationTitle("Lotus Download")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(isChinese ? "取消" : "Cancel", action: onCancel)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(isChinese ? "添加下载" : "Download", action: onConfirm)
                        .disabled(urls.isEmpty)
                }
            }
        }
    }
}
