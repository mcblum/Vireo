# Vireo Architecture — the mail-operation pipeline

This document exists because **roughly half of all rework on Vireo has been one
recurring bug**: user interactions (delete, arrow keys, selection) turning sluggish
because background work got in front of them. It has been "fixed" repeatedly with
ordering changes, and each new feature broke it again. This is the structural
answer, and the rules that keep it fixed. Treat every rule here as BINDING —
alongside DESIGN.md (UI standards) and STYLEGUIDE.md (components).

## The one-sentence model

**User actions touch only instant layers; everything the server needs to hear
about becomes data on a queue; one worker executes it serially; one sync runs
per drain — and interactive reads always outrank background work at the
notmuch database.**

## The four layers

```
┌───────────────────────────────────────────────────────────────────────────┐
│ L0  DISPLAY OVERLAYS                                        ~0 ms, main    │
│     optimisticallyHidden / optimisticallyRead (ThreadListModel / AppState) │
│     Pure in-memory id-sets. A delete adds the id; the inbox never shows    │
│     ids in the set. Un-delete removes it. No I/O of any kind.              │
├───────────────────────────────────────────────────────────────────────────┤
│ L1  LOCAL TRUTH                                             ~ms, durable   │
│     notmuch tags (NotmuchClient, lane: .interactive)                       │
│     The user action's tag write (+deleted, +spam, -inbox…). Local DB       │
│     only. Survives restart; feeds every view/query; the veil covers the    │
│     window until the tag's reconcile lands.                                │
├───────────────────────────────────────────────────────────────────────────┤
│ L2  THE OP QUEUE                                            NEW (2026-07)  │
│     MailOpQueue + MailIntent (App/MailOpQueue.swift)                       │
│     Every SERVER side effect a user op owes — IMAP moves for trash,        │
│     restore, spam route/rescue, folder moves — expressed as pure data      │
│     and drained by ONE serial worker. See "The queue contract" below.     │
├───────────────────────────────────────────────────────────────────────────┤
│ L3  SYNC + RECONCILE                                        post-drain     │
│     syncMail (serialized chain) → retagAfterIndex → inbox adoption →       │
│     workflow visibility sweep (0.0.57 no-flash filing: non-llm workflow    │
│     firings complete BEFORE the inboxVersion bump; capped + skip-never-    │
│     wait) → version bump → detached tail in order:                         │
│     workflows → nests → assistant → screening — then the self-heal matrix: │
│     reconcileSpamRouting / NotSpam / Restore / Trash (incl. orphan purge)  │
│     ONE sync per queue drain — never one per click. Reconciles run after   │
│     each OK sync and re-route anything the server didn't hear about.      │
└───────────────────────────────────────────────────────────────────────────┘
```

## Walkthrough: what happens when you press Delete

1. **L0** — `ThreadListModel.dismiss()`: selection advances, the thread id joins
   `optimisticallyHidden`, the row disappears. Synchronous. (`veil: hid N row(s)`
   in ~/Library/Logs/Vireo/vireo.log.)
2. **L1** — `AppState.trashWithMove`: one notmuch tag write
   (`+deleted -inbox -unread`, interactive lane), `inboxVersion` bumps, and the
   outcome event publishes — the undo log records **immediately**, so ⌘Z works
   before any network happens.
3. **L2** — the file locations captured before tagging become
   `MailIntent(kind: .trash)` entries on `AppState.mailOps`. The click handler's
   involvement ends here. **No IMAP connection, no sync, no await on anything
   slow has happened on the user's action path.**
4. The queue's worker (already running if a burst is in progress) drains intents
   serially, batched by account × kind × destination — ten rapid deletes on one
   account become ONE IMAP conversation with one `UID MOVE` batch
   (`ops: executing N intent(s) [acct|trash]`).
5. **L3** — when the queue empties, ONE `syncMail` chains
   (`mbsync` relocates files, `notmuch new` reindexes, hygiene retags), the
   list splices the changes in (lastmod window), and the veil is pruned against
   fresh truth.

**Undo before step 4 executed:** `applyInverse` restores tags (L1) and enqueues
the inverse intent (`.restoreFromTrash`). The queue cancels the pair —
`ops: N intent pair(s) cancelled out before reaching the network` — and the
server never hears about either. Delete → undo → mark-spam → undo costs zero
network operations, exactly as a queue design should.

## Inbox adoption (InboxAdoptionEngine)

