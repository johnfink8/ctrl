#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
BUILD_CONFIG="${1:-debug}"
APP_DIR="$ROOT_DIR/.build/Ctrl.app"
CONTENTS="$APP_DIR/Contents"
MACOS_DIR="$CONTENTS/MacOS"
RESOURCES_DIR="$CONTENTS/Resources"
BUNDLE_ID="com.ctrl.app"

echo "==> Building CtrlApp ($BUILD_CONFIG)..."
CLANG_MODULE_CACHE_PATH=/tmp/ctrl-clang-cache \
SWIFT_MODULECACHE_PATH=/tmp/ctrl-swift-cache \
swift build --disable-sandbox --package-path "$ROOT_DIR" -c "$BUILD_CONFIG" --product CtrlApp

BIN_PATH="$ROOT_DIR/.build/arm64-apple-macosx/$BUILD_CONFIG/CtrlApp"
if [[ ! -x "$BIN_PATH" ]]; then
  echo "ERROR: Built binary not found at $BIN_PATH" >&2
  exit 1
fi

echo "==> Updating $APP_DIR in place (preserving bundle inode for macOS TCC / Local Network)..."
mkdir -p "$MACOS_DIR" "$RESOURCES_DIR/prompts" "$RESOURCES_DIR/skills"
cp "$BIN_PATH" "$MACOS_DIR/CtrlApp"
rm -f "$RESOURCES_DIR/prompts/"*.md
cp "$ROOT_DIR/prompts/"*.md "$RESOURCES_DIR/prompts/"
rm -f "$RESOURCES_DIR/skills/"*.md
if compgen -G "$ROOT_DIR/skills/*.md" >/dev/null; then
  cp "$ROOT_DIR/skills/"*.md "$RESOURCES_DIR/skills/"
fi
rm -rf "$RESOURCES_DIR/speech"
cp -R "$ROOT_DIR/speech" "$RESOURCES_DIR/speech"

cat > "$CONTENTS/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleDevelopmentRegion</key>
    <string>en</string>
    <key>CFBundleExecutable</key>
    <string>CtrlApp</string>
    <key>CFBundleIdentifier</key>
    <string>com.ctrl.app</string>
    <key>CFBundleInfoDictionaryVersion</key>
    <string>6.0</string>
    <key>CFBundleName</key>
    <string>ctrl</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleShortVersionString</key>
    <string>0.1.0</string>
    <key>CFBundleVersion</key>
    <string>1</string>
    <key>LSMinimumSystemVersion</key>
    <string>26.0</string>
    <key>LSUIElement</key>
    <true/>
    <key>NSAppTransportSecurity</key>
    <dict>
        <key>NSAllowsArbitraryLoads</key>
        <false/>
        <key>NSAllowsLocalNetworking</key>
        <true/>
    </dict>
    <key>NSLocalNetworkUsageDescription</key>
    <string>ctrl connects to your local or LAN inference server over HTTP.</string>
    <key>NSMicrophoneUsageDescription</key>
    <string>ctrl uses your microphone for local on-device voice commands.</string>
    <key>NSAppleEventsUsageDescription</key>
    <string>ctrl reads browser tabs and Finder selection on request via read-only Apple Events.</string>
</dict>
</plist>
PLIST

# Prefer a stable local signing identity so macOS TCC permissions survive rebuilds.
SIGN_ID=""
if security find-identity -v -p codesigning 2>/dev/null | grep -q "Ctrl Dev Signing"; then
  SIGN_ID="Ctrl Dev Signing"
elif security find-identity -v -p codesigning 2>/dev/null | grep -q "Apple Development"; then
  SIGN_ID="$(security find-identity -v -p codesigning 2>/dev/null | awk -F'"' '/Apple Development/{print $2; exit}')"
fi

if [[ -n "$SIGN_ID" ]]; then
  echo "==> Signing Ctrl.app with stable identity: $SIGN_ID"
  codesign --force --deep --sign "$SIGN_ID" --identifier "$BUNDLE_ID" "$APP_DIR"
else
  echo "==> Signing Ctrl.app ad-hoc (NOTE: create a 'Ctrl Dev Signing' self-signed Code Signing cert in Keychain Access so Accessibility/Screen Recording grants persist across rebuilds)"
  codesign --force --deep --sign - --identifier "$BUNDLE_ID" "$APP_DIR"
fi

codesign --verify --deep --strict "$APP_DIR"
echo "==> Built and verified: $APP_DIR"
PLIST_CHECK="$(plutil -lint "$CONTENTS/Info.plist")"
echo "    $PLIST_CHECK"
