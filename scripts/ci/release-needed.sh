#!/usr/bin/env bash
# Decide whether the tree in front of us is a release, and say so in one line.
#
#   scripts/ci/release-needed.sh [dotenv-out]
#
# Exit 0  → release needed (the build number beats what the appcast serves)
# Exit 10 → nothing to release (an ordinary merge that didn't bump the version)
# Exit 1  → cannot tell (malformed project.yml, feed unreachable) — never guess
#
# The published appcast is the source of truth for "has this shipped?", not git
# tags: Sparkle reads the appcast, the repo carries no v* tags, and a tag can be
# force-pushed away while a shipped version can never be unshipped. It is also
# the exact comparison make-release.sh makes before packaging — hoisted here so
# it decides whether to START a release rather than aborting one 20 minutes in
# (0.0.75 burned a full notarization pass learning that).
set -uo pipefail
cd "$(dirname "$0")/../.." || exit 1

FEED="${VIREO_APPCAST_FEED:-https://starfish.nationalmachine.io/vireo/releases/-/raw/main/appcast.xml}"
OUT="${1:-}"

field() { sed -n "s/^ *$1: *\"\{0,1\}\([^\"#]*\)\"\{0,1\}.*/\1/p" project.yml | head -1 | tr -d ' '; }
VERSION="$(field MARKETING_VERSION)"
BUILD="$(field CURRENT_PROJECT_VERSION)"

[ -n "$VERSION" ] || { echo "!! no MARKETING_VERSION in project.yml" >&2; exit 1; }
case "$BUILD" in ''|*[!0-9]*) echo "!! CURRENT_PROJECT_VERSION is not an integer: '$BUILD'" >&2; exit 1;; esac

# A version bumped without its build number is invisible to every installed copy
# (0.0.34 shipped with 0.0.33's build and no install was ever offered it). The
# two move together; disagreeing is a mistake, not a release.
EXPECTED="${VERSION##*.}"
if [ "$BUILD" != "$EXPECTED" ]; then
  echo "!! version mismatch: MARKETING_VERSION=$VERSION implies build $EXPECTED, but CURRENT_PROJECT_VERSION=$BUILD" >&2
  echo "   Bump both with: Packaging/bump-version.sh $VERSION" >&2
  exit 1
fi

PUBLISHED="$(curl -fsS --max-time 15 "$FEED" 2>/dev/null \
  | sed -n 's/.*<sparkle:version>\([0-9][0-9]*\)<.*/\1/p' | sort -n | tail -1)"
if [ -z "$PUBLISHED" ]; then
  # An empty feed is legitimate exactly once (the very first release). An
  # UNREACHABLE feed is not, and must never be read as "nothing has shipped" —
  # that would re-publish over a live version.
  if curl -fsS --max-time 15 "$FEED" >/dev/null 2>&1; then
    PUBLISHED=0
  else
    echo "!! appcast unreachable ($FEED) — refusing to guess whether $VERSION has shipped" >&2
    exit 1
  fi
fi

if [ -n "$OUT" ]; then
  { echo "APP_VERSION=$VERSION"; echo "APP_BUILD=$BUILD"; echo "APP_PUBLISHED_BUILD=$PUBLISHED"; } > "$OUT"
fi

if [ "$BUILD" -gt "$PUBLISHED" ]; then
  echo "release needed: $VERSION (build $BUILD) > published build $PUBLISHED"
  exit 0
fi
echo "nothing to release: build $BUILD is not ahead of the published build $PUBLISHED"
exit 10
