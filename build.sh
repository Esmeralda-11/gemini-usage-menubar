#!/bin/sh
set -eu

ROOT_DIR="$(CDPATH= cd -- "$(dirname "$0")" && pwd)"
APP_NAME="GeminiUsageMenuBar"
DISPLAY_NAME="Gemini 用量"
BUNDLE_ID="com.esmeralda.gemini-usage-menubar"
HOST_NAME="com.esmeralda.gemini_usage_bridge"
EXT_ID="nnicicidikekpkldgibphoolhpaaegjg"
VERSION="5.1.0"
BUILD_NUMBER="51"
ARCH="$(uname -m)"

RUN_TEST=0
PREVIEW_DIR=""

while [ "$#" -gt 0 ]; do
  case "$1" in
    --test)
      RUN_TEST=1
      shift
      ;;
    --render-preview)
      if [ "$#" -lt 2 ] || [ -z "$2" ]; then
        echo "Error: --render-preview requires an output directory argument." >&2
        exit 1
      fi
      PREVIEW_DIR="$2"
      shift 2
      ;;
    *)
      echo "Usage: $0 [--test] [--render-preview <output_dir>]" >&2
      exit 1
      ;;
  esac
done

case "$ARCH" in
  arm64|x86_64) ;;
  *) echo "Error: Unsupported architecture '${ARCH}' (expected arm64 or x86_64)." >&2; exit 1 ;;
esac

if ! command -v swiftc >/dev/null 2>&1; then
  echo "Error: Swift 6.0+ compiler (Xcode 16+ Command Line Tools) is required. Run: xcode-select --install" >&2
  exit 1
fi
SWIFT_VER_LINE="$(swiftc --version 2>/dev/null | head -n 1 || true)"
SWIFT_MAJOR="$(printf '%s\n' "$SWIFT_VER_LINE" | sed -nE 's/.*Swift version ([0-9]+)\..*/\1/p')"
if [ -z "$SWIFT_MAJOR" ] || [ "$SWIFT_MAJOR" -lt 6 ]; then
  echo "Error: Swift 6.0+ (Xcode 16+ Command Line Tools) is required, found: ${SWIFT_VER_LINE:-unknown}" >&2
  exit 1
fi

