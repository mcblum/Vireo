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
- [ ] CI green on this branch — link the green starfish pipeline here:

<!-- Remember: local-green ≠ CI-green (TESTING.md ▸ CI). CI runs on the self-hosted
     macOS runner — Xcode 26 SDK on macOS 15 — so macOS-26 APIs COMPILE but can crash
     at runtime on the runner; guard them with a runtime `#available` skip, not just a
     compile guard. Merge only after the branch pipeline is green. -->
