#!/usr/bin/env bash
# One-shot release: build Release → bundle helpers → sign + notarize the app → build,
# sign, notarize, staple the DMG. Output: Vireo-<version>.dmg at the repo root, ready
# for publish-appcast.sh. Run in bash (not zsh: $status is read-only there). See README.
#
# Usage: SIGN_ID="Developer ID Application: … (TEAMID)" NOTARY_PROFILE="Vireo" \
#        Packaging/make-release.sh
set -euo pipefail
: "${SIGN_ID:?set SIGN_ID to your Developer ID Application identity}"
: "${NOTARY_PROFILE:?set NOTARY_PROFILE (notarytool --keychain-profile)}"
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"; cd "$ROOT"
DDIR="build/dd-release"
APP="$DDIR/Build/Products/Release/Vireo.app"

# Fail fast on credentials BEFORE the ~15-minute build: a missing keychain profile
# used to surface only at the notarize step, after build+sign were already done
# (2026-07-06: the profile silently vanished — likely an iCloud Local Items sync
# casualty; store it pinned to the login keychain so sync can't eat it).
echo "==> [0/5] Preflight: notary profile + signing identity + GlitchTip disk space"
# Distinguish "no keychain item" from "Apple's notary service is down" — a
# transient 502 used to print the recreate-your-credentials advice, which is
# exactly wrong (2026-07-08: creds were fine, Apple blipped for ~1 minute).
NOTARY_ERR="$(xcrun notarytool history --keychain-profile "$NOTARY_PROFILE" 2>&1 >/dev/null)" || {
  if echo "$NOTARY_ERR" | grep -qi "No Keychain password item"; then
    echo "ERROR: notarytool profile '$NOTARY_PROFILE' not found in the keychain." >&2
    echo "Recreate it (pinned to the login keychain):" >&2
    echo "  xcrun notarytool store-credentials \"$NOTARY_PROFILE\" --apple-id <email> \\" >&2
    echo "    --team-id NLJAPE8842 --keychain ~/Library/Keychains/login.keychain-db" >&2
  else
    echo "ERROR: notary service unreachable (credentials are probably FINE — do not recreate):" >&2
    echo "  $NOTARY_ERR" >&2
    echo "Apple 5xx blips usually pass within minutes; retry." >&2
  fi
  exit 1
}
security find-identity -v -p codesigning | grep -qF "$SIGN_ID" || {
  echo "ERROR: signing identity not found in keychain: $SIGN_ID" >&2
  exit 1
}
# Since 0.0.78 the public build ships NO Google OAuth client: users register
# their own (Settings ▸ Servers ▸ Gmail — see OAUTH.md). An unverified client
# carries a 100-user LIFETIME cap that never resets, so shipping the
# maintainer's inside a public DMG would burn it permanently on strangers.
# This gate is therefore the inverse of the pre-0.0.78 one: a client present in
# a release worktree is an accident, and must not be packaged. Set
# VIREO_ALLOW_EMBEDDED_CLIENT=1 to cut a deliberately private build with one.
OAUTH_CLIENT="Vireo/Resources/oauth-client.json"
if [ -s "$OAUTH_CLIENT" ] && ! grep -q "YOUR_" "$OAUTH_CLIENT"; then
  if [ "${VIREO_ALLOW_EMBEDDED_CLIENT:-0}" = "1" ]; then
    echo "WARN: packaging the embedded Google client (VIREO_ALLOW_EMBEDDED_CLIENT=1) — do not publish this DMG." >&2
  else
    echo "ERROR: $OAUTH_CLIENT is present — a public release must not embed a Google OAuth client." >&2
    echo "Move it aside for the cut (it is gitignored, so this worktree keeps it):" >&2
    echo "    mv $OAUTH_CLIENT $OAUTH_CLIENT.local" >&2
    echo "Or set VIREO_ALLOW_EMBEDDED_CLIENT=1 for a private build. See OAUTH.md." >&2
    exit 1
  fi
fi

