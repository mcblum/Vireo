#!/usr/bin/env bash
# Move the app to a new version — BOTH version keys, together.
#
#   Packaging/bump-version.sh            # patch bump (0.0.75 → 0.0.76)
#   Packaging/bump-version.sh 0.1.0      # explicit
#
# project.yml carries two numbers that must agree: MARKETING_VERSION is what
# people read, CURRENT_PROJECT_VERSION (CFBundleVersion) is what SPARKLE
# compares. Editing one and not the other ships a release no installed copy is
# ever offered — 0.0.34 did it once, 0.0.75 did it again on two adjacent lines
# with the rule written in the comment between them. One command, both keys.
set -euo pipefail
cd "$(dirname "$0")/.."

field() { sed -n "s/^ *$1: *\"\{0,1\}\([^\"#]*\)\"\{0,1\}.*/\1/p" project.yml | head -1 | tr -d ' '; }
CURRENT="$(field MARKETING_VERSION)"
[ -n "$CURRENT" ] || { echo "!! no MARKETING_VERSION in project.yml" >&2; exit 1; }

NEW="${1:-}"
if [ -z "$NEW" ]; then
  NEW="${CURRENT%.*}.$(( ${CURRENT##*.} + 1 ))"
fi
case "$NEW" in
  [0-9]*.[0-9]*.[0-9]*) ;;
  *) echo "!! version must be X.Y.Z, got '$NEW'" >&2; exit 1;;
esac

# The build number is the patch component — the convention every release since
# 0.0.70 has followed. Deriving it is the point: it can no longer drift.
BUILD="${NEW##*.}"

python3 - "$NEW" "$BUILD" <<'PY'
import io, re, sys
new, build = sys.argv[1], sys.argv[2]
p = "project.yml"; s = io.open(p, encoding="utf-8").read()
s, n1 = re.subn(r'(MARKETING_VERSION: *")[^"]*(")', r'\g<1>%s\g<2>' % new, s, count=1)
s, n2 = re.subn(r'(CURRENT_PROJECT_VERSION: *")[^"]*(")', r'\g<1>%s\g<2>' % build, s, count=1)
if n1 != 1 or n2 != 1:
    raise SystemExit("!! could not rewrite project.yml (marketing=%d build=%d)" % (n1, n2))
io.open(p, "w", encoding="utf-8").write(s)
PY

echo "$CURRENT -> $NEW  (CFBundleVersion $BUILD)"
grep -nE "MARKETING_VERSION|CURRENT_PROJECT_VERSION" project.yml
echo
echo "Next: add a ReleaseNote for $NEW in Vireo/Features/WhatsNew/ReleaseNotes.swift,"
echo "      then merge to main — CI cuts and publishes the release."
