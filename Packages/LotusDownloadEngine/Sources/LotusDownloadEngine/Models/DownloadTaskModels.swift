import Foundation

/// Lifecycle state of a download task.
public enum DownloadStatus: String, Codable, Sendable, CaseIterable {
    case queued
    case probing
    case downloading
    case backgroundDownloading
    case paused
    case waitingForNetwork
    case verifying
    case completed
    case failed
    case cancelled

    public var isTerminal: Bool {
        switch self {
        case .completed, .failed, .cancelled:
            return true
        default:
            return false
        }
    }

    public var isActive: Bool {
        switch self {
        case .probing, .downloading, .backgroundDownloading, .verifying:
            return true
        default:
            return false
        }
    }
}

/// Queue scheduling priority for a download task.
public enum DownloadPriority: Int, Codable, Sendable, CaseIterable, Comparable {
    case low = 0
    case normal = 1
    case high = 2

    public static func < (lhs: DownloadPriority, rhs: DownloadPriority) -> Bool {
        lhs.rawValue < rhs.rawValue
    }
}

/// Execution state of an individual byte-range segment.
public enum SegmentState: String, Codable, Sendable {
    case pending
    case active
    case backgroundActive
    case completed
    case failed
}

/// Immutable snapshot of a byte-range segment `[startOffset, endOffset]` (inclusive).
/// If `endOffset < 0`, the segment represents an unbounded single-stream download (unknown total length).
public struct SegmentSnapshot: Codable, Sendable, Identifiable, Equatable {
    public let id: UUID
    public let index: Int
    public let startOffset: Int64
    public var endOffset: Int64
    public var downloadedBytes: Int64
    public var state: SegmentState
    public var currentSpeedBytesPerSecond: Double
    public var retryCount: Int
    public var lastError: String?

    public init(
        id: UUID = UUID(),
        index: Int,
        startOffset: Int64,
        endOffset: Int64,
        downloadedBytes: Int64 = 0,
        state: SegmentState = .pending,
        currentSpeedBytesPerSecond: Double = 0,
        retryCount: Int = 0,
        lastError: String? = nil
    ) {
        self.id = id
        self.index = index
        self.startOffset = startOffset
        self.endOffset = endOffset
        self.downloadedBytes = downloadedBytes
        self.state = state
        self.currentSpeedBytesPerSecond = currentSpeedBytesPerSecond
        self.retryCount = retryCount
        self.lastError = lastError
    }

    /// Inclusive byte length of this segment, or nil if unbounded.
    public var totalBytes: Int64? {
        guard endOffset >= startOffset else { return nil }
        return (endOffset - startOffset) + 1
    }

    /// Next byte offset to request/write.
    public var currentOffset: Int64 {
        startOffset + downloadedBytes
    }

    /// Remaining bytes in this segment, or nil if unbounded.
    public var remainingBytes: Int64? {
        guard let total = totalBytes else { return nil }
        return max(0, total - downloadedBytes)
    }

    /// Completion fraction in `[0, 1]`.
    public var progress: Double {
        guard let total = totalBytes, total > 0 else {
            return state == .completed ? 1.0 : 0.0
        }
        return min(1.0, max(0.0, Double(downloadedBytes) / Double(total)))
    }
}

/// Single timestamped speed telemetry sample for charts.
public struct SpeedSample: Codable, Sendable, Identifiable, Equatable {
    public let id: UUID
    public let timestamp: Date
    public let bytesPerSecond: Double
    public let activeConnections: Int

    public init(
        id: UUID = UUID(),
        timestamp: Date = Date(),
        bytesPerSecond: Double,
        activeConnections: Int
    ) {
        self.id = id
        self.timestamp = timestamp
        self.bytesPerSecond = max(0, bytesPerSecond)
        self.activeConnections = max(0, activeConnections)
    }
}

/// Current network interface state reported by NWPathMonitor.
public struct NetworkSnapshot: Codable, Sendable, Equatable {
    public let isConnected: Bool
    public let isWiFi: Bool
    public let isCellular: Bool
    public let isWired: Bool
    public let isVPN: Bool
    public let isExpensive: Bool
    public let isConstrained: Bool
    public let interfaceDescription: String