# dSYM prerequisites, checked HERE rather than at upload time. 0.0.81 shipped
# unsymbolicated because both were absent on the CI runner and the only signal
# was a warning printed AFTER a 20-minute build+notarize had already succeeded
# (internal/GLITCHTIP-HANDOFF.md, 2026-09-20). In CI this is now fatal, and fatal
# in the first seconds: a release that cannot symbolicate is not one to publish
# silently, and failing fast makes a missing token cost a retry, not a whole cut.
# Local runs keep warning and proceeding — a hand-cut from a laptop must never be
# blocked on crash-reporting plumbing.
if [ -n "${CI:-}" ]; then
  DSYM_TOKEN="${GLITCHTIP_AUTH_TOKEN:-$(security find-generic-password -a vireo -s glitchtip-token -w 2>/dev/null || true)}"
  DSYM_MISSING=""
  command -v sentry-cli >/dev/null || DSYM_MISSING="sentry-cli not on PATH"
  if [ -z "${DSYM_TOKEN:-}" ]; then
    DSYM_MISSING="${DSYM_MISSING:+$DSYM_MISSING; }no GlitchTip token (GLITCHTIP_AUTH_TOKEN, or keychain vireo/glitchtip-token)"
  fi
  unset DSYM_TOKEN            # never keep the secret in the environment
  if [ -n "$DSYM_MISSING" ]; then
    echo "ERROR: [dSYMs] this release could not symbolicate — $DSYM_MISSING" >&2
    echo "  Crashes from a build published without dSYMs are unreadable, and 0.0.81" >&2
    echo "  already shipped that way. Provision the runner before releasing:" >&2
    echo "    internal/GLITCHTIP-HANDOFF.md — the 2026-09-20 correction block" >&2
    echo "  To cut anyway, accepting unsymbolicated crashes: VIREO_ALLOW_NO_DSYMS=1" >&2
    if [ "${VIREO_ALLOW_NO_DSYMS:-0}" != "1" ]; then exit 1; fi
    echo "WARN: proceeding without dSYMs (VIREO_ALLOW_NO_DSYMS=1)." >&2
  else
    echo "   [dSYMs] prerequisites OK (sentry-cli + token both present)"
  fi
fi

# GlitchTip's uploads volume filling up kills the dSYM upload at the END of the
# release (2026-07-15: 0.0.44 hit "No space left on device" after build+notarize;
# DIFs accrue ~300MB/release and GlitchTip never prunes them). Check up front,
# while there's still time to expand the PVC or prune old DIFs. Needs kubectl
# access to the k3s cluster; skipped with a soft warning when unreachable.
GLITCHTIP_MIN_FREE_MB="${GLITCHTIP_MIN_FREE_MB:-1024}"
if ! command -v kubectl >/dev/null; then
  # Say what is actually true. "kubectl unreachable?" read like a transient blip
  # worth chasing; on a host with no kubectl at all this check can NEVER run, and
  # the CI runner VM is exactly that host (vireo-ci has no kubectl — verified
  # 2026-09-20), so it fired on every single CI release and meant nothing.
  echo "   [dSYMs] uploads free-space preflight: SKIPPED, no kubectl on this host (expected in CI)."
  echo "   [dSYMs] A full uploads volume would surface as an ENOSPC at upload time instead."
else
  UPLOADS_FREE_KB="$(kubectl exec -n glitchtip deploy/glitchtip -- \
    df -kP /code/uploads 2>/dev/null | awk 'NR==2 {print $4}')" || true
  if [ -n "${UPLOADS_FREE_KB:-}" ] && [ "$UPLOADS_FREE_KB" -eq "$UPLOADS_FREE_KB" ] 2>/dev/null; then
    UPLOADS_FREE_MB=$((UPLOADS_FREE_KB / 1024))
    if [ "$UPLOADS_FREE_MB" -lt "$GLITCHTIP_MIN_FREE_MB" ]; then
      echo "!! [dSYMs] GlitchTip uploads volume: only ${UPLOADS_FREE_MB}MB free (< ${GLITCHTIP_MIN_FREE_MB}MB)." >&2
      echo "   The dSYM upload will likely fail ENOSPC and crashes on this build will NOT" >&2
      echo "   symbolicate. Expand glitchtip-uploads-pvc or prune old DIFs first. Release continues." >&2
    else
      echo "   [dSYMs] GlitchTip uploads volume OK (${UPLOADS_FREE_MB}MB free)"
    fi
  else
    # kubectl IS here, so this one really is a cluster/credentials problem.
    echo "WARN: kubectl is installed but the GlitchTip uploads check returned nothing" >&2
    echo "      (cluster unreachable, or no access to deploy/glitchtip) — check skipped." >&2
  fi
fi

echo "==> [1/5] Regenerate project + build Release"
command -v xcodegen >/dev/null && xcodegen generate >/dev/null
# Remove the prior run's signed/hardened .app first: Xcode's lipo can't overwrite the
# hardened Mach-O in place ("lipo: … Operation not permitted") on an incremental rebuild.
rm -rf "$APP"
xcodebuild -project Vireo.xcodeproj -scheme Vireo -configuration Release \
  -derivedDataPath "$DDIR" -clonedSourcePackagesDirPath build/spm build \
  2>&1 | grep -iE "error:|BUILD SUCCEEDED|BUILD FAILED" | tail -5
