#!/usr/bin/env bash
# Vireo IMAP integration-test harness — single entrypoint.
#
#   scripts/integration-test.sh            start Dovecot (docker) → seed → run tests → tear down
#   scripts/integration-test.sh --server   start + seed only, leave running (Ctrl-C to stop);
#                                          useful for running individual tests from Xcode with
#                                          VIREO_IMAP_FIXTURE=1 in the scheme environment.
#
# Prereqs: Docker (Desktop/OrbStack), python3, and — for the sync-loop tests —
# mbsync + notmuch (brew install isync notmuch; the app's BundledTools falls
# back to Homebrew paths when running unbundled). See TESTING.md.
set -euo pipefail

REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
FIXTURE="$REPO/scripts/imap-fixture"
IMAGE="dovecot/dovecot:2.3-latest"
NAME="vireo-imap-fixture"
PLAIN_PORT="${VIREO_FIXTURE_PORT:-10143}"
TLS_PORT="${VIREO_FIXTURE_TLS_PORT:-10993}"

command -v docker >/dev/null || { echo "error: docker not found — install Docker Desktop or OrbStack" >&2; exit 1; }
docker info >/dev/null 2>&1 || { echo "error: docker daemon not running" >&2; exit 1; }
command -v python3 >/dev/null || { echo "error: python3 not found" >&2; exit 1; }

# Self-signed cert for the :10993 IMAPS listener (gitignored; generated once).
if [[ ! -f "$FIXTURE/ssl/cert.pem" ]]; then
  mkdir -p "$FIXTURE/ssl"
  openssl req -x509 -newkey rsa:2048 -sha256 -days 3650 -nodes \
    -keyout "$FIXTURE/ssl/key.pem" -out "$FIXTURE/ssl/cert.pem" \
    -subj "/CN=localhost" \
    -addext "subjectAltName=DNS:localhost,IP:127.0.0.1" 2>/dev/null \
  || openssl req -x509 -newkey rsa:2048 -sha256 -days 3650 -nodes \
    -keyout "$FIXTURE/ssl/key.pem" -out "$FIXTURE/ssl/cert.pem" \
    -subj "/CN=localhost"
  chmod 600 "$FIXTURE/ssl/key.pem"
fi

teardown() { docker rm -f "$NAME" >/dev/null 2>&1 || true; }
trap teardown EXIT

teardown   # clear any leftover container from an aborted run
echo "▶ starting Dovecot fixture ($IMAGE) on :$PLAIN_PORT (plain) / :$TLS_PORT (imaps)"
docker run -d --name "$NAME" \
  -p "127.0.0.1:$PLAIN_PORT:143" -p "127.0.0.1:$TLS_PORT:993" \
  -v "$FIXTURE/dovecot.conf:/etc/dovecot/dovecot.conf:ro" \
  -v "$FIXTURE/users:/etc/dovecot/users:ro" \
  -v "$FIXTURE/ssl:/etc/dovecot/ssl:ro" \
  "$IMAGE" >/dev/null

echo "▶ waiting for IMAP greeting"
for i in $(seq 1 60); do
  if VIREO_FIXTURE_PORT="$PLAIN_PORT" python3 "$FIXTURE/imapctl.py" ping >/dev/null 2>&1; then
    break
  fi
  [[ "$i" == 60 ]] && { echo "error: fixture never came up; docker logs $NAME:" >&2; docker logs "$NAME" >&2; exit 1; }
  sleep 0.5
done

echo "▶ seeding fixture corpus"
VIREO_FIXTURE_PORT="$PLAIN_PORT" python3 "$FIXTURE/imapctl.py" seed

if [[ "${1:-}" == "--server" ]]; then
  echo "fixture running — user vireo / vireopass on 127.0.0.1:$PLAIN_PORT (Ctrl-C to stop)"
  trap - EXIT
  echo "stop with: docker rm -f $NAME"
  exit 0
fi

echo "▶ running test suite (integration tests enabled)"
cd "$REPO"
xcodegen generate >/dev/null
TEST_RUNNER_VIREO_IMAP_FIXTURE=1 \
TEST_RUNNER_VIREO_FIXTURE_PORT="$PLAIN_PORT" \
xcodebuild -project Vireo.xcodeproj -scheme Vireo -configuration Debug \
  -derivedDataPath build/dd -clonedSourcePackagesDirPath build/spm \
  -destination 'platform=macOS' test
echo "✔ integration suite passed"