`notmuch new` applies `new.tags` (`unread;inbox`) only to message-ids it has
never indexed — a new FILE joining an already-indexed message gets nothing.
Classic casualty: mail sent between two configured accounts (the local Sent
append indexes the message before the recipient's INBOX copy syncs down), plus
external moves of known messages into an inbox and undone folder moves coming
home. The adoption pass (run from `indexNewMail`, right after
`retagAfterIndex`) is the hygiene strip's symmetric half: a message that
gained a *fresh* file physically inside an account's INBOX folder re-gains
`inbox` (+`unread` when the copy is unseen). Three guards keep archived mail
archived — the `vireo::unboxed` marker Vireo's own inbox-removing verbs stamp
(tag-only archive, pending folder moves; it self-cleans once no INBOX file
has remained for a grace of 15 minutes and two passes, so an INBOX copy still
in flight when the message was moved can't arrive unmarked), APFS-birthtime freshness against the lastmod watermark (protects
pre-marker history from vault/screening lastmod bumps), and a physical-path
check that ignores Vault and All Mail copies. See the engine's header doc.

## The queue contract (MailOpQueue)

- **Intents are pure data**: `{accountMaildir, messageID, sourceFolder, kind}`.
  Kinds: `.trash`, `.restoreFromTrash(to:)`, `.routeSpam`, `.rescueSpam`,
  `.moveTo(folder:)`, `.moveBack(from:to:)`, `.addLabel(folder:)`,
  `.removeLabel(folder:)`.
- **Coalescing** (`MailOpQueue.merging`, unit-tested): an incoming intent that is
  the *inverse* of a pending one (trash↔restore, routeSpam↔rescueSpam, same
  account + message) removes both. Duplicates (reconciles re-offering owed work)
  collapse. Once an intent's batch has been handed to the executor it is
  committed — a later inverse *executes* (restores) rather than cancelling.
- **Serial worker**: one batch at a time. No concurrent per-click IMAP
  conversations competing with each other, mbsync, or the UI's notmuch reads.
- **One drain = one sync** (`onDrain` → `syncMail`), then deferred completions:
  folder-moves drop their `inbox` tag only *after* the sync has physically
  relocated the file (`postSyncInboxUntagIDs`) — the message is never invisible.
- **Failure policy**: the executor logs and moves on. Tags (L1) already hold the
  user's truth; the post-sync reconciles (L3) detect tag-vs-folder disagreement
  and re-route with a per-file attempt cap; local files whose server copy is
  definitively gone get purged (orphan cleanup). Folder moves (`.moveTo` /
  `.moveBack`) and label ops (`.addToFolder` / `.removeFromFolder`) carry their target
  in the intent, not in tags — `owedFolder` names the folder a copy must appear
  in, or disappear from — so their L3
  state is the persisted `MoveRetryStore`: a network-class failure parks the
  intent (and rolls the `inbox` tag back so the mail stays visible), and it
  re-queues after the next sync in which its account's channel succeeded — the
  channel's success is the reachability probe. The "Move failed" banner fires
  only when a move is *abandoned*: a permanent refusal (a tagged `NO`) at once,
  or the attempt/age cap later — never on a transient blip. Nothing retries in
  a loop and nothing is silently lost. A failed LABEL op rolls back its L0
  overlay instead of a tag (there is none to write) and parks the same way;
  the banner names the verb, so an abandoned label never reports a failed move.
- **Labels are additive, and one of them can delete mail** (0.0.74). `.addToFolder`
  is `UID COPY` with no expunge — the message gains a place and leaves nothing,
  which is why it must NOT strip `inbox` or veil the row the way a move does.
  `.removeFromFolder` expunges that one copy, so when it is the message's LAST copy
  expunging would destroy the mail — no Trash, no recoverable undo. So
  `TriageEngine.removeLabel` splits the batch per message
  (`MessageFolders.locationCount`): messages with other copies get
  `.removeFromFolder`, and the rest get `.moveTo` the account's ARCHIVE instead
  (INBOX when the account has none). The label still comes off; the mail
  survives; the op is an ordinary, already-tested move that undoes as a
  move-back into the label. This mirrors Gmail, where removing a last label
  leaves the message in All Mail rather than the inbox — Archive is Vireo's
  All Mail. **`.removeFromFolder` therefore never reaches the server for a
  last-copy message**, which is what makes the kind safe by construction.
  Because the split happens per message at EXECUTION time, no UI surface needs
  to know the copy count — which is why list rows and multi-selections can
  offer removal at all. `IMAPClient.removeFrom` additionally requires RFC 4315
  UIDPLUS: a bare `EXPUNGE` would take every other `\Deleted` message in that
  mailbox with it.
- **Trash-folder resolution happens at execution time** on both sides (trash
  and restore use the same explicit-override-or-LIST resolution), so undo
  records don't need to know server folder names in advance
  (`TriageEngine.resolveTrashAtExecution` sentinel).

## The interactive lane (NotmuchClient)

The other half of the fix (commit `0754ccf`), for READS: every `NotmuchClient`
call carries a lane. `.interactive` (default — reader `show`, list reload,
triage reconcile, user tag writes) takes right-of-way; `.background` (sync
retag pass, screening tag-storms, classifier, catch-up, reconcile queries,
splice probes, the splice path's sent-dates) **parks in `InteractiveGate` until
no interactive call is in flight**. Background tag writes park *before* the
write gate, never while holding it (priority inversion otherwise) — and, once
holding it, still run on the BACKGROUND lane, unparked: until 0.0.86 they ran
as interactive, which marked the gate busy and parked every background read
for the write's whole run (a 22s bulk rescreen held the new-mail splice, so
sidebar badges led the list by ~20s; `NotmuchClient.heldWriteRun`). Bulk
background writes go in pages (`SpamPipeline.clearStrangerScreening`) so
none holds the write lock long enough to stall a user's own writes. Corollary:
an interactive path must never AWAIT a background-lane call — the full
reload's own sent-dates query is interactive because it gates the user's first
paint (awaited on the background lane it parked every typing-pause reload
behind the assistant's re-classification passes — the 2026-07-12
search-latency inversion).

## One process per mail store (SingleInstanceLock)

Two Vireo processes on one maildir corrupt state no matter how correct each is
alone: mbsync races itself on the sync channels, and two notmuch writers
interleave tag/flag synchronization (field case 2026-07-07: the installed
release ran beside a dev build for hours — mail ended up `deleted`+`unread`
simultaneously, invisible locally, unread on the phone). macOS only prevents
double-launching the SAME bundle, so `SingleInstanceLock` flocks a file in the
support directory at launch; a second copy explains itself and quits. The lock
is per data dir, so `--smoke`/test runs with `VIREO_DATA_DIR` never collide.

The decision is made in `VireoLauncher.main` — the process entry point, BEFORE
the SwiftUI app exists — and recorded as a `LaunchPlan` that every start-up
with a side effect asks first. A refused copy never builds the app: no
AppState (so no config re-save, notmuch, MCP listener, sync, IDLE, timers or
workflows), no telemetry, no Sparkle; it runs a bare `NSApplication` that
focuses the owner or shows the alert, then terminates. (Until 0.0.87 the
refusal ran in `applicationDidFinishLaunching`, after all of that had
started.) The XCTest host is exempt from the refusal but runs as a scaffold:
no sync, no MCP listener, no telemetry. Launch-phase log lines carry the pid
(`[pid 7425] Vireo 0.0.87 launched`) because they interleave two processes.

## Rules for new features (this is how it stays fixed)

1. **A user action may touch L0 + one L1 tag write + an event publish + an
   enqueue. Nothing else.** If your new verb wants IMAP, a sync, or a slow
   query on the action path — it doesn't. It emits a `MailIntent` (add a kind
   if needed, with its inverse pair declared in `isInverse`).
