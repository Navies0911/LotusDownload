import XCTest
import CryptoKit
@testable import LotusDownloadEngine

final class RandomAccessFileWriterTests: XCTestCase {

    func testConcurrentDisjointWritesAndStreamingSHA256() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("LotusIO-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { _ = try? FileManager.default.removeItem(at: dir) }

        let fileURL = dir.appendingPathComponent("concurrent.bin")
        let writer = try RandomAccessFileWriter(url: fileURL)

        let chunkCount = 16
        let chunkSize = 256 * 1024 // 4 MB total across 16 concurrent threads
        var expectedFull = Data(count: chunkCount * chunkSize)
        for i in 0..<chunkCount {
            let byteVal = UInt8((i * 37 + 11) & 0xFF)
            let rangeStart = i * chunkSize
            expectedFull.replaceSubrange(rangeStart..<(rangeStart + chunkSize), with: Data(repeating: byteVal, count: chunkSize))
        }
        let expectedHash = SHA256.hash(data: expectedFull).map { String(format: "%02x", $0) }.joined()

        try await withThrowingTaskGroup(of: Void.self) { group in
            for i in 0..<chunkCount {
                let offset = Int64(i * chunkSize)
                let slice = expectedFull.subdata(in: (i * chunkSize)..<((i + 1) * chunkSize))
                group.addTask {
                    try writer.write(slice, at: offset)
                }
            }
            try await group.waitForAll()
        }
        try writer.synchronize()
        writer.close()

        let actualHash = try await ChecksumVerifier.computeSHA256(for: fileURL)
        XCTAssertEqual(actualHash, expectedHash)
    }

    func test64BitOffsetOver100GBSparseWriteAndRead() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("Lotus64Bit-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { _ = try? FileManager.default.removeItem(at: dir) }

        let fileURL = dir.appendingPathComponent("sparse120gb.bin")
        let writer = try RandomAccessFileWriter(url: fileURL)
        defer { writer.close() }

        // Write sentinel payload at 120 GB + 777 bytes (64-bit off_t > 100GB!)
        let offset120GB: Int64 = 120 * 1024 * 1024 * 1024 + 777
        let sentinel = Data("LOTUS_64BIT_OFFSET_VERIFIED_120GB".utf8)
        try writer.write(sentinel, at: offset120GB)

        let logicalSize = try writer.fileSize()
        XCTAssertEqual(logicalSize, offset120GB + Int64(sentinel.count))

        let readBack = try writer.read(at: offset120GB, length: sentinel.count)
        XCTAssertEqual(readBack, sentinel)
    }

    func testDiskSpaceGuardAndUniqueFilenameDeduplication() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("LotusDisk-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { _ = try? FileManager.default.removeItem(at: dir) }

        // Impossibly huge requirement (100 PB) must throw insufficientDiskSpace
        let hundredPB: Int64 = 100 * 1024 * 1024 * 1024 * 1024 * 1024
        XCTAssertThrowsError(try DiskSpaceGuard.ensureSpaceAvailable(requiredBytes: hundredPB, at: dir)) { error in
            guard case DownloadError.insufficientDiskSpace = error else {
                return XCTFail("Expected insufficientDiskSpace, got \(error)")
            }
        }

        // Duplicate filename resolution
        let first = DiskSpaceGuard.uniqueDestinationURL(in: dir, preferredFilename: "movie.mkv")
        XCTAssertEqual(first.lastPathComponent, "movie.mkv")
        try Data("a".utf8).write(to: first)

        let second = DiskSpaceGuard.uniqueDestinationURL(in: dir, preferredFilename: "movie.mkv")
        XCTAssertEqual(second.lastPathComponent, "movie (1).mkv")
        try Data("b".utf8).write(to: second)

        let third = DiskSpaceGuard.uniqueDestinationURL(in: dir, preferredFilename: "movie.mkv")
        XCTAssertEqual(third.lastPathComponent, "movie (2).mkv")
    }
}
