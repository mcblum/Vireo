#!/usr/bin/env bash
# Vireo in-app self-smoke — build the app, launch it with `--smoke`, and let it
# introspect its own menu bar / windows / Settings panes, print [smoke] PASS/FAIL
# lines, and exit (0 = all pass). See SmokeTest.swift and TESTING.md.
#
# Unlike scripts/ui-smoke.sh (XCUITest — steals the desktop, explicit-run-only),
# this is the CI-SAFE everyday layer: no UI automation, no TCC prompts, no focus
# theft. It catches the "a menu item / Settings tab silently stopped rendering"
# regression class in ~2s.
#
# ISOLATION: launches with VIREO_DATA_DIR at a throwaway temp dir — the real
# mail/config is never touched, and --smoke never syncs accounts anyway.
set -euo pipefail

REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$REPO"

xcodegen generate >/dev/null
# CI runners don't have the "Vireo Dev" signing identity — VIREO_ADHOC_SIGN=1
# builds with ad-hoc signing instead (same override CONTRIBUTING.md documents).
SIGN_ARGS=()
[ -n "${VIREO_ADHOC_SIGN:-}" ] && SIGN_ARGS=('CODE_SIGN_IDENTITY=-')
xcodebuild -project Vireo.xcodeproj -scheme Vireo -configuration Debug \
  -derivedDataPath build/dd -clonedSourcePackagesDirPath build/spm \
  ${SIGN_ARGS[@]+"${SIGN_ARGS[@]}"} build \
  2>&1 | grep -iE "error:|BUILD SUCCEEDED|BUILD FAILED" | tail -3

BIN="build/dd/Build/Products/Debug/Vireo.app/Contents/MacOS/Vireo"
[ -x "$BIN" ] || { echo "!! build produced no runnable binary"; exit 1; }

TMPD="$(mktemp -d)"
trap 'rm -rf "$TMPD"' EXIT

# Run the Mach-O directly (not `open`) so we get a fresh process instead of
# focusing an already-running Vireo. Hard cap in case something wedges launch.
# --demo-update-pill stages a fake ready-update so the smoke can assert the
# sidebar update pill actually renders (the UI that historically never showed).
# Clear crash history first: smoke ends in exit() (or the kill -9 below), which
# macOS records as abnormal termination — after a couple of runs every launch
# blocks on the "reopen windows?" crash-history modal BEFORE
# applicationDidFinishLaunching, so no window appears and the smoke fails/hangs.
# (-ApplePersistenceIgnoreState YES was tried instead and is WORSE: with it set,
# NSApp.windows reports the main window as not-visible in-process for >4s in
# both configs, failing the "main window visible" check even on good builds.)
rm -rf "$HOME/Library/Saved Application State/io.nationalmachine.vireo.savedState"
set +e
VIREO_DATA_DIR="$TMPD" "$BIN" --smoke --demo-update-pill > "$TMPD/out.txt" 2>&1 &
PID=$!
for _ in $(seq 1 25); do kill -0 "$PID" 2>/dev/null || break; sleep 1; done
kill -9 "$PID" 2>/dev/null
set -e

grep "\[smoke\]" "$TMPD/out.txt" || { echo "!! no [smoke] output — app didn't reach the self-test"; cat "$TMPD/out.txt"; exit 1; }
if grep -q "\[smoke\] ALL PASS" "$TMPD/out.txt"; then
  echo "✔ self-smoke passed"
else
  echo "✖ self-smoke FAILED"; exit 1
fi
