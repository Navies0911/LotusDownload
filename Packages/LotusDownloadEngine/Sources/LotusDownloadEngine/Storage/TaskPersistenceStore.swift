import Foundation

/// Persisted mapping between a system Background URLSessionDownloadTask and its download segment.
public struct BackgroundSegmentMapping: Codable, Sendable, Equatable {
    public let taskDescription: String
    public let downloadTaskID: UUID
    public let segmentID: UUID
    public let startOffset: Int64
    public let endOffset: Int64
    public let expectedETag: String?
    public let expectedLastModified: String?
    public let expectedTotalBytes: Int64?
    public let isFullFileFallback: Bool

    public init(
        taskDescription: String,
        downloadTaskID: UUID,
        segmentID: UUID,
        startOffset: Int64,
        endOffset: Int64,
        expectedETag: String?,
        expectedLastModified: String?,
        expectedTotalBytes: Int64?,
        isFullFileFallback: Bool
    ) {
        self.taskDescription = taskDescription
        self.downloadTaskID = downloadTaskID
        self.segmentID = segmentID
        self.startOffset = startOffset
        self.endOffset = endOffset
        self.expectedETag = expectedETag
        self.expectedLastModified = expectedLastModified
        self.expectedTotalBytes = expectedTotalBytes
        self.isFullFileFallback = isFullFileFallback
    }
}

/// Persisted state envelope written atomically to disk.
public struct PersistedEngineState: Codable, Sendable {
    public var schemaVersion: Int
    public var configuration: DownloadEngineConfiguration
    public var tasks: [DownloadTaskSnapshot]
    public var backgroundMappings: [String: BackgroundSegmentMapping]

    public init(
        schemaVersion: Int = 1,
        configuration: DownloadEngineConfiguration = .default,
        tasks: [DownloadTaskSnapshot] = [],
        backgroundMappings: [String: BackgroundSegmentMapping] = [:]
    ) {
        self.schemaVersion = schemaVersion
        self.configuration = configuration
        self.tasks = tasks
        self.backgroundMappings = backgroundMappings
    }
}

/// Crash-safe atomic JSON state store for tasks, segments, settings, and background session mappings.
public actor TaskPersistenceStore {
    public let stateFileURL: URL
    private let backupFileURL: URL
    private let encoder: JSONEncoder
    private let decoder: JSONDecoder

    public init(storageDirectory: URL) throws {
        try FileManager.default.createDirectory(at: storageDirectory, withIntermediateDirectories: true)
        self.stateFileURL = storageDirectory.appendingPathComponent("lotus_state_v1.json")
        self.backupFileURL = storageDirectory.appendingPathComponent("lotus_state_v1.backup.json")

        let enc = JSONEncoder()
        enc.dateEncodingStrategy = .iso8601
        enc.outputFormatting = [.sortedKeys]
        self.encoder = enc

        let dec = JSONDecoder()
        dec.dateDecodingStrategy = .iso8601
        self.decoder = dec
    }

    public func load() -> PersistedEngineState {
        if let data = try? Data(contentsOf: stateFileURL),
           let decoded = try? decoder.decode(PersistedEngineState.self, from: data) {
            return decoded
        }
        if let backupData = try? Data(contentsOf: backupFileURL),
           let decoded = try? decoder.decode(PersistedEngineState.self, from: backupData) {
            return decoded
        }
        return PersistedEngineState()
    }

    public func save(_ state: PersistedEngineState) throws {
        let data = try encoder.encode(state)
        let fm = FileManager.default
        if fm.fileExists(atPath: stateFileURL.path) {
            _ = try? fm.removeItem(at: backupFileURL)
            _ = try? fm.copyItem(at: stateFileURL, to: backupFileURL)
        }
        try data.write(to: stateFileURL, options: [.atomic])
    }
}
