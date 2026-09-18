#!/usr/bin/env bash
# Vireo demo environment — a believable, fully FAKE mail store for screen
# recordings (product demos, the Google OAuth video) with zero real mail.
#
#   scripts/demo-env.sh            start (create + seed on first run), launch demo Vireo
#   scripts/demo-env.sh stop       quit the demo Vireo, stop (not remove) the IMAP fixture
#   scripts/demo-env.sh reset      tear everything down and rebuild from scratch
#   scripts/demo-env.sh status     what's running
#
# VIREO_DEMO_SKIP_REAL=1 seeds a fully synthetic corpus (no real newsletters
# ported in) — use it for anything that will be published.
#
# How it works: a demo Dovecot (Docker, localhost-only, plaintext — the same
# fixture image/config as scripts/integration-test.sh) is seeded with a
# generated corpus for persona "Sam Finch" (two accounts, nests, flocks,
# starred school mail — see demo-env-seed.py). The INSTALLED Vireo.app is then
# launched with VIREO_DATA_DIR pointing at ~/VireoDemo, so it runs a REAL
# sync/IDLE loop against the fixture while your real store stays untouched
# (the instance lock is per data dir — both copies can run at once).
#
# Caveats (all cosmetic, worth knowing before recording):
#   - UserDefaults are per-bundle, so sidebar layout / folder-order tweaks
#     made in the demo bleed into the real app and vice versa.
#   - SMTP points at a dead port: composing works, actually SENDING fails.
#   - Quit the REAL Vireo while recording if its notifications might pop.
set -euo pipefail

REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
DEMO_DIR="${VIREO_DEMO_DIR:-$HOME/VireoDemo}"
APP="/Applications/Vireo.app"
HELPERS="$APP/Contents/Helpers"
BIN="$APP/Contents/MacOS/Vireo"
FIXTURE="$REPO/scripts/imap-fixture"
IMAGE="dovecot/dovecot:2.3-latest"
NAME="vireo-demo-imap"
PORT="${VIREO_DEMO_PORT:-11143}"
MARKER="--demo-profile"   # inert app arg; used only to find/kill the demo process

DEMO_PASSWORD="vireo-demo"
USERS=("sam@vireodemo.com" "hello@littlewing.studio")

nm() { NOTMUCH_CONFIG="$DEMO_DIR/notmuch-config" "$HELPERS/notmuch" "$@"; }

kill_demo_app() { pkill -f -- "$MARKER" 2>/dev/null || true; }

wait_for_imap() {
  for i in $(seq 1 60); do
    if python3 - "$PORT" <<'EOF' 2>/dev/null; then return 0; fi
import socket, sys
s = socket.create_connection(("127.0.0.1", int(sys.argv[1])), timeout=1)
ok = b"OK" in s.recv(128); s.close(); sys.exit(0 if ok else 1)
EOF
    sleep 0.5
  done
  echo "error: demo IMAP fixture never answered on :$PORT" >&2
  docker logs "$NAME" >&2 || true
  return 1
}

start_fixture() {
  if docker ps --format '{{.Names}}' | grep -qx "$NAME"; then
    return 0
  fi
  if docker ps -a --format '{{.Names}}' | grep -qx "$NAME"; then
    docker start "$NAME" >/dev/null
    return 0
  fi
  # Fresh container. Dovecot's config demands an ssl cert — reuse/generate the
  # integration fixture's self-signed pair (we only ever connect plaintext).
  if [[ ! -f "$FIXTURE/ssl/cert.pem" ]]; then
    mkdir -p "$FIXTURE/ssl"
    openssl req -x509 -newkey rsa:2048 -sha256 -days 3650 -nodes \
      -keyout "$FIXTURE/ssl/key.pem" -out "$FIXTURE/ssl/cert.pem" \
      -subj "/CN=localhost" 2>/dev/null
    chmod 600 "$FIXTURE/ssl/key.pem"
  fi
  mkdir -p "$DEMO_DIR/fixture"
  : > "$DEMO_DIR/fixture/users"
  for u in "${USERS[@]}"; do
    echo "$u:{PLAIN}$DEMO_PASSWORD:1000:1000::/srv/mail/$u" >> "$DEMO_DIR/fixture/users"
  done
  echo "▶ starting demo IMAP fixture on 127.0.0.1:$PORT"
  docker run -d --name "$NAME" \
    -p "127.0.0.1:$PORT:143" \
    -v "$FIXTURE/dovecot.conf:/etc/dovecot/dovecot.conf:ro" \
    -v "$DEMO_DIR/fixture/users:/etc/dovecot/users:ro" \
    -v "$FIXTURE/ssl:/etc/dovecot/ssl:ro" \
    "$IMAGE" >/dev/null
}

