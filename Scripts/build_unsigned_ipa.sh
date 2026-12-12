#!/usr/bin/env bash
set -euo pipefail

VERSION="${1:-1.0.0}"
BUILD_NUMBER="${2:-${GITHUB_RUN_NUMBER:-1}}"
OUTPUT_DIR="build/output"
DERIVED_DATA="build/DerivedData"

echo "=== Lotus Download: Building Unsigned ARM64 IPA ==="
echo "Version:      ${VERSION}"
echo "Build Number: ${BUILD_NUMBER}"

if ! command -v xcodegen >/dev/null 2>&1; then
  echo "Installing xcodegen via Homebrew..."
  brew install xcodegen
fi

echo "Generating LotusDownload.xcodeproj via XcodeGen..."
xcodegen generate --spec project.yml

rm -rf "${DERIVED_DATA}" "${OUTPUT_DIR}" build/Payload
mkdir -p "${OUTPUT_DIR}"

echo "Compiling LotusDownload (Release, iphoneos, arm64, unsigned)..."
xcodebuild \
  -project LotusDownload.xcodeproj \
  -scheme LotusDownload \
  -configuration Release \
  -sdk iphoneos \
  -destination 'generic/platform=iOS' \
  -derivedDataPath "${DERIVED_DATA}" \
  ARCHS=arm64 \
  ONLY_ACTIVE_ARCH=NO \
  MARKETING_VERSION="${VERSION}" \
  CURRENT_PROJECT_VERSION="${BUILD_NUMBER}" \
  CODE_SIGNING_ALLOWED=NO \
  CODE_SIGNING_REQUIRED=NO \
  CODE_SIGN_IDENTITY="" \
  AD_HOC_CODE_SIGNING_ALLOWED=NO \
  DEVELOPMENT_TEAM="" \
  PROVISIONING_PROFILE_SPECIFIER="" \
  build

APP_PATH="${DERIVED_DATA}/Build/Products/Release-iphoneos/LotusDownload.app"
if [ ! -d "${APP_PATH}" ]; then
  echo "ERROR: Expected built .app bundle at ${APP_PATH}" >&2
  exit 1
fi

echo "Packaging standard Payload/LotusDownload.app into unsigned IPA..."
mkdir -p build/Payload
cp -R "${APP_PATH}" build/Payload/LotusDownload.app

# Ensure completely clean unsigned bundle (no stray signature folders or provisioning profiles)
find build/Payload -name "_CodeSignature" -type d -exec rm -rf {} +
find build/Payload -name "embedded.mobileprovision" -type f -delete

IPA_VERSIONED="${OUTPUT_DIR}/LotusDownload-${VERSION}-unsigned.ipa"
IPA_GENERIC="${OUTPUT_DIR}/LotusDownload-unsigned.ipa"

(
  cd build
  zip -qr -y "output/LotusDownload-${VERSION}-unsigned.ipa" Payload
)
cp "${IPA_VERSIONED}" "${IPA_GENERIC}"

(
  cd "${OUTPUT_DIR}"
  shasum -a 256 "LotusDownload-${VERSION}-unsigned.ipa" > "LotusDownload-${VERSION}-unsigned.ipa.sha256"
  shasum -a 256 "LotusDownload-unsigned.ipa" > "LotusDownload-unsigned.ipa.sha256"
)

echo "=== Verifying IPA Structure & ARM64 Architecture ==="
unzip -tq "${IPA_VERSIONED}"

VERIFY_DIR="$(mktemp -d)"
trap 'rm -rf "${VERIFY_DIR}"' EXIT
unzip -q "${IPA_VERSIONED}" -d "${VERIFY_DIR}"

MAIN_BIN="${VERIFY_DIR}/Payload/LotusDownload.app/LotusDownload"
MAIN_PLIST="${VERIFY_DIR}/Payload/LotusDownload.app/Info.plist"
EXT_BIN="${VERIFY_DIR}/Payload/LotusDownload.app/PlugIns/LotusDownloadShareExtension.appex/LotusDownloadShareExtension"

test -f "${MAIN_BIN}" || { echo "ERROR: Missing main executable in IPA!" >&2; exit 1; }
test -f "${MAIN_PLIST}" || { echo "ERROR: Missing Info.plist in IPA!" >&2; exit 1; }
test -f "${EXT_BIN}" || { echo "ERROR: Missing Share Extension executable in IPA!" >&2; exit 1; }

MAIN_ARCH="$(lipo -info "${MAIN_BIN}")"
EXT_ARCH="$(lipo -info "${EXT_BIN}")"
echo "Main binary: ${MAIN_ARCH}"
echo "ShareExt:    ${EXT_ARCH}"

echo "${MAIN_ARCH}" | grep -q "arm64" || { echo "ERROR: Main binary is not arm64!" >&2; exit 1; }
echo "${EXT_ARCH}" | grep -q "arm64" || { echo "ERROR: Share Extension binary is not arm64!" >&2; exit 1; }

BUNDLE_ID="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "${MAIN_PLIST}")"
BUNDLE_VER="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "${MAIN_PLIST}")"
FILE_SHARING="$(/usr/libexec/PlistBuddy -c 'Print :UIFileSharingEnabled' "${MAIN_PLIST}")"

echo "CFBundleIdentifier:         ${BUNDLE_ID}"
echo "CFBundleShortVersionString: ${BUNDLE_VER}"
echo "UIFileSharingEnabled:       ${FILE_SHARING}"

if [ "${BUNDLE_VER}" != "${VERSION}" ]; then
  echo "ERROR: Expected version ${VERSION}, found ${BUNDLE_VER}" >&2
  exit 1
fi
if [ "${FILE_SHARING}" != "true" ]; then
  echo "ERROR: UIFileSharingEnabled must be true for iOS Files App access!" >&2
  exit 1
fi

ls -lh "${OUTPUT_DIR}"
cat "${OUTPUT_DIR}/LotusDownload-${VERSION}-unsigned.ipa.sha256"
echo "=== Unsigned IPA Build & Verification PASSED ==="
