import Foundation
import CryptoKit
#if canImport(Darwin)
import Darwin
#endif

/// Constant-memory streaming SHA256 verifier suitable for 100GB+ files.
public enum ChecksumVerifier {

    /// Computes lowercase hex SHA256 digest of `fileURL` reading in 4 MB chunks.
    public static func computeSHA256(
        for fileURL: URL,
        chunkSize: Int = 4 * 1024 * 1024,
        progress: (@Sendable (Double) -> Void)? = nil
    ) async throws -> String {
        try await Task.detached(priority: .utility) {
            let fd = fileURL.withUnsafeFileSystemRepresentation { ptr -> Int32 in
                guard let ptr else { return -1 }
                return Darwin.open(ptr, O_RDONLY)
            }
            guard fd >= 0 else {
                let msg = String(cString: strerror(errno))
                throw DownloadError.fileSystemError("Cannot open file for SHA256: \(msg)")
            }
            defer { _ = Darwin.close(fd) }

            var st = stat()
            let totalBytes: Int64 = (Darwin.fstat(fd, &st) == 0) ? Int64(st.st_size) : 0

            var hasher = SHA256()
            let readSize = max(64 * 1024, chunkSize)
            let buffer = UnsafeMutableRawPointer.allocate(byteCount: readSize, alignment: 4096)
            defer { buffer.deallocate() }

            var processed: Int64 = 0
            while true {
                if Task.isCancelled {
                    throw DownloadError.cancelled
                }
                let bytesRead = Darwin.read(fd, buffer, readSize)
                if bytesRead < 0 {
                    if errno == EINTR { continue }
                    let msg = String(cString: strerror(errno))
                    throw DownloadError.fileSystemError("SHA256 read error: \(msg)")
                }
                if bytesRead == 0 {
                    break
                }
                let rawPointer = UnsafeRawBufferPointer(start: buffer, count: bytesRead)
                hasher.update(bufferPointer: rawPointer)
                processed += Int64(bytesRead)
                if totalBytes > 0 {
                    progress?(min(1.0, Double(processed) / Double(totalBytes)))
                }
            }

            let digest = hasher.finalize()
            progress?(1.0)
            return digest.map { String(format: "%02x", $0) }.joined()
        }.value
    }

    /// Compares two hex SHA256 strings ignoring whitespace and casing.
    public static func hashesMatch(_ lhs: String, _ rhs: String) -> Bool {
        let a = lhs.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let b = rhs.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return !a.isEmpty && a == b
    }
}
