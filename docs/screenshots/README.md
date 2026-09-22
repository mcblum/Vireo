# README screenshots

Real Vireo 0.0.82 app captures, retaken September 22, 2026. All mail is synthetic,
from the Sam Finch / Little Wing Studio corpus in `scripts/demo-env-seed.py`,
seeded with `VIREO_DEMO_SKIP_REAL=1 scripts/demo-env.sh reset` into the isolated
`~/VireoDemo` store, so no real mail or credentials were used. No image
generation or retouching was used. The draft shown was never sent.

| Asset | Purpose |
| --- | --- |
| `inbox-dark.webp` | Hero in every README appearance |
| `saved-search-dark.webp` | Dark School Nest and its domain filter |
| `compose-dark.webp` | Dark composer with a synthetic draft, slash menu open |
| `inbox-light.jpg` | Older 0.0.79 light capture; not used in the README |
| `saved-search.jpg` | Older 0.0.79 light capture; not used in the README |
| `compose.jpg` | Older 0.0.79 light capture; not used in the README |

The dark captures are 1889 × 1034 pixels, 2× (taken on a scaled Retina
display), and trimmed exactly to the window: the drop shadow is cut away along
its alpha edge and the window's rounded corners stay transparent, so the images
sit cleanly on any page background. They are WebP to keep that transparency at
about 105 KB each; a JPEG flattens the corners and the shadow into a visible
border, which is what the previous set did.

The same three files are published on nationalmachine.io/apps/vireo/ and
dearvireo.com (the `national-machine-web` repo); replace them there together.

## Refreshing the captures

Use a throwaway mail store, never a live account. The corpus generator exposes
`build_corpus()`; use only that synthetic corpus, or pass `--skip-real` when
using the seeder. The general demo launcher can import sanitized real newsletters
and shares application preferences, so do not run it unchanged for public
captures — `VIREO_DEMO_SKIP_REAL=1 scripts/demo-env.sh reset` is the safe form,
and the current set was built with it.

Docker must be running for the demo's IMAP fixture. Capture the actual app at
one window size for the whole set (don't resize between shots), with
⌘⇧4 then Space then click the window. Trim the shadow off each capture along its
alpha channel rather than by eye, and export WebP. Show the
account groups, a selected conversation, and a successful fixture sync. The
MAILBOXES section is COLLAPSED in the current set — it pushed the Nests down the
sidebar and competed with them for attention (owner ruling, 2026-09-18).
Keep AI, telemetry, and external integrations disabled. For composer captures,
use an address under `example.test` and never send or schedule the draft.
Review every capture for private data, dialogs, errors, and unrelated windows.
Update the version and date above when replacing screenshots.
