#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
SCRATCH_DIR="/tmp/gezi-mac-build"
STAGE_DIR="/tmp/gezi-mac-dist"
APP_NAME="鸽子下载.app"
DMG_NAME="GeZi-v2.4.5-macOS-arm64.dmg"
DIST_DIR="$ROOT_DIR/dist"

echo "==> [1/6] Building Release binary..."
cd "$ROOT_DIR"
swift build -c release --scratch-path "$SCRATCH_DIR"
BIN_DIR="$(swift build -c release --scratch-path "$SCRATCH_DIR" --show-bin-path)"
EXEC_PATH="$BIN_DIR/GeZiApp"

if [ ! -f "$EXEC_PATH" ]; then
  echo "ERROR: GeZiApp executable not found at $EXEC_PATH"
  exit 1
fi

echo "==> [2/6] Staging bundle in $STAGE_DIR..."
rm -rf "$STAGE_DIR"
mkdir -p "$STAGE_DIR/$APP_NAME/Contents/MacOS"
mkdir -p "$STAGE_DIR/$APP_NAME/Contents/Resources"

cp "$EXEC_PATH" "$STAGE_DIR/$APP_NAME/Contents/MacOS/GeZiApp"
chmod +x "$STAGE_DIR/$APP_NAME/Contents/MacOS/GeZiApp"

if [ -d "$BIN_DIR/GeZi_GeZiApp.bundle" ]; then
  cp -R "$BIN_DIR/GeZi_GeZiApp.bundle" "$STAGE_DIR/$APP_NAME/Contents/Resources/"
fi

LOGO_SRC="$ROOT_DIR/Resources/app-logo.png"
if [ -f "$LOGO_SRC" ]; then
  cp "$LOGO_SRC" "$STAGE_DIR/$APP_NAME/Contents/Resources/app-logo.png"

  echo "==> [3/6] Generating AppIcon.icns..."
  ICONSET_DIR="$STAGE_DIR/AppIcon.iconset"
  mkdir -p "$ICONSET_DIR"
  sips -z 16 16     "$LOGO_SRC" --out "$ICONSET_DIR/icon_16x16.png" >/dev/null
  sips -z 32 32     "$LOGO_SRC" --out "$ICONSET_DIR/icon_16x16@2x.png" >/dev/null
  sips -z 32 32     "$LOGO_SRC" --out "$ICONSET_DIR/icon_32x32.png" >/dev/null
  sips -z 64 64     "$LOGO_SRC" --out "$ICONSET_DIR/icon_32x32@2x.png" >/dev/null
  sips -z 128 128   "$LOGO_SRC" --out "$ICONSET_DIR/icon_128x128.png" >/dev/null
  sips -z 256 256   "$LOGO_SRC" --out "$ICONSET_DIR/icon_128x128@2x.png" >/dev/null
  sips -z 256 256   "$LOGO_SRC" --out "$ICONSET_DIR/icon_256x256.png" >/dev/null
  sips -z 512 512   "$LOGO_SRC" --out "$ICONSET_DIR/icon_256x256@2x.png" >/dev/null
  sips -z 512 512   "$LOGO_SRC" --out "$ICONSET_DIR/icon_512x512.png" >/dev/null
  sips -z 1024 1024 "$LOGO_SRC" --out "$ICONSET_DIR/icon_512x512@2x.png" >/dev/null
  iconutil -c icns "$ICONSET_DIR" -o "$STAGE_DIR/$APP_NAME/Contents/Resources/AppIcon.icns"
fi

cat > "$STAGE_DIR/$APP_NAME/Contents/Info.plist" << 'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleDevelopmentRegion</key>
    <string>zh_CN</string>
    <key>CFBundleDisplayName</key>
    <string>鸽子下载</string>
    <key>CFBundleExecutable</key>
    <string>GeZiApp</string>
    <key>CFBundleIconFile</key>
    <string>AppIcon</string>
    <key>CFBundleIdentifier</key>
    <string>com.gezi.mac</string>
    <key>CFBundleInfoDictionaryVersion</key>
    <string>6.0</string>
    <key>CFBundleName</key>
    <string>鸽子下载</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleShortVersionString</key>
    <string>2.4.5</string>
    <key>CFBundleVersion</key>
    <string>245</string>
    <key>LSMinimumSystemVersion</key>
    <string>14.0</string>
    <key>NSHighResolutionCapable</key>
    <true/>
    <key>NSAppTransportSecurity</key>
    <dict>
        <key>NSAllowsArbitraryLoads</key>
        <true/>
    </dict>
</dict>
</plist>
EOF

echo "==> [4/6] Stripping extended attributes and ad-hoc signing..."
xattr -cr "$STAGE_DIR/$APP_NAME"
codesign --force --deep --sign - "$STAGE_DIR/$APP_NAME"
codesign --verify --deep --strict "$STAGE_DIR/$APP_NAME"

echo "==> [5/6] Creating DMG installer..."
DMG_SRC="$STAGE_DIR/dmg-root"
mkdir -p "$DMG_SRC"
cp -R "$STAGE_DIR/$APP_NAME" "$DMG_SRC/"
ln -s /Applications "$DMG_SRC/Applications"
hdiutil create -volname "鸽子下载 v2.4.5" -srcfolder "$DMG_SRC" -ov -format UDZO "$STAGE_DIR/$DMG_NAME" >/dev/null

echo "==> [6/6] Copying deliverables to $DIST_DIR..."
mkdir -p "$DIST_DIR"
rm -rf "$DIST_DIR/$APP_NAME" "$DIST_DIR/$DMG_NAME" "$DIST_DIR/$DMG_NAME.sha256"
cp -R "$STAGE_DIR/$APP_NAME" "$DIST_DIR/$APP_NAME"
cp "$STAGE_DIR/$DMG_NAME" "$DIST_DIR/$DMG_NAME"
(cd "$DIST_DIR" && shasum -a 256 "$DMG_NAME" > "$DMG_NAME.sha256")

echo "Done:"
ls -lh "$DIST_DIR/$DMG_NAME"
