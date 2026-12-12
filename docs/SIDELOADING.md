# Self-Signing & Installing `unsigned.ipa`

Lotus Download is distributed as an **unsigned ARM64 iOS IPA** (`LotusDownload-<version>-unsigned.ipa`) built directly on GitHub Actions from open source code, with zero developer certificates or private keys stored in CI.

## Download the IPA
1. Open the repository's **Releases** page on GitHub (or download the `LotusDownload-unsigned-ipa` artifact from a GitHub Actions workflow run).
2. Download `LotusDownload-<version>-unsigned.ipa` and optionally verify its integrity using the accompanying `.sha256` checksum file:
   ```powershell
   # Windows PowerShell
   Get-FileHash .\LotusDownload-1.0.0-unsigned.ipa -Algorithm SHA256
   ```

## Option A: Sideloadly (Windows / macOS)
1. Install [Sideloadly](https://sideloadly.io/) and connect your iPhone via USB (or Wi-Fi sync).
2. Drag and drop `LotusDownload-<version>-unsigned.ipa` into Sideloadly.
3. Enter your Apple ID and click **Start**.
4. Note on Share Extension:
   - By default, Sideloadly signs both the main app and `LotusDownloadShareExtension.appex` (consumes 2 of the 3 App IDs on a free Apple ID).
   - If you hit the 3 App ID limit, enable **"Remove PlugIns"** in Sideloadly's Advanced Options—Lotus Download will continue working normally via paste, batch URLs, built-in browser, and `lotusdownload://` URL scheme.
5. On your iPhone, go to **Settings → General → VPN & Device Management** and trust your developer profile.
6. Ensure **Developer Mode** is enabled under **Settings → Privacy & Security → Developer Mode**.

## Option B: AltStore / SideStore
1. Send `LotusDownload-<version>-unsigned.ipa` to your iPhone (Files App / AirDrop / iCloud Drive).
2. Open **AltStore** or **SideStore**, tap **My Apps → `+`**, and select the IPA.
3. When prompted about App Extensions (`LotusDownloadShareExtension`), choose **Keep App Extensions** (recommended for Safari Share Sheet support) or **Remove App Extensions** if conserving free Apple ID slots.

## Option C: Paid Apple Developer Certificate / ESign / Feather / Xcode
- Import the IPA into your preferred signing tool with your `.p12` certificate and `.mobileprovision` profile (enable App Groups `group.com.lotusdownload.shared` for seamless silent background queueing from Safari Share Sheet).
- Install directly onto your device.

## Option D: TrollStore (Supported iOS Versions)
- Open `LotusDownload-<version>-unsigned.ipa` directly in TrollStore—no Apple ID signing or 7-day refresh required.

## Accessing Downloaded Files in the iOS Files App
- Open the Apple **Files** app → **Browse** → **On My iPhone** → **Lotus Download**.
- All completed downloads inside `Documents/Downloads` are natively accessible for viewing, AirDrop, external SSD export, or opening in third-party apps.
