import Foundation

/// Formatting helpers for byte counts, transfer rates, and remaining durations.
public enum ByteFormatting {
    public static func formatBytes(_ bytes: Int64) -> String {
        let clamped = max(0, bytes)
        let units = ["B", "KB", "MB", "GB", "TB", "PB"]
        var value = Double(clamped)
        var idx = 0
        while value >= 1024.0 && idx < units.count - 1 {
            value /= 1024.0
            idx += 1
        }
        if idx == 0 {
            return "\(clamped) B"
        }
        return String(format: "%.2f %@", value, units[idx])
    }

    public static func formatSpeed(_ bytesPerSecond: Double) -> String {
        guard bytesPerSecond.isFinite, bytesPerSecond > 0 else {
            return "0 B/s"
        }
        let units = ["B/s", "KB/s", "MB/s", "GB/s"]
        var value = bytesPerSecond
        var idx = 0
        while value >= 1024.0 && idx < units.count - 1 {
            value /= 1024.0
            idx += 1
        }
        if idx == 0 {
            return "\(Int(value)) B/s"
        }
        return String(format: "%.2f %@", value, units[idx])
    }

    public static func formatETA(_ seconds: TimeInterval?) -> String {
        guard let seconds, seconds.isFinite, seconds >= 0 else { return "--" }
        let total = Int(seconds.rounded())
        if total < 60 {
            return "\(total)s"
        }
        let hours = total / 3600
        let minutes = (total % 3600) / 60
        let secs = total % 60
        if hours > 0 {
            return String(format: "%dh %02dm %02ds", hours, minutes, secs)
        }
        return String(format: "%dm %02ds", minutes, secs)
    }
}
