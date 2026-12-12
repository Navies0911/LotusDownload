import Foundation

/// Severity level for structured engine diagnostic logs.
public enum LogLevel: String, Codable, Sendable, CaseIterable, Comparable {
    case debug
    case info
    case warning
    case error

    private var rank: Int {
        switch self {
        case .debug: return 0
        case .info: return 1
        case .warning: return 2
        case .error: return 3
        }
    }

    public static func < (lhs: LogLevel, rhs: LogLevel) -> Bool {
        lhs.rank < rhs.rank
    }
}

/// Structured diagnostic log entry associated with a task or the global engine.
public struct DiagnosticLogEntry: Codable, Sendable, Identifiable, Equatable {
    public let id: UUID
    public let timestamp: Date
    public let level: LogLevel
    public let category: String
    public let message: String
    public let taskID: UUID?

    public init(
        id: UUID = UUID(),
        timestamp: Date = Date(),
        level: LogLevel,
        category: String,
        message: String,
        taskID: UUID? = nil
    ) {
        self.id = id
        self.timestamp = timestamp
        self.level = level
        self.category = category
        self.message = message
        self.taskID = taskID
    }

    public var formattedLine: String {
        let iso = timestamp.formatted(.iso8601)
        let prefix = taskID.map { "[\($0.uuidString.prefix(8))] " } ?? ""
        return "[\(iso)] [\(level.rawValue.uppercased())] [\(category)] \(prefix)\(message)"
    }
}
