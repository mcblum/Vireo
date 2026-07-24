#!/usr/bin/env bash
# DR crash rehearsal — kill -9 a bulk Purgatory restore mid-job, then prove a
# fresh process resumes it to a perfect finish (BACKUPS.md §2.4's "safe to
# quit mid-way", tested against a REAL crash, not a polite Stop).
#
#   scripts/dr-crash-rehearsal.sh [count]     default 10000
#
# Phase 1 (setup): a test process generates <count> messages, vaults them,
#   wipes the "server", sweeps them into Purgatory, and starts the chunked
#   restore. This script watches the pinned fixture dir for restore progress
#   and kill -9's the TEST HOST (never a real Vireo — matched by the
#   build/dd DerivedData path) mid-job.
# Phase 2 (resume): a fresh test process inherits the pinned dir, runs
#   resumePendingRestore() — the app's launch path — and asserts every
#   message restored, zero duplicates, queue drained.
#
# Requires a test build in build/dd (the script makes one if missing).
set -euo pipefail

REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
COUNT="${1:-10000}"
# /private/tmp, not /tmp: the symlink would defeat the test fixture's
# maildir-prefix checks (the test also realpaths defensively, but hand it a
# resolved path to begin with).
PIN_DIR="$(mktemp -d /private/tmp/vireo-dr-crash.XXXXXX)"
DB="$PIN_DIR/dr-rehearsal.sqlite"
NEW_DIR="$PIN_DIR/Mail/acct/INBOX/new"
TEST_HOST_PATTERN="build/dd/Build/Products/Debug/Vireo.app/Contents/MacOS/Vireo"
SETUP_LOG="$PIN_DIR/setup.log"

cleanup() {
  # Reap our own children first — an early exit must never orphan an
  # xcodebuild still writing into the dir we're about to delete.
  [[ -n "${XCODEBUILD_PID:-}" ]] && kill "$XCODEBUILD_PID" 2>/dev/null || true
  pkill -9 -f "$TEST_HOST_PATTERN" 2>/dev/null || true
  rm -rf "$PIN_DIR"
}
trap cleanup EXIT

# Status-proof under `set -euo pipefail`: find exits nonzero while the dir
# doesn't exist yet, but wc has already printed 0 — force the pipeline green.
count_new_files() { find "$NEW_DIR" -type f 2>/dev/null | wc -l | tr -d ' ' || true; }

cd "$REPO"
echo "▶ pinned fixture dir: $PIN_DIR (count=$COUNT)"

if [[ ! -d "build/dd/Build/Products/Debug/Vireo.app" ]]; then
  echo "▶ no test build found — building"
  xcodegen generate >/dev/null
  xcodebuild -project Vireo.xcodeproj -scheme Vireo -derivedDataPath build/dd \
    build-for-testing 2>&1 | tail -1
fi

# ── Phase 1: setup, killed mid-restore ──────────────────────────────────────
echo "▶ phase 1: corpus + restore (will be killed mid-job)"
TEST_RUNNER_VIREO_DR_REHEARSAL=1 \
TEST_RUNNER_VIREO_DR_REHEARSAL_PHASE=setup \
TEST_RUNNER_VIREO_DR_REHEARSAL_DIR="$PIN_DIR" \
TEST_RUNNER_VIREO_DR_REHEARSAL_COUNT="$COUNT" \
xcodebuild -project Vireo.xcodeproj -scheme Vireo -derivedDataPath build/dd \
  test-without-building \
  -only-testing:VireoTests/DRRestoreRehearsalTests/test_crashRehearsal_setup_buildsCorpus_andRestoresUntilKilled \
  >"$SETUP_LOG" 2>&1 &
XCODEBUILD_PID=$!

# Wait for the restore to actually start (files appearing in INBOX/new), then
# let it get a few chunks deep and kill the test host — hard.
echo "▶ waiting for restore to start"
KILLED=0
for i in $(seq 1 1200); do   # up to 10 min for the corpus build
  if ! kill -0 "$XCODEBUILD_PID" 2>/dev/null; then
    break   # setup exited on its own — killed too late (checked below)
  fi
  FILES=$(count_new_files)
  if [[ "$FILES" -gt $((COUNT / 5)) ]]; then
    HOST_PID=$(pgrep -f "$TEST_HOST_PATTERN" | head -1 || true)
    if [[ -n "$HOST_PID" ]]; then
      echo "▶ restore is $FILES/$COUNT files in — kill -9 $HOST_PID"
      kill -9 "$HOST_PID"
      KILLED=1
      break
    fi
  fi
  sleep 0.5
done
wait "$XCODEBUILD_PID" 2>/dev/null || true   # xcodebuild exits nonzero after the kill — expected

if [[ "$KILLED" != 1 ]]; then
  echo "✗ never killed the test host — did setup fail before restoring?" >&2
  tail -20 "$SETUP_LOG" >&2
  exit 1
fi
if grep -q "SETUP-SURVIVED" "$SETUP_LOG"; then
  echo "✗ setup ran to completion before the kill landed — rehearsal is vacuous; lower the kill threshold or raise count" >&2
  exit 1
fi

# The kill must have left real work behind, or the resume proves nothing.
PENDING=$(sqlite3 "$DB" "SELECT COUNT(*) FROM restore_queue WHERE failed = 0;" 2>/dev/null || echo 0)
LINKED=$(count_new_files)
echo "▶ killed mid-job: $LINKED files hardlinked, $PENDING still queued"
if [[ "$PENDING" -eq 0 ]]; then
  echo "✗ queue empty at kill time — killed too late; rehearsal is vacuous" >&2
  exit 1
fi

# ── Phase 2: fresh process resumes ──────────────────────────────────────────
echo "▶ phase 2: resume in a fresh process"
TEST_RUNNER_VIREO_DR_REHEARSAL=1 \
TEST_RUNNER_VIREO_DR_REHEARSAL_PHASE=resume \
TEST_RUNNER_VIREO_DR_REHEARSAL_DIR="$PIN_DIR" \
TEST_RUNNER_VIREO_DR_REHEARSAL_COUNT="$COUNT" \
xcodebuild -project Vireo.xcodeproj -scheme Vireo -derivedDataPath build/dd \
  test-without-building \
  -only-testing:VireoTests/DRRestoreRehearsalTests/test_crashRehearsal_resume_finishesInterruptedJob_noDuplicates \
  2>&1 | grep -E "dr-rehearsal|Test Case.*(passed|failed)|error:" || true

FINAL=$(count_new_files)
REMAINING=$(sqlite3 "$DB" "SELECT COUNT(*) FROM restore_queue;" 2>/dev/null || echo "?")
echo "▶ final: $FINAL/$COUNT files, $REMAINING rows left in queue"
if [[ "$FINAL" != "$COUNT" || "$REMAINING" != 0 ]]; then
  echo "✗ crash rehearsal FAILED" >&2
  exit 1
fi
echo "✔ crash rehearsal passed — kill -9 mid-restore, clean resume, zero duplicates"
