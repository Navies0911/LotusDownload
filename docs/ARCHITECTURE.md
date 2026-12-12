# Lotus Download Architecture

## 1. System Overview

Lotus Download is a native Swift + SwiftUI iOS high-speed download manager engineered to maximize network utilization and guarantee byte-exact file integrity for multi-gigabyte (100GB+) downloads without private APIs, remote servers, telemetry, or non-compliant background keep-alive hacks.

```
┌────────────────────────────────────────────────────────────────────────────┐
│                             iOS Application Layer                          │
│  SwiftUI Views (Downloads, Browser, Files, Settings)  │  Share Extension   │
│  AppDelegate (BG URLSession Events + Notifications)   │  WKWebView Bridge  │
└───────────────────────────────────┬────────────────────────────────────────┘
                                    │
                                    ▼
┌────────────────────────────────────────────────────────────────────────────┐
│                       LotusDownloadEngine (SwiftPM)                        │
│  ┌──────────────────────┐   ┌───────────────────────────────────────────┐  │
│  │   DownloadManager    │──▶│ TaskPersistenceStore (Atomic JSON/WAL)    │  │
│  │ (Queue, Priority,    │   │ DiskSpaceGuard + Unique Filename Resolver │  │
│  │  Lifecycle Facade)   │   └───────────────────────────────────────────┘  │
│  └──────────┬───────────┘                                                  │
│             ├──────────────────────────────┐                               │
│             ▼                              ▼                               │
│  ┌─────────────────────────────┐  ┌─────────────────────────────────────┐  │
│  │ ForegroundDownloadCoordinator│  │      BackgroundDownloadBridge       │  │
│  │ • ProbeService (Range 0-0)  │  │ • URLSessionConfiguration.background│  │
│  │ • AdaptiveConcurrency (AIMD)│  │ • Segment Range DownloadTasks       │  │
│  │ • SegmentScheduler (Steal)  │  │ • OS Relaunch Event Restoration     │  │
│  │ • StreamingSessionDelegate  │  │ • Streaming Merge into .lotuspart   │  │
│  └──────────────┬──────────────┘  └──────────────────┬──────────────────┘  │
│                 └──────────────────┬─────────────────┘                     │
│                                    ▼                                       │
│  ┌──────────────────────────────────────────────────────────────────────┐  │
│  │  RandomAccessFileWriter (POSIX 64-bit pwrite) + ChecksumVerifier     │  │
│  │  NetworkPathMonitor (NWPathMonitor: Wi-Fi / Cellular / VPN)          │  │
│  └──────────────────────────────────────────────────────────────────────┘  │
└────────────────────────────────────────────────────────────────────────────┘
```

## 2. Core Download Engine Design

### 2.1 Capability Probing (`ProbeService`)
- Performs a real `GET` request with `Range: bytes=0-0` rather than relying solely on `HEAD`, because many CDNs and signed URLs either reject `HEAD` (403/405) or advertise `Accept-Ranges: bytes` on `HEAD` while ignoring `Range` on `GET`.
- Tracks HTTP redirects (`301`/`302`/`303`/`307`/`308`) and records the resolved final URL while preserving custom headers, `Cookie`, `Referer`, and `User-Agent`.
- Interprets response status codes strictly:
  - `206 Partial Content`: parses `Content-Range: bytes 0-0/<total>` to confirm true random-access Range support and exact 64-bit total byte length.
  - `200 OK`: immediately cancels the probe stream, disables segmented mode, and automatically downgrades to single-connection streaming.
  - `416 Range Not Satisfiable`: checks `Content-Range: bytes */0` (valid zero-byte file) or falls back cleanly.

### 2.2 Validator Integrity & Anti-Corruption
- Captures `ETag`, `Last-Modified`, and `Content-Range` total length during initial probe.
- Sends `If-Range` with strong `ETag` (or `Last-Modified` HTTP-date) when fetching segments.
- On every `206` segment response, verifies that `ETag`, `Last-Modified`, and total size match the task snapshot.
- If the remote file changes mid-download or between pause/resume sessions, the engine **never splices incompatible bytes**. It emits a `.remoteFileChanged` diagnostic event, resets the segment table and staging file, and either performs a clean restart from byte 0 (configurable) or halts with a clear integrity error.

### 2.3 Adaptive Concurrency & Dynamic Work Stealing
- Supports fixed concurrency caps (`1, 2, 4, 8, 16, 32`) plus **Adaptive Concurrency** (`AdaptiveConcurrencyController`).
- Adaptive mode uses an AIMD / throughput-gradient controller:
  - Scales up smoothly when aggregate throughput improves by ≥ 8% and error rate is zero.
  - Holds or steps back when additional connections yield diminishing returns (avoiding TCP/TLS congestion and server-side rate limiting).
  - Applies immediate multiplicative decrease (`target = max(1, target / 2)`) and honors `Retry-After` headers when HTTP `429` or `503` occurs.
