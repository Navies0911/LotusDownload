import Foundation

/// Parsed representation of an HTTP Content-Range header.
public struct ContentRangeInfo: Sendable, Equatable {
    public let start: Int64?
    public let end: Int64?
    public let totalLength: Int64?

    public init(start: Int64?, end: Int64?, totalLength: Int64?) {
        self.start = start
        self.end = end
        self.totalLength = totalLength
    }

    public var expectedChunkLength: Int64? {
        guard let start, let end, end >= start else { return nil }
        return (end - start) + 1
    }
}

/// RFC-compliant HTTP header parsing and validator verification helpers.
public enum HTTPHeaderParser {

    /// Case-insensitive header lookup on HTTPURLResponse.
    public static func headerValue(_ name: String, in response: HTTPURLResponse) -> String? {
        response.value(forHTTPHeaderField: name)
    }

    /// Parses `Content-Range` per RFC 9110 §14.4:
    /// - `bytes 0-1023/4096`
    /// - `bytes 0-1023/*`
    /// - `bytes */4096`
    /// - `bytes */0`
    public static func parseContentRange(_ raw: String?) -> ContentRangeInfo? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.lowercased().hasPrefix("bytes ") else { return nil }

        let rest = String(trimmed.dropFirst(6)).trimmingCharacters(in: .whitespaces)
        let parts = rest.split(separator: "/", maxSplits: 1, omittingEmptySubsequences: false)
        guard parts.count == 2 else { return nil }

        let rangePart = String(parts[0]).trimmingCharacters(in: .whitespaces)
        let totalPart = String(parts[1]).trimmingCharacters(in: .whitespaces)

        let totalLength: Int64?
        if totalPart == "*" {
            totalLength = nil
        } else if let parsed = Int64(totalPart), parsed >= 0 {
            totalLength = parsed
        } else {
            return nil
        }

        if rangePart == "*" {
            return ContentRangeInfo(start: nil, end: nil, totalLength: totalLength)
        }

        let bounds = rangePart.split(separator: "-", maxSplits: 1, omittingEmptySubsequences: false)
        guard bounds.count == 2,
              let start = Int64(bounds[0].trimmingCharacters(in: .whitespaces)),
              let end = Int64(bounds[1].trimmingCharacters(in: .whitespaces)),
              start >= 0,
              end >= start else {
            return nil
        }

        if let totalLength, end >= totalLength {
            return nil
        }

