#!/usr/bin/env bash
# Dev smoke-test launcher: compile Vireo straight to a minimal .app bundle
# with swiftc — NO Xcode required (Command Line Tools is enough). This is for
# *seeing it run* during development; real releases go through XcodeGen +
# Xcode + the Packaging/ pipeline.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
APP="$ROOT/build/Vireo.app"
SDK="$(xcrun --show-sdk-path --sdk macosx)"
TARGET="arm64-apple-macos14.0"

echo "==> Assembling bundle skeleton"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"

cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleName</key><string>Vireo</string>
  <key>CFBundleDisplayName</key><string>Vireo</string>
  <key>CFBundleIdentifier</key><string>io.nationalmachine.vireo</string>
  <key>CFBundleExecutable</key><string>Vireo</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>0.0.1</string>
  <key>CFBundleVersion</key><string>1</string>
  <key>LSMinimumSystemVersion</key><string>14.0</string>
  <key>NSPrincipalClass</key><string>NSApplication</string>
  <key>NSHighResolutionCapable</key><true/>
</dict></plist>
PLIST

echo "==> Bundling resources (reader.css)"
cp "$ROOT/Vireo/Resources/reader.css" "$APP/Contents/Resources/"

echo "==> Ensuring app-managed notmuch config points at the dev corpus"
SUPPORT="$HOME/Library/Application Support/Vireo"
mkdir -p "$SUPPORT"
if [ ! -f "$SUPPORT/notmuch-config" ]; then
  if [ -f "$HOME/.notmuch-config" ]; then
    cp "$HOME/.notmuch-config" "$SUPPORT/notmuch-config"
    echo "    copied ~/.notmuch-config → $SUPPORT/notmuch-config"
  else
    echo "    WARNING: no ~/.notmuch-config to copy; run the spike first."
  fi
fi

echo "==> Compiling (swiftc, whole-module)"
# DEV_NO_WEBKIT: WKWebView can't spawn its web-content process in a hand-built
# ad-hoc bundle, so the reader uses a native text renderer here. The real Xcode
# build omits this flag and gets the full WKWebView reader.
swiftc -O -sdk "$SDK" -target "$TARGET" -lsqlite3 -D DEV_NO_WEBKIT \
  -o "$APP/Contents/MacOS/Vireo" \
  $(find "$ROOT/Vireo" -name '*.swift')

echo "==> Ad-hoc signing"
codesign --force --deep -s - "$APP" >/dev/null 2>&1 || true

echo "==> Launching"
open "$APP"
echo "    (if no window appears, click the Vireo dock icon)"
