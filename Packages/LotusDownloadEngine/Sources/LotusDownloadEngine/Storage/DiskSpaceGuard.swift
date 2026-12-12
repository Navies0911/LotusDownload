import Foundation
#if canImport(Darwin)
import Darwin
#endif

/// Guards against disk exhaustion and resolves duplicate destination filenames cleanly.
public enum DiskSpaceGuard {

    /// Returns available free bytes on the volume containing `directoryURL`.
    public static func availableBytes(at directoryURL: URL) -> Int64? {
        let target = directoryURL
        if let values = try? target.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]),
           let important = values.volumeAvailableCapacityForImportantUsage {
            return important
        }
        if let values = try? target.resourceValues(forKeys: [.volumeAvailableCapacityKey]),
           let regular = values.volumeAvailableCapacity {
            return Int64(regular)
        }
        var stats = statvfs()
        let ok = target.withUnsafeFileSystemRepresentation { ptr -> Bool in
            guard let ptr else { return false }
            return statvfs(ptr, &stats) == 0
        }
        if ok {
            let available = UInt64(stats.f_bavail) * UInt64(stats.f_frsize)
            return Int64(min(available, UInt64(Int64.max)))
        }
        return nil
    }

    /// Throws `DownloadError.insufficientDiskSpace` when remaining space is insufficient for `requiredBytes + safetyMargin`.
    public static func ensureSpaceAvailable(
        requiredBytes: Int64,
        at directoryURL: URL,
        safetyMarginBytes: Int64 = 64 * 1024 * 1024
    ) throws {
        guard requiredBytes > 0 else { return }
        guard let available = availableBytes(at: directoryURL) else { return }

        let needed = requiredBytes.addingReportingOverflow(max(0, safetyMarginBytes))
        let totalRequired = needed.overflow ? Int64.max : needed.partialValue
        if available < totalRequired {
            throw DownloadError.insufficientDiskSpace(requiredBytes: totalRequired, availableBytes: available)
        }
    }

    /// Resolves a unique file URL inside `directoryURL` without overwriting existing files:
    /// `archive.zip` -> `archive (1).zip` -> `archive (2).zip`.
    public static func uniqueDestinationURL(in directoryURL: URL, preferredFilename: String) -> URL {
        let sanitized = HTTPHeaderParser.sanitizeFilename(preferredFilename)
        let fm = FileManager.default
        let initial = directoryURL.appendingPathComponent(sanitized)
        if !fm.fileExists(atPath: initial.path) {
            return initial
        }

        let nsName = sanitized as NSString
        let ext = nsName.pathExtension
        let stem = ext.isEmpty ? sanitized : nsName.deletingPathExtension

        var counter = 1
        while counter < 10_000 {
            let candidateName = ext.isEmpty ? "\(stem) (\(counter))" : "\(stem) (\(counter)).\(ext)"
            let candidate = directoryURL.appendingPathComponent(candidateName)
            if !fm.fileExists(atPath: candidate.path) {
                return candidate
            }
            counter += 1
        }
        let fallbackName = ext.isEmpty ? "\(stem)_\(UUID().uuidString.prefix(8))" : "\(stem)_\(UUID().uuidString.prefix(8)).\(ext)"
        return directoryURL.appendingPathComponent(fallbackName)
    }
}