    public init(
        isConnected: Bool = true,
        isWiFi: Bool = true,
        isCellular: Bool = false,
        isWired: Bool = false,
        isVPN: Bool = false,
        isExpensive: Bool = false,
        isConstrained: Bool = false,
        interfaceDescription: String = "Wi-Fi"
    ) {
        self.isConnected = isConnected
        self.isWiFi = isWiFi
        self.isCellular = isCellular
        self.isWired = isWired
        self.isVPN = isVPN
        self.isExpensive = isExpensive
        self.isConstrained = isConstrained
        self.interfaceDescription = interfaceDescription
    }

    public func satisfiesPolicy(wifiOnly: Bool, allowCellular: Bool) -> Bool {
        guard isConnected else { return false }
        if wifiOnly {
            return isWiFi || isWired
        }
        if !allowCellular && isCellular && !isWiFi && !isWired {
            return false
        }
        return true
    }
}

/// Request customization options attached to a download task.
public struct DownloadRequestOptions: Codable, Sendable, Equatable {
    public var customHeaders: [String: String]
    public var cookies: String?
    public var referer: String?
    public var userAgent: String?
    public var suggestedFileName: String?
    public var concurrencyPreset: ConcurrencyPreset?
    public var adaptiveConcurrency: Bool?
    public var priority: DownloadPriority
    public var expectedSHA256: String?
    public var destinationSubdirectory: String?

    public init(
        customHeaders: [String: String] = [:],
        cookies: String? = nil,
        referer: String? = nil,
        userAgent: String? = nil,
        suggestedFileName: String? = nil,
        concurrencyPreset: ConcurrencyPreset? = nil,
        adaptiveConcurrency: Bool? = nil,
        priority: DownloadPriority = .normal,
        expectedSHA256: String? = nil,
        destinationSubdirectory: String? = nil
    ) {
        self.customHeaders = customHeaders
        self.cookies = cookies
        self.referer = referer
        self.userAgent = userAgent
        self.suggestedFileName = suggestedFileName
        self.concurrencyPreset = concurrencyPreset
        self.adaptiveConcurrency = adaptiveConcurrency
        self.priority = priority
        self.expectedSHA256 = expectedSHA256
        self.destinationSubdirectory = destinationSubdirectory
    }

    /// Builds HTTP headers merging custom headers, Cookie, Referer, and User-Agent.
    public func resolvedHeaders(defaultUserAgent: String) -> [String: String] {
        var headers = customHeaders
        let hasUA = headers.keys.contains { $0.caseInsensitiveCompare("User-Agent") == .orderedSame }
        if !hasUA {
            headers["User-Agent"] = (userAgent?.isEmpty == false ? userAgent! : defaultUserAgent)
        }
        if let referer, !referer.isEmpty,
           !headers.keys.contains(where: { $0.caseInsensitiveCompare("Referer") == .orderedSame }) {
            headers["Referer"] = referer
        }
        if let cookies, !cookies.isEmpty,
           !headers.keys.contains(where: { $0.caseInsensitiveCompare("Cookie") == .orderedSame }) {
            headers["Cookie"] = cookies
        }
        return headers
    }
}

/// Typed, structured error taxonomy for LotusDownloadEngine.
public enum DownloadError: Error, Codable, Sendable, Equatable, LocalizedError {
    case invalidURL(String)
    case networkUnavailable
    case wifiOnlyPolicyBlocked
    case cellularBlocked
    case insufficientDiskSpace(requiredBytes: Int64, availableBytes: Int64)
    case remoteFileChanged(reason: String)
    case httpStatusError(statusCode: Int, retryAfterSeconds: TimeInterval?, message: String)
    case rangeNotSatisfiable(contentRange: String?)
    case invalidContentRange(String)
    case checksumMismatch(expected: String, actual: String)
    case fileSystemError(String)
    case timeout(String)
    case cancelled
    case unknown(String)