- Dynamic load balancing (`SegmentScheduler`):
  - When a worker finishes its assigned segment, it searches active segments for the straggler with the largest remaining byte span (or longest estimated remaining time).
  - If the remaining span exceeds `minSplitSize`, the scheduler dynamically splits that segment at a 4KB-aligned midpoint, shrinks the original worker's `endOffset`, and assigns the tail to the idle worker.
  - Original workers enforce `endOffset` on every incoming chunk, eliminating overlapping writes.

### 2.4 64-Bit Streaming Storage & Memory Efficiency
- Uses POSIX `pwrite(fd, ptr, len, off_t)` with 64-bit `Int64` byte offsets, supporting files > 100GB on APFS.
- Each worker maintains a bounded write buffer (256 KB flush threshold) to batch syscalls while keeping total peak RAM low even at 32 connections.
- Never loads complete files into memory—both file transfers and CryptoKit `SHA256` verification operate strictly in constant-memory streaming chunks (4 MB read chunks for SHA256).
- `DiskSpaceGuard` validates available volume capacity prior to allocation and catches `ENOSPC` gracefully during writes.
- Staging files use `.lotuspart` and atomically move into deduplicated destination filenames (`file.bin`, `file (1).bin`) upon completion.

## 3. Foreground vs. Background URLSession Architecture

iOS enforces strict process lifecycle constraints that separate foreground high-speed transfers from system-managed background transfers:

| Aspect | Foreground Multi-Connection Engine | Apple Background URLSession (`BackgroundDownloadBridge`) |
| --- | --- | --- |
| Session Type | `URLSessionConfiguration.default` / `.ephemeral` | `URLSessionConfiguration.background(withIdentifier:)` |
| Task Type | Streaming `URLSessionDataTask` | Out-of-process `URLSessionDownloadTask` (`nsurlsessiond`) |
| Concurrency | 1–32 adaptive connections + dynamic work-stealing | System-managed conservative concurrency (up to 4 range slices) |
| Disk Write Path | Direct streaming `pwrite` into `.lotuspart` | System temp file → streaming `pwrite` merge on completion |
| Runs While Locked / Suspended | Only during short transition grace period | **Yes**, managed natively by `nsurlsessiond` |
| Survives OS Memory Reclamation | Restored from `TaskPersistenceStore` on launch | **Yes**, `nsurlsessiond` relaunches app via `handleEventsForBackgroundURLSession` |
| Survives Manual Force-Quit | Restored as resumable on next manual launch | **No** (iOS intentionally stops background transfers on manual swipe-kill) |

### Transition Lifecycle
1. **App Entering Background / Screen Lock**:
   - Requests a standard short-lived background task (`beginBackgroundTask`) strictly to flush active buffers and persist exact per-segment byte offsets.
   - Hands off uncompleted segments (or full remaining Range) to `BackgroundDownloadBridge` as official `URLSessionDownloadTask`s carrying `Range` and `If-Range` headers.
   - Saves a durable `backgroundTaskDescription -> SegmentMapping` record to disk.
2. **Completion While Suspended or Relaunched**:
   - `AppDelegate` captures the system `completionHandler` in `application(_:handleEventsForBackgroundURLSession:completionHandler:)`.
   - `BackgroundDownloadBridge` streams each completed system temp file into `.lotuspart` at its exact `Int64` offset, advances or finalizes the task, dispatches a local notification on completion, and calls `completionHandler()` inside `urlSessionDidFinishEvents(forBackgroundURLSession:)`.
3. **App Returning to Foreground**:
   - Reconciles completed background slices, cancels remaining slow background slices cleanly with persisted offset tracking, and resumes full multi-connection foreground acceleration.

## 4. Network Policy & Diagnostics
- `NetworkPathMonitor` observes `NWPathMonitor` for Wi-Fi / Cellular / Wired / VPN interface changes.
- Respects **Wi-Fi Only** and **Cellular Access** toggles both in foreground workers and via `URLSessionConfiguration.allowsCellularAccess` / `allowsExpensiveNetworkAccess`.
- On VPN tunnel transitions or interface swaps, transient network errors trigger bounded exponential backoff with jitter rather than aborting tasks.
- Every task records structured diagnostic logs (`HTTP status`, `Content-Range`, `ETag`, retries, backoff intervals, concurrency shifts, network transitions, errors) inspectable and exportable from the UI.
