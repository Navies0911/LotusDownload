import XCTest
@testable import LotusDownloadEngine

/// Full end-to-end integration tests exercising real HTTP transfers and fault injection
/// against `TestServer/server.py`. Runs automatically when `LOTUS_TEST_SERVER_URL` is set.
final class IntegrationEngineTests: XCTestCase {

    private var serverBaseURL: String? {
        ProcessInfo.processInfo.environment["LOTUS_TEST_SERVER_URL"]
    }

    private func makeManager(
        config: DownloadEngineConfiguration = {
            var c = DownloadEngineConfiguration.default
            c.enableBackgroundTransfers = false
            c.minSegmentSizeBytes = 256 * 1024
            c.diskSpaceSafetyMarginBytes = 16 * 1024 * 1024
            c.maxRetryAttempts = 10
            return c
        }(),
        existingBaseDir: URL? = nil
    ) async throws -> (DownloadManager, URL) {
        let base = existingBaseDir ?? FileManager.default.temporaryDirectory
            .appendingPathComponent("LotusInt-\(UUID().uuidString)", isDirectory: true)
        let manager = try DownloadManager(
            downloadsDirectory: base.appendingPathComponent("Downloads"),
            stateDirectory: base.appendingPathComponent("State"),
            enableBackgroundSession: false,
            initialConfiguration: config
        )
        await manager.start()
        return (manager, base)
    }

    private func fetchExpectedSHA256(_ baseURL: String, sizeToken: String, seed: Int = 1) async throws -> String {
        let url = URL(string: "\(baseURL)/sha256/\(sizeToken)?seed=\(seed)")!
        let (data, _) = try await URLSession.shared.data(from: url)
        let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        return try XCTUnwrap(obj?["sha256"] as? String)
    }

    func testMultiConnectionRangeDownload100MBWithSHA256() async throws {
        guard let base = serverBaseURL else {
            throw XCTSkip("LOTUS_TEST_SERVER_URL not set; skipping live HTTP integration tests.")
        }

        let expectedSHA = try await fetchExpectedSHA256(base, sizeToken: "100m")
        var cfg = DownloadEngineConfiguration.default
        cfg.enableBackgroundTransfers = false
        cfg.defaultConcurrency = .eight
        cfg.adaptiveConcurrency = true
        cfg.diskSpaceSafetyMarginBytes = 16 * 1024 * 1024

        let (manager, dir) = try await makeManager(config: cfg)
        defer { _ = try? FileManager.default.removeItem(at: dir) }

        var options = DownloadRequestOptions()
        options.expectedSHA256 = expectedSHA

        let task = try await manager.enqueue(url: URL(string: "\(base)/files/100m")!, options: options)
        let done = try await manager.waitUntilFinished(taskID: task.id, timeoutSeconds: 120)

        XCTAssertEqual(done.status, .completed, "Error: \(String(describing: done.error))")
        XCTAssertTrue(done.supportsRange)
        XCTAssertEqual(done.totalBytes, 100 * 1024 * 1024)
        XCTAssertEqual(done.computedSHA256, expectedSHA)
        XCTAssertEqual(done.sha256Matched, true)
        await manager.stop()
    }

    func testNoRangeServerDowngradesCleanlyWithSHA256() async throws {
        guard let base = serverBaseURL else { throw XCTSkip("LOTUS_TEST_SERVER_URL not set.") }

        let expectedSHA = try await fetchExpectedSHA256(base, sizeToken: "8m")
        let (manager, dir) = try await makeManager()
        defer { _ = try? FileManager.default.removeItem(at: dir) }

        var options = DownloadRequestOptions()
        options.concurrencyPreset = .eight
        options.expectedSHA256 = expectedSHA

        let task = try await manager.enqueue(url: URL(string: "\(base)/no-range/8m")!, options: options)
        let done = try await manager.waitUntilFinished(taskID: task.id, timeoutSeconds: 60)

        XCTAssertEqual(done.status, .completed)
        XCTAssertFalse(done.supportsRange)
        XCTAssertEqual(done.maxConnectionCount, 1)
        XCTAssertEqual(done.sha256Matched, true)
        await manager.stop()
    }

    func testMidStreamTCPDropsResumeAndMatchSHA256() async throws {
        guard let base = serverBaseURL else { throw XCTSkip("LOTUS_TEST_SERVER_URL not set.") }

        let expectedSHA = try await fetchExpectedSHA256(base, sizeToken: "12m")
        let (manager, dir) = try await makeManager()
        defer { _ = try? FileManager.default.removeItem(at: dir) }

        var options = DownloadRequestOptions()
        options.concurrencyPreset = .four
        options.expectedSHA256 = expectedSHA

        let id = UUID().uuidString
        let url = URL(string: "\(base)/fault/drop/12m?id=\(id)&drops=3&drop_after_kb=512")!
        let task = try await manager.enqueue(url: url, options: options)
        let done = try await manager.waitUntilFinished(taskID: task.id, timeoutSeconds: 60)

        XCTAssertEqual(done.status, .completed, "Error: \(String(describing: done.error))")
        XCTAssertEqual(done.sha256Matched, true)
        await manager.stop()
    }

