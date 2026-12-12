import XCTest
@testable import LotusDownloadEngine

final class PersistenceAndRecoveryTests: XCTestCase {

    func testAtomicPersistenceSaveLoadAndBackupFallback() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("LotusPersist-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { _ = try? FileManager.default.removeItem(at: dir) }

        let store = try TaskPersistenceStore(storageDirectory: dir)
        var task = DownloadTaskSnapshot(
            originalURL: URL(string: "https://example.com/archive.tar.gz")!,
            fileName: "archive.tar.gz",
            status: .downloading,
            priority: .high
        )
        task.totalBytes = 10_000_000
        task.downloadedBytes = 4_500_000
        task.etag = "\"etag-42\""
        task.segments = [
            SegmentSnapshot(index: 0, startOffset: 0, endOffset: 4_999_999, downloadedBytes: 4_500_000, state: .active),
            SegmentSnapshot(index: 1, startOffset: 5_000_000, endOffset: 9_999_999, downloadedBytes: 0, state: .pending)
        ]

        var state = PersistedEngineState(configuration: .default, tasks: [task])
        try await store.save(state)
        // Save a second time so backup file is populated
        state.configuration.wifiOnly = true
        try await store.save(state)

        let loaded = await store.load()
        XCTAssertEqual(loaded?.tasks.count, 1)
        XCTAssertEqual(loaded?.tasks.first?.etag, "\"etag-42\"")
        XCTAssertEqual(loaded?.configuration.wifiOnly, true)

        // Corrupt primary file and verify backup recovery works cleanly
        try Data("corrupted-json{{{".utf8).write(to: store.stateFileURL)
        let recovered = await store.load()
        XCTAssertNotNil(recovered)
        XCTAssertEqual(recovered?.tasks.first?.fileName, "archive.tar.gz")
    }

    func testNetworkPolicyBlocksCellularWhenWifiOnlyEnabled() async throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("LotusNet-\(UUID().uuidString)", isDirectory: true)
        defer { _ = try? FileManager.default.removeItem(at: base) }

        var cfg = DownloadEngineConfiguration.default
        cfg.wifiOnly = true
        cfg.enableBackgroundTransfers = false

        let manager = try DownloadManager(
            downloadsDirectory: base.appendingPathComponent("Downloads"),
            stateDirectory: base.appendingPathComponent("State"),
            enableBackgroundSession: false,
            initialConfiguration: cfg
        )
        await manager.start()

        // Inject cellular-only network snapshot
        manager.networkMonitor.publishSnapshot(NetworkSnapshot(
            isConnected: true,
            isWiFi: false,
            isCellular: true,
            isWired: false,
            isVPN: false,
            isExpensive: true,
            isConstrained: false,
            interfaceDescription: "Cellular"
        ))
        try await Task.sleep(nanoseconds: 100_000_000)

        let queued = try await manager.enqueue(url: URL(string: "http://127.0.0.1:1/test.bin")!)
        try await Task.sleep(nanoseconds: 150_000_000)

        let snap = await manager.task(id: queued.id)
        XCTAssertEqual(snap?.status, .waitingForNetwork)
        XCTAssertEqual(snap?.error, .wifiOnlyPolicyBlocked)

        await manager.stop()
    }
}
