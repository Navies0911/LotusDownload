import Foundation
import LotusDownloadEngine

/// Shared item queued by the Safari Share Extension for immediate pickup by the main app.
struct PendingSharedDownload: Codable, Sendable {
    let urlString: String
    let referer: String?
    let suggestedFileName: String?
    let createdAt: Date
}

/// Bridges URL handoff between Safari Share Extension and LotusDownload main app via:
/// 1. App Group shared container (when provisioned/signed with App Groups)
/// 2. Custom URL scheme `lotusdownload://add?url=...` (always works, even on free Apple ID sideloads)
enum SharedQueueBridge {
    static let appGroupIdentifier = "group.com.lotusdownload.shared"
    static let queueFileName = "pending_shared_downloads.json"

    static func queueFileURL() -> URL? {
        FileManager.default
            .containerURL(forSecurityApplicationGroupIdentifier: appGroupIdentifier)?
            .appendingPathComponent(queueFileName)
    }

    static func enqueueSharedItem(_ item: PendingSharedDownload) -> Bool {
        guard let fileURL = queueFileURL() else { return false }
        var items = readPendingItems(from: fileURL)
        items.append(item)
        guard let data = try? JSONEncoder().encode(items) else { return false }
        do {
            try data.write(to: fileURL, options: [.atomic])
            return true
        } catch {
            return false
        }
    }

    static func drainPendingItems() -> [PendingSharedDownload] {
        guard let fileURL = queueFileURL() else { return [] }
        let items = readPendingItems(from: fileURL)
        if !items.isEmpty {
            _ = try? FileManager.default.removeItem(at: fileURL)
        }
        return items
    }

    private static func readPendingItems(from url: URL) -> [PendingSharedDownload] {
        guard let data = try? Data(contentsOf: url),
              let decoded = try? JSONDecoder().decode([PendingSharedDownload].self, from: data) else {
            return []
        }
        return decoded
    }

    /// Parses `lotusdownload://add?url=<encoded>&referer=<encoded>&name=<encoded>`.
    static func parseCustomSchemeURL(_ incoming: URL) -> PendingSharedDownload? {
        guard incoming.scheme?.lowercased() == "lotusdownload" else { return nil }
        guard let components = URLComponents(url: incoming, resolvingAgainstBaseURL: false) else { return nil }
        let queryItems = components.queryItems ?? []
        guard let rawURL = queryItems.first(where: { $0.name == "url" })?.value,
              !rawURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return nil
        }
        let referer = queryItems.first(where: { $0.name == "referer" })?.value
        let name = queryItems.first(where: { $0.name == "name" })?.value
        return PendingSharedDownload(
            urlString: rawURL,
            referer: referer,
            suggestedFileName: name,
            createdAt: Date()
        )
    }
}
