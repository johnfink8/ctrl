#!/usr/bin/env bash
set -euo pipefail

# Usage: build-app.sh [debug|release] [app|core]
#   app   ctrl for the machine you talk to: microphone, speaker and hotkeys, and no permission to see or control other apps
#   core  the agent alone, for the machine it controls: no microphone, speaker or hotkeys
ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
BUILD_CONFIG="${1:-debug}"
case "${2:-app}" in
  app)
    PRODUCT="CtrlApp"
    APP_NAME="Ctrl"
    LOCAL_NETWORK_USE="ctrl connects to a ctrl core on another machine, and to your local or LAN speech server."
    MICROPHONE_ENTRY="<key>NSMicrophoneUsageDescription</key>
    <string>ctrl uses your microphone for local on-device voice commands.</string>"
    APPLE_EVENTS_ENTRY=""
    ;;
  core)
    PRODUCT="CtrlCoreApp"
    APP_NAME="Ctrl Core"
    LOCAL_NETWORK_USE="ctrl connects to your local or LAN inference server, and accepts connections from the devices you talk to."
    MICROPHONE_ENTRY=""
    APPLE_EVENTS_ENTRY="<key>NSAppleEventsUsageDescription</key>
    <string>ctrl reads browser tabs and Finder selection on request via read-only Apple Events.</string>"
    ;;
  *)
    echo "ERROR: unknown build '$2', expected app or core" >&2
    exit 2
    ;;
esac
APP_DIR="$ROOT_DIR/.build/$APP_NAME.app"
CONTENTS="$APP_DIR/Contents"
MACOS_DIR="$CONTENTS/MacOS"
RESOURCES_DIR="$CONTENTS/Resources"
# Both share one ID, so macOS permissions and saved API keys carry over when a machine changes from one to the other.
BUNDLE_ID="com.ctrl.app"

echo "==> Building $PRODUCT ($BUILD_CONFIG)..."
CLANG_MODULE_CACHE_PATH=/tmp/ctrl-clang-cache \
SWIFT_MODULECACHE_PATH=/tmp/ctrl-swift-cache \
swift build --disable-sandbox --package-path "$ROOT_DIR" -c "$BUILD_CONFIG" --product "$PRODUCT"

BIN_PATH="$ROOT_DIR/.build/arm64-apple-macosx/$BUILD_CONFIG/$PRODUCT"
if [[ ! -x "$BIN_PATH" ]]; then
  echo "ERROR: Built binary not found at $BIN_PATH" >&2
  exit 1
fi

if [[ "$PRODUCT" == "CtrlApp" ]]; then
  IMPORTS="$(nm -u "$BIN_PATH")"
  if FORBIDDEN="$(grep -E '_(CGEventTapCreate|AXIsProcessTrusted|AXUIElement|CG(Request|Preflight)(ScreenCapture|ListenEvent|PostEvent)Access)' <<<"$IMPORTS")"; then
    echo "ERROR: the client must not need Accessibility, Input Monitoring or Screen Recording, but it calls:" >&2
    echo "$FORBIDDEN" >&2
    exit 1
  fi
fi

echo "==> Updating $APP_DIR in place (preserving bundle inode for macOS TCC / Local Network)..."
mkdir -p "$MACOS_DIR" "$RESOURCES_DIR"
cp "$BIN_PATH" "$MACOS_DIR/$PRODUCT"
cp "$ROOT_DIR/LICENSE" "$ROOT_DIR/NOTICE" "$ROOT_DIR/THIRD-PARTY-NOTICES.md" "$RESOURCES_DIR/"
rm -rf "$RESOURCES_DIR/prompts" "$RESOURCES_DIR/skills" "$RESOURCES_DIR/speech"
if [[ "$PRODUCT" == "CtrlCoreApp" ]]; then
  mkdir "$RESOURCES_DIR/prompts" "$RESOURCES_DIR/skills"
  cp "$ROOT_DIR/prompts/"*.md "$RESOURCES_DIR/prompts/"
  if compgen -G "$ROOT_DIR/skills/*.md" >/dev/null; then
    cp "$ROOT_DIR/skills/"*.md "$RESOURCES_DIR/skills/"
  fi
  cp -R "$ROOT_DIR/speech" "$RESOURCES_DIR/speech"
fi

cat > "$CONTENTS/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleDevelopmentRegion</key>
    <string>en</string>
    <key>CFBundleExecutable</key>
    <string>$PRODUCT</string>
    <key>CFBundleIdentifier</key>
    <string>$BUNDLE_ID</string>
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
    <string>$LOCAL_NETWORK_USE</string>
    $MICROPHONE_ENTRY
    $APPLE_EVENTS_ENTRY
</dict>
</plist>
PLIST

# Prefer a stable local signing identity so macOS TCC permissions survive rebuilds.
SIGN_ID=""
# Without -v, which leaves out a self-signed certificate that has not been marked as trusted. codesign can use it.
if security find-identity -p codesigning 2>/dev/null | grep -q "Ctrl Dev Signing"; then
  SIGN_ID="Ctrl Dev Signing"
elif security find-identity -v -p codesigning 2>/dev/null | grep -q "Apple Development"; then
  SIGN_ID="$(security find-identity -v -p codesigning 2>/dev/null | awk -F'"' '/Apple Development/{print $2; exit}')"
fi

if [[ -n "$SIGN_ID" ]]; then
  echo "==> Signing $APP_NAME.app with stable identity: $SIGN_ID"
  codesign --force --deep --sign "$SIGN_ID" --identifier "$BUNDLE_ID" "$APP_DIR"
else
  echo "==> Signing $APP_NAME.app ad-hoc (NOTE: create a 'Ctrl Dev Signing' self-signed Code Signing cert in Keychain Access so Accessibility/Screen Recording grants persist across rebuilds)"
  codesign --force --deep --sign - --identifier "$BUNDLE_ID" "$APP_DIR"
fi

codesign --verify --deep --strict "$APP_DIR"
echo "==> Built and verified: $APP_DIR"
PLIST_CHECK="$(plutil -lint "$CONTENTS/Info.plist")"
echo "    $PLIST_CHECK"