        return ContentRangeInfo(start: start, end: end, totalLength: totalLength)
    }

    /// Parses 64-bit `Content-Length` strictly.
    public static func parseContentLength(_ raw: String?) -> Int64? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let value = Int64(trimmed), value >= 0 else { return nil }
        return value
    }

    /// Parses `Retry-After` as either integer delta-seconds or HTTP-date (RFC 9110 §10.2.3).
    public static func parseRetryAfter(_ raw: String?, now: Date = Date()) -> TimeInterval? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        if let seconds = Double(trimmed), seconds >= 0 {
            return seconds
        }

        let formats = [
            "EEE, dd MMM yyyy HH:mm:ss zzz",   // IMF-fixdate
            "EEEE, dd-MMM-yy HH:mm:ss zzz",    // RFC 850
            "EEE MMM d HH:mm:ss yyyy"          // asctime
        ]
        for format in formats {
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.timeZone = TimeZone(secondsFromGMT: 0)
            formatter.dateFormat = format
            if let date = formatter.date(from: trimmed) {
                return max(0, date.timeIntervalSince(now))
            }
        }
        return nil
    }

    /// Parses `Content-Disposition` for RFC 5987 `filename*=` or standard `filename=`.
    public static func parseContentDispositionFilename(_ raw: String?) -> String? {
        guard let raw, !raw.isEmpty else { return nil }

        let segments = raw.split(separator: ";").map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }

        // Prefer RFC 5987 extended parameter filename*=charset'lang'percent-encoded
        for segment in segments {
            let lower = segment.lowercased()
            if lower.hasPrefix("filename*=") {
                var value = String(segment.dropFirst("filename*=".count)).trimmingCharacters(in: .whitespaces)
                if value.hasPrefix("\"") && value.hasSuffix("\"") && value.count >= 2 {
                    value = String(value.dropFirst().dropLast())
                }
                let extParts = value.split(separator: "'", maxSplits: 2, omittingEmptySubsequences: false)
                if extParts.count == 3 {
                    let encoded = String(extParts[2])
                    if let decoded = encoded.removingPercentEncoding, !decoded.isEmpty {
                        return sanitizeFilename(decoded)
                    }
                }
            }
        }

        // Fallback to standard filename="..." or filename=...
        for segment in segments {
            let lower = segment.lowercased()
            if lower.hasPrefix("filename=") {
                var value = String(segment.dropFirst("filename=".count)).trimmingCharacters(in: .whitespaces)
                if value.hasPrefix("\"") && value.hasSuffix("\"") && value.count >= 2 {
                    value = String(value.dropFirst().dropLast())
                }
                let decoded = value.removingPercentEncoding ?? value
                if !decoded.isEmpty {
                    return sanitizeFilename(decoded)
                }
            }
        }

        return nil
    }

    /// Derives a safe filename from suggested name, Content-Disposition, or URL path.
    public static func resolveFilename(
        suggested: String?,
        contentDisposition: String?,
        finalURL: URL,
        fallbackExtension: String? = nil
    ) -> String {
        if let suggested, !suggested.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return sanitizeFilename(suggested)
        }
        if let fromHeader = parseContentDispositionFilename(contentDisposition), !fromHeader.isEmpty {
            return fromHeader
        }
        let pathComponent = finalURL.lastPathComponent
        if !pathComponent.isEmpty && pathComponent != "/" {
            let decoded = pathComponent.removingPercentEncoding ?? pathComponent
            let sanitized = sanitizeFilename(decoded)
            if !sanitized.isEmpty {
                return sanitized
            }
        }
        let host = sanitizeFilename(finalURL.host ?? "download")
        if let ext = fallbackExtension, !ext.isEmpty {
            return "\(host).\(ext)"
        }
        return "\(host)_download.bin"
    }

    /// Strips path separators, traversal sequences, and illegal characters.
    public static func sanitizeFilename(_ raw: String) -> String {
        var name = raw.replacingOccurrences(of: "\\", with: "/")
        if let last = name.split(separator: "/").last {
            name = String(last)
        }
        let forbidden = CharacterSet(charactersIn: "\0:/\\?%*|\"<>")
        name = name.unicodeScalars.map { forbidden.contains($0) ? "_" : String($0) }.joined()
        name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        while name.hasPrefix(".") && name.count > 1 {
            name.removeFirst()
        }
        if name.isEmpty || name == "." || name == ".." {
            return "download.bin"
        }
        if name.count > 200 {
            let ext = (name as NSString).pathExtension
            let stem = (name as NSString).deletingPathExtension
            if !ext.isEmpty && ext.count <= 16 {
                let maxStem = 200 - ext.count - 1
                return String(stem.prefix(maxStem)) + "." + ext
            }
            return String(name.prefix(200))
        }
        return name
    }

    /// Returns true when the ETag is a strong validator (not prefixed with `W/`).
    public static func isStrongETag(_ etag: String?) -> Bool {
        guard let etag = etag?.trimmingCharacters(in: .whitespacesAndNewlines), !etag.isEmpty else {
            return false
        }
        return !etag.hasPrefix("W/") && !etag.hasPrefix("w/")
    }

    /// Chooses an RFC 9110 `If-Range` validator value (prefers strong ETag, falls back to Last-Modified).
    public static func ifRangeValidator(etag: String?, lastModified: String?) -> String? {
        if let etag, isStrongETag(etag) {
            return etag.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        if let lastModified = lastModified?.trimmingCharacters(in: .whitespacesAndNewlines), !lastModified.isEmpty {
            return lastModified
        }
        return nil
    }

    /// Verifies that response validators (`ETag`, `Last-Modified`, and total length) match previously recorded values.
    /// Returns a mismatch description if the remote resource changed, or `nil` if consistent.
    public static func validateConsistency(
        expectedETag: String?,
        expectedLastModified: String?,
        expectedTotalBytes: Int64?,
        actualETag: String?,
        actualLastModified: String?,
        actualTotalBytes: Int64?
    ) -> String? {
        if let expEtag = expectedETag?.trimmingCharacters(in: .whitespacesAndNewlines),
           let actEtag = actualETag?.trimmingCharacters(in: .whitespacesAndNewlines),
           !expEtag.isEmpty, !actEtag.isEmpty,
           expEtag != actEtag {
            return "ETag changed from \(expEtag) to \(actEtag)"
        }

        if let expLM = expectedLastModified?.trimmingCharacters(in: .whitespacesAndNewlines),
           let actLM = actualLastModified?.trimmingCharacters(in: .whitespacesAndNewlines),
           !expLM.isEmpty, !actLM.isEmpty,
           expLM != actLM {
            return "Last-Modified changed from \(expLM) to \(actLM)"
        }

        if let expTotal = expectedTotalBytes,
           let actTotal = actualTotalBytes,
           expTotal >= 0, actTotal >= 0,
           expTotal != actTotal {
            return "Content length changed from \(expTotal) to \(actTotal)"
        }

        return nil
    }
}
