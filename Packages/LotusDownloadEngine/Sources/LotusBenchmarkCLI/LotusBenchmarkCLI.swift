import Foundation
import LotusDownloadEngine
#if canImport(Darwin)
import Darwin
#endif

struct BenchmarkResultRow: Codable {
    let scenario: String
    let mode: String
    let concurrency: Int
    let adaptive: Bool
    let sizeBytes: Int64
    let durationSeconds: Double
    let throughputMBps: Double
    let currentRSSMB: Double
    let peakRSSMB: Double
    let cpuPercent: Double
    let segmentsCompleted: Int
    let sha256Verified: Bool
    let status: String
}

private func currentProcessMemoryMB() -> (currentMB: Double, peakMB: Double) {
    var info = mach_task_basic_info()
    var count = mach_msg_type_number_t(MemoryLayout<mach_task_basic_info>.size) / 4
    let kerr: kern_return_t = withUnsafeMutablePointer(to: &info) {
        $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
            task_info(mach_task_self_, task_flavor_t(MACH_TASK_BASIC_INFO), $0, &count)
        }
    }
    let current = (kerr == KERN_SUCCESS) ? Double(info.resident_size) / (1024.0 * 1024.0) : 0.0

    var usage = rusage()
    getrusage(RUSAGE_SELF, &usage)
    let peak = Double(usage.ru_maxrss) / (1024.0 * 1024.0)
    return (current, peak)
}

private func currentCPUTimeSeconds() -> Double {
    var usage = rusage()
    getrusage(RUSAGE_SELF, &usage)
    let user = Double(usage.ru_utime.tv_sec) + Double(usage.ru_utime.tv_usec) / 1_000_000.0
    let sys = Double(usage.ru_stime.tv_sec) + Double(usage.ru_stime.tv_usec) / 1_000_000.0
    return user + sys
}

private func fetchExpectedSHA256(baseURL: String, sizeToken: String) async throws -> String {
    guard let url = URL(string: "\(baseURL)/sha256/\(sizeToken)") else {
        throw DownloadError.invalidURL("\(baseURL)/sha256/\(sizeToken)")
    }
    let (data, _) = try await URLSession.shared.data(from: url)
    let json = try JSONSerialization.jsonObject(with: data) as? [String: Any]
    guard let sha = json?["sha256"] as? String else {
        throw DownloadError.unknown("Missing sha256 in server response")
    }
    return sha
}

private func runBenchmarkCase(
    scenarioName: String,
    urlString: String,
    expectedSHA256: String,
    preset: ConcurrencyPreset,
    adaptive: Bool,
    workDir: URL
) async throws -> BenchmarkResultRow {
    let caseDir = workDir.appendingPathComponent(UUID().uuidString, isDirectory: true)
    let downloadsDir = caseDir.appendingPathComponent("Downloads", isDirectory: true)
    let stateDir = caseDir.appendingPathComponent("State", isDirectory: true)
    defer { _ = try? FileManager.default.removeItem(at: caseDir) }

    var config = DownloadEngineConfiguration.default
    config.defaultConcurrency = preset
    config.adaptiveConcurrency = adaptive
    config.enableBackgroundTransfers = false
    config.minSegmentSizeBytes = 1 * 1024 * 1024
    config.diskSpaceSafetyMarginBytes = 32 * 1024 * 1024

    let manager = try DownloadManager(
        downloadsDirectory: downloadsDir,
        stateDirectory: stateDir,
        enableBackgroundSession: false,
        initialConfiguration: config
    )
    await manager.start()

    guard let url = URL(string: urlString) else {
        throw DownloadError.invalidURL(urlString)
    }

    var options = DownloadRequestOptions()
    options.concurrencyPreset = preset
    options.adaptiveConcurrency = adaptive

    let cpuBefore = currentCPUTimeSeconds()
    let wallStart = CFAbsoluteTimeGetCurrent()

    let queued = try await manager.enqueue(url: url, options: options)
    let finished = try await manager.waitUntilFinished(taskID: queued.id, timeoutSeconds: 300)

    let wallEnd = CFAbsoluteTimeGetCurrent()
    let cpuAfter = currentCPUTimeSeconds()

    let elapsed = max(0.001, wallEnd - wallStart)
    let cpuDelta = max(0, cpuAfter - cpuBefore)
    let cpuPercent = (cpuDelta / elapsed) * 100.0
    let mem = currentProcessMemoryMB()

    var shaOK = false
    if finished.status == .completed {
        let actualSHA = try await manager.verifySHA256(taskID: finished.id, expectedHash: expectedSHA256)
        shaOK = ChecksumVerifier.hashesMatch(actualSHA, expectedSHA256)
    }

    await manager.stop()

    let totalBytes = finished.totalBytes ?? finished.downloadedBytes
    let mbps = (Double(totalBytes) / (1024.0 * 1024.0)) / elapsed

    return BenchmarkResultRow(
        scenario: scenarioName,
        mode: adaptive ? "Adaptive(max \(preset.rawValue))" : "Fixed(\(preset.rawValue))",
        concurrency: preset.rawValue,
        adaptive: adaptive,
        sizeBytes: totalBytes,
        durationSeconds: elapsed,
        throughputMBps: mbps,
        currentRSSMB: mem.currentMB,
        peakRSSMB: mem.peakMB,
        cpuPercent: cpuPercent,
        segmentsCompleted: finished.segments.filter { $0.state == .completed }.count,
        sha256Verified: shaOK,
        status: finished.status.rawValue
    )
}

