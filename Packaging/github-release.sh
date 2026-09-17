#!/usr/bin/env bash
# Publish a notarized release DMG to GitHub Releases, alongside the GitLab
# publish that gitlab-release.sh does. Run in bash.
#
#   bash Packaging/github-release.sh Vireo-<version>.dmg
#
# Deliberately a SECOND home, not a replacement: the Sparkle appcast still lives
# on starfish (vireo/releases) and its enclosure URLs still point at the GitLab
# package registry, because SUFeedURL is baked into every installed copy and
# every one of them polls starfish. This script only adds a GitHub Release so
# the public repo carries the downloads too. Moving the feed itself is a
# separate migration — see OAUTH.md/README and the notes in gitlab-release.sh.
#
# Needs a GitHub token with contents:write on the target repo:
#   VIREO_GITHUB_TOKEN in the environment (how CI supplies it), or a local `gh`
#   login (gh auth token) for hand runs. Absent → this step SKIPS with a
#   warning rather than failing the release; the GitLab publish is what
#   installed copies actually need.
set -euo pipefail
DMG="${1:?usage: github-release.sh Vireo-<version>.dmg}"
[ -f "$DMG" ] || { echo "!! not found: $DMG"; exit 1; }

REPO="${VIREO_GITHUB_REPO:-mcblum/Vireo}"
VERSION="$(basename "$DMG" .dmg | sed 's/^Vireo-//')"
TAG="v$VERSION"
FILE="$(basename "$DMG")"

TOKEN="${VIREO_GITHUB_TOKEN:-${GITHUB_TOKEN:-$(gh auth token 2>/dev/null || true)}}"
if [ -z "$TOKEN" ]; then
  echo "!! no GitHub token (VIREO_GITHUB_TOKEN, or a local gh login) — skipping the GitHub release."
  echo "   The GitLab publish is unaffected; installed copies update from starfish."
  exit 0
fi

api() { curl -sS -H "Authorization: Bearer $TOKEN" \
              -H "Accept: application/vnd.github+json" \
              -H "X-GitHub-Api-Version: 2022-11-28" "$@"; }

echo "==> [1/3] Create the $TAG release on $REPO"
# --no-buffer off; keep the body small and let GitHub resolve the tag against
# the default branch. A re-run reuses the existing release rather than failing.
existing="$(api "https://api.github.com/repos/$REPO/releases/tags/$TAG" | python3 -c 'import sys,json; d=json.load(sys.stdin); print(d.get("id",""))' 2>/dev/null || true)"
if [ -n "$existing" ]; then
  echo "    release $TAG already exists (id $existing) — reusing"
  release_id="$existing"
else
  body="$(python3 - "$VERSION" <<'PY'
import json, sys
v = sys.argv[1]
print(json.dumps({
    "tag_name": f"v{v}",
    "name": f"Vireo {v}",
    "body": (f"Vireo {v} — a notarized, self-contained `Vireo.app`.\n\n"
             "Drag it into /Applications; the `mbsync`/`notmuch` engines are "
             "bundled, no Homebrew or Terminal required. Installed copies "
             "auto-update via Sparkle.\n\n"
             "Requires macOS 14 (Sonoma) or later, Apple Silicon.\n\n"
             "See the in-app What's New, or CHANGELOG-style notes in "
             "`Vireo/Features/WhatsNew/ReleaseNotes.swift`."),
    "draft": False,
    "prerelease": True,
}))
PY
)"
  release_id="$(api -X POST -d "$body" "https://api.github.com/repos/$REPO/releases" \
    | python3 -c 'import sys,json; d=json.load(sys.stdin); print(d.get("id",""))')"
  [ -n "$release_id" ] || { echo "!! could not create the release (token scope? repo?)"; exit 1; }
fi

echo "==> [2/3] Upload $FILE"
# Replace an asset of the same name so a re-cut is idempotent.
old="$(api "https://api.github.com/repos/$REPO/releases/$release_id/assets" \
  | python3 -c "import sys,json;print(next((a['id'] for a in json.load(sys.stdin) if a['name']=='$FILE'),''))" 2>/dev/null || true)"
[ -n "$old" ] && api -X DELETE "https://api.github.com/repos/$REPO/releases/assets/$old" >/dev/null

curl -sS -H "Authorization: Bearer $TOKEN" \
     -H "Content-Type: application/octet-stream" \
     -H "X-GitHub-Api-Version: 2022-11-28" \
     --data-binary @"$DMG" \
     "https://uploads.github.com/repos/$REPO/releases/$release_id/assets?name=$FILE" >/dev/null

echo "==> [3/3] Done"
echo "    Release: https://github.com/$REPO/releases/tag/$TAG"
echo "    Asset:   $FILE"
echo "    NOTE: the Sparkle feed still serves the GitLab copy — installed apps update from starfish."
