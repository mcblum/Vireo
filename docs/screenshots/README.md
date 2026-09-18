# README screenshots

Real Vireo 0.0.79 app captures, retaken September 18, 2026. All mail is synthetic,
from the Sam Finch / Little Wing Studio corpus in `scripts/demo-env-seed.py`.
The screenshot process used an isolated `VIREO_DATA_DIR` and a separate app
bundle identity so real mail, credentials, and appearance settings were not used.
No image generation or retouching was used. The draft shown was never sent.

| Asset | Purpose |
| --- | --- |
| `inbox-dark.jpg` | Hero in every README appearance |
| `inbox-light.jpg` | Original light capture; not used in the README |
| `saved-search-dark.jpg` | Dark School Nest and its domain filter |
| `saved-search.jpg` | Original light capture; not used in the README |
| `compose-dark.jpg` | Dark composer with a synthetic draft, slash menu open |
| `compose.jpg` | Original light capture; not used in the README |

Each image is 1272 × 792 pixels, trimmed to the window (the capture's drop
shadow is cropped off, so the assets butt cleanly against a page background).
They are 1× — the display they were taken on runs unscaled, so a window capture
there is one pixel per point no matter what the screenshot tool does. Retaking
them on the built-in Retina display would yield 2×; check with
`screencapture -R x,y,100,100` and see whether the file is 100 or 200 px wide. Keep assets local to the repository so forks
and downloaded source retain the illustrations. The README always displays the dark captures, regardless of the reader’s theme.

## Refreshing the captures

Use a throwaway mail store, never a live account. The corpus generator exposes
`build_corpus()`; use only that synthetic corpus, or pass `--skip-real` when
using the seeder. The general demo launcher can import sanitized real newsletters
and shares application preferences, so do not run it unchanged for public
captures — `VIREO_DEMO_SKIP_REAL=1 scripts/demo-env.sh reset` is the safe form,
and the current set was built with it.

Capture the actual app at a consistent window size (1272 × 792 here). Show the
account groups, a selected conversation, and a successful fixture sync. The
MAILBOXES section is COLLAPSED in the current set — it pushed the Nests down the
sidebar and competed with them for attention (owner ruling, 2026-09-18).
Keep AI, telemetry, and external integrations disabled. For composer captures,
use an address under `example.test` and never send or schedule the draft.
Review every capture for private data, dialogs, errors, and unrelated windows.
Update the version and date above when replacing screenshots.
