# README screenshots

Real Vireo 0.0.76 app captures, taken September 17, 2026. All mail is synthetic,
from the Sam Finch / Little Wing Studio corpus in `scripts/demo-env-seed.py`.
The screenshot process used an isolated `VIREO_DATA_DIR` and a separate app
bundle identity so real mail, credentials, and appearance settings were not used.
No image generation or retouching was used. The draft shown was never sent.

| Asset | Purpose |
| --- | --- |
| `inbox-dark.jpg` | Default hero and GitHub dark appearance |
| `inbox-light.jpg` | GitHub light appearance |
| `saved-search.jpg` | School Nest and its domain filter |
| `compose.jpg` | Focused composer with a synthetic draft |

Each image is 1172 × 612 pixels. Keep assets local to the repository so forks
and downloaded source retain the illustrations. The README uses a `<picture>`
element with an `<img>` fallback for renderers without theme selection.

## Refreshing the captures

Use a throwaway mail store, never a live account. The corpus generator exposes
`build_corpus()`; use only that synthetic corpus, or pass `--skip-real` when
using the seeder. The general demo launcher can import sanitized real newsletters
and shares application preferences, so do not run it unchanged for public captures.

Capture the actual app at a consistent window size. Show account groups and
mailboxes expanded, a selected conversation, and a successful fixture sync.
Keep AI, telemetry, and external integrations disabled. For composer captures,
use an address under `example.test` and never send or schedule the draft.
Review every capture for private data, dialogs, errors, and unrelated windows.
Update the version and date above when replacing screenshots.
