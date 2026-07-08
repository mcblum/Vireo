#!/usr/bin/env bash
# Compile the vendored cyrus-sasl-xoauth2 plugin (see README.md) into a SASL
# plugin dylib the system libsasl2 can load via SASL_PATH.
#
# Usage: build-plugin.sh <output-dir>     → <output-dir>/libxoauth2.2.so
#
# Incremental: skips the compile when the output is newer than every source.
set -euo pipefail

OUT_DIR="${1:?usage: build-plugin.sh <output-dir>}"
SRC_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
OUT="$OUT_DIR/libxoauth2.2.so"

# Client side only — Vireo never runs a SASL server. (xoauth2_init.c still
# references the server entry point, so its source stays in the compile.)
SOURCES=("$SRC_DIR"/xoauth2_client.c "$SRC_DIR"/xoauth2_init.c \
         "$SRC_DIR"/xoauth2_str.c "$SRC_DIR"/xoauth2_server.c)

if [ -f "$OUT" ]; then
  newer=0
  for s in "${SOURCES[@]}" "$SRC_DIR/xoauth2_plugin.h"; do
    [ "$s" -nt "$OUT" ] && newer=1
  done
  [ "$newer" = 0 ] && exit 0
fi

mkdir -p "$OUT_DIR"
SDK="$(xcrun --show-sdk-path --sdk macosx)"
# arm64-only for now, matching the Homebrew-copied helpers (see build-helpers.sh TODO).
xcrun clang -dynamiclib -O2 -arch arm64 -isysroot "$SDK" -lsasl2 -w \
  -o "$OUT" "${SOURCES[@]}"
echo "==> SASL xoauth2 plugin: $OUT"
