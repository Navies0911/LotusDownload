import Foundation
#if canImport(Darwin)
import Darwin
#endif

/// Thread-safe, 64-bit random-access POSIX file writer supporting files > 100GB.
/// Uses POSIX `pwrite`/`pread` under a `pthread_rwlock_t` so multiple segment workers can write
/// concurrently to disjoint byte ranges without lock contention on a shared file cursor.
public final class RandomAccessFileWriter: @unchecked Sendable {
    public let url: URL
    private var fd: Int32
    private var rwlock: pthread_rwlock_t

    public init(url: URL) throws {
        self.url = url
        self.rwlock = pthread_rwlock_t()
        pthread_rwlock_init(&self.rwlock, nil)

        let directory = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)

        let flags = O_RDWR | O_CREAT
        let mode: mode_t = S_IRUSR | S_IWUSR | S_IRGRP | S_IROTH
        let descriptor = url.withUnsafeFileSystemRepresentation { pathPtr -> Int32 in
            guard let pathPtr else { return -1 }
            return Darwin.open(pathPtr, flags, mode)
        }

        guard descriptor >= 0 else {
            let errCode = errno
            pthread_rwlock_destroy(&self.rwlock)
            throw Self.mapErrno(errCode, context: "open(\(url.lastPathComponent))")
        }
        self.fd = descriptor
    }

    deinit {
        close()
        pthread_rwlock_destroy(&rwlock)
    }

    /// Atomically writes `data` starting at 64-bit byte `offset` via `pwrite`.
    public func write(_ data: Data, at offset: Int64) throws {
        guard offset >= 0 else {
            throw DownloadError.fileSystemError("Negative write offset: \(offset)")
        }
        if data.isEmpty { return }

        pthread_rwlock_rdlock(&rwlock)
        defer { pthread_rwlock_unlock(&rwlock) }

        guard fd >= 0 else {
            throw DownloadError.fileSystemError("Attempted write to closed file descriptor.")
        }

        try data.withUnsafeBytes { rawBuffer in
            guard let base = rawBuffer.baseAddress else { return }
            var totalWritten = 0
            let totalCount = rawBuffer.count

            while totalWritten < totalCount {
                let remaining = totalCount - totalWritten
                let writeOffset = off_t(offset + Int64(totalWritten))
                let written = Darwin.pwrite(fd, base.advanced(by: totalWritten), remaining, writeOffset)
                if written < 0 {
                    let errCode = errno
                    if errCode == EINTR {
                        continue
                    }
                    throw Self.mapErrno(errCode, context: "pwrite(offset=\(writeOffset), bytes=\(remaining))")
                }
                if written == 0 {
                    throw DownloadError.fileSystemError("pwrite returned 0 bytes at offset \(writeOffset)")
                }
                totalWritten += written
            }
        }
    }

    /// Streams contents of `sourceFileURL` into this file starting at `destinationOffset` using constant memory.
    public func copyStream(from sourceFileURL: URL, toOffset destinationOffset: Int64, chunkSize: Int = 1024 * 1024) throws -> Int64 {
        let srcFD = sourceFileURL.withUnsafeFileSystemRepresentation { ptr -> Int32 in
            guard let ptr else { return -1 }
            return Darwin.open(ptr, O_RDONLY)
        }
        guard srcFD >= 0 else {
            throw Self.mapErrno(errno, context: "open source(\(sourceFileURL.lastPathComponent))")
        }
        defer { _ = Darwin.close(srcFD) }

        let bufferSize = max(64 * 1024, chunkSize)
        var buffer = Data(count: bufferSize)
        var totalCopied: Int64 = 0

        while true {
            let bytesRead: Int = buffer.withUnsafeMutableBytes { rawBuf in
                guard let base = rawBuf.baseAddress else { return -1 }
                while true {
                    let r = Darwin.read(srcFD, base, bufferSize)
                    if r < 0 && errno == EINTR { continue }
                    return r
                }
            }

            if bytesRead < 0 {
                throw Self.mapErrno(errno, context: "read(\(sourceFileURL.lastPathComponent))")
            }
            if bytesRead == 0 {
                break
            }

            let slice = bytesRead == bufferSize ? buffer : buffer.prefix(bytesRead)
            try write(slice, at: destinationOffset + totalCopied)
            totalCopied += Int64(bytesRead)
        }

        return totalCopied
    }

    /// Reads up to `length` bytes starting at 64-bit byte `offset` via `pread`.
    public func read(at offset: Int64, length: Int) throws -> Data {
        guard offset >= 0, length >= 0 else {
            throw DownloadError.fileSystemError("Invalid read range offset=\(offset), length=\(length)")
        }
        if length == 0 { return Data() }

        pthread_rwlock_rdlock(&rwlock)
        defer { pthread_rwlock_unlock(&rwlock) }

        guard fd >= 0 else {
            throw DownloadError.fileSystemError("Attempted read from closed file descriptor.")
        }

        var buffer = Data(count: length)
        var totalRead = 0
        try buffer.withUnsafeMutableBytes { rawBuf in
            guard let base = rawBuf.baseAddress else { return }
            while totalRead < length {
                let remaining = length - totalRead
                let readOffset = off_t(offset + Int64(totalRead))
                let count = Darwin.pread(fd, base.advanced(by: totalRead), remaining, readOffset)
                if count < 0 {
                    let errCode = errno
                    if errCode == EINTR { continue }
                    throw Self.mapErrno(errCode, context: "pread(offset=\(readOffset))")
                }
                if count == 0 {
                    break
                }
                totalRead += count
            }
        }
        if totalRead < length {
            buffer.removeSubrange(totalRead..<length)
        }
        return buffer
    }

    /// Truncates or extends the logical file size to `length` bytes (64-bit `off_t`).
    public func truncate(to length: Int64) throws {
        guard length >= 0 else {
            throw DownloadError.fileSystemError("Negative truncate size: \(length)")
        }
        pthread_rwlock_wrlock(&rwlock)
        defer { pthread_rwlock_unlock(&rwlock) }

        guard fd >= 0 else {
            throw DownloadError.fileSystemError("Attempted truncate on closed file descriptor.")
        }
        let result = Darwin.ftruncate(fd, off_t(length))
        if result != 0 {
            throw Self.mapErrno(errno, context: "ftruncate(\(length))")
        }
    }

    /// Returns the current logical file size in bytes.
    public func fileSize() throws -> Int64 {
        pthread_rwlock_rdlock(&rwlock)
        defer { pthread_rwlock_unlock(&rwlock) }

        guard fd >= 0 else {
            throw DownloadError.fileSystemError("Attempted stat on closed file descriptor.")
        }
        var st = stat()
        if Darwin.fstat(fd, &st) != 0 {
            throw Self.mapErrno(errno, context: "fstat")
        }
        return Int64(st.st_size)
    }

    /// Flushes dirty kernel buffers for this descriptor to durable storage.
    public func synchronize() throws {
        pthread_rwlock_rdlock(&rwlock)
        defer { pthread_rwlock_unlock(&rwlock) }

        guard fd >= 0 else { return }
        if Darwin.fsync(fd) != 0 {
            let errCode = errno
            if errCode != EINVAL && errCode != ENOTSUP {
                throw Self.mapErrno(errCode, context: "fsync")
            }
        }
    }

    /// Closes the underlying file descriptor safely. Idempotent.
    public func close() {
        pthread_rwlock_wrlock(&rwlock)
        defer { pthread_rwlock_unlock(&rwlock) }

        if fd >= 0 {
            _ = Darwin.close(fd)
            fd = -1
        }
    }

    private static func mapErrno(_ code: Int32, context: String) -> DownloadError {
        if code == ENOSPC || code == EDQUOT {
            return .insufficientDiskSpace(requiredBytes: 0, availableBytes: 0)
        }
        let message = String(cString: strerror(code))
        return .fileSystemError("\(context): \(message) (errno \(code))")
    }
}
