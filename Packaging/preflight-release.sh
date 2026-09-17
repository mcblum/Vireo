#!/usr/bin/env bash
# Fail fast, and say exactly what is missing.
#
# The release spends 20+ minutes building and waiting on Apple's notary service.
# Every prerequisite is checkable in about two seconds, so check them ALL first
# and report every failure at once rather than discovering them one painful run
# at a time. 0.0.75 is why this exists: a build number that hadn't moved was
# caught by make-release.sh only AFTER the app was built, signed, notarized and
# stapled — a comparison that takes one HTTP GET.
#
# Run by the CI release job; also useful by hand after provisioning the runner.
# Adapted from Shrike's Packaging/preflight-release.sh (same runner, same certs).
set -uo pipefail
cd "$(dirname "$0")/.." || exit 1

SIGN_ID="${VIREO_SIGN_ID:-${SIGN_ID:-Developer ID Application: Matthew Blum (NLJAPE8842)}}"
NOTARY_PROFILE="${VIREO_NOTARY_PROFILE:-${NOTARY_PROFILE:-Vireo}}"
GITLAB_HOST="${GITLAB_PUBLIC_HOST:-https://starfish.nationalmachine.io}"
# CI supplies VIREO_GITLAB_TOKEN; a local run falls back to the keychain item
# gitlab-release.sh has always used, so running this by hand reports real state.
TOKEN="${VIREO_GITLAB_TOKEN:-${GITLAB_TOKEN:-$(security find-generic-password -a vireo -s gitlab-token -w 2>/dev/null || true)}}"
[ -f Packaging/release.env ] && . Packaging/release.env

fail=0
ok()  { printf '  ok    %s\n' "$1"; }
bad() { printf '  MISS  %s\n' "$1" >&2; printf '        %s\n' "$2" >&2; fail=1; }

echo "==> Release preflight"

if xcrun --find xcodebuild >/dev/null 2>&1 && command -v xcodegen >/dev/null 2>&1; then
  ok "toolchain (xcodebuild + xcodegen)"
else
  bad "toolchain" "needs Xcode and 'brew install xcodegen' on this runner"
fi

if security find-identity -v -p codesigning 2>/dev/null | grep -qF "$SIGN_ID"; then
  ok "signing identity ($SIGN_ID)"
else
  bad "signing identity: $SIGN_ID" "import the Developer ID .p12 into the runner keychain"
fi

notary_err="$(xcrun notarytool history --keychain-profile "$NOTARY_PROFILE" 2>&1 >/dev/null)"
if [ -z "$notary_err" ]; then
  ok "notary profile ($NOTARY_PROFILE)"
elif echo "$notary_err" | grep -qi "No Keychain password item"; then
  bad "notary profile: $NOTARY_PROFILE" \
      "xcrun notarytool store-credentials '$NOTARY_PROFILE' --apple-id <email> --team-id NLJAPE8842"
else
  # An Apple outage is not a provisioning problem — naming the difference keeps
  # a red pipeline from sending anyone hunting through the keychain.
  bad "notary service reachable" "notarytool said: $notary_err"
fi

if security find-generic-password -s "https://sparkle-project.org" -a ed25519 >/dev/null 2>&1; then
  ok "Sparkle EdDSA signing key"
else
  bad "Sparkle EdDSA signing key" "import the private key so generate_appcast can sign the appcast"
fi

# Since 0.0.78 a public release ships NO Google OAuth client (users bring their
# own; an unverified client has a 100-user lifetime cap). Absent is the healthy
# state here — a client present in a release worktree would be packaged, so
# make-release.sh refuses, and this says so in seconds rather than after a build.
OAUTH="Vireo/Resources/oauth-client.json"
if [ -s "$OAUTH" ] && ! grep -q "YOUR_" "$OAUTH"; then
  bad "Gmail OAuth client present ($OAUTH)" \
      "a public build must not embed one — mv it aside for the cut, or set VIREO_ALLOW_EMBEDDED_CLIENT=1"
else
  ok "no embedded Gmail OAuth client (users bring their own)"
fi

if [ -n "${GITLAB_UPLOAD_HOST:-}" ]; then
  ok "upload host (GITLAB_UPLOAD_HOST)"
else
  bad "GITLAB_UPLOAD_HOST" "set it as a CI variable, or in Packaging/release.env locally"
fi

if [ -z "$TOKEN" ]; then
  bad "GitLab token" "set VIREO_GITLAB_TOKEN (api scope) in the project CI/CD variables"
elif curl -fsS --max-time 10 --header "PRIVATE-TOKEN: $TOKEN" "${GITLAB_HOST}/api/v4/user" >/dev/null 2>&1; then
  ok "GitLab token accepted by ${GITLAB_HOST}"
else
  bad "GitLab token rejected" "expired or wrong scope — needs api on ${GITLAB_HOST}"
fi

# The check 0.0.75 learned the hard way — and the only one here that can fail on
# a correctly provisioned runner.
if out="$(scripts/ci/release-needed.sh)"; then
  ok "version: $out"
else
  case $? in
    10) bad "version has not moved" "$out — bump with Packaging/bump-version.sh";;
     *) bad "version undeterminable" "$out";;
  esac
fi

if [ "$fail" = 0 ]; then
  echo "==> All release prerequisites present"
else
  echo "!! Release cannot proceed — see MISS lines above." >&2
fi
exit "$fail"
