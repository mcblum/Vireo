# Workflows — spec (SHIPPED, 0.0.36 → 0.0.38)

> **New to workflows?** Start with [WORKFLOWS-GUIDE.md](WORKFLOWS-GUIDE.md) —
> triggers/actions/template variables in plain language plus worked examples.
> This file is the implementation spec: data model, exact semantics, decision
> log, and sequencing.

Status: IMPLEMENTED · Owner: Matt · Written 2026-07-08, updated 2026-07-12 (0.0.38)

> Implementation notes: engine = `Backend/Workflows/` (WorkflowEngine +
> WorkflowStateStore + WorkflowActivityLog + WorkflowTemplate + WorkflowWebhook
> + PipelineWorkflowMigration + WorkflowScheduler + WorkflowReminderTrigger +
> WorkflowManualRun + WorkflowEngineLLM + WorkflowLLM + WorkflowApplyScope +
> WorkflowHistogram), model = `Models/Workflow.swift`, UI =
> `Features/Settings/WorkflowsSettings.swift`, MCP tools in
> `Backend/MCP/MCPTools.swift`. The v1 engine + all v1 actions incl. `webhook`
> shipped in 0.0.36; §8 (pipelines stored/executed as workflows) shipped in
> 0.0.37; the Wave 2 triggers (`messageSent`, `scheduled`, `reminderFired`,
> manual run-on-selection), the `llm` action, and the MCP three-step
> test/apply flow all shipped in 0.0.38 — see §10 for the full sequencing.

Mail automation: **trigger → condition → actions**, n8n-shaped but Vireo-flavored.
The headline use case is LLM authorship — you tell Claude:

> "Write me a workflow that takes all school emails for my kids, sorts them
> into the School folder, and sends me a Slack message."

and Claude creates it through the MCP server. You review and enable it.

---

## 1. Design principles

