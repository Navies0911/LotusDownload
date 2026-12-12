# Known Limitations & Honest Engineering Boundaries

Lotus Download strictly adheres to Apple's public SDKs and iOS power/memory policies. It does **not** use private APIs, silent audio playback, fake location tracking, or VoIP hacks to circumvent iOS lifecycle rules.

## 1. iOS Background Execution Constraints
- **Manual Force-Quit (App Switcher Swipe-Up)**: When a user explicitly force-quits any iOS app from the App Switcher, iOS permanently cancels/disables automatic background relaunch for its `URLSession` background transfers until the user opens the app again. Lotus Download persists exact segment offsets to disk so reopening the app allows instant resume without losing downloaded bytes, but no compliant iOS app can continue downloading after a user-initiated force-quit.
- **Background Concurrency & Throttling**: When the screen locks or the app is suspended, transfers hand off to Apple's `nsurlsessiond` via `URLSessionConfiguration.background`. Compared to foreground multi-connection mode (up to 32 adaptive connections), `nsurlsessiond` runs conservative concurrency (up to 4 Range slices per task) and applies iOS system thermal, battery, and discretionary scheduling policies.
- **Non-Range Sources in Background**: If a server does not support HTTP `Range` requests, transitioning between foreground and background cannot resume mid-stream without server support; the background session must restart from byte 0 unless the server supplies valid `URLSession` resume data (which requires `ETag`/`Last-Modified` and `Accept-Ranges: bytes`).
- **Background Storage Overhead**: `URLSessionDownloadTask` downloads each background slice to a system-managed temporary file before handing it to Lotus Download to merge into `.lotuspart`. For very large single non-Range files downloaded entirely in the background, temporary peak disk usage may briefly approach 2× the slice size during merge.

## 2. Unsigned IPA & Self-Signing Caveats
- The CI/CD release delivers an **unsigned ARM64 `.ipa`** (`Payload/LotusDownload.app`). You must sign it using your own Apple ID or developer certificate (e.g., AltStore, SideStore, Sideloadly, ESign, or TrollStore).
- **Free Apple ID Sideloading Limits**:
  - Free Apple Developer accounts expire provisioning profiles after 7 days and allow up to 3 active App IDs per device.
  - Because Lotus Download includes a Safari Share Extension (`LotusDownloadShareExtension.appex`), signing both the main app and the Share Extension consumes 2 App IDs.
  - If your signing tool strips App Group entitlements, the Share Extension automatically falls back to opening the main app via the `lotusdownload://add?url=...` custom URL scheme.
- **Local Notifications**: Require user authorization on first launch and valid push/local notification provisioning by your signing tool.

## 3. Built-in Browser (`WKWebView`) Constraints
- Sites using DRM-encrypted streams (HLS FairPlay, Widevine), Blob-only JavaScript chunk assembly without direct HTTP URLs, or strict Cloudflare bot challenges may not expose a direct HTTP/HTTPS file URL to the download engine.
- Cookies marked `HttpOnly` inside `WKWebView` are exported via `WKHTTPCookieStore.getAllCookies` and forwarded to `LotusDownloadEngine`, subject to standard WebKit domain/path matching rules.

## 4. Verification Scope (CI vs. Physical Device)
- Unit tests, fault-injection HTTP integration tests, 64-bit sparse file I/O verification, concurrency scaling benchmarks, and ARM64 Release `.ipa` packaging are executed automatically on GitHub Actions macOS runners.
- Real-device iOS behaviors—including lock-screen `nsurlsessiond` transfers, OS background memory reclamation and relaunch, live Wi-Fi ↔ 5G ↔ VPN handoff, 50GB+ sustained physical NAND writes on iPhone 17 Pro Max, and Safari Share Sheet handoff—require physical iOS device acceptance testing and are explicitly marked as **Pending Real-Device Verification** in [`docs/TEST_REPORT.md`](TEST_REPORT.md).
