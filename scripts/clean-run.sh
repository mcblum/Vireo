#!/usr/bin/env bash
# Launch Vireo as a FRESH INSTALL — for eyeballing onboarding (the setup wizard)
# and any other first-run UI. Builds the real Xcode Debug app (full WKWebView
# reader, unlike dev-run.sh's swiftc bundle) and launches it against a throwaway
# VIREO_DATA_DIR, so it has no accounts → the onboarding overlay shows.
#
# Safe alongside your installed Vireo: the SingleInstanceLock is per mail store,
# and a fresh data dir is its own store — this never touches your real mail,
# config, or the running app.
#
#   scripts/clean-run.sh              # fresh state every launch (default)
#   VIREO_CLEAN_DIR=~/vireo-fresh scripts/clean-run.sh --keep   # reuse/inspect a dir
#
# Flags:
#   --keep   don't wipe VIREO_CLEAN_DIR first (resume the last clean session)
#
# NOTE: to see the SIDEBAR UPDATE PILL you need an instance that's PAST onboarding
# (the pill lives in the sidebar, which a fresh no-accounts launch hides behind the
# onboarding overlay). Quit your installed Vireo, then run the built Debug binary
# against your REAL data with the demo flag:
#   build/dd/Build/Products/Debug/Vireo.app/Contents/MacOS/Vireo --demo-update-pill
set -euo pipefail

REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$REPO"

KEEP=0
APP_ARGS=()
while [ $# -gt 0 ]; do
  case "$1" in
    --keep) KEEP=1; shift ;;
    --) shift; APP_ARGS+=("$@"); break ;;
    *) APP_ARGS+=("$1"); shift ;;
  esac
done

DATA_DIR="${VIREO_CLEAN_DIR:-$(mktemp -d -t vireo-clean)}"
if [ "$KEEP" -eq 0 ]; then
  rm -rf "$DATA_DIR"
fi
mkdir -p "$DATA_DIR"

echo "==> Generating project + building Debug (Xcode)"
xcodegen generate >/dev/null
xcodebuild -project Vireo.xcodeproj -scheme Vireo -configuration Debug \
  -derivedDataPath build/dd -clonedSourcePackagesDirPath build/spm build \
  2>&1 | grep -iE "error:|BUILD SUCCEEDED|BUILD FAILED" | tail -5

BIN="build/dd/Build/Products/Debug/Vireo.app/Contents/MacOS/Vireo"
[ -x "$BIN" ] || { echo "!! build produced no runnable binary"; exit 1; }

echo "==> Launching a FRESH install"
echo "    data dir : $DATA_DIR"
echo "    (quit the app to end; the dir persists so you can inspect config.json)"
# Run the Mach-O directly (not `open`) so the env var is inherited and we get a
# NEW process instead of focusing the installed Vireo.
exec env VIREO_DATA_DIR="$DATA_DIR" "$BIN" "${APP_ARGS[@]}"