[ -d "$APP" ] || { echo "!! Release build failed"; exit 1; }

echo "==> [2/5] Stage bundled helpers (mbsync, notmuch + libs)"
bash Packaging/build-helpers.sh "$APP" >/dev/null

# Every bundled Mach-O must run on the OS the app CLAIMS to support. Homebrew
# binaries target the build machine's OS — copying them once shipped minos=26.0
# helpers into a "macOS 14+" app, and on macOS 15 xapian jumped through a NULL
# libc++ symbol on every range query (the Kess crash storm, 2026-07-16). Gate on
# it forever: a helper newer than LSMinimumSystemVersion never leaves this Mac.
MIN_OS="$(defaults read "$ROOT/$APP/Contents/Info.plist" LSMinimumSystemVersion)"
echo "==> [2b/5] Preflight: all bundled binaries must have minos <= $MIN_OS"
BAD_MINOS=0
while IFS= read -r -d '' BIN; do
  file -b "$BIN" | grep -q Mach-O || continue
  BIN_MINOS="$(otool -l "$BIN" 2>/dev/null | awk '/LC_BUILD_VERSION/{f=1} f && /minos/{print $2; exit}')"
  [ -z "$BIN_MINOS" ] && continue
  if [ "$(printf '%s\n' "$BIN_MINOS" "$MIN_OS" | sort -V | tail -1)" != "$MIN_OS" ]; then
    echo "ERROR: ${BIN#"$ROOT/"} has minos $BIN_MINOS > LSMinimumSystemVersion $MIN_OS" >&2
    BAD_MINOS=1
  fi
done < <(find "$APP/Contents/Helpers" "$APP/Contents/libs" -type f -print0 2>/dev/null)
if [ "$BAD_MINOS" != 0 ]; then
  echo "A user on an older macOS would hit NULL-symbol crashes. Rebuild the tools:" >&2
  echo "  bash Packaging/build-tools-src.sh   (see that script's header)" >&2
  exit 1
fi

echo "==> [3/5] Sign + notarize + staple the app (incl. Sparkle's nested helpers)"
bash Packaging/sign-and-notarize.sh "$APP"

VERSION="$(defaults read "$ROOT/$APP/Contents/Info.plist" CFBundleShortVersionString)"
BUILD="$(defaults read "$ROOT/$APP/Contents/Info.plist" CFBundleVersion)"
# Sparkle compares CFBundleVersion, NOT the marketing string — a release whose
# build number didn't move is INVISIBLE to installed copies (real incident:
# 0.0.34 shipped with build 33 = 0.0.33's, so no .33 install was ever offered
# it). Refuse to package unless the build number beats the published appcast.
FEED="https://starfish.nationalmachine.io/vireo/releases/-/raw/main/appcast.xml"
PUBLISHED="$(curl -fsS --max-time 10 "$FEED" 2>/dev/null | sed -n 's/.*<sparkle:version>\([0-9][0-9]*\)<.*/\1/p' | sort -n | tail -1)"
if [ -n "$PUBLISHED" ]; then
  if [ "$BUILD" -le "$PUBLISHED" ] 2>/dev/null; then
    echo "ERROR: CFBundleVersion=$BUILD but the appcast already serves sparkle:version=$PUBLISHED." >&2
    echo "Bump CURRENT_PROJECT_VERSION in project.yml (Sparkle compares the build number)." >&2
    exit 1
  fi
else
  echo "WARN: could not read the published appcast — build-number check skipped (offline?)." >&2
fi
DMG="Vireo-$VERSION.dmg"

