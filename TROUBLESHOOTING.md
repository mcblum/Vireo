# Troubleshooting Bundle

**Bundle format: 3** — this line states the schema this guide documents; it must
equal `TroubleshootingBundle.formatVersion` (a test pins the two together, and
`manifest.json` in every bundle carries the version the user's app stamped).

Settings ▸ Diagnostics ▸ **Generate Troubleshooting Bundle…** produces a zip a user
can attach to a bug report — enough to diagnose assistant/spam/badge/sync-class
issues without interactive back-and-forth on their machine. This document is the
contract for what's inside and how to read it — and a copy ships INSIDE every
bundle as `AGENT-GUIDE.md` (bundled as an app resource), so the instructions an
agent reads always match the app version that generated the bundle. If you
change what the bundle collects
(`Vireo/Backend/Diagnostics/TroubleshootingBundle.swift`), bump `formatVersion`
and update this file AND the disclosure text in the Diagnostics pane — all three
must agree.

## Where Vireo's data lives

Two places, by design (this regularly surprises people):

- **`~/Library/Application Support/Vireo`** — config.json, the verdict store,
  the model-call log, mbsyncrc, notmuch-config, OAuth token files. NOTE:
  `~/Library` is **hidden in Finder** by default (Go ▸ Library, or ⌘⇧. in a
  file dialog) — "the folder isn't there" almost always means this. Before the
  2026-06-29 rename the directory was `…/PureMail` (auto-migrated on first run).
- **`~/Mail`** — the maildir (the actual mail files) and the notmuch database.
  This one IS visible in the user's home folder.
- The `VIREO_DATA_DIR` environment variable relocates the support directory
  (dev/QA profiles only — never set for normal users).

Every bundle records the resolved paths in `state.json → system`
(`supportDirectoryPath`, `maildirRootPath`, `dataDirOverride`), so never guess.

## Privacy boundaries

Included: sender names, subject lines, AI-generated one-line summaries, server
hostnames, account addresses, tag COUNTS, timing/verdict metadata.
**Never included:** message bodies, attachments, passwords/tokens (those live in
Keychain and are never read), or the raw request/response text of model calls
(which embeds message content — it is stripped before packaging).

## Contents

| File | What it is | Source |
|------|-----------|--------|
| `manifest.json` | Bundle format version, app version/build, macOS version, generation time | assembled |
| `state.json` | Live state report — see below; **read this first** | assembled + live probes |
| `config.json` | The full account/server/assistant/workflow configuration | verbatim copy |
| `vireo.log` | The app's diagnostic log (bounded; includes sender/subject lines) | verbatim copy |
| `llm-verdicts.json` | The assistant's durable per-message verdict store — what the list badges render from | verbatim copy |
| `llm-calls.metadata.jsonl` | Every model call: date, model, service, verdict, latency, from, subject. `request`/`response` fields stripped | filtered copy |
| `AGENT-GUIDE.md` | This document, as shipped in the generating app version | app resource copy |
| `README.txt` | Pointer to the guide | static |

## `state.json` field guide

- **`system`** — machine + storage facts: macOS version, hardware model,
  architecture, CPU count, physical memory, free/total disk on the data volume,
  the resolved `supportDirectoryPath` and `maildirRootPath` (see "Where Vireo's
  data lives"), any `dataDirOverride`, the support-dir and maildir sizes (KB),
  and which `notmuch`/`mbsync` binaries resolve (bundled `Contents/Helpers/…`
  vs a Homebrew fallback — dev builds without bundled helpers behave
  differently). Check disk free first on any "sync stopped/index corrupt"
  report; check the paths first whenever files seem missing.
- **Assistant gates** — `llmEnabled`, `spamDetection`, `llmMode`, `summaries`,
  `llmBackend`, `llmModel`, `llmSummaryModel`, `llmBaseURL`. The auto catch-up
  pass (the ONLY thing that classifies new arrivals) requires `llmEnabled`,
  `spamDetection`, and a passing classify probe. The "Preview on recent mail"
  button does NOT require `spamDetection` — so "the preview works but new mail
  never gets badges" does not rule the gates out.
- **`classifyProbe` / `summaryProbe`** — live connectivity checks run at
  generation time against the configured classify and summary models. `reachable:
  false` on the classify probe with a working summary probe is the classic
  "summaries flow, classification silent" split (the two are often DIFFERENT
  models: check `llmModel` vs `llmSummaryModel`). The probe requires the model
  name to appear in the server's installed list (exact, or as a `name:` prefix —
  note `qwen2.5:7b` does NOT match `qwen2.5:7b-instruct`).
- **`llmPreviewing` / `llmSummarizing`** — a pass in flight at generation time.
  Persistently true across bundles = a wedged pass (every catch-up skips).
- **`inboxFolderClause`** — empty string silently disables both the catch-up and
  the preview pass (no inbox-role folders resolved for any account).
- **`catchUpWindowSelector` / `catchUpWindowMatchCount` /
  `catchUpWindowMatchesWithStoreEntry`** — the EXACT notmuch query the catch-up
  runs, how many messages it currently matches (capped at 500), and how many of
  those already have a verdict-store entry. A large match count that never
  shrinks between two bundles = the pass isn't consuming its window. Matches
  that have store entries which are summary-only = the
  sparkles-but-no-badge shape (see below).
- **`catchUpWindowClauseCounts`** (format 3) — the same window built up clause by
  clause, each entry ANDing one more onto the last, with a live count per step.
  Read top to bottom: the step where the count collapses names the clause that
  emptied the window. (Added after a field bundle showed
  `catchUpWindowMatchCount: 0` over a store with visibly-unbadged inbox mail and
  nothing else in the bundle could say which clause was responsible.)
- **`tagCounts`** — raw counts for the pipeline's working tags. Sanity checks:
  `llm-reviewed` ≈ `llm-spam + llm-ham + trusted-skips`; a big `llm-error` count
  = chronic model failures; `spam-routing` stuck high = filings the server never
  confirmed.
- **`verdictCounts` / `verdictCountsLast48h` / `newestVerdictDate`** — the shape
  of the store the badges render from. Healthy machines show `ham`/`spam`/
  `trusted` accumulating daily. `summary` entries dominating the last 48h while
  `ham`/`spam` are absent = classification is not recording.

## Debugging guide (for an agent handed a bundle)

1. **Start with `state.json`.** Check the gates, both probes, and
   `inboxFolderClause`. Most "assistant went quiet" reports die here.
2. **Then `vireo.log`.** The two load-bearing line families:
   - `llm: <model> <ms> → <verdict> · <from> · <subject>` — one per
     classification call. On a healthy machine these appear within minutes of
     mail arriving. Where they STOP is when classification stopped.
   - `assistant: catch-up skipped/halted — <reason>` — every declined pass
     states why (spam detection off, busy, no inbox folders, model unreachable).
3. **Cross-check `llm-calls.metadata.jsonl` against `llm-verdicts.json`.** A
   `spam`/`ham` call for a message that shows a different (or no) verdict in the
   store = a recording bug — that's a real code defect, not config.
4. **Known symptom signatures:**
   - *Rows show only a sparkles pill (no OK/Spam badge)* — the store entry for
     those messages has `verdict: "summary"`, created by summarize-on-view (the
     reader's 2s-dwell auto-summary) on mail classification never reached. The
     sparkles prove the row↔store id lookup works; the question is always "why
     didn't the catch-up classify" → step 1 + 2.
   - *Badges appeared for "Preview on recent mail" but never for new arrivals* —
     preview and catch-up have different gates (see above); check
     `spamDetection` and the classify probe.
   - *Whole panel shows "Error" rows* — check verdict distribution first; in
     0.0.40 a rendering bug mislabeled summary entries as errors (fixed 0.0.41).
5. **Compare two bundles a day apart** when a single snapshot is ambiguous —
   `catchUpWindowMatchCount` shrinking (or not) and `verdictCountsLast48h` tell
   you whether the pipeline is moving.
