#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
APP_NAME="红果漫剧"
BIN_NAME="HongguoManjuMac"
BUNDLE_ID="dev.hongguomanju.mac"
VERSION="${VERSION:-4.2.1}"
DIST_DIR="$ROOT_DIR/dist"
APP_BUNDLE="$DIST_DIR/${APP_NAME}.app"
CONTENTS_DIR="$APP_BUNDLE/Contents"
MACOS_DIR="$CONTENTS_DIR/MacOS"
RESOURCES_DIR="$CONTENTS_DIR/Resources"
OFFICIAL_ICON_CACHE="$HOME/Library/Application Support/HongguoManjuMac/official_icon.png"

echo "==> [1/4] Building arm64 release binary..."
cd "$ROOT_DIR"
swift build -c release --arch arm64

BIN_PATH="$(swift build -c release --arch arm64 --show-bin-path)/$BIN_NAME"
if [[ ! -f "$BIN_PATH" ]]; then
  echo "ERROR: Built binary not found at $BIN_PATH" >&2
  exit 1
fi

echo "==> [2/4] Generating macOS AppIcon.icns..."
ICONSET_DIR="$DIST_DIR/AppIcon.iconset"
mkdir -p "$DIST_DIR"
if [[ "${PUBLIC_RELEASE:-0}" != "1" && -f "$OFFICIAL_ICON_CACHE" ]]; then
  swift "$ROOT_DIR/scripts/generate-icon.swift" "$ICONSET_DIR" "$OFFICIAL_ICON_CACHE"
else
  swift "$ROOT_DIR/scripts/generate-icon.swift" "$ICONSET_DIR"
fi
iconutil -c icns "$ICONSET_DIR" -o "$DIST_DIR/AppIcon.icns"
rm -rf "$ICONSET_DIR"

echo "==> [3/4] Assembling ${APP_NAME}.app bundle..."
rm -rf "$APP_BUNDLE"
mkdir -p "$MACOS_DIR" "$RESOURCES_DIR"
cp "$BIN_PATH" "$MACOS_DIR/$BIN_NAME"
cp "$DIST_DIR/AppIcon.icns" "$RESOURCES_DIR/AppIcon.icns"
rm -f "$DIST_DIR/AppIcon.icns"

cat > "$CONTENTS_DIR/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleDevelopmentRegion</key>
    <string>zh_CN</string>
    <key>CFBundleDisplayName</key>
    <string>${APP_NAME}</string>
    <key>CFBundleExecutable</key>
    <string>${BIN_NAME}</string>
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
    <string>${VERSION}</string>
    <key>LSApplicationCategoryType</key>
    <string>public.app-category.entertainment</string>
    <key>LSMinimumSystemVersion</key>
    <string>14.0</string>
    <key>NSHighResolutionCapable</key>
    <true/>
</dict>
</plist>
EOF

if [[ -n "${CODESIGN_IDENTITY:-}" ]]; then
  echo "==> [4/4] Signing ${APP_NAME}.app with identity: ${CODESIGN_IDENTITY}..."
  codesign --force --deep --sign "$CODESIGN_IDENTITY" "$APP_BUNDLE"
else
  echo "==> [4/4] Ad-hoc signing ${APP_NAME}.app with stable bundle identifier requirement..."
  codesign --force --deep --sign - \
    --identifier "$BUNDLE_ID" \
    -r="designated => identifier \"${BUNDLE_ID}\"" \
    "$APP_BUNDLE"
fi

echo ""
echo "✅ Build complete: $APP_BUNDLE"
ls -lh "$MACOS_DIR/$BIN_NAME"

if [[ "${CREATE_DMG:-0}" == "1" ]]; then
  DMG_PATH="$DIST_DIR/HongguoManjuMac-${VERSION}-arm64.dmg"
  echo "==> Creating DMG: $DMG_PATH"
  rm -f "$DMG_PATH"
  hdiutil create -volname "$APP_NAME" -srcfolder "$APP_BUNDLE" -ov -format UDZO "$DMG_PATH"
  echo "✅ DMG created: $DMG_PATH"
fi
