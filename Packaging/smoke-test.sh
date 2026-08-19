#!/usr/bin/env bash
# Clean-install smoke test — catch the "works only on the dev's Mac (Homebrew present)"
# bug class that shipped in 0.0.6–0.0.11 (mbsync not found, unbundled dylibs, no CA store,
# no notmuch config). It runs the BUNDLED helpers in a Homebrew-FREE environment and
# asserts they launch and index mail. No second machine required.
#
# Usage: Packaging/smoke-test.sh [path/to/Vireo.app]
#   Default app: build/dd-release/Build/Products/Release/Vireo.app (from make-release.sh).
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
APP="${1:-$ROOT/build/dd-release/Build/Products/Release/Vireo.app}"
fail() { echo "❌ SMOKE FAIL: $*" >&2; exit 1; }
[ -d "$APP" ] || fail "app not found: $APP  (build Release first, e.g. make-release.sh)"
echo "==> Smoke-testing: $APP"

# A deliberately minimal environment: no Homebrew on PATH, no DYLD_* — i.e. an end
# user's Mac. If a helper needs anything outside the bundle, it fails here.
CLEANENV=(env -i HOME=/tmp PATH=/usr/bin:/bin)

# 1) Bundled helpers are present + executable.
for t in mbsync notmuch bogofilter; do
  [ -x "$APP/Contents/Helpers/$t" ] || fail "missing/not executable: Contents/Helpers/$t"
done
echo "  ✓ helpers present (mbsync, notmuch, bogofilter)"

# 2) Nothing links to Homebrew/local paths — those would be absent on a clean Mac.
escapes=""
while IFS= read -r bin; do
  bad="$(otool -L "$bin" 2>/dev/null | awk 'NR>1{print $1}' | grep -E '^(/opt/homebrew|/usr/local)' || true)"
  [ -z "$bad" ] || escapes+=$'\n'"  $bin →"$'\n'"$(echo "$bad" | sed 's/^/    /')"
done < <(find "$APP/Contents/Helpers" "$APP/Contents/libs" -type f -perm +111 2>/dev/null)
[ -z "$escapes" ] || fail "unbundled Homebrew/local dylib references:$escapes"
echo "  ✓ no Homebrew/local dylib references (self-contained)"

# 3) Helpers actually launch with no Homebrew present (dyld resolves every dylib).
for t in mbsync notmuch bogofilter; do
  err="$("${CLEANENV[@]}" "$APP/Contents/Helpers/$t" --version 2>&1 || true)"
  echo "$err" | grep -qiE "library not loaded|image not found|dyld|no such file" \
    && fail "$t won't launch on a clean Mac (dylib not bundled):"$'\n'"$err"
done
echo "  ✓ mbsync + notmuch + bogofilter launch with no Homebrew in PATH"

# 4) Bundled notmuch indexes a maildir using the config the app generates (clean env).
T="$(mktemp -d)"; MAIL="$T/Mail"; mkdir -p "$MAIL/inbox/cur"
printf 'From: a@b.com\nTo: me@x.com\nSubject: Smoke Test Message\nDate: Mon, 30 Jun 2026 12:00:00 +0000\nMessage-ID: <smoke@x>\n\nhi\n' \
  > "$MAIL/inbox/cur/1.host:2,"
cat > "$T/notmuch-config" <<EOF
[database]
path=$MAIL

[new]
tags=unread;inbox;
ignore=

[search]
exclude_tags=deleted;spam;

[maildir]
synchronize_flags=true
EOF
"${CLEANENV[@]}" NOTMUCH_CONFIG="$T/notmuch-config" "$APP/Contents/Helpers/notmuch" new >/dev/null 2>&1 \
  || fail "notmuch new failed on a fresh database"
out="$("${CLEANENV[@]}" NOTMUCH_CONFIG="$T/notmuch-config" "$APP/Contents/Helpers/notmuch" search tag:inbox 2>/dev/null || true)"
rm -rf "$T"
echo "$out" | grep -q "Smoke Test Message" || fail "indexed message not found under tag:inbox"
echo "  ✓ bundled notmuch indexes a maildir (inbox tag applied)"

# 5) No dev-only defaults shipped (the seeded account / private AI server we removed).
grep -q "matthewcblum@gmail.com" "$ROOT/Vireo/Models/MailConfig.swift" \
  && fail "MailConfig ships a hardcoded dev account"
grep -q "ollama.nationalmachine.io" "$ROOT/Vireo/Models/LLMConfig.swift" \
  && fail "LLMConfig defaults to a private AI server"
echo "  ✓ no seeded account, no default AI server"

# 6) The Gmail OAuth client made it INTO the artifact. The source json is
# gitignored and hand-placed per worktree — 0.0.65 shipped without it and
# every Gmail account lost token refresh (2026-08-15). Enforced only when the
# source tree HAS a real client (the release machine); CI checkouts don't
# carry the secret, so there this is a skip, not a pass.
SRC_OAUTH="$ROOT/Vireo/Resources/oauth-client.json"
if [ -f "$SRC_OAUTH" ] && ! grep -q "YOUR_" "$SRC_OAUTH"; then
  BUNDLED_OAUTH="$APP/Contents/Resources/oauth-client.json"
  [ -f "$BUNDLED_OAUTH" ] || fail "oauth-client.json exists in source but is MISSING from the app bundle"
  grep -q "YOUR_" "$BUNDLED_OAUTH" && fail "bundled oauth-client.json is still the placeholder"
  echo "  ✓ Gmail OAuth client embedded in the bundle"
else
  echo "  – Gmail OAuth client check skipped (no real oauth-client.json in this checkout — CI)"
fi

echo "✅ SMOKE OK — the bundle is self-contained and indexes mail in a clean environment."
