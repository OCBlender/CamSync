#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT_DIR"

VERSION="${VERSION:-1.0.0}"
# Sparkle compares CFBundleVersion with <sparkle:version> in the appcast, which release_appcast.sh
# sets to the marketing version. They must match, or every install would look outdated forever.
BUILD_NUMBER="${BUILD_NUMBER:-$VERSION}"
BUILD_PATH="${BUILD_PATH:-.build-app}"
DIST_DIR="$ROOT_DIR/dist"
APP_NAME="CamSync"
APP_BUNDLE="$DIST_DIR/${APP_NAME}.app"
CONTENTS="$APP_BUNDLE/Contents"
MACOS_DIR="$CONTENTS/MacOS"
FRAMEWORKS_DIR="$CONTENTS/Frameworks"
RESOURCES_DIR="$CONTENTS/Resources"
# Code signing identity. macOS privacy permissions (microphone, network volumes, folders) are tied
# to the app's designated requirement; an ad-hoc signature's requirement is its cdhash, so every
# update looked like a brand-new app and silently lost those permissions. A stable certificate
# (self-signed "CamSync Code Signing", or a Developer ID) keeps them across updates.
SIGNING_CERT_NAME="${SIGNING_CERT_NAME:-CamSync Code Signing}"
LOCAL_SIGNING_KEYCHAIN="$HOME/Library/Keychains/camsync-signing.keychain-db"
LOCAL_SIGNING_PASS_FILE="$HOME/.config/camsync/signing-keychain-pass"
if [[ -z "${CODESIGN_IDENTITY:-}" ]]; then
    if [[ -f "$LOCAL_SIGNING_KEYCHAIN" && -f "$LOCAL_SIGNING_PASS_FILE" ]]; then
        security unlock-keychain -p "$(cat "$LOCAL_SIGNING_PASS_FILE")" "$LOCAL_SIGNING_KEYCHAIN" || true
    fi
    if security find-identity -p codesigning 2>/dev/null | grep -q "\"${SIGNING_CERT_NAME}\""; then
        CODESIGN_IDENTITY="$SIGNING_CERT_NAME"
    else
        echo "warning: signing identity '${SIGNING_CERT_NAME}' not found; using ad-hoc signature (permissions reset on every update)" >&2
        CODESIGN_IDENTITY="-"
    fi
fi
# EdDSA public key (not a secret) for verifying Sparkle updates; forks override it via the env var.
SPARKLE_PUBLIC_KEY="${SPARKLE_PUBLIC_KEY:-pD68SsGq4GPHN3XG+p6Xv9EbRYoYf0yeCGeFoUxesMs=}"
ENTITLEMENTS="$ROOT_DIR/scripts/CamSync.entitlements"

