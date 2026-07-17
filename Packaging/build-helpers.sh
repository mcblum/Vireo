#!/usr/bin/env bash
# Stage the bundled CLI helpers (mbsync, notmuch, bogofilter) + their dylibs into an app
# bundle so the shipped Vireo needs no Homebrew. See Packaging/README.md.
#
# Sources the binaries from the FROM-SOURCE prefix built by build-tools-src.sh —
# NOT from Homebrew. Homebrew binaries target the build machine's OS; that once
# shipped minos=26.0 helpers inside a "macOS 14+" app, and on macOS 15 xapian
# jumped through a NULL libc++ symbol on every range-bearing notmuch query
# (the 2026-07-16 crash storm on Kess's machine).
#
# Usage: ./build-helpers.sh path/to/Vireo.app
set -euo pipefail

APP="${1:?usage: build-helpers.sh Vireo.app}"
HELPERS="$APP/Contents/Helpers"
LIBS="$APP/Contents/libs"
DEPLOYMENT_TARGET="${VIREO_DEPLOYMENT_TARGET:-14.0}"
PREFIX="${VIREO_TOOLS_PREFIX:-$HOME/Code/Vireo/.tools/prefix}"
mkdir -p "$HELPERS" "$LIBS"

command -v dylibbundler >/dev/null || brew install dylibbundler

for tool in mbsync notmuch bogofilter; do
  [ -x "$PREFIX/bin/$tool" ] || {
    echo "!! $tool missing from $PREFIX — run: bash Packaging/build-tools-src.sh" >&2; exit 1; }
done
for tool in mbsync notmuch bogofilter; do
  cp "$PREFIX/bin/$tool" "$HELPERS/$tool"
done

# Vendor + relink every non-system dependency to @executable_path/../libs.
for tool in mbsync notmuch bogofilter; do
  dylibbundler -of -cd -b \
    -x "$HELPERS/$tool" \
    -d "$LIBS" \
    -p "@executable_path/../libs/"
done

# SASL XOAUTH2 plugin for Gmail OAuth sync — loaded by the system libsasl2 via
# SASL_PATH (see Packaging/sasl-xoauth2/README.md). Built from vendored source.
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
VIREO_DEPLOYMENT_TARGET="$DEPLOYMENT_TARGET" bash "$SCRIPT_DIR/sasl-xoauth2/build-plugin.sh" "$LIBS/sasl2"

echo "==> Verify no build-prefix or Homebrew paths remain:"
for tool in mbsync notmuch bogofilter; do
  otool -L "$HELPERS/$tool" | grep -E "/opt/homebrew|/usr/local|$PREFIX" && {
    echo "!! $tool still references a build-machine path" >&2; exit 1; } || true
done

# Belt to the make-release preflight's suspenders: refuse to stage any binary
# built for an OS newer than the app supports.
echo "==> Verify minos <= $DEPLOYMENT_TARGET on every staged binary:"
BAD=0
while IFS= read -r -d '' BIN; do
  file -b "$BIN" | grep -q Mach-O || continue
  MINOS="$(otool -l "$BIN" 2>/dev/null | awk '/LC_BUILD_VERSION/{f=1} f && /minos/{print $2; exit}')"
  [ -z "$MINOS" ] && continue
  if [ "$(printf '%s\n' "$MINOS" "$DEPLOYMENT_TARGET" | sort -V | tail -1)" != "$DEPLOYMENT_TARGET" ]; then
    echo "!! $BIN has minos $MINOS > $DEPLOYMENT_TARGET" >&2; BAD=1
  fi
done < <(find "$HELPERS" "$LIBS" -type f -print0)
[ "$BAD" = 0 ] || exit 1
echo "==> Helpers staged in $HELPERS (minos <= $DEPLOYMENT_TARGET)"
