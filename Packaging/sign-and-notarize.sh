#!/usr/bin/env bash
# Code-sign (inside-out, hardened runtime) then notarize + staple Vireo.app.
# See Packaging/README.md.
#
# Usage: SIGN_ID="Developer ID Application: You (TEAMID)" \
#        NOTARY_PROFILE="Apple Developer" ./sign-and-notarize.sh Vireo.app
set -euo pipefail

APP="${1:?usage: sign-and-notarize.sh Vireo.app}"
: "${SIGN_ID:?set SIGN_ID to your Developer ID Application identity}"
: "${NOTARY_PROFILE:?set NOTARY_PROFILE (notarytool --keychain-profile)}"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ENTITLEMENTS="${ENTITLEMENTS:-$SCRIPT_DIR/../Vireo/Vireo.entitlements}"
[ -f "$ENTITLEMENTS" ] || { echo "!! entitlements not found: $ENTITLEMENTS" >&2; exit 1; }

# Inside-out: nested code first (libs + helpers), then the app bundle. The app must be
# re-signed WITH its entitlements file — re-signing without --entitlements strips them
# (addressbook, network.client). Build Release so no get-task-allow leaks in (notarization
# rejects it).
# Sparkle's auto-updater ships nested helpers (XPC services, Autoupdate, Updater.app) that
# must each be signed inside-out with hardened runtime; preserve their bundled entitlements.
FW="$APP/Contents/Frameworks/Sparkle.framework"
if [ -d "$FW" ]; then
  echo "==> Signing Sparkle's nested helpers (inside-out)"
  V="$FW/Versions/B"
  for nested in \
    "$V/XPCServices/Downloader.xpc" \
    "$V/XPCServices/Installer.xpc" \
    "$V/Updater.app" \
    "$V/Autoupdate"; do
    [ -e "$nested" ] && codesign --force --options runtime --timestamp \
      --preserve-metadata=entitlements --sign "$SIGN_ID" "$nested"
  done
  codesign --force --options runtime --timestamp --sign "$SIGN_ID" "$FW"
fi

# Sentry ships as a PREBUILT xcframework (sentry-cocoa 8.x), so like Sparkle it
# arrives signed by upstream's Team ID — under hardened runtime + library
# validation dyld would reject it, and notarization requires it be signed by us.
# Re-sign it with our identity. No nested XPC helpers (simpler than Sparkle).
SENTRY_FW="$APP/Contents/Frameworks/Sentry.framework"
if [ -d "$SENTRY_FW" ]; then
  echo "==> Re-signing Sentry.framework with our identity"
  codesign --force --options runtime --timestamp --sign "$SIGN_ID" "$SENTRY_FW"
fi

echo "==> Signing nested code (libs + helpers)"
codesign --force --options runtime --timestamp --sign "$SIGN_ID" \
  "$APP"/Contents/libs/*.dylib \
  "$APP"/Contents/libs/sasl2/*.so \
  "$APP"/Contents/Helpers/*
echo "==> Signing app bundle (with entitlements)"
codesign --force --options runtime --timestamp \
  --entitlements "$ENTITLEMENTS" \
  --sign "$SIGN_ID" "$APP"

echo "==> Verifying signature locally before the notary round-trip"
codesign --verify --deep --strict --verbose=2 "$APP"

echo "==> Notarizing"
ditto -c -k --keepParent "$APP" Vireo.zip
xcrun notarytool submit Vireo.zip --keychain-profile "$NOTARY_PROFILE" --wait
xcrun stapler staple "$APP"
rm -f Vireo.zip

echo "==> Signed, notarized, stapled."
codesign --verify --deep --strict --verbose=2 "$APP"
spctl --assess --type execute --verbose=2 "$APP"