    func testHTTP429RateLimitingBackoffAndRecovery() async throws {
        guard let base = serverBaseURL else { throw XCTSkip("LOTUS_TEST_SERVER_URL not set.") }

        let expectedSHA = try await fetchExpectedSHA256(base, sizeToken: "8m")
        let (manager, dir) = try await makeManager()
        defer { _ = try? FileManager.default.removeItem(at: dir) }

        var options = DownloadRequestOptions()
        options.concurrencyPreset = .eight
        options.adaptiveConcurrency = true
        options.expectedSHA256 = expectedSHA

        let id = UUID().uuidString
        let url = URL(string: "\(base)/fault/429/8m?id=\(id)&fail_count=4&retry_after=1")!
        let task = try await manager.enqueue(url: url, options: options)
        let done = try await manager.waitUntilFinished(taskID: task.id, timeoutSeconds: 60)

        XCTAssertEqual(done.status, .completed, "Error: \(String(describing: done.error))")
        XCTAssertEqual(done.sha256Matched, true)
        await manager.stop()
    }

    func testHTTP503ServiceUnavailableRecovery() async throws {
        guard let base = serverBaseURL else { throw XCTSkip("LOTUS_TEST_SERVER_URL not set.") }

        let expectedSHA = try await fetchExpectedSHA256(base, sizeToken: "8m")
        let (manager, dir) = try await makeManager()
        defer { _ = try? FileManager.default.removeItem(at: dir) }

        var options = DownloadRequestOptions()
        options.concurrencyPreset = .four
        options.expectedSHA256 = expectedSHA

        let id = UUID().uuidString
        let url = URL(string: "\(base)/fault/503/8m?id=\(id)&fail_count=3&retry_after=1")!
        let task = try await manager.enqueue(url: url, options: options)
        let done = try await manager.waitUntilFinished(taskID: task.id, timeoutSeconds: 60)

        XCTAssertEqual(done.status, .completed, "Error: \(String(describing: done.error))")
        XCTAssertEqual(done.sha256Matched, true)
        await manager.stop()
    }

    func testRemoteETagChangeDetectsMismatchAndPreventsSplicing() async throws {
        guard let base = serverBaseURL else { throw XCTSkip("LOTUS_TEST_SERVER_URL not set.") }

        // 1. Strict fail mode (autoRestartOnRemoteFileChange = false) MUST fail with .remoteFileChanged
        var strictCfg = DownloadEngineConfiguration.default
        strictCfg.enableBackgroundTransfers = false
        strictCfg.autoRestartOnRemoteFileChange = false
        strictCfg.minSegmentSizeBytes = 256 * 1024
        strictCfg.diskSpaceSafetyMarginBytes = 16 * 1024 * 1024

        let (strictMgr, strictDir) = try await makeManager(config: strictCfg)
        defer { _ = try? FileManager.default.removeItem(at: strictDir) }

        var opts = DownloadRequestOptions()
        opts.concurrencyPreset = .four
        opts.adaptiveConcurrency = false

        let strictID = UUID().uuidString
        let strictURL = URL(string: "\(base)/fault/etag-change/8m?id=\(strictID)&switch_after=2&mode=ifrange")!
        let t1 = try await strictMgr.enqueue(url: strictURL, options: opts)
        let res1 = try await strictMgr.waitUntilFinished(taskID: t1.id, timeoutSeconds: 45)
        XCTAssertEqual(res1.status, .failed)
        if case .remoteFileChanged = res1.error {
            // Expected!
        } else {
            XCTFail("Expected .remoteFileChanged error, got \(String(describing: res1.error))")
        }
        await strictMgr.stop()

        // 2. Auto-restart mode MUST discard stale partial bytes and download clean V2 matching V2 SHA256!
        let v2SHA = try await fetchExpectedSHA256(base, sizeToken: "8m", seed: 2)
        var autoCfg = strictCfg
        autoCfg.autoRestartOnRemoteFileChange = true

        let (autoMgr, autoDir) = try await makeManager(config: autoCfg)
        defer { _ = try? FileManager.default.removeItem(at: autoDir) }

        var opts2 = opts
        opts2.expectedSHA256 = v2SHA
        let autoID = UUID().uuidString
        let autoURL = URL(string: "\(base)/fault/etag-change/8m?id=\(autoID)&switch_after=2&mode=etag206")!
        let t2 = try await autoMgr.enqueue(url: autoURL, options: opts2)
        let res2 = try await autoMgr.waitUntilFinished(taskID: t2.id, timeoutSeconds: 45)
        XCTAssertEqual(res2.status, .completed, "Error: \(String(describing: res2.error))")
        XCTAssertGreaterThanOrEqual(res2.restartCount, 1)
        XCTAssertEqual(res2.computedSHA256, v2SHA)
        XCTAssertEqual(res2.sha256Matched, true)
        await autoMgr.stop()
    }

