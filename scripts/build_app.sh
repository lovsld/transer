#!/bin/bash
# Build NotchDrop.app from the SwiftPM release binary (no Xcode needed).
set -eu
cd "$(dirname "$0")/.."
ROOT=$(pwd)

swift build -c release

APP="$ROOT/build/NotchDrop.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$ROOT/.build/release/NotchDrop" "$APP/Contents/MacOS/NotchDrop"

cat > "$APP/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleName</key><string>NotchDrop</string>
  <key>CFBundleDisplayName</key><string>NotchDrop</string>
  <key>CFBundleIdentifier</key><string>io.lovsld.notchdrop</string>
  <key>CFBundleExecutable</key><string>NotchDrop</string>
  <key>CFBundleVersion</key><string>0.1.0</string>
  <key>CFBundleShortVersionString</key><string>0.1.0</string>
  <key>LSMinimumSystemVersion</key><string>14.0</string>
  <key>CFBundleIconFile</key><string>AppIcon</string>
  <key>LSUIElement</key><true/>
  <key>NSHighResolutionCapable</key><true/>
</dict>
</plist>
PLIST

[ -f "$ROOT/resources/AppIcon.icns" ] && cp "$ROOT/resources/AppIcon.icns" "$APP/Contents/Resources/AppIcon.icns"

# Bundle the engine so the app is self-contained; NOTCH_ENGINE_DIR overrides.
rm -rf "$APP/Contents/Resources/engine"
cp -R "$ROOT/engine" "$APP/Contents/Resources/engine"
rm -rf "$APP/Contents/Resources/engine/.venv"

codesign --force --sign - "$APP"
echo "built: $APP"