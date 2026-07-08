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

xcodegen generate >/dev/null
xcodebuild -project Vireo.xcodeproj -scheme VireoUITests -configuration Debug \
  -derivedDataPath build/dd -clonedSourcePackagesDirPath build/spm \
  -destination 'platform=macOS' test
echo "✔ UI smoke suite passed"
