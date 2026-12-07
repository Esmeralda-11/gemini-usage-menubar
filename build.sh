#!/bin/zsh
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")" && pwd)"
APP_NAME="GeminiUsageMenuBar"
DISPLAY_NAME="Gemini 用量"
BUNDLE_ID="com.esmeralda.gemini-usage-menubar"
VERSION="4.3.1"
BUILD_NUMBER="44"
ARCH="$(uname -m)"

case "$ARCH" in
  arm64|x86_64) ;;
  *)
    echo "Error: Unsupported architecture '${ARCH}' (expected arm64 or x86_64)." >&2
    exit 1
    ;;
esac

APP_BUNDLE="$ROOT_DIR/${APP_NAME}.app"
CONTENTS="$APP_BUNDLE/Contents"
MACOS_DIR="$CONTENTS/MacOS"
RES_DIR="$CONTENTS/Resources"
ICONSET_DIR="$ROOT_DIR/.build/AppIcon.iconset"

rm -rf "$APP_BUNDLE" "$ROOT_DIR/.build"
mkdir -p "$MACOS_DIR" "$RES_DIR" "$ROOT_DIR/.build"

echo "[1/5] Generating AppIcon.icns..."
swift "$ROOT_DIR/scripts/make-icon.swift" "$ICONSET_DIR"
iconutil -c icns "$ICONSET_DIR" -o "$RES_DIR/AppIcon.icns"

echo "[2/5] Compiling Swift 6 native NSPopover app (${ARCH})..."
swiftc \
  -swift-version 6 \
  -O \
  -target "${ARCH}-apple-macosx14.0" \
  -framework AppKit \
  -framework SwiftUI \
  "$ROOT_DIR/Sources/main.swift" \
  -o "$MACOS_DIR/$APP_NAME"

echo "[3/5] Writing Info.plist (v${VERSION}, build ${BUILD_NUMBER}) & bundling chrome-bridge..."
rm -rf "$RES_DIR/chrome-bridge"
cp -R "$ROOT_DIR/chrome-bridge" "$RES_DIR/chrome-bridge"
cat > "$CONTENTS/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleDevelopmentRegion</key>
  <string>zh_CN</string>
  <key>CFBundleDisplayName</key>
  <string>${DISPLAY_NAME}</string>
  <key>CFBundleExecutable</key>
  <string>${APP_NAME}</string>
  <key>CFBundleIconFile</key>
  <string>AppIcon</string>
  <key>CFBundleIdentifier</key>
  <string>${BUNDLE_ID}</string>
  <key>CFBundleInfoDictionaryVersion</key>
  <string>6.0</string>
  <key>CFBundleName</key>
  <string>${DISPLAY_NAME}</string>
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
</dict>
</plist>
EOF

if [[ "${SKIP_REGISTER:-0}" == "1" ]]; then
  echo "[4/5] Skipping Chrome Native Messaging registration (SKIP_REGISTER=1)..."
else
  echo "[4/5] Registering Chrome Native Messaging bridge..."
  chmod +x "$ROOT_DIR/register-bridge.sh" "$ROOT_DIR/bridge/run-bridge-host.sh"
  "$ROOT_DIR/register-bridge.sh"
fi

SIGN_ID="${CODESIGN_IDENTITY:-}"
if [[ -n "$SIGN_ID" ]]; then
  echo "[5/5] Signing app bundle with identity: $SIGN_ID..."
  codesign --force --sign "$SIGN_ID" --identifier "$BUNDLE_ID" "$APP_BUNDLE"
else
  echo "[5/5] Ad-hoc signing app bundle..."
  codesign --force --sign - --identifier "$BUNDLE_ID" "$APP_BUNDLE"
fi

rm -rf "$ROOT_DIR/.build"

echo "Built: $APP_BUNDLE (v${VERSION}, build ${BUILD_NUMBER}, ${ARCH})"
ls -lh "$MACOS_DIR/$APP_NAME" "$RES_DIR/AppIcon.icns"