# Optional: upload dSYMs to GlitchTip so notarized-Release crashes symbolicate.
# Without this, macOS crash stacks arrive as raw addresses. Non-fatal — skipped
# unless sentry-cli + GLITCHTIP_AUTH_TOKEN are present, so a normal release never
# blocks on it. Store the token the way the release flow handles secrets (keychain
# / env), never in the repo. Org/project slugs default to "vireo"; override via env.
# Token: env var wins; otherwise the keychain item created 2026-07-07
# (`security add-generic-password -a vireo -s glitchtip-token`), so a normal
# release symbolicates with no environment setup at all.
GLITCHTIP_AUTH_TOKEN="${GLITCHTIP_AUTH_TOKEN:-$(security find-generic-password -a vireo -s glitchtip-token -w 2>/dev/null || true)}"
DSYM_ROOT="$DDIR/Build/Products/Release"
DSYM_COUNT="$(find "$DSYM_ROOT" -name '*.dSYM' -maxdepth 2 2>/dev/null | wc -l | tr -d ' ')"
if ! command -v sentry-cli >/dev/null || [ -z "${GLITCHTIP_AUTH_TOKEN:-}" ]; then
  # Loud, not silent: an unsymbolicated crash report is nearly useless, and this
  # used to be swallowed so nobody noticed dSYMs stopped uploading (0.0.33 shipped
  # blind — GlitchTip only had 0.0.28's). Warn hard; the release still proceeds.
  echo "!! [dSYMs] NOT UPLOADED — $( command -v sentry-cli >/dev/null || echo 'sentry-cli missing; ' )${GLITCHTIP_AUTH_TOKEN:+}$( [ -z "${GLITCHTIP_AUTH_TOKEN:-}" ] && echo 'glitchtip-token missing; ')crashes on this build will NOT symbolicate." >&2
  # Both prerequisites are absent on the CI runner VM, so every pipeline-cut
  # release lands unsymbolicated (0.0.81 did). Provisioning steps, and why this
  # is not fixed in the script: internal/GLITCHTIP-HANDOFF.md, the 2026-09-20
  # correction block at the top.
  # An `if`, not `[ … ] && echo`: a trailing false AND-list would leave this
  # branch with status 1, which is a `set -e` trip wire waiting for someone to
  # add a line after it.
  if [ -n "${CI:-}" ]; then
    echo "   This is a RUNNER PROVISIONING gap — see internal/GLITCHTIP-HANDOFF.md (2026-09-20)." >&2
  fi
elif [ "$DSYM_COUNT" = "0" ]; then
  echo "!! [dSYMs] No .dSYM found under $DSYM_ROOT — the Release build emitted no debug symbols" >&2
  echo "   (check DEBUG_INFORMATION_FORMAT=dwarf-with-dsym). Crashes will NOT symbolicate. Release continues." >&2
else
  echo "==> [dSYMs] Uploading $DSYM_COUNT dSYM bundle(s) to GlitchTip (org ${GLITCHTIP_ORG:-vireo}/project ${GLITCHTIP_PROJECT:-macos-app})"
  if sentry-cli --url "${GLITCHTIP_URL:-https://whoops.dearvireo.com/}" \
       --auth-token "$GLITCHTIP_AUTH_TOKEN" \
       upload-dif --org "${GLITCHTIP_ORG:-vireo}" --project "${GLITCHTIP_PROJECT:-macos-app}" \
       "$DSYM_ROOT"; then
    echo "   [dSYMs] Upload OK — this release's crashes will symbolicate."
  else
    echo "!! [dSYMs] Upload FAILED (see sentry-cli output above) — crashes will NOT symbolicate. Release continues." >&2
  fi
fi

echo "==> [4/5] Build + sign the DMG ($DMG)"
WORK="$(mktemp -d)"; mkdir -p "$WORK/Vireo"
cp -R "$APP" "$WORK/Vireo/"
ln -s /Applications "$WORK/Vireo/Applications"   # drag target
rm -f "$DMG"
hdiutil create -volname "Vireo" -srcfolder "$WORK/Vireo" -ov -format UDZO "$DMG" >/dev/null
rm -rf "$WORK"
codesign --force --sign "$SIGN_ID" --timestamp "$DMG"

# The diskimages agent can silently ATTACH the freshly-built DMG (no /Volumes
# mount, invisible in Finder — a Finder preview or Gatekeeper assess is enough).
# While it holds the file, `notarytool submit` hangs forever PRE-network with no
# output (bit 0.0.38 on 2026-07-08 and 0.0.39 on 2026-07-14, ~15 min each).
# Detach any attach of our DMG before submitting, then refuse if still held.
hdiutil info | awk -v img="$ROOT/$DMG" '
  index($0, "image-path") == 1 && index($0, img) {found=1}
  found && /^\/dev\/disk/ {print $1; found=0}' | while read -r dev; do
  echo "  WARN: $DMG was attached at $dev (diskimages agent) — detaching"
  hdiutil detach "$dev"
done
if lsof "$DMG" >/dev/null 2>&1; then
  echo "!! $DMG is still held open (lsof below) — notarytool would hang; aborting."
  lsof "$DMG"; exit 1
fi

echo "==> [5/5] Notarize + staple the DMG"
out="$(xcrun notarytool submit "$DMG" --keychain-profile "$NOTARY_PROFILE" --wait 2>&1)"
echo "$out" | grep -iE "^  (status|id):" | tail -2
echo "$out" | grep -q "status: Accepted" || { echo "!! DMG notarization failed:"; echo "$out" | tail -8; exit 1; }
xcrun stapler staple "$DMG"
spctl --assess --type open --context context:primary-signature "$DMG" && echo "  DMG: Notarized Developer ID ✓"
echo "==> Release ready: $ROOT/$DMG  (version $VERSION) — next: Packaging/publish-appcast.sh"
