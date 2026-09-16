#!/usr/bin/env bash
# Publish a notarized release DMG to the public GitLab project (vireo/releases): upload
# it to the generic package registry, (re)generate the EdDSA-signed appcast, and push the
# appcast to the feed branch so installed apps detect the update. Run in bash.
#
# Pairs with make-release.sh — a full release is just:
#   SIGN_ID=… NOTARY_PROFILE="Vireo" bash Packaging/make-release.sh
#   bash Packaging/gitlab-release.sh Vireo-<version>.dmg
#
# Needs a GitLab api-scoped token — VIREO_GITLAB_TOKEN in the environment (how CI
# supplies it), or in the keychain for local runs:
#   security add-generic-password -a vireo -s gitlab-token -w 'glpat-…'
set -euo pipefail
DMG="${1:?usage: gitlab-release.sh Vireo-<version>.dmg}"
[ -f "$DMG" ] || { echo "!! not found: $DMG"; exit 1; }

PROJECT_ID="${GITLAB_PROJECT_ID:-157}"                          # vireo/releases
PROJECT_PATH="${GITLAB_PROJECT_PATH:-vireo/releases}"
PUBLIC_HOST="${GITLAB_PUBLIC_HOST:-https://starfish.nationalmachine.io}"
# Local release plumbing (upload host etc.) lives in Packaging/release.env —
# gitignored, so site-specific hosts stay out of the public repo. See
# release.env.example.
[ -f "$(dirname "${BASH_SOURCE[0]}")/release.env" ] && . "$(dirname "${BASH_SOURCE[0]}")/release.env"
# Direct-to-GitLab host for the DMG upload (bypasses any proxy upload cap).
UPLOAD_HOST="${GITLAB_UPLOAD_HOST:?set GITLAB_UPLOAD_HOST (direct GitLab URL for large uploads) — via env or Packaging/release.env}"
PACKAGE="${GITLAB_PACKAGE:-vireo}"
SPARKLE_VERSION="${SPARKLE_VERSION:-2.9.3}"
DOMAIN="${PUBLIC_HOST#https://}"; DOMAIN="${DOMAIN#http://}"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
TOOLS="$SCRIPT_DIR/.sparkle-tools/$SPARKLE_VERSION"

# CI supplies the token as a masked variable; a local run falls back to the
# keychain item this script has always used. Env first so the runner never needs
# a credential planted in its keychain — rotating it is a GitLab UI edit.
TOKEN="${VIREO_GITLAB_TOKEN:-${GITLAB_TOKEN:-$(security find-generic-password -a vireo -s gitlab-token -w 2>/dev/null || true)}}"
[ -n "$TOKEN" ] || { echo "!! no GitLab token: set VIREO_GITLAB_TOKEN, or add the keychain item (security add-generic-password -a vireo -s gitlab-token -w 'glpat-…')"; exit 1; }

VERSION="$(basename "$DMG" .dmg | sed 's/^Vireo-//')"
FILE="$(basename "$DMG")"
PUBLIC_PREFIX="$PUBLIC_HOST/api/v4/projects/$PROJECT_ID/packages/generic/$PACKAGE/$VERSION/"

if [ ! -x "$TOOLS/bin/generate_appcast" ]; then
  echo "==> Fetching Sparkle $SPARKLE_VERSION tools"; mkdir -p "$TOOLS"
  curl -fsSL "https://github.com/sparkle-project/Sparkle/releases/download/$SPARKLE_VERSION/Sparkle-$SPARKLE_VERSION.tar.xz" | tar xJ -C "$TOOLS"
fi

echo "==> [1/4] Upload $FILE to the package registry (direct to GitLab on the LAN)"
up="$(curl -s --max-time 600 --header "Host: $DOMAIN" --header "PRIVATE-TOKEN: $TOKEN" \
  --upload-file "$DMG" "$UPLOAD_HOST/api/v4/projects/$PROJECT_ID/packages/generic/$PACKAGE/$VERSION/$FILE")"
echo "   $up"
echo "$up" | grep -qE "201 Created|200 OK" || { echo "!! upload failed"; exit 1; }

echo "==> [2/4] Generate + EdDSA-sign the appcast"
WORK="$(mktemp -d)"; cp "$DMG" "$WORK/"
"$TOOLS/bin/generate_appcast" --download-url-prefix "$PUBLIC_PREFIX" "$WORK" >/dev/null

echo "==> [3/4] Push appcast.xml to the feed branch (main)"
content="$(base64 < "$WORK/appcast.xml" | tr -d '\n')"
req="$(mktemp)"
printf '{"branch":"main","content":"%s","encoding":"base64","commit_message":"Publish appcast: %s"}' "$content" "$VERSION" > "$req"
out="$(curl -s --request POST --header "PRIVATE-TOKEN: $TOKEN" --header "Content-Type: application/json" \
  --data @"$req" "$PUBLIC_HOST/api/v4/projects/$PROJECT_ID/repository/files/appcast.xml")"
echo "$out" | grep -q "already exists" && out="$(curl -s --request PUT --header "PRIVATE-TOKEN: $TOKEN" \
  --header "Content-Type: application/json" --data @"$req" \
  "$PUBLIC_HOST/api/v4/projects/$PROJECT_ID/repository/files/appcast.xml")"
echo "   $out"
rm -rf "$WORK" "$req"

echo "==> [4/4] Create GitLab Release v$VERSION (release notes + always-latest download link)"
# The release description IS the release notes — extracted from ReleaseNotes.swift
# (single source of truth), so the public releases page and the in-app What's New
# window say the same thing and the website never needs a per-release edit.
NOTES="$(python3 "$SCRIPT_DIR/release-notes-md.py" "$VERSION" "$SCRIPT_DIR/../Vireo/Features/WhatsNew/ReleaseNotes.swift" 2>/dev/null || true)"
rel="$(mktemp)"
NOTES="$NOTES" python3 - "$VERSION" "$FILE" "$PUBLIC_PREFIX" > "$rel" <<'PY'
import json, os, sys
v, f, prefix = sys.argv[1:4]
notes = os.environ.get("NOTES") or f"Vireo {v}"
print(json.dumps({
    "tag_name": f"v{v}", "ref": "main", "name": f"Vireo {v}",
    "description": notes,
    "assets": {"links": [{"name": f, "url": prefix + f,
                          "filepath": "/Vireo.dmg", "link_type": "package"}]},
}))
PY
curl -s --request POST --header "PRIVATE-TOKEN: $TOKEN" --header "Content-Type: application/json" \
  --data @"$rel" "$PUBLIC_HOST/api/v4/projects/$PROJECT_ID/releases" \
  | grep -qiE '"tag_name"' && echo "   release v$VERSION created" || echo "   (release exists or skipped)"
rm -f "$rel"

echo "==> Published $VERSION."
echo "    Feed:    $PUBLIC_HOST/$PROJECT_PATH/-/raw/main/appcast.xml"
echo "    Latest:  $PUBLIC_HOST/$PROJECT_PATH/-/releases/permalink/latest/downloads/Vireo.dmg"
