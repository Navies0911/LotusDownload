import Foundation

/// Supported multi-connection concurrency presets.
public enum ConcurrencyPreset: Int, CaseIterable, Codable, Sendable, Identifiable {
    case one = 1
    case two = 2
    case four = 4
    case eight = 8
    case sixteen = 16
    case thirtyTwo = 32

    public var id: Int { rawValue }
}

/// Global configuration for LotusDownloadEngine.
public struct DownloadEngineConfiguration: Codable, Sendable, Equatable {
    /// Maximum connections per task (1, 2, 4, 8, 16, 32).
    /// Empirically tuned default; updated based on benchmark validation.
    public var defaultConcurrency: ConcurrencyPreset

    /// Dynamically adjust active worker count based on throughput gain and server health.
    public var adaptiveConcurrency: Bool

    /// Maximum number of tasks actively downloading at once.
    public var maxConcurrentTasks: Int

    /// When true, pause/defer downloads unless connected over Wi-Fi or wired Ethernet.
    public var wifiOnly: Bool

    /// When false, disallow cellular interfaces on URLSessions.
    public var allowCellular: Bool

    /// If true, automatically reset and restart a download from byte 0 when remote ETag/Last-Modified changes.
    /// If false, fail the task with `.remoteFileChanged` so the user can decide explicitly.
    public var autoRestartOnRemoteFileChange: Bool

    /// Default User-Agent header when a request does not specify one.
    public var defaultUserAgent: String

    /// Minimum byte span for creating or splitting a segment (default 1 MB).
    public var minSegmentSizeBytes: Int64

    /// Per-worker write buffer flush threshold (default 256 KB).
    public var writeBufferSizeBytes: Int

    /// Minimum free disk headroom preserved beyond the target file size (default 64 MB).
    public var diskSpaceSafetyMarginBytes: Int64

    /// Optional global speed limit in bytes/sec. `nil` means unlimited (default).
    public var speedLimitBytesPerSecond: Int64?

    /// Maximum consecutive retry attempts per segment before failing a task.
    public var maxRetryAttempts: Int

    /// Request timeout for individual network operations in seconds.
    public var requestTimeoutSeconds: TimeInterval

    /// Enable system Background URLSession handoff when app enters background.
    public var enableBackgroundTransfers: Bool

    /// Maximum number of concurrent Range download tasks handed to Background URLSession per download.
    public var maxBackgroundSegmentsPerTask: Int

    public init(
        defaultConcurrency: ConcurrencyPreset = .eight,
        adaptiveConcurrency: Bool = true,
        maxConcurrentTasks: Int = 3,
        wifiOnly: Bool = false,
        allowCellular: Bool = true,
        autoRestartOnRemoteFileChange: Bool = true,
        defaultUserAgent: String = "LotusDownload/1.0 (iPhone; iOS; Native)",
        minSegmentSizeBytes: Int64 = 1 * 1024 * 1024,
        writeBufferSizeBytes: Int = 256 * 1024,
        diskSpaceSafetyMarginBytes: Int64 = 64 * 1024 * 1024,
        speedLimitBytesPerSecond: Int64? = nil,
        maxRetryAttempts: Int = 8,
        requestTimeoutSeconds: TimeInterval = 30,
        enableBackgroundTransfers: Bool = true,
        maxBackgroundSegmentsPerTask: Int = 4
    ) {
        self.defaultConcurrency = defaultConcurrency
        self.adaptiveConcurrency = adaptiveConcurrency
        self.maxConcurrentTasks = max(1, min(10, maxConcurrentTasks))
        self.wifiOnly = wifiOnly
        self.allowCellular = allowCellular
        self.autoRestartOnRemoteFileChange = autoRestartOnRemoteFileChange
        self.defaultUserAgent = defaultUserAgent
        self.minSegmentSizeBytes = max(16 * 1024, minSegmentSizeBytes)
        self.writeBufferSizeBytes = max(16 * 1024, min(4 * 1024 * 1024, writeBufferSizeBytes))
        self.diskSpaceSafetyMarginBytes = max(0, diskSpaceSafetyMarginBytes)
        self.speedLimitBytesPerSecond = speedLimitBytesPerSecond
        self.maxRetryAttempts = max(1, maxRetryAttempts)
        self.requestTimeoutSeconds = max(5, requestTimeoutSeconds)
        self.enableBackgroundTransfers = enableBackgroundTransfers
        self.maxBackgroundSegmentsPerTask = max(1, min(8, maxBackgroundSegmentsPerTask))
    }

    public static let `default` = DownloadEngineConfiguration()
}
