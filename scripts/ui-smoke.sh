#!/usr/bin/env bash
# Vireo UI smoke suite — XCUITest launches the REAL app and asserts the
# "feature is invisible / app doesn't render" regression class unit tests
# can't see: menu items present (the Save As… CommandGroup regression), the
# composer opens, every settings tab renders, signatures autosave, window
# floors hold, quit/relaunch works. See TESTING.md § UI smoke tests.
#
# ⚠️  EXPLICIT-RUN-ONLY. Runs synthesized UI on the CURRENT desktop — steals
# ⚠️  focus, moves windows, quits any running Vireo. Run only when you are
# ⚠️  not using the machine, or on a CI runner.
#
# ISOLATION: each test launches the app with VIREO_DATA_DIR pointing at a
# fresh /tmp dir — the developer's real mail/config is never touched.
#
# First run per login session needs macOS Automation Mode: approve the
# authentication dialog the run pops, or grant ahead of time with
#   xcrun automationmodetool enable-automationmode-without-authentication
set -euo pipefail

REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$REPO"

# VIREO_UI_SMOKE_ONLY: space-separated -only-testing targets, e.g.
#   VIREO_UI_SMOKE_ONLY="VireoUITests/SettingsSmokeTests VireoUITests/WindowSmokeTests"
# Bisecting cross-test interference needs this: these tests share one desktop and
# one UserDefaults domain, so "passes alone, fails after X" is a real and common
# diagnosis and running the whole suite to check it wastes minutes per attempt.
# Play the CI job with it as a job variable rather than running this locally.
# NB the ${ONLY[@]+...} guard below: macOS ships bash 3.2, where expanding an
# EMPTY array as "${ONLY[@]}" under `set -u` is an unbound-variable abort. Without
# it this script dies on every ordinary (unrestricted) run. The CI runner uses
# /bin/bash 3.2 too — `env bash` does not find a newer one there.
ONLY=()
for T in ${VIREO_UI_SMOKE_ONLY:-}; do ONLY+=(-only-testing:"$T"); done
if [ ${#ONLY[@]} -gt 0 ]; then echo "ℹ Restricted run: ${VIREO_UI_SMOKE_ONLY}"; fi

xcodegen generate >/dev/null
xcodebuild -project Vireo.xcodeproj -scheme VireoUITests -configuration Debug \
  -derivedDataPath build/dd -clonedSourcePackagesDirPath build/spm \
  -destination 'platform=macOS' ${ONLY[@]+"${ONLY[@]}"} test
echo "✔ UI smoke suite passed"
