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
# S4 B3: official SHA-256 of cpython-3.13.0+20241016-aarch64-apple-darwin-
# install_only.tar.gz — taken from the .sha256 asset of the SAME GitHub
# release (astral-sh/python-build-standalone tag 20241016, fetched
# 2027-01-02). Pinned here, not fetched at build time: a changed or broken
# remote must not silently change what we install.
PBS_SHA=31397953849d275aa2506580f3fa1cb5a85b6a3d392e495f8030e8b6412f5556
PBS="$ROOT/build/pythons"
mkdir -p "$PBS"
if [ ! -x "$PBS/python/bin/python3" ]; then
  echo "fetching python-build-standalone ${PYVER}…"
  URL="https://github.com/astral-sh/python-build-standalone/releases/download/$PYTAG/cpython-$PYVER+$PYTAG-aarch64-apple-darwin-install_only.tar.gz"
  # S4 B3: -f turns an HTTP error into a non-zero exit (the old `curl -sL`
  # happily saved a 404 page as the "tarball"); verify the SHA-256 BEFORE
  # extracting; on any failure remove the half product so the next run
  # starts clean instead of reusing a corrupt cache.
  curl -fL --retry 3 --retry-delay 2 -o "$PBS/cpython.tar.gz" "$URL"
  ACTUAL_SHA=$(shasum -a 256 "$PBS/cpython.tar.gz" | cut -d' ' -f1)
  if [ "$ACTUAL_SHA" != "$PBS_SHA" ]; then
    rm -f "$PBS/cpython.tar.gz"
    echo "error: sha256 mismatch — expected $PBS_SHA, got $ACTUAL_SHA (half-download removed)" >&2
    exit 1
  fi
  tar xzf "$PBS/cpython.tar.gz" -C "$PBS"   # extracts to python/
  rm "$PBS/cpython.tar.gz"
fi
# S4 B2: the vendor cache goes stale on the requirements.txt HASH and on the
# Python version — the old check (does build/vendor/trafilatura exist?) never
# noticed a changed requirements file or a new interpreter, and installed an
# unpinned three-package set. Install into a TEMPORARY directory and swap on
# success: a failed install leaves the previous vendor intact.
VENDOR="$ROOT/build/vendor"
STAMP="$ROOT/build/vendor.stamp"
REQ_SHA=$(shasum -a 256 "$ROOT/engine/requirements.txt" | cut -d' ' -f1)
PY_ACTUAL=$("$PBS/python/bin/python3" -c 'import sys; print(sys.version.split()[0])')
if [ -d "$VENDOR" ] && [ -f "$STAMP" ] && [ "$(cat "$STAMP" 2>/dev/null)" = "$REQ_SHA:$PY_ACTUAL" ]; then
  echo "vendor cache up to date ($REQ_SHA / $PY_ACTUAL)"
else
  echo "vendoring engine deps from requirements.txt (stale: hash=$REQ_SHA python=$PY_ACTUAL)…"
  rm -rf "$VENDOR.tmp"
  "$PBS/python/bin/python3" -m pip install --quiet --target "$VENDOR.tmp" \
    -r "$ROOT/engine/requirements.txt"
  rm -rf "$VENDOR"
  mv "$VENDOR.tmp" "$VENDOR"
  echo "$REQ_SHA:$PY_ACTUAL" > "$STAMP"
fi
rm -rf "$APP/Contents/Resources/python"
rm -rf "$APP/Contents/Resources/python.tmp"
cp -R "$PBS/python" "$APP/Contents/Resources/python.tmp"
mv "$APP/Contents/Resources/python.tmp" "$APP/Contents/Resources/python"
rm -rf "$APP/Contents/Resources/engine/_vendor"
cp -R "$VENDOR" "$APP/Contents/Resources/engine/_vendor"

# S4 B5 follow-up: don't SHIP caches either. Dev-time runs of the cached
# interpreter (measured: 4300 .pyc files, +10M of stdlib __pycache__ back
# into the bundle) and pip leave caches behind; the bundle should start
# clean — at runtime the app itself sets PYTHONDONTWRITEBYTECODE=1, so
# nothing new is written into the package.
find "$APP/Contents/Resources" -name "__pycache__" -type d -prune -exec rm -rf {} + 2>/dev/null || true

codesign --force --sign - "$APP"
echo "built: $APP ($(du -sh "$APP" | cut -f1))"