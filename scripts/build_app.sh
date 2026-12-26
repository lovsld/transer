#!/bin/bash
# Build NotchDrop.app from the SwiftPM release binary (no Xcode needed).
#
# TARGET PLATFORM: Apple Silicon only (arm64). Intel is NOT supported and is
# not planned — the bundled self-contained Python (python-build-standalone,
# below) is an aarch64-apple-darwin build, and the vector/FTS performance
# targets are calibrated on arm64. Building on Intel would produce a bundle
# that cannot run its own engine; the guard below refuses instead.
set -eu
cd "$(dirname "$0")/.."
ROOT=$(pwd)

if [ "$(uname -m)" != "arm64" ]; then
  echo "error: NotchDrop targets Apple Silicon (arm64) only — refusing to build on $(uname -m)." >&2
  exit 1
fi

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
rm -rf "$APP/Contents/Resources/engine/tests"

# Self-contained Python (DESIGN_RAG.md §12.7): python-build-standalone is
# relocatable, so the bundle needs no first-launch network. Cached under
# build/pythons; vendored pip packages under build/vendor (installed once).
PYVER=3.13.0
PYTAG=20241016
PBS="$ROOT/build/pythons"
mkdir -p "$PBS"
if [ ! -x "$PBS/python/bin/python3" ]; then
  echo "fetching python-build-standalone ${PYVER}…"
  curl -sL -o "$PBS/cpython.tar.gz" \
    "https://github.com/astral-sh/python-build-standalone/releases/download/$PYTAG/cpython-$PYVER+$PYTAG-aarch64-apple-darwin-install_only.tar.gz"
  tar xzf "$PBS/cpython.tar.gz" -C "$PBS"   # extracts to python/
  rm "$PBS/cpython.tar.gz"
fi
VENDOR="$ROOT/build/vendor"
if [ ! -d "$VENDOR/trafilatura" ]; then
  echo "vendoring engine deps (first time)…"
  "$PBS/python/bin/python3" -m pip install --quiet --target "$VENDOR" \
    trafilatura extract_msg beautifulsoup4
fi
rm -rf "$APP/Contents/Resources/python"
rm -rf "$APP/Contents/Resources/python.tmp"
cp -R "$PBS/python" "$APP/Contents/Resources/python.tmp"
mv "$APP/Contents/Resources/python.tmp" "$APP/Contents/Resources/python"
rm -rf "$APP/Contents/Resources/engine/_vendor"
cp -R "$VENDOR" "$APP/Contents/Resources/engine/_vendor"

codesign --force --sign - "$APP"
echo "built: $APP ($(du -sh "$APP" | cut -f1))"