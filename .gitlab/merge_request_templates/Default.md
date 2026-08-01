<!-- Title: conventional-commit style — feat:/fix:/refactor:/docs:/test:/chore:/perf:/ci: -->

## Why

<!-- The problem or ruling this serves — not a restatement of the diff. -->

## What

<!-- Short summary of the change. Screenshots or a recording for anything visual. -->

## Checks

- [ ] Unit suite green locally (`xcodebuild … test`)
- [ ] `scripts/self-smoke.sh` passes
- [ ] `xcodegen generate` re-run if files were added/removed/renamed
- [ ] New behavior ships with tests (isolated via the seams in TESTING.md)
- [ ] UI changes follow DESIGN.md / STYLEGUIDE.md (cite the rule if it speeds review)
- [ ] Anything touching notmuch/sync/queue follows ARCHITECTURE.md's lane rules
- [ ] Branch pushed to the `github` CI mirror — link the green Actions run here:

<!-- Remember: local-green ≠ CI-green (TESTING.md ▸ CI) — the macos-15 runner has a
     smaller type-check budget, and macOS-26-only SDK symbols need #if compiler guards.
     Merge only after the mirror's Actions run is green. -->