    public var errorDescription: String? {
        switch self {
        case .invalidURL(let url):
            return "Invalid URL: \(url)"
        case .networkUnavailable:
            return "Network connection is unavailable."
        case .wifiOnlyPolicyBlocked:
            return "Paused by Wi-Fi Only policy."
        case .cellularBlocked:
            return "Paused because cellular downloads are disabled."
        case .insufficientDiskSpace(let req, let avail):
            return "Insufficient storage: need \(ByteFormatting.formatBytes(req)), available \(ByteFormatting.formatBytes(avail))."
        case .remoteFileChanged(let reason):
            return "Remote file changed during download (\(reason))."
        case .httpStatusError(let code, let retry, let msg):
            if let retry {
                return "HTTP \(code) (\(msg), Retry-After: \(Int(retry))s)"
            }
            return "HTTP \(code): \(msg)"
        case .rangeNotSatisfiable(let cr):
            return "HTTP 416 Range Not Satisfiable (\(cr ?? "none"))."
        case .invalidContentRange(let raw):
            return "Invalid Content-Range header: \(raw)"
        case .checksumMismatch(let expected, let actual):
            return "SHA256 mismatch: expected \(expected), got \(actual)."
        case .fileSystemError(let detail):
            return "File system error: \(detail)"
        case .timeout(let detail):
            return "Network timeout: \(detail)"
        case .cancelled:
            return "Download cancelled."
        case .unknown(let detail):
            return detail
        }
    }
}

/// Complete, Codable snapshot of a download task used by persistence and UI.
public struct DownloadTaskSnapshot: Codable, Sendable, Identifiable, Equatable {
    public let id: UUID
    public let originalURL: URL
    public var resolvedURL: URL
    public var fileName: String
    public var relativeDestinationPath: String?
    public var partialFileName: String
    public var options: DownloadRequestOptions

    public var status: DownloadStatus
    public var priority: DownloadPriority
    public var createdAt: Date
    public var updatedAt: Date
    public var completedAt: Date?

    public var totalBytes: Int64?
    public var downloadedBytes: Int64
    public var supportsRange: Bool
    public var etag: String?
    public var lastModified: String?
    public var mimeType: String?
    public var lastHTTPStatusCode: Int?

    public var currentSpeedBytesPerSecond: Double
    public var averageSpeedBytesPerSecond: Double
    public var peakSpeedBytesPerSecond: Double
    public var estimatedRemainingSeconds: TimeInterval?

    public var activeConnectionCount: Int
    public var targetConnectionCount: Int
    public var maxConnectionCount: Int
    public var isAdaptiveConcurrency: Bool

    public var segments: [SegmentSnapshot]
    public var speedHistory: [SpeedSample]

    public var computedSHA256: String?
    public var sha256Matched: Bool?
    public var error: DownloadError?
    public var restartCount: Int
    public var lastNetworkInfo: String?

    public init(
        id: UUID = UUID(),
        originalURL: URL,
        resolvedURL: URL? = nil,
        fileName: String,
        partialFileName: String? = nil,
        options: DownloadRequestOptions = DownloadRequestOptions(),
        status: DownloadStatus = .queued,
        priority: DownloadPriority = .normal,
        maxConnectionCount: Int = 8,
        isAdaptiveConcurrency: Bool = true
    ) {
        let now = Date()
        self.id = id
        self.originalURL = originalURL
        self.resolvedURL = resolvedURL ?? originalURL
        self.fileName = fileName
        self.relativeDestinationPath = nil
        self.partialFileName = partialFileName ?? "\(id.uuidString).lotuspart"
        self.options = options
        self.status = status
        self.priority = priority
        self.createdAt = now
        self.updatedAt = now
        self.completedAt = nil
        self.totalBytes = nil
        self.downloadedBytes = 0
        self.supportsRange = false
        self.etag = nil
        self.lastModified = nil
        self.mimeType = nil
        self.lastHTTPStatusCode = nil
        self.currentSpeedBytesPerSecond = 0
        self.averageSpeedBytesPerSecond = 0
        self.peakSpeedBytesPerSecond = 0
        self.estimatedRemainingSeconds = nil
        self.activeConnectionCount = 0
        self.targetConnectionCount = 1
        self.maxConnectionCount = maxConnectionCount
        self.isAdaptiveConcurrency = isAdaptiveConcurrency
        self.segments = []
        self.speedHistory = []
        self.computedSHA256 = nil
        self.sha256Matched = nil
        self.error = nil
        self.restartCount = 0
        self.lastNetworkInfo = nil
    }

    public var progress: Double {
        if status == .completed { return 1.0 }
        guard let total = totalBytes, total > 0 else { return 0.0 }
        return min(1.0, max(0.0, Double(downloadedBytes) / Double(total)))
    }
}