2. **Code that runs without a user gesture passes `lane: .background`** on every
   notmuch call. No "it's just one quick query" exceptions — that is how every
   prior regression started.
3. **Never call `refreshMail`/`syncMail` from an operation.** Syncs belong to:
   the timer, the ↻ button, the queue's drain, the IDLE doorbell (IdleEngine —
   an IMAP server push requests a sync through the same serialized chain,
   scoped to the ringing account's INBOX and promoted to a full pass on
   multi-account bursts), the MCP `sync_now` tool (an explicit user-driven
   flow relayed by an agent — it joins or awaits the same serialized chain,
   never a parallel pass), and (rarely) explicit user flows like adding an
   account, spam retrain, or Empty Trash. (Send does NOT sync: it appends the
   sent copy to the local Sent maildir and reindexes — see OutboxEngine.) If
   you think you need a sync "so the change shows up", what you actually need
   is a tag (L1) — the list already reflects tags.
4. **Events publish at action time, not execution time** — the undo log,
   assistant training, and any future listener record what the user *decided*,
   immediately.
5. **Prove it with the tripwires** before shipping anything that touches this
   pipeline (all in ~/Library/Logs/Vireo/vireo.log):
   - `veil: hid N row(s)` — the keypress marker
   - `notmuch: interactive <cmd> took Nms` — any >300ms interactive call names
     its subcommand; this line appearing during your feature = you broke rule 2
   - `list: rebuild N row(s) took Nms` — table rebuilds >50ms;
     `list: spliced −R +I ~C` / `list: FULL rebuild — <reason>` name every
     table update (a FULL one outside a folder switch or re-sort is a bug)
   - `ops: executing … / cancelled out …` — queue behavior
   - `reconcile: N thread(s) in Nms` / `splice: …` — should stay ~tens of ms
   - `sync: STALLED — no progress for Nm in <stage>; N full pass(es) queued
     behind it` — a sync pass has shown no sign of life for
     `SyncStallMonitor.threshold` of awake time. Passes are serial, so this
     one line means NO mail is arriving; `<stage>` (pre-sync preparation /
     mbsync / final index / post-sync cascade) names the await that never
     returned, and the footer shows the stuck warning until `sync: moving
     again — <why>`. The threshold measures the gap since the pass last
     showed life, not its run time. Three things count: mbsync's download
     ticks, each finished post-sync step (`SyncEngine.noteCascadeProgress`),
     and `SyncLiveness.pulse()` from the I/O the pass is waiting on — every
     line an IMAP server sends, every notmuch call that returns, every file
     the vault examines. The pulse is what keeps one long batch (a server
     search per message) from reading as stuck; it rides a task-local bound
     around the pass (a fresh heartbeat per pass, so work an earlier pass
     left running cannot vouch for a later one), so new awaited work that goes through those leaves is
     covered already, and a new kind of long-running leaf must call
     `pulse()` itself. Anything awaited on the sync chain must be bounded: the
     2026-12-22 outage was an un-deadlined IMAP read in the post-sync
     cascade (now `IMAPClient.ioTimeout`).
   - `main thread: STALLED ~Nms` — the MainThreadWatchdog heartbeat caught the
     main thread blocked. This is the catch-all: lanes and rules prevent the
     KNOWN sources, the watchdog catches whatever nobody thought to lane.
     Durations are awake time (a sleep-paused clock; beats that straddle a
     sleep/wake are discarded and logged as `main thread: beat spanned system
     sleep`), and each stall report carries `last_operation` — the category of
     the log line before it (`App/StallAttribution.swift`). The watchdog's
     FIRST beat is sent before the main run loop exists, so it times the cold
     start, not a stall: it logs `launch: run loop up at Nms (main thread busy
     ~Nms before it)` instead (#24).
   - `launch: first page on screen at Nms — starting N held launch task(s)` —
     the frame holding the first list page committed; sync, IDLE, the MCP
     bind, the contacts warm start and the label index were held for it
     (`App/FirstPaintGate.swift`) and start now. Nothing a launch needs
     before its first page belongs behind the gate; nothing it doesn't
     belongs in front of it.
   - **Instruments ▸ Points of Interest** — `App/Signposts.swift` intervals
     name the usual suspects: `list reload`, `list splice` / `list FULL
     rebuild` (the table update — see DESIGN.md ▸ Tables), `post-sync
     cascade` (inside it: `index hygiene + adoption`, `index publish`,
     `after-sync maintenance`, `after-sync reconciles`), `contacts
     republish`, `folders index`, `reader thread load`, `workflow sweep`.
     Line a recorded hang up against them.

## What is deliberately NOT on the queue

- **Tag-only ops** (read/unread, flag, archive-without-folder, snooze tags):
  L1 is their entire effect; mbsync propagates flags on the normal sync cadence.
- **Reconciles** (L3): they are the self-heal lane, already serialized behind
  sync completion, and they own the orphan-purge policy. They repair; the queue
  acts.
- **Send** (`PendingSend` undo-hold → SMTP, plus `ScheduledSendEngine` for
  Send Later — scheduled drafts fire into the same `queueSend`/`performSend`
  path with the 5s hold): a distinct pipeline with its own undo semantics;
  validation happens at Send-click (see ComposeView), and again at fire time
  for scheduled sends.

## Known gaps / future work

- The L0 overlays are maintained by the list view and pruned against fresh
  query results; deriving them *from* the queue's pending intents would give
  one source of truth for "acted on but not yet indexed" (nice-to-have — the
  current pruning is correct in practice).
- `.moveTo`/`.moveBack` pairs don't auto-cancel (rare; both execute, correct
  either way). Same for `.moveTo(X)` followed by `.addLabel(X)`: the COPY finds
  nothing in the now-vacated source folder and returns it as unresolved.
  Self-correcting.
