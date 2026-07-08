#!/usr/bin/env bash
# Build the distributable .dmg with an /Applications drop target.
# See Packaging/README.md.
#
# Usage: ./make-dmg.sh Vireo.app [version]
set -euo pipefail

APP="${1:?usage: make-dmg.sh Vireo.app [version]}"
VERSION="${2:-0.0.1}"
OUT="Vireo-$VERSION.dmg"

command -v create-dmg >/dev/null || brew install create-dmg

create-dmg \
  --volname "Vireo" \
  --window-size 540 380 \
  --icon-size 110 \
  --icon "Vireo.app" 150 190 \
  --app-drop-link 390 190 \
  --hdiutil-quiet \
  "$OUT" "$APP"

echo "==> Built $OUT (drag-to-Applications layout)"
