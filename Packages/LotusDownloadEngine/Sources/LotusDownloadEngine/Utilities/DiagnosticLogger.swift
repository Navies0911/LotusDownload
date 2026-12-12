import Foundation
import os

/// Thread-safe bounded ring buffer for engine and per-task diagnostic logs.
public final class DiagnosticLogger: @unchecked Sendable {
    private let lock = NSLock()
    private var entries: [DiagnosticLogEntry] = []
    private let maxEntries: Int
    private let osLogger = Logger(subsystem: "com.lotusdownload.engine", category: "DownloadEngine")
    private var listeners: [UUID: @Sendable (DiagnosticLogEntry) -> Void] = [:]

    public init(maxEntries: Int = 2000) {
        self.maxEntries = max(100, maxEntries)
    }

    public func log(
        _ level: LogLevel,
        category: String,
        _ message: String,
        taskID: UUID? = nil
    ) {
        let entry = DiagnosticLogEntry(
            level: level,
            category: category,
            message: message,
            taskID: taskID
        )

        var activeListeners: [@Sendable (DiagnosticLogEntry) -> Void] = []
        lock.lock()
        entries.append(entry)
        if entries.count > maxEntries {
            entries.removeFirst(entries.count - maxEntries)
        }
        activeListeners = Array(listeners.values)
        lock.unlock()

        switch level {
        case .debug:
            osLogger.debug("[\(category, privacy: .public)] \(message, privacy: .public)")
        case .info:
            osLogger.info("[\(category, privacy: .public)] \(message, privacy: .public)")
        case .warning:
            osLogger.warning("[\(category, privacy: .public)] \(message, privacy: .public)")
        case .error:
            osLogger.error("[\(category, privacy: .public)] \(message, privacy: .public)")
        }

        for listener in activeListeners {
            listener(entry)
        }
    }

    public func allEntries(for taskID: UUID? = nil) -> [DiagnosticLogEntry] {
        lock.lock()
        defer { lock.unlock() }
        if let taskID {
            return entries.filter { $0.taskID == taskID }
        }
        return entries
    }

    public func clear(for taskID: UUID? = nil) {
        lock.lock()
        defer { lock.unlock() }
        if let taskID {
            entries.removeAll { $0.taskID == taskID }
        } else {
            entries.removeAll()
        }
    }

    public func exportText(for taskID: UUID? = nil) -> String {
        allEntries(for: taskID).map(\.formattedLine).joined(separator: "\n")
    }

    @discardableResult
    public func addListener(_ handler: @escaping @Sendable (DiagnosticLogEntry) -> Void) -> UUID {
        let token = UUID()
        lock.lock()
        listeners[token] = handler
        lock.unlock()
        return token
    }

    public func removeListener(_ token: UUID) {
        lock.lock()
        listeners.removeValue(forKey: token)
        lock.unlock()
    }
}