if [ "$RUN_TEST" -eq 1 ] || [ -n "$PREVIEW_DIR" ]; then
  DEV_BUILD_DIR="$ROOT_DIR/.build"
  DEV_BIN="$DEV_BUILD_DIR/${APP_NAME}-dev"
  rm -rf "$DEV_BUILD_DIR"
  mkdir -p "$DEV_BUILD_DIR"
  trap 'rm -rf "$DEV_BUILD_DIR"' EXIT

  echo "[DEV] Compiling temporary DEV_TOOLS binary (${ARCH})..."
  swiftc -swift-version 6 -warnings-as-errors -DDEV_TOOLS -target "${ARCH}-apple-macosx14.0" \
    -framework AppKit -framework SwiftUI \
    "$ROOT_DIR"/Sources/*.swift -o "$DEV_BIN"

  if [ "$RUN_TEST" -eq 1 ]; then
    echo "[DEV] Running pure-Swift self-tests (--self-test)..."
    "$DEV_BIN" --self-test
  fi
  if [ -n "$PREVIEW_DIR" ]; then
    echo "[DEV] Rendering offscreen Retina previews (--render-preview $PREVIEW_DIR)..."
    "$DEV_BIN" --render-preview "$PREVIEW_DIR"
  fi
  exit 0
fi

APP_BUNDLE="$ROOT_DIR/${APP_NAME}.app"
CONTENTS="$APP_BUNDLE/Contents"
MACOS_DIR="$CONTENTS/MacOS"
RES_DIR="$CONTENTS/Resources"
ICONSET_DIR="$ROOT_DIR/.build/AppIcon.iconset"

rm -rf "$APP_BUNDLE" "$ROOT_DIR/.build"
mkdir -p "$MACOS_DIR" "$RES_DIR" "$ROOT_DIR/.build"

echo "[1/5] Generating AppIcon.icns..."
swift "$ROOT_DIR/scripts/make-icon.swift" "$ICONSET_DIR"
if ! iconutil -c icns "$ICONSET_DIR" -o "$RES_DIR/AppIcon.icns" 2>/dev/null; then
  swift - "$ICONSET_DIR" "$RES_DIR/AppIcon.icns" <<'SWIFT_ICNS'
import Foundation
let dir = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
let out = URL(fileURLWithPath: CommandLine.arguments[2])
let entries = [("icp4","icon_16x16.png"),("ic11","icon_16x16@2x.png"),("icp5","icon_32x32.png"),("ic12","icon_32x32@2x.png"),("ic07","icon_128x128.png"),("ic13","icon_128x128@2x.png"),("ic08","icon_256x256.png"),("ic14","icon_256x256@2x.png"),("ic09","icon_512x512.png"),("ic10","icon_512x512@2x.png")]
var body = Data()
for (ostype, name) in entries {
    let png = try Data(contentsOf: dir.appendingPathComponent(name))
    var lenBE = UInt32(8 + png.count).bigEndian
    body.append(contentsOf: ostype.utf8)
    withUnsafeBytes(of: &lenBE) { body.append(contentsOf: $0) }
    body.append(png)
}
var fileData = Data("icns".utf8)
var totalBE = UInt32(8 + body.count).bigEndian
withUnsafeBytes(of: &totalBE) { fileData.append(contentsOf: $0) }
fileData.append(body)
try fileData.write(to: out, options: .atomic)
SWIFT_ICNS
fi

echo "[2/5] Compiling pure-Swift 6 production app & Native Messaging host (${ARCH})..."
swiftc -swift-version 6 -warnings-as-errors -O -target "${ARCH}-apple-macosx14.0" \
  -framework AppKit -framework SwiftUI \
  "$ROOT_DIR/Sources/App.swift" \
  "$ROOT_DIR/Sources/Core.swift" \
  "$ROOT_DIR/Sources/NativeHost.swift" \
  "$ROOT_DIR/Sources/PopoverView.swift" \
  "$ROOT_DIR/Sources/main.swift" \
  -o "$MACOS_DIR/$APP_NAME"

echo "[3/5] Writing Info.plist (v${VERSION}, build ${BUILD_NUMBER}) & bundling chrome-bridge..."
cp -R "$ROOT_DIR/chrome-bridge" "$RES_DIR/chrome-bridge"
cat > "$CONTENTS/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleDevelopmentRegion</key><string>zh_CN</string>
  <key>CFBundleDisplayName</key><string>${DISPLAY_NAME}</string>
  <key>CFBundleExecutable</key><string>${APP_NAME}</string>
  <key>CFBundleIconFile</key><string>AppIcon</string>
  <key>CFBundleIdentifier</key><string>${BUNDLE_ID}</string>
  <key>CFBundleInfoDictionaryVersion</key><string>6.0</string>
  <key>CFBundleName</key><string>${DISPLAY_NAME}</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>${VERSION}</string>
  <key>CFBundleVersion</key><string>${BUILD_NUMBER}</string>
  <key>LSMinimumSystemVersion</key><string>14.0</string>
  <key>LSUIElement</key><true/>
  <key>NSHighResolutionCapable</key><true/>
</dict>
</plist>
EOF

if [ "${SKIP_REGISTER:-0}" = "1" ]; then
  echo "[4/5] Skipping Chrome Native Messaging registration (SKIP_REGISTER=1)..."
else
  echo "[4/5] Registering pure-Swift Chrome Native Messaging host..."
  STATE_DIR="$HOME/.gemini-usage"
  LOCAL_HOST_DIR="$STATE_DIR/host"
  HOST_BIN="$LOCAL_HOST_DIR/gemini-usage-host"
  LOCAL_EXT_DIR="$STATE_DIR/chrome-bridge"
  mkdir -p "$STATE_DIR/hosts" "$STATE_DIR/snapshots" "$LOCAL_HOST_DIR"
  chmod 700 "$STATE_DIR" "$STATE_DIR/hosts" "$STATE_DIR/snapshots" "$LOCAL_HOST_DIR"
  rm -f "$LOCAL_HOST_DIR/bridge-host.mjs" "$LOCAL_HOST_DIR/run-bridge-host.sh" "$LOCAL_HOST_DIR/parser.js" "$LOCAL_HOST_DIR/node-path"

  HOST_TMP="${HOST_BIN}.tmp.$$"
  cp "$MACOS_DIR/$APP_NAME" "$HOST_TMP"
  chmod 700 "$HOST_TMP"
  xattr -c "$HOST_TMP" 2>/dev/null || true
  codesign --force --sign - --identifier "com.esmeralda.gemini-usage-host" "$HOST_TMP"
  mv -f "$HOST_TMP" "$HOST_BIN"

  EXT_TMP="${LOCAL_EXT_DIR}.tmp.$$"
  rm -rf "$EXT_TMP"
  cp -R "$ROOT_DIR/chrome-bridge" "$EXT_TMP"
  chmod 700 "$EXT_TMP"
  xattr -cr "$EXT_TMP" 2>/dev/null || true
  if [ -d "$LOCAL_EXT_DIR" ]; then
    EXT_OLD="${LOCAL_EXT_DIR}.old.$$"
    rm -rf "$EXT_OLD"
    mv "$LOCAL_EXT_DIR" "$EXT_OLD"
    mv "$EXT_TMP" "$LOCAL_EXT_DIR"
    rm -rf "$EXT_OLD"
  else
    mv "$EXT_TMP" "$LOCAL_EXT_DIR"
  fi

  TARGET_DIR="$HOME/Library/Application Support/Google/Chrome/NativeMessagingHosts"
  MANIFEST_PATH="$TARGET_DIR/${HOST_NAME}.json"
  mkdir -p "$TARGET_DIR"
  chmod 700 "$TARGET_DIR" 2>/dev/null || true
  cat > "$MANIFEST_PATH" <<EOF
{
  "name": "${HOST_NAME}",
  "description": "Gemini Usage MenuBar Pure-Swift Native Messaging Host",
  "path": "${HOST_BIN}",
  "type": "stdio",
  "allowed_origins": [
    "chrome-extension://${EXT_ID}/"
  ]
}
EOF
  chmod 600 "$MANIFEST_PATH"
  xattr -c "$MANIFEST_PATH" 2>/dev/null || true
  echo "Registered: $MANIFEST_PATH -> $HOST_BIN"

  "$MACOS_DIR/$APP_NAME" --sync-profiles-cache
  "$MACOS_DIR/$APP_NAME" --probe-host "$HOST_BIN"
fi

SIGN_ID="${CODESIGN_IDENTITY:-}"
if [ -n "$SIGN_ID" ]; then
  echo "[5/5] Signing app bundle with identity: $SIGN_ID..."
  codesign --force --sign "$SIGN_ID" --identifier "$BUNDLE_ID" "$APP_BUNDLE"
else
  echo "[5/5] Ad-hoc signing app bundle..."
  codesign --force --sign - --identifier "$BUNDLE_ID" "$APP_BUNDLE"
fi

rm -rf "$ROOT_DIR/.build"
echo "Built: $APP_BUNDLE (v${VERSION}, build ${BUILD_NUMBER}, ${ARCH})"
ls -lh "$MACOS_DIR/$APP_NAME" "$RES_DIR/AppIcon.icns"