cmd_start() {
  [[ -x "$BIN" ]] || { echo "error: $APP not found" >&2; exit 1; }
  command -v docker >/dev/null || { echo "error: docker not found (Docker Desktop / OrbStack)" >&2; exit 1; }
  docker info >/dev/null 2>&1 || { echo "error: docker daemon not running" >&2; exit 1; }

  if [[ -f "$DEMO_DIR/.seeded" ]] && ! docker ps -a --format '{{.Names}}' | grep -qx "$NAME"; then
    echo "error: demo store exists but its IMAP container is gone — run: $0 reset" >&2
    exit 1
  fi

  start_fixture
  wait_for_imap

  if [[ ! -f "$DEMO_DIR/.seeded" ]]; then
    # VIREO_DEMO_SKIP_REAL=1 keeps the corpus 100% synthetic. REQUIRED for the
    # README screenshots: the default run ports sanitized real newsletters out
    # of the maintainer's live store, and sanitized is not the same as public
    # (see docs/screenshots/README.md).
    seed_args=()
    if [[ "${VIREO_DEMO_SKIP_REAL:-0}" = "1" ]]; then
      seed_args+=(--skip-real)
      echo "▶ seeding demo corpus (fake accounts only — VIREO_DEMO_SKIP_REAL=1)"
    else
      echo "▶ seeding demo corpus (fake accounts + sanitized real newsletters)"
    fi
    python3 "$REPO/scripts/demo-env-seed.py" --demo-dir "$DEMO_DIR" --port "$PORT" --helpers "$HELPERS" "${seed_args[@]}"
    echo "▶ first sync (bundled mbsync)"
    "$HELPERS/mbsync" -c "$DEMO_DIR/mbsyncrc" -a
    echo "▶ indexing + tagging (bundled notmuch)"
    nm new --quiet
    nm tag --batch --input="$DEMO_DIR/tags.batch"
    touch "$DEMO_DIR/.seeded"
  fi

  # Demo account passwords, pre-authorized for the app so sync never prompts.
  # Only ADD missing items: updating an existing item's ACL (-U) blocks on a
  # keychain authorization dialog, which hangs a scripted run.
  for u in "${USERS[@]}"; do
    if ! security find-generic-password -a "$u" -s "Vireo" >/dev/null 2>&1; then
      security add-generic-password -a "$u" -s "Vireo" -w "$DEMO_PASSWORD" \
        -T "$BIN" -T "$APP" >/dev/null 2>&1 || true
    fi
  done

  kill_demo_app
  echo "▶ launching demo Vireo (data dir: $DEMO_DIR)"
  VIREO_DATA_DIR="$DEMO_DIR" "$BIN" "$MARKER" >/dev/null 2>&1 &
  disown
  cat <<EOF

Demo Vireo is up — persona "Sam Finch", accounts sam@vireodemo.com +
hello@littlewing.studio, nests (School / Family / Book Club), all flocks
populated, school mail pre-starred by the "Star school mail" workflow.

Recording notes:
  - Your REAL Vireo can stay running (separate store), but quit it if its
    notification banners might photobomb the take.
  - Don't press Send in the demo (SMTP is a dead port) — compose freely.
  - Stop with:  scripts/demo-env.sh stop      Rebuild with:  scripts/demo-env.sh reset
EOF
}

cmd_stop() {
  kill_demo_app
  docker stop "$NAME" >/dev/null 2>&1 || true
  echo "demo Vireo quit; fixture container stopped (mail preserved — 'start' resumes)"
}

cmd_reset() {
  kill_demo_app
  docker rm -f "$NAME" >/dev/null 2>&1 || true
  rm -rf "$DEMO_DIR"
  echo "demo store wiped"
  cmd_start
}

cmd_status() {
  docker ps --filter "name=$NAME" --format 'fixture: {{.Names}} ({{.Status}})' | grep . \
    || echo "fixture: not running"
  pgrep -f -- "$MARKER" >/dev/null && echo "demo Vireo: running" || echo "demo Vireo: not running"
  [[ -f "$DEMO_DIR/.seeded" ]] && echo "store: seeded at $DEMO_DIR ($(nm count '*' 2>/dev/null || echo '?') messages)" \
    || echo "store: not seeded"
}

case "${1:-start}" in
  start)  cmd_start ;;
  stop)   cmd_stop ;;
  reset)  cmd_reset ;;
  status) cmd_status ;;
  *) echo "usage: $0 [start|stop|reset|status]" >&2; exit 1 ;;
esac
