#!/usr/bin/env bash
# DR restore, live and clickable — set up a disaster and watch Vireo recover it.
#
#   scripts/dr-demo.sh [count]     default 3000
#
# What you get: a real Vireo (dev build) running against a THROWAWAY profile
# whose <count> messages all sit in Purgatory, wired to a local Dovecot the
# messages are missing from. You click restore; Vireo hardlinks them back,
# shows the footer progress bar, and the next sync uploads every one to the
# server. Your real Vireo and real mail store are untouched (isolated
# VIREO_DATA_DIR profile — config, maildir, notmuch DB, logs, lock all live
# under /private/tmp/vireo-dr-demo).
#
# Try it:
#   1. Click the "Purgatory" nest in the sidebar.
#   2. Select all (⌘A) → right-click → Restore to Inbox.
#   3. Watch the footer: "Restoring N of M · Stop".
#   4. Hit ↻ (or wait for auto-sync) — Push New uploads everything to Dovecot.
#   5. Verify server-side:
#        VIREO_FIXTURE_PORT=10143 python3 scripts/imap-fixture/imapctl.py count-id INBOX dr-
#
# Cleanup when done: quit the demo Vireo (⌘Q), then
#   docker rm -f vireo-imap-fixture && rm -rf /private/tmp/vireo-dr-demo
# Re-run this script any time — it resets everything first.
set -euo pipefail

REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
COUNT="${1:-3000}"
DEMO_DIR="/private/tmp/vireo-dr-demo"   # fixed path so re-runs reset cleanly
APP="$REPO/build/dd/Build/Products/Debug/Vireo.app"

cd "$REPO"

# ── Reset any previous demo ─────────────────────────────────────────────────
if [[ -f "$DEMO_DIR/demo.pid" ]]; then
  kill "$(cat "$DEMO_DIR/demo.pid")" 2>/dev/null || true
  sleep 1
fi
rm -rf "$DEMO_DIR"
mkdir -p "$DEMO_DIR"

# ── Dovecot fixture (fresh container, seeded) ───────────────────────────────
echo "▶ starting the Dovecot fixture"
./scripts/integration-test.sh --server

# ── Test build (hosts the prep phase) ───────────────────────────────────────
# The PlugIns check matters: a previous demo instance's Sparkle on-quit
# update can replace the dev build with the RELEASE app (no test bundle),
# which fails the prep phase with a confusing "bundle instance" error.
if [[ ! -d "$APP/Contents/PlugIns/VireoTests.xctest" ]]; then
  echo "▶ test build missing or overwritten — rebuilding"
  xcodegen generate >/dev/null
  xcodebuild -project Vireo.xcodeproj -scheme Vireo -derivedDataPath build/dd \
    build-for-testing 2>&1 | tail -1
fi

# ── Build the disaster: corpus → vault → wipe → Purgatory + demo profile ────
echo "▶ preparing $COUNT purgatoried messages (takes ~a minute at 3k)"
TEST_RUNNER_VIREO_DR_REHEARSAL=1 \
TEST_RUNNER_VIREO_DR_REHEARSAL_PHASE=demo \
TEST_RUNNER_VIREO_DR_REHEARSAL_DIR="$DEMO_DIR" \
TEST_RUNNER_VIREO_DR_REHEARSAL_COUNT="$COUNT" \
xcodebuild -project Vireo.xcodeproj -scheme Vireo -derivedDataPath build/dd \
  test-without-building \
  -only-testing:VireoTests/DRRestoreRehearsalTests/test_demoPrep_buildsPurgatoriedProfile_pointedAtTheFixture \
  2>&1 | grep -E "dr-rehearsal|Test Case.*(passed|failed)" || true

if [[ ! -f "$DEMO_DIR/config.json" ]]; then
  echo "✗ demo prep did not produce a profile — see xcodebuild output above" >&2
  exit 1
fi

# ── Launch the demo Vireo against the throwaway profile ─────────────────────
# Argument-domain defaults keep Sparkle quiet for THIS process only: the demo
# copy must never stage/install an update over the dev build it's running
# from (Sparkle state is per bundle id — VIREO_DATA_DIR doesn't isolate it).
echo "▶ launching Vireo against the demo profile"
VIREO_DATA_DIR="$DEMO_DIR" "$APP/Contents/MacOS/Vireo" \
  -SUEnableAutomaticChecks NO -SUAutomaticallyUpdate NO >/dev/null 2>&1 &
echo $! > "$DEMO_DIR/demo.pid"

cat <<EOF

✔ demo is up — a separate Vireo window is opening (your real Vireo is untouched)

   $COUNT messages are waiting in the Purgatory nest, and the local Dovecot
   server has none of them. To watch the recovery:

     1. Click "Purgatory" in the sidebar
     2. ⌘A → right-click → Restore to Inbox
     3. Watch the footer bar (Stop works — quit works too; both resume)
     4. Hit ↻ — every message uploads to the server

   Server-side check:
     VIREO_FIXTURE_PORT=10143 python3 scripts/imap-fixture/imapctl.py count-id INBOX dr-

   Demo log: $DEMO_DIR/vireo.log
   Cleanup:  quit the demo Vireo, then:
     docker rm -f vireo-imap-fixture && rm -rf $DEMO_DIR

EOF