# Extract githubOwner & bundleIdentifier from AppInfo.swift
GITHUB_OWNER="$(sed -n 's/.*githubOwner = "\([^"]*\)".*/\1/p' Sources/CamSyncCore/AppInfo.swift | head -1)"
GITHUB_OWNER="${GITHUB_OWNER:-OCBlender}"
BUNDLE_ID="$(sed -n 's/.*bundleIdentifier = "\([^"]*\)".*/\1/p' Sources/CamSyncCore/AppInfo.swift | head -1)"
BUNDLE_ID="${BUNDLE_ID:-io.github.camsync.app}"
SU_FEED_URL="${SU_FEED_URL:-https://${GITHUB_OWNER}.github.io/CamSync/appcast.xml}"

echo "==> Building ${APP_NAME} v${VERSION} (${BUNDLE_ID})"

BIN_PATH=""
if [[ "${UNIVERSAL:-0}" == "1" ]]; then
    echo "==> Attempting universal (arm64 + x86_64) release build..."
    if swift build -c release --build-path "$BUILD_PATH" --arch arm64 --arch x86_64 --product "$APP_NAME"; then
        BIN_PATH="$BUILD_PATH/apple/Products/Release/$APP_NAME"
    else
        echo "==> Universal build failed; falling back to native arm64 release build..."
    fi
fi

if [[ -z "$BIN_PATH" || ! -f "$BIN_PATH" ]]; then
    echo "==> Building native release binary..."
    swift build -c release --build-path "$BUILD_PATH" --product "$APP_NAME"
    BIN_DIR="$(swift build -c release --build-path "$BUILD_PATH" --show-bin-path)"
    BIN_PATH="$BIN_DIR/$APP_NAME"
fi

if [[ ! -f "$BIN_PATH" ]]; then
    echo "ERROR: Built binary not found at $BIN_PATH" >&2
    exit 1
fi

echo "==> Assembling $APP_BUNDLE"
rm -rf "$APP_BUNDLE"
mkdir -p "$MACOS_DIR" "$FRAMEWORKS_DIR" "$RESOURCES_DIR"

cp "$BIN_PATH" "$MACOS_DIR/$APP_NAME"
chmod +x "$MACOS_DIR/$APP_NAME"

# Embed Sparkle.framework (preserve symlinks with ditto)
SPARKLE_FW="$(find "$BUILD_PATH" -type d -name "Sparkle.framework" -path "*/macos-*" | head -1 || true)"
if [[ -z "$SPARKLE_FW" ]]; then
    SPARKLE_FW="$(find "$BUILD_PATH" .build -type d -name "Sparkle.framework" | head -1 || true)"
fi
if [[ -z "$SPARKLE_FW" || ! -d "$SPARKLE_FW" ]]; then
    echo "ERROR: Sparkle.framework not found in $BUILD_PATH" >&2
    exit 1
fi
echo "==> Embedding $SPARKLE_FW"
ditto "$SPARKLE_FW" "$FRAMEWORKS_DIR/Sparkle.framework"

# Copy SwiftPM resource bundle if generated
BIN_DIR_PARENT="$(dirname "$BIN_PATH")"
if [[ -d "$BIN_DIR_PARENT/CamSync_CamSync.bundle" ]]; then
    ditto "$BIN_DIR_PARENT/CamSync_CamSync.bundle" "$RESOURCES_DIR/CamSync_CamSync.bundle"
fi

# Copy localization .lproj directories directly into Contents/Resources
for lproj in Sources/CamSync/Resources/*.lproj; do
    if [[ -d "$lproj" ]]; then
        ditto "$lproj" "$RESOURCES_DIR/$(basename "$lproj")"
    fi
done

# Copy AppIcon.icns if present
if [[ -f "$ROOT_DIR/assets/AppIcon.icns" ]]; then
    cp "$ROOT_DIR/assets/AppIcon.icns" "$RESOURCES_DIR/AppIcon.icns"
fi

# Generate Info.plist
cat > "$CONTENTS/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleDevelopmentRegion</key>
    <string>en</string>
    <key>CFBundleExecutable</key>
    <string>${APP_NAME}</string>
    <key>CFBundleIconFile</key>
    <string>AppIcon</string>
    <key>CFBundleIdentifier</key>
    <string>${BUNDLE_ID}</string>
    <key>CFBundleInfoDictionaryVersion</key>
    <string>6.0</string>
    <key>CFBundleName</key>
    <string>${APP_NAME}</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleShortVersionString</key>
    <string>${VERSION}</string>
    <key>CFBundleVersion</key>
    <string>${BUILD_NUMBER}</string>
    <key>LSMinimumSystemVersion</key>
    <string>14.0</string>
    <key>LSUIElement</key>
    <true/>
    <key>NSHighResolutionCapable</key>
    <true/>
    <key>NSMicrophoneUsageDescription</key>
    <string>CamSync records audio from your selected audio interface for camera synchronization.</string>
    <key>NSSpeechRecognitionUsageDescription</key>
    <string>CamSync optionally uses on-device speech recognition to detect spoken NG phrases at the end of clips.</string>
    <key>SUEnableAutomaticChecks</key>
    <true/>
    <key>SUFeedURL</key>
    <string>${SU_FEED_URL}</string>
    <key>SUPublicEDKey</key>
    <string>${SPARKLE_PUBLIC_KEY}</string>
</dict>
</plist>
EOF

# Codesign Sparkle nested components then the app bundle
echo "==> Codesigning with identity: ${CODESIGN_IDENTITY}"
SIGN_ARGS=(--force --sign "$CODESIGN_IDENTITY")
# Hardened runtime + secure timestamp need an Apple-issued certificate (library validation would
# reject the embedded Sparkle.framework under a self-signed one).
if [[ "$CODESIGN_IDENTITY" == Developer\ ID* ]]; then
    SIGN_ARGS+=(--options runtime --timestamp)
fi

if [[ -d "$FRAMEWORKS_DIR/Sparkle.framework" ]]; then
    # Sign nested XPC services & apps inside Sparkle if present
    find "$FRAMEWORKS_DIR/Sparkle.framework" \( -name "*.xpc" -o -name "*.app" -o -name "Autoupdate" \) -maxdepth 6 | while read -r item; do
        codesign "${SIGN_ARGS[@]}" "$item" || true
    done
    codesign "${SIGN_ARGS[@]}" "$FRAMEWORKS_DIR/Sparkle.framework"
fi

if [[ -f "$ENTITLEMENTS" ]]; then
    codesign "${SIGN_ARGS[@]}" --entitlements "$ENTITLEMENTS" "$APP_BUNDLE"
else
    codesign "${SIGN_ARGS[@]}" "$APP_BUNDLE"
fi

codesign --verify --deep --strict "$APP_BUNDLE"

# Create ZIP archive
ZIP_PATH="$DIST_DIR/${APP_NAME}-${VERSION}.zip"
rm -f "$ZIP_PATH"
echo "==> Creating $ZIP_PATH"
ditto -c -k --keepParent "$APP_BUNDLE" "$ZIP_PATH"

# Create DMG image
DMG_PATH="$DIST_DIR/${APP_NAME}-${VERSION}.dmg"
DMG_STAGING="$DIST_DIR/.dmg-staging"
rm -rf "$DMG_PATH" "$DMG_STAGING"
mkdir -p "$DMG_STAGING"
ditto "$APP_BUNDLE" "$DMG_STAGING/${APP_NAME}.app"
ln -s /Applications "$DMG_STAGING/Applications"
echo "==> Creating $DMG_PATH"
hdiutil create -volname "$APP_NAME" -srcfolder "$DMG_STAGING" -ov -format UDZO "$DMG_PATH" >/dev/null
rm -rf "$DMG_STAGING"

echo "==> Done!"
echo "    App: $APP_BUNDLE"
echo "    Zip: $ZIP_PATH"
echo "    DMG: $DMG_PATH"
