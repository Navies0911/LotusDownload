# Lotus Download

A production-grade, native Swift + SwiftUI high-speed download manager for iOS—engineered to solve Safari's slow downloads, dropped large-file transfers, and unreliable lock-screen downloads.

- **100% Free & Local**: No ads, no subscriptions, no in-app purchases, no accounts, no analytics, no telemetry, no remote servers.
- **Native Swift + SwiftUI**: Zero Flutter, React Native, or WebView shell overhead.
- **ARM64 Unsigned IPA**: Automatically compiled, tested, verified, and published via GitHub Actions macOS runners—ready for self-signing with Sideloadly, AltStore, SideStore, ESign, or TrollStore.

---

## Key Capabilities

### Core Download Engine (`Packages/LotusDownloadEngine`)
- **True Range Capability Probing**: Probes servers with `GET Range: bytes=0-0` (following redirects) instead of blindly trusting `HEAD`. Automatically downgrades to single-connection streaming when `Range` is unsupported.
- **Adaptive Multi-Connection Engine**: Supports `1, 2, 4, 8, 16, 32` concurrency presets plus **Adaptive Concurrency** (AIMD / throughput-gradient control) that scales connections based on real throughput gain, error rate, and HTTP `429`/`503` throttling.
- **Dynamic Segment Work Stealing**: Idle workers automatically split slow/large active segments at 4KB-aligned midpoints so straggling connections never stall overall completion.
- **Strict Integrity Validation**: Verifies `Content-Range`, `Content-Length`, `ETag`, and `Last-Modified` on every segment. Refuses to splice bytes if the remote file changes mid-transfer.
- **64-Bit Streaming I/O (>100GB Ready)**: Uses POSIX `pwrite` with 64-bit `Int64` offsets and bounded per-worker write buffers—never loading full files into RAM.
- **Streaming SHA256 Verification**: Computes CryptoKit SHA256 in 4MB constant-memory chunks and supports comparing against an expected hash.
- **Resilient Error Handling**: Exponential backoff with jitter, `Retry-After` honoring, HTTP `200`/`206`/`416`/`429`/`503` handling, `ENOSPC` disk-space guards, and automatic duplicate filename deduplication.
- **Custom Request Headers**: Supports redirects, `Cookie`, `Referer`, `User-Agent`, and arbitrary HTTP headers.

### Official System Background Downloads
- Uses Apple's official `URLSessionConfiguration.background` (`nsurlsessiond`) for lock-screen and background continuation, plus OS-relaunch task recovery and local completion notifications.
- Persists full queue and segment offsets atomically to disk.
- No private APIs, no fake silent audio, no background location hacks. See [Known Limitations](docs/KNOWN_LIMITATIONS.md).

### Full Native iOS App
- **Downloads**: Single URL & batch URL addition, clipboard quick-paste, priority levels, pause/resume/cancel/restart, live & historical Swift Charts speed curve, per-segment status map, concurrency telemetry, SHA256 verifier, and diagnostic logs.
- **Browser**: Built-in `WKWebView` with download interception that automatically forwards cookies, `Referer`, and `User-Agent` to the download engine.
- **Files**: Local file manager with search, sort, folders, rename, move, QuickLook preview, Share Sheet export, and direct **iOS Files App** visibility (`On My iPhone → Lotus Download`).
- **Safari Share Extension**: Share links directly from Safari into Lotus Download.
- **Settings**: Concurrency presets, adaptive mode, Wi-Fi-only mode, cellular toggle, Chinese/English bilingual UI, light/dark mode, storage summary, and log export.

---

## Project Structure

```text
LotusDownload/
├── project.yml                         # XcodeGen specification (App + Share Extension + Tests)
├── Packages/LotusDownloadEngine/       # Independent SwiftPM download engine, CLI benchmark & tests
├── Sources/
│   ├── App/                            # Native SwiftUI iOS App
│   └── ShareExtension/                 # Safari Share Sheet Extension
├── Tests/LotusDownloadAppTests/        # iOS App unit tests
├── TestServer/                         # Independent Python HTTP test & fault-injection server
├── Scripts/                            # Unsigned IPA build & CI test automation scripts
├── .github/workflows/                  # macOS CI + GitHub Releases automation
└── docs/                               # Architecture, Sideloading, Test Report, Known Limitations
```

## Documentation
- [Architecture Design](docs/ARCHITECTURE.md)
- [Self-Signing & Installation Guide (`unsigned.ipa`)](docs/SIDELOADING.md)
- [Test & Benchmark Report](docs/TEST_REPORT.md)
- [Known Limitations](docs/KNOWN_LIMITATIONS.md)