@main
struct LotusBenchmarkCLI {
    static func main() async {
        let args = CommandLine.arguments
        func argValue(_ flag: String, default def: String) -> String {
            if let idx = args.firstIndex(of: flag), idx + 1 < args.count {
                return args[idx + 1]
            }
            return def
        }

        let baseURL = argValue("--server", default: "http://127.0.0.1:18080")
        let shapedSize = argValue("--shaped-size", default: "64m")
        let shapedRateKBps = argValue("--conn-rate-kbps", default: "4096")
        let rawSize = argValue("--raw-size", default: "256m")
        let jsonOut = argValue("--json-out", default: "")

        let workDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("LotusBenchmark-\(UUID().uuidString)", isDirectory: true)
        defer { _ = try? FileManager.default.removeItem(at: workDir) }

        do {
            try FileManager.default.createDirectory(at: workDir, withIntermediateDirectories: true)
            print("Computing reference SHA256 digests on \(baseURL)...")
            let shapedSHA = try await fetchExpectedSHA256(baseURL: baseURL, sizeToken: shapedSize)
            let rawSHA = try await fetchExpectedSHA256(baseURL: baseURL, sizeToken: rawSize)

            let presets: [(ConcurrencyPreset, Bool)] = [
                (.one, false),
                (.four, false),
                (.eight, false),
                (.sixteen, false),
                (.thirtyTwo, false),
                (.eight, true),
                (.sixteen, true),
                (.thirtyTwo, true)
            ]

            var results: [BenchmarkResultRow] = []

            print("\n=== Scenario A: Per-Connection Shaped Network (\(shapedSize), \(shapedRateKBps) KB/s per connection) ===")
            for (preset, adaptive) in presets {
                let url = "\(baseURL)/files/\(shapedSize)?conn_rate_kbps=\(shapedRateKBps)"
                let row = try await runBenchmarkCase(
                    scenarioName: "Shaped(\(shapedSize), \(shapedRateKBps)KB/s/conn)",
                    urlString: url,
                    expectedSHA256: shapedSHA,
                    preset: preset,
                    adaptive: adaptive,
                    workDir: workDir
                )
                results.append(row)
                let modeLabel = row.mode.padding(toLength: 18, withPad: " ", startingAt: 0)
                print(String(
                    format: "  %@ | %6.2fs | %8.2f MB/s | RSS %5.1f MB (Peak %5.1f MB) | CPU %5.1f%% | SHA256=%@",
                    modeLabel,
                    row.durationSeconds,
                    row.throughputMBps,
                    row.currentRSSMB,
                    row.peakRSSMB,
                    row.cpuPercent,
                    row.sha256Verified ? "OK" : "FAIL"
                ))
            }

            print("\n=== Scenario B: Unthrottled Localhost Saturation (\(rawSize)) ===")
            for (preset, adaptive) in presets {
                let url = "\(baseURL)/files/\(rawSize)"
                let row = try await runBenchmarkCase(
                    scenarioName: "Unthrottled(\(rawSize))",
                    urlString: url,
                    expectedSHA256: rawSHA,
                    preset: preset,
                    adaptive: adaptive,
                    workDir: workDir
                )
                results.append(row)
                let modeLabel = row.mode.padding(toLength: 18, withPad: " ", startingAt: 0)
                print(String(
                    format: "  %@ | %6.2fs | %8.2f MB/s | RSS %5.1f MB (Peak %5.1f MB) | CPU %5.1f%% | SHA256=%@",
                    modeLabel,
                    row.durationSeconds,
                    row.throughputMBps,
                    row.currentRSSMB,
                    row.peakRSSMB,
                    row.cpuPercent,
                    row.sha256Verified ? "OK" : "FAIL"
                ))
            }

            if !jsonOut.isEmpty {
                let enc = JSONEncoder()
                enc.outputFormatting = [.prettyPrinted, .sortedKeys]
                let data = try enc.encode(results)
                try data.write(to: URL(fileURLWithPath: jsonOut), options: [.atomic])
                print("\nSaved benchmark JSON to \(jsonOut)")
            }

            if results.contains(where: { !$0.sha256Verified || $0.status != "completed" }) {
                fputs("ERROR: One or more benchmark runs failed SHA256 or completion check!\n", stderr)
                exit(1)
            }
        } catch {
            fputs("Benchmark failed: \(error)\n", stderr)
            exit(1)
        }
    }
}
