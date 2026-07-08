#!/usr/bin/env bash
# Stage the bundled CLI helpers (mbsync, notmuch, bogofilter) + their dylibs into an app
# bundle so the shipped Vireo needs no Homebrew. See Packaging/README.md.
#
# Usage: ./build-helpers.sh path/to/Vireo.app
set -euo pipefail

APP="${1:?usage: build-helpers.sh Vireo.app}"
HELPERS="$APP/Contents/Helpers"
LIBS="$APP/Contents/libs"
mkdir -p "$HELPERS" "$LIBS"

command -v dylibbundler >/dev/null || brew install dylibbundler

# TODO: build universal (arm64+x86_64) binaries from source for Intel support.
# Fast path for now: copy the arm64 Homebrew builds.
BREW="$(brew --prefix)"
# Preflight ALL tools first with a fix-it message — a missing formula otherwise
# surfaces as a bare `cp` error mid-release. NOTE: "bundled in the app" still
# means COPIED FROM HOMEBREW HERE — the build machine must keep these formulae
# installed. (Real incident 2026-07-08: bogofilter was uninstalled as
# "we bundle it now" and the release died mid-staging.)
for tool in mbsync notmuch bogofilter; do
  src="$BREW/bin/$tool"
  [ -e "$src" ] || { formula=$tool; [ "$tool" = mbsync ] && formula=isync
    echo "!! $tool missing from Homebrew — run: brew install $formula" >&2; exit 1; }
done
for tool in mbsync notmuch bogofilter; do
  cp "$BREW/bin/$tool" "$HELPERS/$tool"
done

# Vendor + relink every non-system dependency to @executable_path/../libs.
for tool in mbsync notmuch bogofilter; do
  dylibbundler -of -cd -b \
    -x "$HELPERS/$tool" \
    -d "$LIBS" \
    -p "@executable_path/../libs/"
done

# SASL XOAUTH2 plugin for Gmail OAuth sync — loaded by the system libsasl2 via
# SASL_PATH (see Packaging/sasl-xoauth2/README.md). Built from vendored source,
# not copied from Homebrew.
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
bash "$SCRIPT_DIR/sasl-xoauth2/build-plugin.sh" "$LIBS/sasl2"

echo "==> Verify no Homebrew paths remain:"
for tool in mbsync notmuch bogofilter; do
  otool -L "$HELPERS/$tool" | grep -E "/opt/homebrew|/usr/local" && {
    echo "!! $tool still references a system path" >&2; exit 1; } || true
done
echo "==> Helpers staged in $HELPERS"