1. **Conditions are the search language.** No node graph, no new boolean DSL.
   A workflow's condition is ONE friendly-syntax query (`from:*@lakecountryschool.org
   is:unread`), compiled by the same `SearchQueryTranslator` the search bar and
   MCP tools use. It already does AND/OR/NOT/parens/regex, and every LLM that
   can drive Vireo's `search_mail` can already write one. Testability for free:
   paste the condition into the search bar and SEE what matches.
   **Conditions never match mail living in a Trash or Spam/Junk folder unless
   they explicitly opt in** (RULED 2026-08-01, after a retroactive
   `from:*chewy*` apply resurrected never-read mail out of Trash — externally
   deleted mail carries no `deleted` tag, so only its folder identifies it).
   The opt-in is the condition "specifically stating" it wants that mail:
   naming a folder (`folder:`/`path:`), scoping with `in:trash`/`in:spam`
   (only that place), or revealing with `with:trash`/`with:spam` (normal
   scope plus the normally-hidden mail). The guard is a folder exclusion
   composed once in `workflowMatchSelector`
   (`AppState.trashSpamExclusion` — pure, tested), so every automatic
   trigger slice, the preview pane, MCP `test_workflow`, and retroactive
   apply all share it. Sent-role folders are deliberately NOT excluded — the
   `messageSent` trigger lives there.
2. **Actions are the existing verbs.** Move/archive/tag/flag/read run through
   AppState's triage machinery on the mail-events bus — undo, spam training,
   assistant reconcile, and the activity log all keep working. A workflow is
   not a second mail-mutation path; it's a robot clicking the same buttons.
3. **Declarative JSON in config.json.** Human-readable (`"folder": "School"`,
   not UUIDs — the server-rename cascade precedent), editable in Settings ▸
   Advanced, versionable, and exactly the shape an LLM can emit.
4. **Agents propose, the user disposes.** A workflow created via MCP arrives
   **disabled** with a pending-review flag. Vireo surfaces it (badge on
   Settings ▸ Workflows + a banner); the user reads the plain-English summary
   and enables it — by clicking Enable in Settings, or by telling the agent
   to in chat, in which case the agent relays the summary and calls
   `enable_workflow` with `confirm: true` only after the user's explicit yes
   (a workflow that still needs a webhook-host or model-call grant refuses:
   those grants are Settings-only). No standing automation ever starts
   running because an LLM said so — the yes is always the human's. (Same
   posture as "agents can never send mail".)
5. **Nothing leaves the machine without opt-in, ever.** The `webhook` action is
   the one egress: each distinct host is authorized once, explicitly, at
   enable time, and every firing is logged. SECURITY.md gains a row.

## 2. Data model

```jsonc
// config.json
"workflows": [
  {
    "id": "9C3A…",                    // UUID, assigned by Vireo
    "name": "Kids' school mail",
    "enabled": true,                  // MCP-created workflows start false
    "source": "mcp",                  // "user" | "mcp" — shown in UI
    "trigger": "messageReceived",     // see §3
    "condition": "from:(*@lakecountryschool.org or *@lakecountryschoolnews.org)",
    "stopProcessing": false,          // true = later workflows skip this message
    "actions": [                      // run in order; see §4
      { "type": "move",    "folder": "School" },
      { "type": "webhook", "url": "https://hooks.slack.com/services/…",
        "body": "School mail: {{subject}} — {{from}}" },
      { "type": "markRead" }
    ]
  }
]
```

Decode tolerantly (the NotificationPipeline pattern): unknown keys ignored,
missing optionals defaulted, an unknown action type disables the workflow with
a visible "needs a newer Vireo" note rather than failing the whole config.

**Template variables** in string fields: `{{subject}}`, `{{from}}` (alias
`{{sender}}`), `{{fromAddress}}`, `{{to}}` (alias `{{recipient}}`), `{{date}}`,
`{{messageID}}`, `{{snippet}}` (first ~200 chars, plain-text), `{{summary}}`
(the assistant's one-liner — single-match renders wait up to 45s for it; a
batch never does, see §4's `notify` row), `{{body}}` (the full message text,
plain-text, capped ~8,000 chars — the one variable that pulls the whole
message into a template; see the egress note on `webhook`/`llm` in §4).
`{{llm}}` / `{{llm.field}}` — outputs of an earlier `llm` action in the same
workflow (empty until it runs; fallback chains apply, e.g.
`{{summary|snippet}}`). `{{count}}` / `{{matches}}` — run-level variables with
values in batched/scheduled runs: how many messages the run matched, and
their subjects one per line (capped at 10, "… and N more"); empty on a plain
single arrival. No arbitrary code, no shell. (Full canonical list:
`WorkflowTemplate.variableNames`/`reservedNames`.)

## 3. Triggers

v1 shipped ONE trigger; the enum exists so more slot in without migration.

| Trigger | v | Fires |
|---|---|---|
| `messageReceived` | 1 | A message NEW to the store matches the condition after a sync/index pass |
| `reminderFired`   | 2 — SHIPPED 0.0.38 | A reminder/snooze wake matches the condition |
| `messageSent`     | 2 — SHIPPED 0.0.38 | A sent copy lands matching the condition |
| `scheduled`       | 2 — SHIPPED 0.0.38 | Re-evaluate the condition daily at a set time ("digest unread newsletters at 5pm") |

`messageReceived` semantics (the NestNotifier/pipeline machinery, generalized):
- Evaluated once per index tick over the lastmod window (the splice pipeline
  already computes changed threads — reuse it; no whole-store rescans) —
  **ANDed with the `vireo::fresh` arrival marker since 0.0.58** (stamped by
  `new.tags` on messages genuinely new to the store, stripped once the
  tick's consumers run). The lastmod window alone fired on RETAGS: the v4
  re-screen heal bumped 90k old messages into every workflow's window and
  notify pipelines announced weeks-old mail (field find 2026-08-04).
  Consequences: mass retags of any origin can never impersonate arrivals;
  and an adoption re-inboxing a KNOWN message no longer fires
  `messageReceived` (it isn't new to the store — the spec's own words).
  Nest notifications consume the same marker (NestNotifier). The strip
  clears markers up to the pass's revision AND, by id, every message the
  pass acted on — a firing's own tag lands above that revision (0.0.87 CI
  find: otherwise the handled arrival kept its marker and one later retag
  read as an arrival to a newly enabled workflow).
- **Two-phase since 0.0.57 (no-flash filing; whole-firing shape owner-ruled
  2026-08-03).** Phase one is the *visibility sweep*: the same arrival pass
  run inline inside the index tick BEFORE the `inboxVersion` bump, so a
  workflow-filed arrival never appears in the inbox (Apple Mail files rules
  before the inbox shows the message; so do we). The sweep runs WHOLE
  firings — not split halves — for workflows without `llm` actions: verb tag
  writes are awaited, webhook transport detaches (guards/budget/receipt
  still spend inline), notify banners keep their deferred `{{summary}}`
  transport, and captures never retry via the sync chain (the sweep runs
  inside it). Phase two is the detached pass, unchanged: it completes
  everything the sweep deferred — llm workflows (a model gate deciding
  visibility can't be pre-render, so those still flash), backfill-sized
  ticks (≥ `workflowArrivalCap` fresh ids abort the sweep wholesale, before
  any markSeen — render latency outranks the polish), overlapped passes
  (the sweep skips rather than waits), and an unstopped llm workflow's
  later-in-array successors on a message (its gate may stop them; the pass
  re-walks that message in array order). The sweep never primes and never
  advances watermarks — the pass stays the sole watermark owner, so an
  interrupted sweep loses nothing; the seen-ring (marked by whichever phase
  executes) keeps at-most-once, receipts stay one per firing stamped
  `arrival`, and undo stays one ⌘Z group per firing.
- **Once per message per workflow.** A persisted seen-watermark
  (`workflow-state.json`: per-workflow lastmod + recent message-id ring)
  guarantees at-most-once even across relaunches. First pass after enabling
  primes silently (no retroactive storm over 87k messages — the NestNotifier
  lesson).
- **The offline gap fires; downloads don't (0.0.64, RULED 2026-08-08).**
  Arrival windows come from each workflow's PERSISTED watermark alone —
  across relaunches — so mail that arrived while Vireo was closed still gets
  "Email is received" processing (and no-flash filing, via the sweep) on the
  next launch's catch-up sync. The pre-0.0.64 session fire-floor
  re-armed at every launch and silently swallowed exactly that gap (field
  find 2026-08-08: the Medium digest filed at 8:10 every morning the app was
  running, stranded in the inbox the one morning it wasn't). What suppresses
  instead (`WorkflowStateStore` settle state, both persisted):
  an UNSETTLED store — first-ever download, pre-0.0.64 upgrade (one last
  gap adopts silently at update, then it settles), or a rebuilt index's new
  dbUUID — and an open account-add **backfill window**
  (`beginBackfillWindow`, survives quitting mid-download). Both adopt every
  window silently while watermarks advance; the settle (`recordSettle`, at
  afterSync's floor-arming moment) fast-forwards marks THEN stamps — the
  order is the race-freedom. The storm guards are unchanged and carry the
  load the floor used to: `vireo::fresh` keeps retag storms out of the
  mark-to-now window, `workflowArrivalCap` keeps mass imports out, and the
  dbUUID check re-primes rebuilt indexes. Visible consequence, intended: a
  notify workflow now banners at launch for matching mail that arrived while
  closed (batched per workflow per tick, capped).
- A message can match several workflows: they run in array order;
  `stopProcessing` short-circuits (Mail.app rules semantics).
- **Drafts never fire workflows** (RULED 2026-07-12): both index-driven
  slices — and the `scheduled`/`reminderFired` slices too — carry
  `and not tag:draft` (`workflowScopedSelector`). A draft autosave is a new
  file for the same logical message; without the exclusion an arrival
  workflow could template `{{body}}` from a half-written draft into a
  webhook or model call, and a sweep could spam/move a draft. Manual
  "Run Workflow ▸" is exempt — the selection is the user's explicit
  authority (it never evaluates this selector).

`messageSent` semantics (SHIPPED 0.0.38 — the same index-tick machinery,
different store slice):
- Rides the SAME engine pass as `messageReceived` — a sent copy lands via the
  local Sent APPEND + index or via a Sent-folder sync, and both funnel through
  the index tick. Same lastmod window, same per-workflow watermark + seen-ring,
  same silent priming on enable (no storm over historical sent mail).
- **The trigger scopes the selector, not a new evaluator**
  (`AppState.workflowScopedSelector`): `messageSent` = condition AND the
  sent-role folder clause (the Sent view's own `MailFolder` classification);
  `messageReceived` = condition AND NOT that clause. The scopes PARTITION
  arrivals, so a message can never fire both trigger kinds — sent workflows
  never see received mail and vice versa. Before any sent folder has synced, a
  `messageSent` workflow matches NOTHING (fails closed, never the whole store).
- Preview pane, MCP `test_workflow`, and retroactive apply all evaluate the
  same scoped selector — what you see is the slice that fires.

`scheduled` semantics (SHIPPED 0.0.38 — its own timer wake into the shared
executor, never the index tick):
- **Schedule shape (v1): daily at a time of day** — `"schedule": {"kind":
  "daily", "at": "17:00"}` (24-hour, local time) on the workflow. No cron
  grammar; the spec's canonical cases are "nightly" and "at 5pm". The shape
  decodes tolerantly by `kind`, so a future Vireo's weekly/cron form parks the
  workflow ("needs a newer Vireo") instead of misfiring daily; a missing
  `schedule` key means the deterministic fallback (daily 09:00), and a missing
  `kind` means daily. UI: the trigger picker's "Every day at a time" + an At
  field; MCP `upsert_workflow` validates kind and time.
- **Store slice: the whole store** — minus Trash/Spam folders. A scheduled
  evaluation re-asks the CONDITION (which carries its own constraints —
  `is:unread`, `date:..7d`); no arrival scoping, because a retention sweep's
  whole point is matching mail that arrived long ago. Standard exclusions
  (deleted/spam tags) still apply, and so does the trash/spam FOLDER guard
  (§1): a sweep never touches mail living in Trash or Spam unless its
  condition opts in with `folder:`/`in:trash`/`in:spam`/`with:…`.
- **At-most-once per window, dedupe BY window.** Each run covers one slot
  (that day's fire time). The slot is recorded — and the per-window acted ring
  reset — BEFORE acting (`WorkflowStateStore.beginScheduledRun`), so a
  relaunch/refire inside the window skips (never double-acts), while the next
  window starts clean: a nightly sweep re-acts on a message it acted on
  yesterday if it still matches. State is the same durable
  `workflow-state.json` mark, extended tolerantly (`lastScheduledFire`).
- **Priming: enabling never storms the store.** Enable/save stamps
  "considered up to now"; the first run is the NEXT scheduled time. (Want it
  now? Retroactive apply through the preview pane is the explicit path.)
- **Missed-fire rule (v1): catch up within 12h, else skip.** One timer is
  armed for the earliest next fire; a fire missed while the app was closed or
  the Mac asleep still runs on launch/wake if it's ≤ 12h stale, otherwise it's
  skipped and the next scheduled time fires normally. At most ONE catch-up per
  workflow — only the latest slot is considered, windows never stack. Live
  wake and catch-up share one predicate (`WorkflowScheduleRule.dueSlot`,
  injected-clock tested).
- **Digests ride the §8 batched-notify path**: one run collects every match
  into ONE "<subject> (+N more)" banner per workflow. Runs use the retroactive
  caps (2,000 messages, 20 webhooks) and never wait on `{{summary}}`; activity
  receipts carry `origin: "scheduled"`.

`reminderFired` semantics (SHIPPED 0.0.38 — the escalation trigger, "a
reminder on mail from the client fires → also hit the webhook that pages
me"):
- **Wake source: the reminder store's wake, never the index tick.** Both
  kinds — a plain "Remind Me" and a snooze coming back — go through the SAME
  single wake implementation (`AppState.wake(_:cancelBanner:)`), whether it
  fires via the precise pre-banner timer or the launch/sweep catch-up, so a
  `reminderFired` workflow escalates regardless of which path woke it.
  Evaluation runs AFTER that function's own tag writes land (the message is
  re-tagged unread, a snooze's tags restore), so a condition like `is:unread`
  sees the post-wake state.
- **Scope is the ONE fired message, and the condition IS evaluated** — unlike
  a manual run, which never re-asks the condition at all
  (`AppState.reminderFiredMatchSelector` ANDs the compiled, scoped condition
  with that single message's id). The trigger's own scope composition
  (`workflowScopedSelector`'s `.reminderFired` case) is unscoped like
  `scheduled` — full store shape — because the real selectivity comes from
  being anded with one message id at the call site, not from the scope
  itself; the preview pane and MCP `test_workflow`, which have no single
  message to scope to, show that unscoped form store-wide as a sanity check
  on the condition, not a forecast of which reminder wakes next.
- **Mail.app rules semantics on that one message.** Every enabled,
  non-parked `reminderFired` workflow is checked against the fired message in
  config order; `stopProcessing` short-circuits later workflows the same way
  an arrival tick does (`AppState.reminderFiredRunList` — a pure decision seam
  over a caller-supplied match set, tested without a notmuch harness).
- **Repeatable BY FIRING, not by message — an intentional escalation
  semantic.** A reminder-fired run never touches `WorkflowStateStore` (the
  arrival watermark/seen-ring) — `origin: .reminder` joins `.manual` as the
  two origins where `WorkflowRunOrigin.marksSeenRing` is false. One firing
  runs each matching workflow at most once, but if the SAME reminder is
  re-snoozed and wakes again later, its workflows can run again: re-paging on
  a second snooze is the point, not a bug. A reminder-fired run can never
  suppress — or be suppressed by — a later arrival/apply/scheduled/manual
  firing either.
- **Never a live arrival:** `origin: .reminder`'s `isLiveArrival` is false —
  the reminded mail is old, so a `notify`/`webhook` action never waits on the
  45s `{{summary}}` transport; it renders whatever fallback chain the
  template carries, immediately.
- **Caps, consent, budget: identical to retroactive apply** (`workflowApplyWebhookCap`
  per firing; the same per-host webhook consent, failing closed on an
  unauthorized host). One coalesced notify batch per firing (§8 machinery,
  kept for consistency though one message rarely needs it).

**Manual run-on-selection (SHIPPED 0.0.38) — a run ORIGIN, not a trigger:**
`trigger` stays whatever the workflow was authored with; running it from the
message list's context menu ("Run Workflow ▸") is orthogonal, the same way
`apply`/`scheduled` are executor origins layered on top of a workflow's own
trigger. `AppState.runWorkflowOnSelection` is `applyWorkflowRetroactively`
pointed at a selection instead of the condition's matches
(`WorkflowManualRun.swift`):
- **The selection IS the scope — the condition is never re-evaluated.** The
  user explicitly chose these messages; a workflow whose condition wouldn't
  match still runs its actions on them. This is macro semantics, not search
  semantics — the opposite of every other trigger/origin, all of which ask
  the condition first.
- **Eligibility: every non-parked workflow with at least one action, enabled
  or not** (`AppState.eligibleForManualRun`). A disabled workflow with actions
  is exactly "a macro that never auto-fires" — the trust on-ramp this trigger
  exists for. Parked (`needsNewerVireo`) and zero-action workflows never
  appear in the menu.
- **Selection resolution:** a thread selection expands to every message in
  that thread (`AppState.manualRunSelector` — the same `thread:<id>` scope the
  other context-menu triage verbs use), not just the row's `topMessageID`.
- **Repeatable BY DESIGN — no seen-ring or watermark touch.** Unlike arrival
  (watermark+ring), apply (one-shot mark), and scheduled (per-window ring),
  origin `.manual` never calls into `WorkflowStateStore`
  (`WorkflowRunOrigin.marksSeenRing` is false only for `.manual`). The click
  is the authority: running the same workflow twice on the same selection
  acts twice, and a manual run can never suppress a later arrival firing.
- **Caps, consent, budget: identical to retroactive apply.** Same
  `workflowApplyCap`/`workflowApplyWebhookCap`, same per-host webhook consent
  (an unauthorized host still fails closed with a receipt — no new consent
  UI), one coalesced notify banner per run (§8 batching). `origin: .manual` is
  never a live arrival, so it never waits on `{{summary}}` — a context-menu
  click is a synchronous gesture, not a background sweep.
- **Feedback is the existing machinery, no new UI:** affected rows update via
  the normal mail-events reload, and triage actions land on the normal
  grouped-undo toast ("Undo workflow '<name>'") exactly like a live arrival's
  — `MailEventSource.workflow(name:runID:)` is origin-agnostic.

## 4. Actions

v1 — all local, all built on existing verbs, plus one gated egress:

| Action | Params | Notes |
|---|---|---|
| `move`       | `folder` | Account-relative folder name; real server-side move, undoable. Nested ("Work/Clients") allowed |
| `addToFolder`   | `label` | APPLIES a label — the message gains a place and leaves nothing (Gmail semantics; it can carry several). `UID COPY`, undoable. Nested allowed |
| `removeFromFolder`| `folder` | Removes it from ONE folder, leaving the others. **Never deletes mail:** when that folder holds the message's only copy, the message is MOVED to the account's archive (INBOX if it has none) instead of being expunged — the same thing Gmail does by keeping a copy in All Mail. The split is per message in `TriageEngine`, so UI, workflows and MCP all inherit it |
| `archive`    | — | |
| `trash`      | — | |
| `markSpam`   | — | Trains bogofilter like a click. RULED 2026-07-12: a message the user explicitly marked NOT spam is skipped — receipt "markSpam: skipped — user marked not spam", no training — checked against both the `llm-user` tags and the durable verdict store; the guard lives at markSpam execution, so arrival, scheduled, reminder, retroactive apply, and manual runs all inherit it |
| `markRead`   | — | |
| `flag`       | — | |
| `tag`        | `add: [..], remove: [..]` | Raw notmuch tags — power users; feeds nests/queries |
| `notify`     | `priority: timeSensitive/standard/quiet`, `sound` (default true) | The existing pipeline banner, templated body. One arrival tick that fires the same workflow's notify for N>1 messages posts ONE banner ("<subject> (+N more)", the pipeline shape); a lone match keeps full template rendering incl. the deferred `{{summary}}`. `sound` is the pipeline's independent toggle (§8 fidelity). |
| `setReminder`| `after: "2h" / at: "18:00"` | Rides the reminder store |
| `webhook`    | `url`, `method` (POST), `body` (templated), `headers?` | THE bridge to Slack/HA/ntfy/n8n itself. Per-host consent at enable; 10s timeout; failures logged, never retried into a storm (3 attempts, exponential, then drop + log) |
| `llm` | `prompt` (templated), `fields?` (name → instruction, or `{instruction, oneOf: [allowed values]}`), `output?` (default `llm`), `gate?`, `model?`, `scope?` (`message`/`run`) | ONE call to the configured assistant engine (Settings ▸ Assistant — the API endpoint or, since 0.0.40, on-device Apple Intelligence; never any other endpoint). Outputs bind as `{{llm}}` / `{{llm.field}}` for LATER actions in the array — so move folders, tag names, notify/webhook bodies, and setReminder times can be model-directed; failure/timeout/budget-skip ⇒ empty outputs (fallback chains apply) and, with `gate`, remaining actions skip — fail closed. HARD RULE: a `move` folder — or an `addToFolder`/`removeFromFolder` folder — templated from an llm output must name a `oneOf` (choice) field; the model cannot invent folders. Folder targets get NO `freeform` escape hatch of the kind `tag` has: a stray tag is recoverable, but a hallucinated folder name either conjures one server-side or resolves to a real one and expunges a copy of the message. `tag` names still allow `freeform: true` (values sanitized to the tag charset). `scope: "run"` = digest synthesis: per-message prompt blocks collect (1,000 chars each, 25 max) and ONE call fires at end of run, binding into the batched notify body. 30s timeout. Consent + per-workflow daily call budget at enable time (§4.1); 25 calls/arrival tick, 20/retroactive apply. Every call audited (`llm-calls.jsonl` + activity log) |

**4.2 Auto-creating the target.** `move` and `addToFolder` create the folder in
the receiving account when it is missing (local maildir + server CREATE +
SUBSCRIBE; the queue's `[TRYCREATE]` path is the fallback if the op races
ahead). Whether a NESTED name may be created depends on who chose it, not on
its depth (`WorkflowFolderPolicy`): a **static, author-written** name creates
at any depth — the user typed it into the editor — while a **templated** name
creates only at top level, so a hallucinated `Q3/Clients/Acme` can't conjure a
folder tree. `removeFromFolder` never creates anything; a miss is simply a label the
message doesn't have, and the receipt says so.

**4.1 `llm` consent & budget.** Approval is per workflow: enabling a workflow
with llm actions asks once, plainly — what leaves (the fields the prompt
names; `{{body}}` = full text ≈8,000 chars), where (the assistant engine —
with the Apple Intelligence backend the call is on-device and nothing leaves
the machine), and how much (`llmBudget`, default 50 model calls per local
day, editable 1–500).
The stored budget IS the consent: `llmBudget` absent ⇒ the action fails
closed, exactly like an unauthorized webhook host. Spend persists across
enable/disable toggles (`workflow-state.json` — a toggle must not be a budget
bypass), resets daily, and is dropped with the workflow. Exhaustion = skip +
receipt + a badge on the Settings row; never a banner storm. MCP upserts that
add or change llm actions clear the budget — any change to what the model
would see routes back through human consent. Retroactive apply,
run-on-selection, and reminder-fired runs spend the same budget, capped 20
calls per run, stated in the apply confirmation. Priming never calls the
model, and the preview pane never simulates one.

**Deliberately NOT in v1** (each needs its own consent design):
- `forward` / `autoReply` / anything that SENDS mail (the "agents can never
  send mail" line holds for robots too; a compose-draft-for-review action is
  the acceptable future shape)
- `runShortcut` (macOS Shortcuts — tempting, arbitrary-execution surface)

## 5. Execution semantics

- Actions run **in order**, on the main actor via AppState verbs; a failed
  action logs and CONTINUES to the next (a dead Slack hook must not strand
  the move). Exception: if `move` fails, dependent later actions still run —
  they're message-scoped, not folder-scoped.
- **Sweep vs pass (0.0.57):** an arrival firing executes in whichever phase
  reaches it first (§3's two-phase `messageReceived`), and exactly one of
  them — the sweep marks the seen-ring before executing, so the pass's
  `hasSeen` filter skips swept messages; a swept firing is never split, so
  nothing here changes: one receipt (origin `arrival`), one runID / ⌘Z
  group, same verb path. The only observable differences in a swept firing:
  it completed before the message could render, and a `webhook` receipt
  reads "(sending)" — transport detached so the render edge never sits
  behind a 10s attempt; late failures still land via the retry chain's
  failure receipts.
- **Loop safety:** actions do not re-trigger workflows. The seen-set is
  checked before evaluation, and workflow-initiated tag/move changes are
  attributed (`source: workflow`) on the mail-events bus so the engine skips
  its own wake. A workflow whose action un-matches its own condition is fine;
  one that re-matches another workflow's condition runs that one ONCE (seen-set
  still guards per-message).
- **Activity log:** every firing appends to `workflow-activity.json` — message
  identity (id + subject/from snapshot), workflow, actions taken/failed
  (skip receipts verbatim), timestamp, `origin` (the `WorkflowRunOrigin` raw),
  and since 0.0.38 the engine `runID` (ties a batch's receipts together and
  matches the undo group's `MailEventSource.workflow(runID:)`; decoded
  tolerantly — older receipts render without it). Capped at 500 entries,
  oldest pruned. Two viewers: the per-workflow "Recent activity" card in
  Settings ▸ Workflows, and the cross-workflow **Workflow activity** tab in
  the assistant panel (`Features/Assistant/WorkflowActivityView.swift`) —
  filterable (workflow / problems-only / free text), context-scoped to the
  selected message, receipt detail with Open Message. The same auditability
  contract as the assistant's verdict log.
  Undo: triage actions land on the normal undo stack, grouped ("Undo workflow
  'Kids' school mail'").

## 6. MCP surface

**Connecting an agent (0.0.37+):** Settings ▸ MCP ▸ "Connect an agent"
has a harness picker — Claude Code, Claude Desktop, Codex CLI, OpenCode,
Cursor, Gemini CLI, or a generic `mcpServers`-shaped JSON for anything else
— each rendering a copy-paste connect snippet (a CLI one-liner for harnesses
that have one; a config.toml/JSON block + "paste into ~/..." caption
otherwise). Claude Desktop is special-cased: its config file is stdio-only
and its cloud-side custom connectors can't reach 127.0.0.1, so its snippet
bridges through `npx mcp-remote` (needs Node). Every
snippet is a pure function of (port, auth token) — `Backend/MCP/
MCPConnectSnippet.swift`, `MCPHarness.snippet(port:token:)`, unit-tested per
harness × auth-on/off — and stays live as the port or "Require
authentication" changes. The picker choice persists via `@AppStorage`
(`MCPHarness.storageKey`). This section covers the tool surface those agents
talk to once connected.

New tools (all behind the existing opt-in server + its auth token):

| Tool | Does |
|---|---|
| `list_workflows`   | Full definitions + enabled/pending state + recent activity counts |
| `upsert_workflow`  | Create/update. Validates schema, compiles the condition, resolves folder/label names (warning when none exists, and distinguishing "created on first fire" from "nothing to remove"), rejects unknown actions. **Created/updated workflows are DISABLED + pending-review** — the response says so and tells the agent to direct the user to Settings ▸ Workflows |
| `delete_workflow`  | Only workflows with `source: "mcp"`; user-created ones refuse. Requires `confirm: true` — the user may have edited it since the agent created it (agents ask before destroying anything) |
| `test_workflow`    | Dry-run: evaluates the SAME condition × trigger slice a real firing sees (`workflowMatchSelector`) and returns the true total match count, a daily histogram (last 7 days + older), a small sample (date/from/subject), and the static action plan. No side effects. The agent's self-check loop — same evaluation the UI preview pane (§7) renders. Works on enabled AND disabled workflows |
| `apply_workflow`   | v1.5, rescoped 0.0.38: retroactive apply over a scoped slice of existing matches (§9 item 2, §6.1 below). Requires the workflow to be ENABLED already, an explicit `scope` (max_messages / newer_than_days / message_ids), **and `confirm: true`** — the user's explicit go-ahead relayed from conversation. Naming the scope is no longer the confirmation by itself |
| `enable_workflow`  | Flips an existing workflow ON — only with the user's relayed yes (`confirm: true` required; without it the error tells the model to ask the user first) and only when enabling needs NO new grant. A workflow still needing webhook-host or model-budget consent gets a structured refusal (`webhook_consent_needed` / `llm_consent_needed`) naming Settings ▸ Workflows — those grants are Settings-only. Enabling primes the watermark; nothing fires retroactively |
| `disable_workflow` | Flips a workflow OFF — no confirm handshake (turning automation off is the conservative direction). Routes through the same state path as the Settings toggle, so the watermark drops and re-enabling never back-fires over the disabled stretch |
| `run_workflow`     | Shipped 0.0.39: runs an ENABLED workflow on an explicit `message_ids` list — the manual "Run Workflow ▸" origin over MCP (macro semantics: condition not re-evaluated, repeatable, no seen-set; refuses disabled workflows, unlike the in-app context menu) |

Authoring flow Claude follows: `test_workflow` the condition → refine →
`upsert_workflow` → relay the summary; Matt enables in Settings ▸ Workflows,
or says "turn it on" and Claude calls `enable_workflow` with `confirm: true`
(webhook/model grants stay Settings-only) → once enabled, `test_workflow`
again (now scoped) to confirm impact → ask Matt, then `apply_workflow` with
that same scope and `confirm: true`.

### 6.1 MCP three-step flow (SHIPPED 0.0.38)

Matt's ruling, verbatim: "I would want to ask Claude what would be affected
if I ran the workflow it made, and then if it says '23 messages over the
last 4 days' then I want to ask it for a preview (dry run) and then allow it
to run the workflow." The three MCP calls that answer that, in order:

1. **`test_workflow`** (no `scope`, or a broad one) — "what would be
   affected?" Returns `total_matches` plus a `histogram` (`recent_days`: one
   `{date, count}` per of the last 7 calendar days, newest first; `older`:
   everything before that) — the numbers behind "23 messages over the last 4
   days". Also a `sample` (date/from/subject, no bodies, `limit` capped 50)
   and the static `plan` (the workflow's action summary lines, unrendered —
   a model-directed value like `move to {{llm.folder}}` stays a literal
   template; `llm_note` says so explicitly, mirroring the Settings preview
   pane's caption). Read-only, no llm calls, works whether or not the
   workflow is enabled yet.
2. **`test_workflow`** again, this time WITH the `scope` the agent intends
   to apply (`max_messages` / `newer_than_days` / `message_ids` — e.g. the
   ids from step 1's `sample`) — "here's the dry run for exactly what I'm
   about to run." Same read-only contract; the selector is the identical one
   `apply_workflow` would use with that same scope object.
3. **`apply_workflow`**, id + that same `scope` + `confirm: true` — runs it
   for real, through `AppState.applyWorkflowRetroactively` (`origin: .apply`),
   the same executor the Settings ▸ Workflows "Apply" button and the
   retroactive-apply caps use (§9 item 2): 2,000 messages / 20 webhooks /
   20 llm calls per apply, daily llm budget respected, every firing logged.
   **Requires the user's explicit go-ahead in conversation** — without
   `confirm: true` the tool refuses and tells the model to ask first; the
   scope alone stopped being the confirmation when `enable_workflow` landed.
   **Requires the workflow to be enabled** — a disabled workflow gets a
   structured `refused` reply naming the enable paths (Settings ▸ Workflows,
   or `enable_workflow` with the user's relayed yes), never a way to apply
   around the enable gate (webhook-host and model-call consent live in
   Settings only). The
   response states the true `matched_in_scope` count, `applied` (post-cap),
   per-action `action_tallies`, and `skipped` reasons — silent truncation is
   forbidden: a scope matching more than the cap says so explicitly
   ("matched N in scope, acting on the newest 2000").

`scope` composes with the workflow's condition via **AND only** — it can
narrow what runs, never widen it. `message_ids` still has to pass the
condition (an id that no longer matches is dropped, not force-run).
An apply also rides the trash/spam folder guard (§1): a retroactive run
never drags mail out of Trash or Spam folders unless the condition opted in
(`folder:`/`in:trash`/`in:spam`/`with:…`) — the resurrection incident that
ruled this was precisely an apply.
`max_messages` is a ceiling on the query's `limit`, not a match filter, so
`test_workflow`'s `total_matches` (unbounded by `max_messages`) and
`apply_workflow`'s `matched_in_scope` can legitimately exceed what actually
ran — that gap is always disclosed, never silent.

## 7. UI (Settings ▸ Workflows)

v1 is review-first, not editor-first (authoring happens via Claude or the
JSON editor):
- List: name, plain-English rendering ("When mail from *@lakecountryschool.org
  arrives → move to School, Slack, mark read"), enable toggle, source badge
  (Claude/you), pending-review highlight, per-row activity count.
- **Detail = the PREVIEW PANE (Datadog-style, Matt's ruling 2026-07-08).**
  Like writing a Datadog log rule: the workflow's condition is live-evaluated
  against the real store and the pane shows what WOULD happen —
  - the matching messages (newest first, capped display, true total count),
  - per message, the concrete action plan ("→ School · webhook slack.com ·
    mark read") with template variables rendered from the real message,
  - updating live as the condition/actions are edited (600ms debounce, the
    search bar's own discipline; queries are millisecond-cheap).
  This pane IS the review step for a pending MCP-created workflow, the Test
  button, and the gateway to retroactive apply (§9 item 2) — one surface, three jobs.
- A visual builder for conditions is explicitly v2+ — the spec's bet is that
  query-as-condition + LLM authoring + the preview pane make hand-built rule
  UIs less urgent.

## 8. Pipelines migration — SHIPPED 0.0.37

`NotificationPipeline` is a workflow with `trigger: messageReceived` +
`actions: [notify]`. Each pipeline is now stored/executed AS a workflow; the
Settings ▸ Notifications pipelines UI stays as a simple lens over the
notify-only, `.pipeline`-marked workflows. `workflows` is the ONE source of
truth; `config.json`'s old `pipelines` array is dropped on first save.

How it landed (`PipelineWorkflowMigration`):
- **Batched notify first** (the deferral reason): a workflow's `notify` now
  batches per-workflow, per-tick into one "<subject> (+N more)" banner — the
  pipeline behavior — so the migration changes nothing a user sees. A single
  match still renders its full template (incl. the 45s `{{summary}}` defer,
  which a batch skips). Retroactive apply coalesces to one banner too.
- **One-time, tolerant, idempotent.** `loadConfig`/`applyJSON` fold stored
  pipelines into workflows (id preserved), then clear the array — a second run
  sees nothing to do, and a re-entry never duplicates (guarded by id). A
  pipeline has no unknown-action surface; the model's existing tolerant decode
  still parks a genuinely unknown workflow (`needsNewerVireo`) without eating
  config.
- **Active stays active.** An enabled pipeline becomes an enabled workflow and
  primes its watermark SILENTLY on the first engine tick — the no-watermark →
  prime path, identical to any enable, never a retroactive storm.
- **Where they render.** Migrated pipelines appear ONLY in the pipelines lens,
  not the Settings ▸ Workflows list (`editorWorkflows` filters out
  `isPipelineShaped`) — least surprise, no double-editing. A `.pipeline`
  workflow hand-edited to grow a real action stops being pipeline-shaped and
  reappears in the Workflows list rather than vanishing.
- **Fidelity.** The lens keeps its independent sound toggle because the
  `notify` action carries `sound`; the banner title stays "New in <name>" for
  lens rules. Grouped undo, activity receipts, `source: workflow` attribution,
  and the 200-msg/tick cap all apply to migrated pipelines like any workflow.

## 9. Decisions & open questions

1. **Slack: webhook-only in v1.** RULED (Matt, 2026-07-08). Slack incoming
   webhooks cover it; Vireo stays vendor-free. A `slack` sugar-action may come
   later.
2. **Retroactive apply: YES, through the preview pane.** RULED (Matt,
   2026-07-08). The preview (§7) shows the true match count and per-message
   action plans; an "Apply to these N messages" button runs the workflow over
   the existing matches after one confirmation. Applies run through the same
   engine path (logged, undoable as a group, seen-set marked so arrival
   processing never double-fires). Webhook actions during a retroactive apply
   are rate-limited (batched/coalesced or capped with a warning) — 4,000
   Slack pings is never what anyone meant.
3. **Per-account scoping** (open): condition can express it (`path:` clauses),
   but a first-class `account:` field might read better in the UI.
   Lean: condition-only.
4. **Where does `scheduled` rank?** RULED — 0.0.38, second in the Wave 2 order
   (§10). The newsletter-digest trigger is the most requested non-arrival shape;
   it drags in timer infra + dedupe-by-window, and reuses the batched-notify path
   shipped in 0.0.37 (§8). SHIPPED 0.0.38 — semantics in §3.
5. **Mail that arrived while Vireo was closed fires arrival workflows.**
   RULED (Matt, 2026-08-08): "once we have that timestamp set and the initial
   sync is complete, use it — if messages arrived after it, they get the
   workflows, even if Vireo was totally closed." The timestamp IS the
   persisted per-workflow watermark; suppression became explicit persisted
   state (unsettled store / account-add backfill window) instead of a
   session floor. SHIPPED 0.0.64 — semantics in §3's offline-gap bullet.

## 10. Sequencing

- **0.0.36 (SHIPPED 2026-07-08):** everything above except §8 — engine,
  all v1 actions including `webhook` (per-host consent, SECURITY.md row 12),
  template vars (incl. `{{summary}}` w/ 45s deferred render, `{{body}}`,
  fallback chains, JSON auto-escaping), the full Settings editor (trigger
  section, chip conditions via SearchConditionEditor, hybrid move picker w/
  folder auto-create), create-from-Search/Nest, MCP tools, grouped undo.
- **0.0.37 (SHIPPED 2026-07-10):** §8 pipelines-as-workflows — batched notify
  (`WorkflowNotifyBatch`) landed first, then the one-time tolerant migration
  (see §8), so digest-shaped `scheduled` workflows can reuse the batched-notify
  path. Also the SearchBarView/SearchConditionEditor unification onto
  `SearchEditorCore` (the editing-glue housekeeping below — now DONE). No new
  triggers shipped in 0.0.37: `messageReceived` is still the only live trigger.

### 0.0.38 — Wave 2 triggers, SHIPPED (ruled with Matt, 2026-07-08; all 5 landed 2026-07-12)

The trigger enum (§3) reserved these as `v2`; this wave built all five, in the
ruled priority order below — the whole wave shipped in a single release.

1. **`messageSent` trigger — SHIPPED (2026-07-12)** — fires when the user's
   sent copy lands. Auto-file sent mail by recipient; with `setReminder` it's
   follow-up tracking ("mail to the client → remind me in 4 days"). See §3
   for the shipped semantics; the trigger picker in Settings ▸ Workflows now
   persists ("Email is received" / "Email is sent"), and later triggers reuse
   the same seam (`WorkflowTrigger.isIndexDriven` + the scoped selector).
2. **`scheduled` trigger — SHIPPED (2026-07-12)** — daily re-evaluation for
   per-message retention rules ("nightly: archive read newsletters older
   than 7d") and digests (ONE notify for N matches, the 0.0.37 batched-notify
   path). Shipped semantics in §3: daily-at-a-time shape (tolerant by kind),
   full-store slice, at-most-once per window with dedupe-by-window,
   prime-at-enable, 12h missed-fire grace. The executor seam it generalized:
   `AppState.WorkflowRunOrigin` (arrival/apply/scheduled) — manual
   run-on-selection adds `.manual` to the same enum and reuses
   `executeWorkflow` + `WorkflowNotifyBatch` exactly like
   `runScheduledWorkflow` does.
3. **Manual "Run on selection" — SHIPPED (2026-07-12)** — a workflow invoked
   from the message list's context menu ("Run Workflow ▸"); workflows as
   reusable triage macros and the trust on-ramp for automation. Shipped
   semantics in §3: the retroactive-apply executor (`applyWorkflowRetroactively`)
   pointed at a selection instead of the condition's matches
   (`AppState.runWorkflowOnSelection`) — the selection IS the scope (condition
   never re-evaluated), every non-parked workflow with actions is eligible
   (enabled or not), thread selection expands to every message in the thread,
   and runs are repeatable by design (no seen-ring touch —
   `WorkflowRunOrigin.marksSeenRing`).
4. **`reminderFired` trigger — SHIPPED (2026-07-12)** — a snooze/reminder wake
   matching the condition escalates (banner/webhook). Shipped semantics in
   §3: wake source is the reminder store's single `wake(_:cancelBanner:)`
   implementation (both the precise timer and the sweep/catch-up path), scope
   is the ONE fired message with the condition re-evaluated against it
   (unlike a manual run), `stopProcessing` short-circuits later workflows on
   that message (`AppState.reminderFiredRunList`), and runs are repeatable BY
   FIRING — `origin: .reminder` never touches the arrival watermark/seen-ring
   (joins `.manual` on `WorkflowRunOrigin.marksSeenRing == false`), so a
   re-snoozed reminder that wakes again can escalate again.
5. **`llm` action — SHIPPED (2026-07-12)** — summarize/extract-then-act
   INSIDE Vireo (closes the loop the `webhook`+`{{body}}`→Ollama pattern only
   half closed). Shipped semantics in §4 (the action row) and §4.1 (the
   consent design it needed: per-workflow daily model-call budget, budget
   presence IS consent, fail-closed guard chain, 25/tick + 20/apply run
   caps). One call to the assistant server only; outputs re-enter the
   template system (`{{llm.field}}`, pre-seeded empty, dotted tokens);
   `gate` fails closed; choice fields (`oneOf`) are the hard rule for
   model-directed `move` targets; `scope: "run"` is the scheduled-digest
   shape. Engine in `Backend/Workflows/WorkflowEngineLLM.swift`, pure helpers
   in `WorkflowLLM.swift`.

Rejected for good: read-state triggers (fuzzy semantics, race-prone).
Done in 0.0.37: SearchBarView migrated onto SearchConditionEditor (one
implementation of the editing glue).
