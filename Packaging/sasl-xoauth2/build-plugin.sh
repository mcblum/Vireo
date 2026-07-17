#!/usr/bin/env bash
# Compile the vendored cyrus-sasl-xoauth2 plugin (see README.md) into a SASL
# plugin dylib the system libsasl2 can load via SASL_PATH.
#
# Usage: build-plugin.sh <output-dir>     → <output-dir>/libxoauth2.2.so
set -euo pipefail

OUT_DIR="${1:?usage: build-plugin.sh <output-dir>}"
SRC_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
OUT="$OUT_DIR/libxoauth2.2.so"

# Client side only — Vireo never runs a SASL server. (xoauth2_init.c still
# references the server entry point, so its source stays in the compile.)
SOURCES=("$SRC_DIR"/xoauth2_client.c "$SRC_DIR"/xoauth2_init.c \
         "$SRC_DIR"/xoauth2_str.c "$SRC_DIR"/xoauth2_server.c)

mkdir -p "$OUT_DIR"
SDK="$(xcrun --show-sdk-path --sdk macosx)"
# -mmacos-version-min: the plugin must run on every OS the app claims
# (LSMinimumSystemVersion), not just the build Mac — see build-tools-src.sh.
# Four files: always compile; an incremental skip once kept a stale minos-26 build.
xcrun clang -dynamiclib -O2 -arch arm64 -isysroot "$SDK" \
  -mmacos-version-min="${VIREO_DEPLOYMENT_TARGET:-14.0}" -lsasl2 -w \
  -o "$OUT" "${SOURCES[@]}"
echo "==> SASL xoauth2 plugin: $OUT"