    func testRedirectCustomHeadersCookieRefererAndUserAgent() async throws {
        guard let base = serverBaseURL else { throw XCTSkip("LOTUS_TEST_SERVER_URL not set.") }

        let expectedSHA = try await fetchExpectedSHA256(base, sizeToken: "4m")
        let (manager, dir) = try await makeManager()
        defer { _ = try? FileManager.default.removeItem(at: dir) }

        var options = DownloadRequestOptions()
        options.userAgent = "LotusCustomUA/1.0"
        options.referer = "https://lotus.example/page"
        options.cookies = "session=abc123"
        options.customHeaders = ["X-Lotus-Token": "secret-42"]
        options.concurrencyPreset = .four
        options.expectedSHA256 = expectedSHA

        let task = try await manager.enqueue(url: URL(string: "\(base)/fault/headers/4m")!, options: options)
        let done = try await manager.waitUntilFinished(taskID: task.id, timeoutSeconds: 45)

        XCTAssertEqual(done.status, .completed, "Error: \(String(describing: done.error))")
        XCTAssertTrue(done.resolvedURL.path.contains("/fault/headers-target/"))
        XCTAssertEqual(done.sha256Matched, true)
        await manager.stop()
    }

    func testPauseProcessRestartResumePreservesProgressAndSHA256() async throws {
        guard let base = serverBaseURL else { throw XCTSkip("LOTUS_TEST_SERVER_URL not set.") }

        let expectedSHA = try await fetchExpectedSHA256(base, sizeToken: "24m")
        let baseDir = FileManager.default.temporaryDirectory.appendingPathComponent("LotusResume-\(UUID().uuidString)", isDirectory: true)
        defer { _ = try? FileManager.default.removeItem(at: baseDir) }

        // Phase 1: start shaped download, let it download part of the file, pause & stop manager (simulating app kill!)
        let (mgr1, _) = try await makeManager(existingBaseDir: baseDir)
        var options = DownloadRequestOptions()
        options.concurrencyPreset = .four
        options.expectedSHA256 = expectedSHA

        let url = URL(string: "\(base)/files/24m?conn_rate_kbps=2048")!
        let task = try await mgr1.enqueue(url: url, options: options)
        try await Task.sleep(nanoseconds: 1_200_000_000) // ~1.2s (~9 MB downloaded)
        await mgr1.pause(taskID: task.id)
        try await Task.sleep(nanoseconds: 300_000_000)
        let pausedSnap = await mgr1.task(id: task.id)
        let bytesBeforeKill = pausedSnap?.downloadedBytes ?? 0
        XCTAssertGreaterThan(bytesBeforeKill, 0, "Expected partial progress before simulated restart")
        await mgr1.stop()

        // Phase 2: construct brand new DownloadManager from same persisted directory, verify recovery and resume
        let (mgr2, _) = try await makeManager(existingBaseDir: baseDir)
        let recovered = await mgr2.task(id: task.id)
        XCTAssertNotNil(recovered)
        XCTAssertGreaterThanOrEqual(recovered?.downloadedBytes ?? 0, bytesBeforeKill)

        await mgr2.resume(taskID: task.id)
        let done = try await mgr2.waitUntilFinished(taskID: task.id, timeoutSeconds: 60)
        XCTAssertEqual(done.status, .completed, "Error: \(String(describing: done.error))")
        XCTAssertEqual(done.computedSHA256, expectedSHA)
        XCTAssertEqual(done.sha256Matched, true)
        await mgr2.stop()
    }

    func testEmptyZeroByteFileAndDuplicateFilenameDeduplication() async throws {
        guard let base = serverBaseURL else { throw XCTSkip("LOTUS_TEST_SERVER_URL not set.") }

        let (manager, dir) = try await makeManager()
        defer { _ = try? FileManager.default.removeItem(at: dir) }

        var opts = DownloadRequestOptions()
        opts.suggestedFileName = "empty.bin"

        let t1 = try await manager.enqueue(url: URL(string: "\(base)/files/0b")!, options: opts)
        let d1 = try await manager.waitUntilFinished(taskID: t1.id, timeoutSeconds: 30)
        XCTAssertEqual(d1.status, .completed)
        XCTAssertEqual(d1.totalBytes, 0)
        XCTAssertEqual(d1.fileName, "empty.bin")

        // Second download with same filename must deduplicate cleanly
        let t2 = try await manager.enqueue(url: URL(string: "\(base)/files/0b")!, options: opts)
        let d2 = try await manager.waitUntilFinished(taskID: t2.id, timeoutSeconds: 30)
        XCTAssertEqual(d2.status, .completed)
        XCTAssertEqual(d2.fileName, "empty (1).bin")

        await manager.stop()
    }
}
