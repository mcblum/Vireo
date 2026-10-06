import Foundation

/// The Workflows engine (WORKFLOWS.md): evaluates the index-driven triggers
/// (`messageReceived`, `messageSent` — same tick, different store slice)
/// once per index tick over the lastmod window, and executes their actions
/// through AppState's existing triage verbs — the ARCHITECTURE.md contract
/// holds because a workflow action IS a user action minus the click: one L1
/// tag write + an event publish + an enqueue, never a direct IMAP call or sync.
///
/// Every notmuch read here is `lane: .background` (rule 2): the engine runs
/// off the sync tick, never on a user gesture. Loop safety is structural —
/// the per-workflow seen-ring (WorkflowStateStore) guarantees at-most-once per
/// message per workflow, so a workflow whose actions bump lastmod (its own
/// tags, another workflow's) can never re-fire on the same message.
extension AppState {

    /// Per-workflow ceiling on messages considered in one tick. Arrivals are
    /// small (one sync's worth); anything bigger means a rebuilt index or a
    /// mass retag, where firing thousands of actions is never what anyone meant.
    static let workflowArrivalCap = 200
    /// Webhook firings allowed in one arrival tick — a mailing-list burst
    /// shouldn't turn into a notification storm on the receiving end.
    static let workflowTickWebhookCap = 50
    /// Retroactive apply bounds: messages per run, webhook firings per run
    /// ("4,000 Slack pings is never what anyone meant" — WORKFLOWS.md §9.2).
    static let workflowApplyCap = 2000
    static let workflowApplyWebhookCap = 20

    /// Why the executor is running a workflow on a message: a live arrival
    /// (index tick), an explicit retroactive apply, a scheduled run, a manual
    /// run-on-selection, or a reminder/snooze wake. Only live arrivals ever
    /// wait on `{{summary}}` — batch origins act on mail the assistant never
    /// scanned, and N × 45s is not a plan. The origin is stamped on every
    /// activity receipt.
    enum WorkflowRunOrigin: String {
        case arrival, apply, scheduled, manual, reminder
        var isLiveArrival: Bool { self == .arrival }
        /// Whether this origin consults/writes the per-workflow seen-ring.
        /// Arrival, apply, and scheduled all guarantee at-most-once (each in
        /// their own way — the watermark+ring, a one-shot mark, the
        /// per-window ring). `manual` and `reminder` are the deliberate
        /// exceptions (WORKFLOWS.md §3): a run-on-selection is a macro, not an
        /// arrival guard — the user's click is the authority, and running the
        /// same workflow twice on the same selection must act twice.
        /// `reminder` is an escalation, not an arrival guard either — a
        /// re-snoozed reminder that fires again later must be able to
        /// escalate again, so a reminder-fired run never touches the arrival
        /// watermark/ring at all (WorkflowReminderTrigger.swift). Runs never
        /// touch the ring, so nothing about a manual or reminder run can ever
        /// suppress a later arrival/apply/scheduled firing either.
        var marksSeenRing: Bool { self != .manual && self != .reminder }
    }

    /// Mutable spend-tracking for one engine run (class so the per-message
    /// execution loop can decrement it without inout-across-await). Also
    /// carries the run's shared render state: the per-workflow run-level
    /// template overlay ({{count}}/{{matches}}) and the run-scoped llm
    /// collections that flush into ONE call at end of run.
    final class WorkflowRunBudget {
        var webhooksRemaining: Int
        var webhookCapHit = false
        var llmRemaining: Int
        let llmCap: Int
        var llmCapHit = false

        /// Run-level template variables per workflow, set by the run's caller
        /// BEFORE messages execute (Amendment 2: model-free, batched runs).
        struct RunOverlay {
            var count: String
            var matches: String
        }
        var runOverlay: [UUID: RunOverlay] = [:]

        /// One run-scoped llm action's collected per-message prompt blocks
        /// (design §6). Budget/name copied at collect time so the flush can't
        /// race a config edit mid-run.
        struct RunScopeLLM {
            let workflowID: UUID
            let workflowName: String
            let llmBudget: Int?
            let fields: [WorkflowLLMField]
            let output: String
            let model: String
            var blocks: [String] = []
            var total = 0
        }
        private(set) var runScopeOrder: [String] = []
        private(set) var runScope: [String: RunScopeLLM] = [:]

        init(webhooks: Int, llm: Int) {
            webhooksRemaining = webhooks
            llmRemaining = llm
            llmCap = llm
        }

        func collectRunScope(workflow: Workflow, actionIndex: Int,
                             fields: [WorkflowLLMField], output: String,
                             model: String, block: String) {
            let key = "\(workflow.id.uuidString)#\(actionIndex)"
            if runScope[key] == nil {
                runScopeOrder.append(key)
                runScope[key] = RunScopeLLM(workflowID: workflow.id, workflowName: workflow.name,
                                            llmBudget: workflow.llmBudget, fields: fields,
                                            output: output, model: model)
            }
            if runScope[key]!.blocks.count < WorkflowLLM.runBlockLimit {
                runScope[key]!.blocks.append(String(block.prefix(WorkflowLLM.runBlockCap)))
            }
            runScope[key]!.total += 1
        }
    }

    /// One tick's `notify` firings, collected so the engine can post ONE banner
    /// per workflow instead of one per message (§8 batching — the pipeline
    /// contract). `executeWorkflow` records here as it runs each message; the
    /// caller flushes once at the end (`flushNotifyBatch`). Grouping is
    /// per-workflow, then per delivery style — different workflows, or the same
    /// workflow's differing priorities/sounds, never merge into one banner.
    final class WorkflowNotifyBatch {
        struct Pending {
            let priority: NotificationPipeline.Priority
            let sound: Bool
            let template: String
            let messageID: String
            let subject: String
            let from: String
            let context: WorkflowTemplate.Context
            /// True only for a live single-match render awaiting {{summary}} —
            /// a batch never waits (see flush).
            let summaryPending: Bool
            /// Whether the user authored a body template (vs. the "from —
            /// subject" default). A batched banner renders a CUSTOM template
            /// against the run-level context; the default keeps the pipeline
            /// "(+N more)" shape.
            var hasCustomTemplate = false
        }
        struct Group { let title: String; let condition: String; var pendings: [Pending] }
        /// Insertion-ordered so banners post in workflow-array order.
        private(set) var order: [UUID] = []
        private(set) var groups: [UUID: Group] = [:]

        func add(workflowID: UUID, title: String, condition: String, _ pending: Pending) {
            if groups[workflowID] == nil {
                order.append(workflowID)
                groups[workflowID] = Group(title: title, condition: condition, pendings: [])
            }
            groups[workflowID]?.pendings.append(pending)
        }

        /// One banner to post. The batching DECISION lives here (pure, tested):
        /// a lone pending renders its full template; N pendings collapse to
        /// ONE banner over the whole bucket — the pipeline "<subject> (+N
        /// more)" shape, or the custom template rendered against the
        /// run-level context when one was authored (see flush).
        enum Banner {
            case single(Pending)
            case batched(bucket: [Pending])
        }

        /// The banners for one workflow's tick: split by delivery style
        /// (priority + sound) preserving arrival order — a workflow with two
        /// notify actions of different priorities yields two banners, each
        /// internally batched — then single-vs-batched per style bucket.
        static func banners(for pendings: [Pending]) -> [Banner] {
            var order: [String] = []
            var buckets: [String: [Pending]] = [:]
            for p in pendings {
                let key = "\(p.priority.rawValue)#\(p.sound)"
                if buckets[key] == nil { order.append(key) }
                buckets[key, default: []].append(p)
            }
            return order.compactMap { buckets[$0] }.map { bucket -> Banner in
                bucket.count > 1 ? .batched(bucket: bucket) : .single(bucket[0])
            }
        }

        /// The batched banner's body — the pipeline phrasing, one place.
        static func batchedBody(subject: String, extra: Int) -> String {
            "\(subject)  (+\(extra) more)"
        }
    }

    // MARK: - Arrival evaluation (the index-driven triggers)

    /// One pass over the lastmod window for every enabled index-driven
    /// workflow — `messageReceived` AND `messageSent` ride the same tick; the
    /// trigger only changes which slice of the store the selector sees
    /// (`workflowTriggerScope`). Called from `indexNewMail()` on changed
    /// passes (the NestNotifier cadence) and after a workflow is enabled (to
    /// prime its watermark). Self-guards overlap.
    func runWorkflows() async {
        // A tick that lands while a pass is running must NOT be dropped: the
        // running pass captured its revision BEFORE this tick's mail was
        // indexed, and quiet syncs used to never re-check — so an arrival could
        // sit unprocessed until the NEXT changed pass, minutes later (field
        // find 2026-07-16: a GlitchTip alert filed 6 minutes late because a
        // post-launch screening backfill held the flag through its arrival
        // tick). Coalesce instead: remember the tick, re-run when the pass ends.
        guard !workflowRunInFlight else {
            workflowRerunRequested = true
            DebugLog.log("workflow: tick overlapped a running pass — follow-up queued")
            return
        }
        workflowRunInFlight = true
        defer { workflowRunInFlight = false }
        repeat {
            workflowRerunRequested = false
            await runWorkflowsPass(mode: .full)
        } while workflowRerunRequested
    }

    /// The pre-render visibility sweep (ROADMAP §0.0.57 "no-flash workflow
    /// filing"): the SAME arrival pass, run inline from `indexNewMail` BEFORE
    /// the `inboxVersion` bump so a workflow-filed arrival never appears in
    /// the inbox. Whole firings, not split halves (owner-ruled 2026-08-03):
    /// inside a firing the only non-detached work is tag writes and an
    /// op-queue append — notify posting, webhook transport, and `{{summary}}`
    /// waits are already deferred. Workflows with llm actions never sweep (a
    /// model gate deciding visibility can't be pre-render); the detached pass
    /// picks them up unchanged. Never waits on a running pass — a skipped
    /// sweep means that one tick flashes, which the burst cap deems
    /// acceptable and a stall never is.
    func sweepWorkflows() async {
        guard !workflowRunInFlight else {
            DebugLog.log("workflow sweep: skipped — a pass is in flight (this tick may flash)")
            return
        }
        workflowRunInFlight = true
        let signpost = Signposts.begin("workflow sweep")
        defer { Signposts.end(signpost) }
        defer { workflowRunInFlight = false }
        await runWorkflowsPass(mode: .sweep)
    }

    /// `.full` is the detached arrival pass, byte-for-byte the pre-sweep
    /// behavior. `.sweep` is the pre-render subset: no priming, no watermark
    /// advance (the pass stays the sole watermark owner — everything the
    /// sweep skips or breaks on is rediscovered there, and the seen-ring
    /// dedupes what already ran), llm workflows deferred, verbs awaited,
    /// webhook transport detached, and a backfill-sized tick aborts wholesale.
    enum WorkflowPassMode { case full, sweep }

    private func runWorkflowsPass(mode: WorkflowPassMode) async {
        workflowState.retain(ids: workflows.map(\.id))
        let active = workflows.filter { $0.enabled && !$0.needsNewerVireo && $0.trigger.isIndexDriven }
        // Sweep: workflows that ask the model are never executed pre-render —
        // discovered only so stopProcessing bookkeeping stays in array order.
        let deferredIDs: Set<UUID> = mode == .sweep
            ? Set(active.filter(\.hasLLMActions).map(\.id)) : []
        if mode == .sweep, deferredIDs.isEmpty == false, deferredIDs.count == active.count { return }
        guard let rev = (try? await notmuch.databaseRevision()) ?? nil else { return }
        // Recorded even when no workflow is active: the fresh-marker strip is
        // gated on this, and markers must never accumulate store-wide just
        // because the user has no workflows (the nest notifier reads them too).
        if mode == .full { workflowLastArrivalRev = rev.revision }
        guard !active.isEmpty else { return }

        // Which messages are NEW to each workflow since its watermark. The
        // suppression gate (0.0.64, replacing the session fire-floor): an
        // UNSETTLED store (initial download, pre-0.0.64 upgrade, rebuilt
        // index) or an open account-add backfill window adopts every window
        // silently — the end-of-pass advance still carries the marks. A
        // settled store fires from each PERSISTED mark alone, which is what
        // lets mail that arrived while Vireo was closed still fire on the
        // next launch's catch-up sync (the 2026-08-08 Medium-digest field
        // find). Read ONCE at pass start — a settle landing mid-pass can't
        // flip a running pass (the old floor's "a value, not a flip" rule).
        let suppressed = workflowState.isBackfillSettling
            || !workflowState.hasSettled(dbUUID: rev.uuid)
        var freshByWorkflow: [UUID: [String]] = [:]
        for wf in active {
            guard let mark = workflowState.watermark(for: wf.id), mark.dbUUID == rev.uuid else {
                // First pass after enabling (or a rebuilt index) primes silently —
                // no retroactive storm; that path is explicit and user-confirmed.
                // The sweep never primes: a primed workflow fires on nothing in
                // this window anyway, and priming is the pass's job.
                if mode == .full {
                    workflowState.prime(wf.id, revision: rev.revision, dbUUID: rev.uuid)
                    DebugLog.log("workflow: primed “\(wf.name)” at lastmod \(rev.revision)")
                }
                continue
            }
            // Suppressed (see above) → adopt this window silently. The
            // end-of-pass advance carries the mark past everything indexed,
            // and `recordSettle` fast-forwards marks BEFORE stamping, so
            // nothing adopted can re-fire once suppression lifts.
            guard !suppressed else { continue }
            // "New" starts at this workflow's persisted watermark — across
            // relaunches, not clamped to the session: the offline gap is
            // exactly the mark-to-now window. `vireo::fresh` below keeps
            // retag storms out of it; the cap keeps mass imports out.
            let windowFloor = mark.lastmod
            guard rev.revision > windowFloor else { continue }
            // `tag:vireo::fresh` is load-bearing: the lastmod window alone
            // fires on RETAGS (the v4 re-screen heal bumped 90k old messages
            // into every workflow's window — notify pipelines announced
            // weeks-old mail, 2026-08-04). Fresh = genuinely new to the
            // store, stamped by new.tags, stripped after the tick's
            // consumers run (see clearFreshArrivalMarkers).
            let selector = "(\(workflowMatchSelector(wf))) and tag:\(NotmuchClient.freshTag)"
                + " and lastmod:\(windowFloor + 1)..\(rev.revision)"
            let ids = (try? await notmuch.messageIDs(matching: selector,
                                                     limit: Self.workflowArrivalCap,
                                                     lane: .background)) ?? []
            // Backfill / mass-retag window — the intent `workflowArrivalCap`
            // was named for ("anything bigger means a rebuilt index or a mass
            // retag, where firing thousands of actions is never what anyone
            // meant"), now actually enforced on the arrival pass and not just as
            // a query ceiling. A window this size is a new account's years of
            // history streaming in over many sync ticks, a rebuilt index, or a
            // mass re-tag — never organic arrival. Priming silences only the
            // FIRST tick, so every later batch of the same initial download
            // would otherwise fire: the "thousands of 'new message' banners for
            // 2021 mail" field report (2026-08-06). Adopt the whole window
            // silently — the end-of-pass watermark advance carries the mark past
            // it (so it never re-fires) and NOTHING runs for backfilled mail
            // (no banner, tag, move, or webhook). Organic arrivals (< cap) are
            // unaffected; this is the same threshold the sweep already treats as
            // backfill.
            if ids.count >= Self.workflowArrivalCap {
                DebugLog.log("workflow: “\(wf.name)” arrival window hit the \(Self.workflowArrivalCap) cap (backfill) — adopting silently, no actions fire")
                continue
            }
            let fresh = ids.filter { !workflowState.hasSeen($0, workflow: wf.id) }
            if !fresh.isEmpty { freshByWorkflow[wf.id] = fresh }
        }

        // Per-message execution, workflows in array order, stopProcessing
        // short-circuiting (Mail.app rules semantics). A message skipped by a
        // stop is still marked seen — it was considered; it must not fire late.
        let matched = orderedUnion(active.compactMap { freshByWorkflow[$0.id] })
        // Burst cap: a backfill-sized window means a rebuilt index or mass
        // retag — the sweep aborts BEFORE any markSeen (a pure no-op; the
        // detached pass re-derives the identical window and fires normally).
        // A flash on a backfill is acceptable; delaying the render is not.
        if mode == .sweep, matched.count >= Self.workflowArrivalCap {
            DebugLog.log("workflow sweep: \(matched.count) fresh ids — backfill-sized, deferring whole tick to the async pass")
            return
        }
        if !matched.isEmpty {
            DebugLog.log("workflow\(mode == .sweep ? " sweep" : ""): \(matched.count) fresh message(s) to process")
            // Only the pass hands ids to the strip: the sweep runs before it in
            // the same tick (its verbs awaited, so below the pass's revision),
            // and may stop short of a deferred workflow that still needs the marker.
            if mode == .full { workflowProcessedSinceStrip.formUnion(matched) }
            let budget = WorkflowRunBudget(webhooks: Self.workflowTickWebhookCap,
                                           llm: Self.workflowTickLLMCap)
            // Run-level template overlay per workflow ({{count}}/{{matches}}
            // — Amendment 2); the matches subjects cost a search, so only
            // workflows whose templates ask pay for it.
            for wf in active {
                guard let fresh = freshByWorkflow[wf.id] else { continue }
                if deferredIDs.contains(wf.id) { continue }   // sweep never runs these
                var matches = ""
                if WorkflowTemplate.uses(wf, anyOf: ["matches"]) {
                    let selector = "(" + fresh.map { NotmuchClient.idTerm($0) }.joined(separator: " or ") + ")"
                    matches = await workflowRunMatches(selector: selector, total: fresh.count)
                }
                budget.runOverlay[wf.id] = .init(count: String(fresh.count), matches: matches)
            }
            let notify = WorkflowNotifyBatch()
            var runIDs: [UUID: UUID] = [:]   // one undo group per workflow per tick
            for wf in active { runIDs[wf.id] = UUID() }
            for mid in matched {
                var stopped = false
                messageWalk: for wf in active where freshByWorkflow[wf.id]?.contains(mid) == true {
                    // Sweep boundary: an unstopped deferred (llm) workflow gets
                    // the message NEXT — its gate may stop everything after it,
                    // so nothing from here on runs or marks seen pre-render.
                    // The pass re-walks this message from the same point in
                    // array order (watermarks untouched, these ids unseen).
                    if mode == .sweep, !stopped, deferredIDs.contains(wf.id) { break messageWalk }
                    workflowState.markSeen([mid], workflow: wf.id)
                    if stopped { continue }
                    await executeWorkflow(wf, on: mid, runID: runIDs[wf.id] ?? UUID(),
                                          origin: .arrival, budget: budget, notify: notify,
                                          preRender: mode == .sweep)
                    if wf.stopProcessing { stopped = true }
                }
            }
            let runOutputs = await finishWorkflowRunLLM(budget: budget, origin: .arrival)
            await flushNotifyBatch(notify, runOutputs: runOutputs)
        }

        // The sweep never advances: the pass re-derives the same window and
        // owns the watermark, so a sweep interrupted anywhere loses nothing.
        guard mode == .full else { return }
        for wf in active where workflowState.watermark(for: wf.id)?.dbUUID == rev.uuid {
            workflowState.advance(wf.id, to: rev.revision)
        }
    }

    /// Strip `vireo::fresh` from everything the arrival tick's consumers have
    /// now seen (the workflow pass and the nest notifier — the caller
    /// sequences this AFTER both). Bounded by the pass's processed revision:
    /// a message arriving mid-tick keeps its marker for the next window.
    /// Without the strip the marker would eventually cover the whole store
    /// and mean nothing.
    ///
    /// The revision bound alone is not enough: the pass's own verbs (detached
    /// interactive writes, which the background strip yields to) re-stamp the
    /// messages it fired on ABOVE that revision, so those are cleared by id.
    func clearFreshArrivalMarkers() async {
        guard let rev = workflowLastArrivalRev else { return }
        let processed = workflowProcessedSinceStrip.sorted()
        workflowProcessedSinceStrip = []
        try? await notmuch.tag(remove: [NotmuchClient.freshTag],
                               matching: Self.freshStripSelector(throughRevision: rev, processedIDs: processed),
                               lane: .background)
    }

    /// The strip's selector (pure, tested): every marker at or below the
    /// pass's revision, plus the messages the pass processed wherever their
    /// lastmod has since moved.
    nonisolated static func freshStripSelector(throughRevision rev: Int, processedIDs: [String]) -> String {
        let bound = "lastmod:..\(rev)"
        guard !processedIDs.isEmpty else { return "tag:\(NotmuchClient.freshTag) and \(bound)" }
        let ids = processedIDs.map { NotmuchClient.idTerm($0) }.joined(separator: " or ")
        return "tag:\(NotmuchClient.freshTag) and (\(bound) or \(ids))"
    }

    /// The workflow's condition compiled to notmuch with the SEARCH BAR's
    /// semantics — same translator, same standard exclusions — so "paste the
    /// condition into the search bar and SEE what matches" stays literally
    /// true, then ANDed with the trigger's scope (received vs. sent). One
    /// selector for everything: arrival evaluation, the preview pane, MCP
    /// test_workflow, and retroactive apply all see the same slice.
    func workflowMatchSelector(_ workflow: Workflow) -> String {
        let compiled = SearchQueryTranslator.translate(workflow.condition,
                                                       newsletterSenders: newsletterSenders,
                                                       trashFolderPaths: trashFolderPaths(),
                                                       junkFolderPaths: junkFolderPaths())
        var scoped = Self.workflowScopedSelector(compiledCondition: compiled,
                                                 trigger: workflow.trigger,
                                                 sentClause: sentFolderClause())
        // RULED 2026-08-01: workflows never touch mail that LIVES in a Trash or
        // Spam/Junk folder unless the condition opts in (see trashSpamExclusion).
        // Composed here — the one place every automatic trigger slice, the
        // preview pane, MCP test_workflow, and retroactive apply share.
        if scoped != Self.workflowMatchNothing,
           let guardClause = Self.trashSpamExclusion(condition: workflow.condition,
                                                     trashPaths: trashFolderPaths(),
                                                     junkPaths: junkFolderPaths()) {
            scoped += " and \(guardClause)"
        }
        return NotmuchClient.excluding(.freeText(scoped))
    }

    /// The trash/spam guard's decision (pure, tested — the codebase's seam
    /// habit): the `not (folder:…)` clause excluding every trash-/junk-role
    /// folder, or nil when the guard must NOT apply. RULED 2026-08-01 after a
    /// retroactive `from:*chewy*` apply resurrected never-read mail out of
    /// Trash: mail deleted by OTHER clients or server rules carries no notmuch
    /// `deleted` tag (the externally-deleted case), so the standard TAG
    /// exclusions never catch it — only its physical folder identifies it.
    /// Same shape as `QueryBuilder.allMailScopeClause`'s exclusion half (the nest
    /// guard) and
    /// TriageEngine's "must not resurrect" rule — but WITHOUT sentPaths: the
    /// messageSent trigger needs sent-role mail.
    ///
    /// Opt-out: a condition that explicitly names a place — `folder:`/`path:`,
    /// the scoping `in:trash`/`in:spam`/`in:junk`, or the reveal-only
    /// `with:trash`/`with:spam`/`with:junk` — is the workflow "specifically
    /// stating" it wants that mail (case-insensitive, on the RAW condition
    /// text before translation). No trash/junk folders known yet → nil
    /// (nothing to exclude) — including the cold-cache window right after
    /// launch, before the async folder-cache warm lands: the guard is simply
    /// not appended for that tick, the same deliberate fail-open posture as
    /// `QueryBuilder.allMailScopeClause` (not a bug).
    nonisolated static func trashSpamExclusion(condition: String,
                                               trashPaths: [String],
                                               junkPaths: [String]) -> String? {
        let optIns = ["folder:", "path:", "in:trash", "in:spam", "in:junk",
                      "with:trash", "with:spam", "with:junk"]
        let lowered = condition.lowercased()
        guard !optIns.contains(where: lowered.contains) else { return nil }
        let paths = trashPaths + junkPaths
        guard !paths.isEmpty else { return nil }
        return "not (" + paths.map { "folder:\"\($0)\"" }.joined(separator: " or ") + ")"
    }

    /// A query term that matches no message — how a trigger whose scope can't
    /// exist yet (messageSent before any sent folder synced) fires on nothing
    /// instead of falling back to the whole store.
    nonisolated static let workflowMatchNothing = "tag:vireo-workflow-never"

    /// The trigger's slice of the store, composed with the compiled condition
    /// (pure, tested). `messageSent` = the user's own sent copies — mail
    /// physically in a sent-role folder, the same `MailFolder` classification
    /// the Sent view uses. `messageReceived` = everything else. The two scopes
    /// PARTITION arrivals, so a message can never fire both trigger kinds —
    /// the cross-trigger half of the at-most-once guarantee (the per-workflow
    /// seen-watermark is the other half).
    nonisolated static func workflowScopedSelector(compiledCondition: String,
                                                   trigger: WorkflowTrigger,
                                                   sentClause: String) -> String {
        // RULED 2026-07-12: DRAFTS NEVER FIRE WORKFLOWS from any automatic
        // wake source — every trigger's slice carries `and not tag:draft`.
        // A draft autosave is a new file for the same logical message, so
        // without this an arrival workflow could template {{body}} from a
        // half-written draft into a webhook or model call; a scheduled sweep
        // or reminder wake spamming/moving a draft would be equally wrong
        // (messageSent keeps it as belt and suspenders — sent-role folders
        // shouldn't hold drafts). Manual "Run Workflow ▸" is EXEMPT by
        // construction: it never evaluates this selector (manualRunSelector —
        // the user's explicit selection is the authority, consistent with its
        // condition-skip semantics).
        let noDrafts = " and not tag:draft"
        switch trigger {
        case .messageReceived:
            guard !sentClause.isEmpty else { return "(\(compiledCondition))" + noDrafts }
            return "(\(compiledCondition)) and not (\(sentClause))" + noDrafts
        case .messageSent:
            guard !sentClause.isEmpty else { return workflowMatchNothing }
            return "(\(compiledCondition)) and (\(sentClause))" + noDrafts
        case .scheduled:
            // The FULL store slice (minus drafts), no arrival scoping: a
            // scheduled evaluation re-asks the condition, and the condition
            // carries its own constraints (is:unread, date:..7d) — a retention
            // sweep's whole point is matching mail that arrived long ago. The
            // standard exclusions (deleted/spam) still apply via excluding()
            // upstream.
            return "(\(compiledCondition))" + noDrafts
        case .reminderFired:
            // Same shape as `scheduled`: no arrival scoping (a reminder can
            // wake on mail from any time), the condition alone decides.
            // reminderFired's actual selectivity comes from WHERE this is
            // used — WorkflowReminderTrigger.swift ANDs the compiled
            // condition with the one fired message's id, never evaluating it
            // over the whole store like a scheduled sweep does. The preview
            // pane and MCP test_workflow, which have no single message to
            // scope to, show this unscoped store-wide result instead — a
            // sanity check on the condition, not a forecast of every future
            // firing (WorkflowsSettings.swift explains this in the UI).
            return "(\(compiledCondition))" + noDrafts
        case .unknown:
            // Parked upstream (needsNewerVireo) — belt and suspenders here.
            return workflowMatchNothing
        }
    }

    private func orderedUnion(_ lists: [[String]]) -> [String] {
        var out: [String] = []
        var seen = Set<String>()
        for list in lists {
            for id in list where !seen.contains(id) {
                out.append(id)
                seen.insert(id)
            }
        }
        return out
    }

    // MARK: - Execution (one workflow × one message)

    /// Run every action in order via the triage verbs; a failed action logs and
    /// CONTINUES (a dead Slack hook must not strand the move) — EXCEPT past a
    /// closed llm gate, where remaining actions skip (fail closed). Publishes
    /// with `source: .workflow` so the undo log groups the batch and
    /// classifiers still train, and appends the activity receipt.
    ///
    /// `preRender` = the visibility sweep's mode, running inside `indexNewMail`
    /// before the `inboxVersion` bump: verb tag writes are AWAITED (they must
    /// commit before the render edge), captures never retry via the sync chain
    /// (we're inside it — awaiting it would deadlock), and webhook transport
    /// detaches (the 10s first attempt is the one slow non-llm thing here).
    @discardableResult
    func executeWorkflow(_ workflow: Workflow, on messageID: String, runID: UUID,
                         origin: WorkflowRunOrigin, budget: WorkflowRunBudget,
                         notify: WorkflowNotifyBatch,
                         preRender: Bool = false) async -> (taken: [String], failures: [String]) {
        let meta = await workflowMessageMeta(messageID: messageID,
                                             wantSnippet: WorkflowTemplate.usesSnippet(workflow),
                                             wantRecipient: WorkflowTemplate.usesRecipient(workflow),
                                             wantBody: WorkflowTemplate.uses(workflow, anyOf: ["body"]))
        let source = MailEventSource.workflow(name: workflow.name, runID: runID)
        var taken: [String] = []
        var failures: [String] = []

        // The render context, mutated as llm actions bind outputs — array
        // order, forward-only: actions ABOVE an llm action see its names
        // pre-seeded "" (never leaked literals); actions below see values.
        var context = meta.templateContext
        context.outputs = WorkflowTemplate.seedOutputs(for: workflow)
        if let overlay = budget.runOverlay[workflow.id] {
            context.count = overlay.count
            context.matches = overlay.matches
        }

        /// A templated string rendered for use as a routing PARAM (move
        /// folder / tag name): nil when the template rendered empty — that
        /// one action fails with a receipt, the chain continues.
        func renderedParam(_ template: String) -> String? {
            guard template.contains("{{") else { return template }
            let rendered = WorkflowTemplate.render(template, context: context)
                .trimmingCharacters(in: .whitespaces)
            return rendered.isEmpty ? nil : rendered
        }

        actionLoop: for (index, action) in workflow.actions.enumerated() {
            switch action {
            case .move(let folderTemplate):
                guard let folderName = renderedParam(folderTemplate) else {
                    failures.append("move: folder rendered empty")
                    continue
                }
                let resolved = resolveWorkflowFolder(
                    named: folderName, template: folderTemplate, verb: "move",
                    accountMaildir: meta.accountMaildir, taken: &taken, failures: &failures)
                if let folder = resolved {
                    let verb = move(messageID: messageID, to: folder, source: source)
                    if preRender { await verb.value }
                    taken.append("move to \(folderName)")   // the RENDERED target, receipts tell the truth
                }
            // Labels (0.0.74). Applying one auto-creates on the same policy as
            // a move; REMOVING one never creates anything — a miss is simply a
            // label the message doesn't have.
            case .addToFolder(let labelTemplate):
                guard let labelName = renderedParam(labelTemplate) else {
                    failures.append("addToFolder: label rendered empty")
                    continue
                }
                let resolved = resolveWorkflowFolder(
                    named: labelName, template: labelTemplate, verb: "addToFolder",
                    accountMaildir: meta.accountMaildir, taken: &taken, failures: &failures)
                if let folder = resolved {
                    let verb = addToFolder(messageID: messageID, folder: folder, source: source)
                    if preRender { await verb.value }
                    taken.append("label as \(labelName)")
                }
            case .removeFromFolder(let labelTemplate):
                guard let labelName = renderedParam(labelTemplate) else {
                    failures.append("removeFromFolder: label rendered empty")
                    continue
                }
                guard let folder = workflowResolveFolder(named: labelName,
                                                         accountMaildir: meta.accountMaildir) else {
                    failures.append("removeFromFolder: no label “\(labelName)” for this account")
                    continue
                }
                let verb = removeFromFolder(messageID: messageID, folder: folder, source: source)
                if preRender { await verb.value }
                taken.append("remove label \(labelName)")
            case .archive:
                let verb = archive(messageID: messageID, source: source, captureRetry: !preRender)
                if preRender { await verb.value }
                taken.append(action.summary)
            case .trash:
                let verb = trash(messageID: messageID, source: source, captureRetry: !preRender)
                if preRender { await verb.value }
                taken.append(action.summary)
            case .markSpam:
                // RULED 2026-07-12: the user's explicit not-spam decision
                // outranks a workflow rule. The guard lives HERE — markSpam
                // execution — not per-origin, so live arrival, scheduled
                // sweeps, reminder wakes, retroactive apply, and manual runs
                // all inherit it. A skipped message trains nothing (markSpam
                // is never called, so no spamDecision event ever publishes).
                if await workflowMarkSpamBlocked(messageID: messageID) {
                    taken.append(Self.workflowMarkSpamSkippedReceipt)
                } else {
                    let verb = markSpam(messageID: messageID, reason: "workflow “\(workflow.name)”",
                                        source: source, captureRetry: !preRender)
                    if preRender { await verb.value }
                    taken.append(action.summary)
                }
            case .markRead:
                let verb = setUnread(false, messageID: messageID)
                if preRender { await verb.value }
                taken.append(action.summary)
            case .flag:
                let verb = setFlag(true, messageID: messageID)
                if preRender { await verb.value }
                taken.append(action.summary)
            case .tag(let addTemplates, let removeTemplates, _):
                // Tag names render through the context (model-directed
                // labels). A TEMPLATED name additionally passes the tag
                // sanitizer — free-form model output must land in the app's
                // tag charset; a name that renders/sanitizes to nothing skips
                // with a receipt, static names pass through untouched.
                var renderedEmpty = false
                func renderTags(_ templates: [String]) -> [String] {
                    templates.compactMap { template in
                        guard template.contains("{{") else { return template }
                        guard let rendered = renderedParam(template),
                              case let clean = WorkflowLLM.sanitizedTag(rendered),
                              !clean.isEmpty else {
                            renderedEmpty = true
                            return nil
                        }
                        return clean
                    }
                }
                let add = renderTags(addTemplates)
                let remove = renderTags(removeTemplates)
                if renderedEmpty { failures.append("tag: name rendered empty") }
                if !add.isEmpty || !remove.isEmpty {
                    let verb = setWorkflowTags(add: add, remove: remove, messageID: messageID)
                    if preRender { await verb.value }
                    let parts = add.map { "+\($0)" } + remove.map { "-\($0)" }
                    taken.append("tag \(parts.joined(separator: " "))")
                }
            case .notify(let priority, let body, let sound):
                // Collect, don't post: the tick's flush decides single vs.
                // batched (§8). A single live match still gets full template
                // rendering incl. the deferred {{summary}} path; a batch of N
                // renders the pipeline "<subject> (+N more)" shape and never
                // waits on N summaries. Title matches the pipeline banner for a
                // lens rule ("New in <name>"), the bare name otherwise.
                let template = body ?? "{{from}} — {{subject}}"
                let title = workflow.isPipelineShaped ? "New in \(workflow.name)" : workflow.name
                notify.add(workflowID: workflow.id, title: title, condition: workflow.condition,
                           .init(priority: priority, sound: sound, template: template,
                                 messageID: messageID, subject: meta.subject, from: meta.from,
                                 context: context,
                                 summaryPending: workflowSummaryPending(templates: [template],
                                                                        meta: meta, origin: origin),
                                 hasCustomTemplate: body != nil))
                taken.append(action.summary)
            case .setReminder(let afterTemplate, let atTemplate):
                // Both times render through the context first — the payoff of
                // extract-then-act: `at: "{{llm.dueDate}}"` becomes a real
                // date (YYYY-MM-DD → 09:00 local) before parsing.
                let after = afterTemplate.map { WorkflowTemplate.render($0, context: context) }
                let at = atTemplate.map { WorkflowTemplate.render($0, context: context) }
                if let fire = WorkflowReminderTime.fireDate(after: after, at: at) {
                    remindThread(messageID: messageID, at: fire, subject: meta.subject, sender: meta.from)
                    taken.append(action.summary)
                } else {
                    failures.append("setReminder: can't parse \(after ?? at ?? "(empty)")")
                }
            case .webhook(let urlString, let method, let body, let headers):
                let templated = [body].compactMap { $0 } + (headers.map { Array($0.values) } ?? [])
                let outcome = await fireWebhook(workflow: workflow, messageID: messageID,
                                                urlString: urlString, method: method, body: body,
                                                headers: headers, context: context, budget: budget,
                                                awaitSummary: workflowSummaryPending(templates: templated,
                                                                                     meta: meta,
                                                                                     origin: origin),
                                                deferTransport: preRender)
                switch outcome {
                case .sent:                    taken.append(action.summary)
                case .deferred(let note):      taken.append(action.summary + note)
                case .failed(let why):         failures.append("\(action.summary): \(why)")
                }
            case .llm(let prompt, let fields, let output, let gate, let model, let scope):
                let result = await executeLLMAction(prompt: prompt, fields: fields, output: output,
                                                    gate: gate, modelOverride: model, scope: scope,
                                                    actionIndex: index, workflow: workflow,
                                                    meta: meta, context: context, budget: budget)
                taken += result.taken
                if let failure = result.failure { failures.append(failure) }
                for (name, value) in result.outputs { context.outputs[name] = value }
                if result.skipRemaining {
                    if let note = result.skipNote { taken.append(note) }
                    break actionLoop   // the gate fails CLOSED — remaining actions skip
                }
            case .unknown(let type):
                failures.append("\(type): needs a newer Vireo")
            }
        }

        workflowActivity.append(.init(date: Date(), workflowID: workflow.id,
                                      workflowName: workflow.name, messageID: messageID,
                                      subject: meta.subject, from: meta.from,
                                      actions: taken, failures: failures,
                                      origin: origin.rawValue, runID: runID))
        if !failures.isEmpty {
            DebugLog.log("workflow: “\(workflow.name)” on \(messageID): \(failures.joined(separator: "; "))")
        }
        return (taken, failures)
    }

    /// RULED 2026-07-12: does the user's explicit not-spam decision block a
    /// workflow `markSpam` on this message? Consults BOTH truths — the durable
    /// llm-verdicts.json record and the live `llm-user`+`llm-ham` notmuch tags
    /// (either blocks; see `AssistantGuards.userMarkedNotSpam`) — so neither a
    /// maildir tag wipe nor a lost verdict store reopens the hole. The store
    /// check is free; the tag probe only runs when the store didn't decide.
    func workflowMarkSpamBlocked(messageID mid: String) async -> Bool {
        // The store prewarms async since 0.0.64 — an empty-because-loading
        // answer here would let a workflow spam-file user-rescued mail, so
        // this guard is one of the few readers that WAITS (sub-second, and
        // only ever near launch).
        await llmActivity.ready()
        let entry = llmActivity.byMessage[mid]
        if Self.userMarkedNotSpam(entry: entry, hasUserHamTag: false) { return true }
        let selector = Self.userNotSpamTagSelector(messageID: mid)
        let tagged = ((try? await notmuch.count(.freeText(selector), output: .messages,
                                                lane: .background)) ?? 0) > 0
        return Self.userMarkedNotSpam(entry: entry, hasUserHamTag: tagged)
    }

    // MARK: - Notify batching (§8)

    /// Post one banner per (workflow × delivery style) for the whole tick. A
    /// single pending renders its full template — including the deferred
    /// {{summary}} transport (detached, 45s timeout, fallback chain), which a
    /// batch deliberately skips (a batched banner must never block on N
    /// summaries). N>1 pendings collapse to ONE banner carrying every id (so
    /// Mark Read clears the lot): a CUSTOM body template renders against the
    /// run-level context (first match's per-message vars + {{count}}/
    /// {{matches}} + any run-scoped llm digest via `runOutputs`); the default
    /// keeps the pipeline "<subject> (+N more)" shape.
    func flushNotifyBatch(_ batch: WorkflowNotifyBatch,
                          runOutputs: [UUID: [String: String]] = [:]) async {
        for workflowID in batch.order {
            guard let group = batch.groups[workflowID] else { continue }
            let extraOutputs = runOutputs[workflowID] ?? [:]
            for banner in WorkflowNotifyBatch.banners(for: group.pendings) {
                switch banner {
                case .single(let p):
                    await postSingleNotify(p, title: group.title, condition: group.condition,
                                           extraOutputs: extraOutputs)
                case .batched(let bucket):
                    let first = bucket[0]
                    let body: String
                    if let custom = bucket.first(where: \.hasCustomTemplate) {
                        var context = first.context
                        for (name, value) in extraOutputs { context.outputs[name] = value }
                        body = WorkflowTemplate.render(custom.template, context: context)
                    } else {
                        body = WorkflowNotifyBatch.batchedBody(subject: first.subject,
                                                               extra: bucket.count - 1)
                    }
                    await NestNotifier.postWorkflow(
                        title: group.title, body: body,
                        subtitle: first.from, condition: group.condition,
                        messageIDs: bucket.map(\.messageID),
                        priority: first.priority, sound: first.sound)
                }
            }
        }
    }

    /// One matched message → its fully rendered banner. When the template still
    /// wants {{summary}} and this is a live arrival, the post is detached and
    /// waits for the assistant's one-liner (or times out) — never stalling the
    /// engine loop. `extraOutputs` is the run-scoped llm digest (single-match
    /// runs: the run IS the message).
    private func postSingleNotify(_ p: WorkflowNotifyBatch.Pending, title: String,
                                  condition: String, extraOutputs: [String: String] = [:]) async {
        var context = p.context
        for (name, value) in extraOutputs { context.outputs[name] = value }
        if p.summaryPending {
            let mid = p.messageID
            Task { @MainActor [weak self] in
                guard let self else { return }
                var deferred = context
                deferred.summary = await self.awaitWorkflowSummary(messageID: mid)
                await NestNotifier.postWorkflow(title: title,
                                                body: WorkflowTemplate.render(p.template, context: deferred),
                                                subtitle: p.from, condition: condition,
                                                messageIDs: [mid], priority: p.priority, sound: p.sound)
            }
        } else {
            await NestNotifier.postWorkflow(title: title,
                                            body: WorkflowTemplate.render(p.template, context: context),
                                            subtitle: p.from, condition: condition,
                                            messageIDs: [p.messageID], priority: p.priority, sound: p.sound)
        }
    }

    private enum WebhookOutcome { case sent, deferred(note: String), failed(String) }

    /// The one egress. Consent is per-host, granted at enable time and stored
    /// in config (`authorizedWebhookHosts`) — an unauthorized host fails CLOSED
    /// and logs; nothing leaves the machine. First attempt runs inline (10s
    /// timeout); retries ride a detached task so a dead hook can't stall the
    /// engine. With `awaitSummary`, the guards and budget still run NOW (this
    /// receipt owns them) but transport defers until the assistant's summary
    /// lands or times out. `deferTransport` (the pre-render sweep) detaches the
    /// transport the same way WITHOUT the summary wait — the render edge must
    /// never sit behind a 10s webhook attempt; late failures still reach the
    /// activity log via the detached retry chain. Every firing is logged.
    private func fireWebhook(workflow: Workflow, messageID: String,
                             urlString: String, method: String, body: String?,
                             headers: [String: String]?, context: WorkflowTemplate.Context,
                             budget: WorkflowRunBudget, awaitSummary: Bool = false,
                             deferTransport: Bool = false) async -> WebhookOutcome {
        guard let url = URL(string: urlString), let host = url.host,
              url.scheme?.lowercased() == "https" else {
            return .failed("invalid or non-HTTPS URL")
        }
        guard authorizedWebhookHosts.contains(host) else {
            return .failed("host \(host) not authorized — enable the workflow to grant it")
        }
        guard budget.webhooksRemaining > 0 else {
            if !budget.webhookCapHit {
                budget.webhookCapHit = true
                DebugLog.log("workflow: webhook cap reached for this run — further firings dropped")
            }
            return .failed("run webhook cap reached")
        }
        budget.webhooksRemaining -= 1

        let workflowID = workflow.id
        let workflowName = workflow.name
        // JSON bodies get their substituted VALUES string-escaped so a quote
        // or newline in a subject/body can't corrupt the payload. The default
        // Content-Type (no override, body present) IS application/json, so
        // escaping is on unless the user explicitly set a non-JSON type.
        // Header values render unescaped — headers aren't JSON strings.
        let explicitContentType = headers?.first {
            $0.key.caseInsensitiveCompare("Content-Type") == .orderedSame
        }?.value
        let bodyEscaping: WorkflowTemplate.Escaping =
            (explicitContentType?.localizedCaseInsensitiveContains("json") ?? true) ? .json : .none

        // Renders and sends; on a first-attempt failure schedules the detached
        // retries and returns the reason (the caller decides whether that
        // lands in this receipt or just the log).
        let send: @MainActor (WorkflowTemplate.Context) async -> String? = { [weak self] context in
            let renderedBody = body.map { WorkflowTemplate.render($0, context: context, escaping: bodyEscaping) }
            let renderedHeaders = headers?.mapValues { WorkflowTemplate.render($0, context: context) }
            do {
                try await WorkflowWebhook.attempt(url: url, method: method,
                                                  body: renderedBody, headers: renderedHeaders)
                return nil
            } catch {
                DebugLog.log("workflow: webhook \(host) attempt 1 failed: \(error)")
                WorkflowWebhook.retryDetached(url: url, method: method, body: renderedBody,
                                              headers: renderedHeaders) { note in
                    self?.workflowActivity.appendFailure(workflowID: workflowID,
                                                         workflowName: workflowName,
                                                         messageID: messageID, note: note)
                }
                return "\(error) (retrying)"
            }
        }

        DebugLog.log("workflow: webhook → \(host) (“\(workflowName)”)\(awaitSummary ? " — deferred for summary" : deferTransport ? " — transport detached (pre-render)" : "")")
        if awaitSummary {
            Task { @MainActor [weak self] in
                guard let self else { return }
                var deferred = context
                deferred.summary = await self.awaitWorkflowSummary(messageID: messageID)
                _ = await send(deferred)   // late failures reach the log via retryDetached
            }
            return .deferred(note: " (awaiting summary)")
        }
        if deferTransport {
            Task { @MainActor in
                _ = await send(context)   // late failures reach the log via retryDetached
            }
            return .deferred(note: " (sending)")
        }
        if let why = await send(context) { return .failed(why) }
        return .sent
    }

    // MARK: - Message metadata (template variables + receipts)

    struct WorkflowMessageMeta {
        var subject = ""
        var from = ""
        var fromAddress = ""
        var to = ""
        var date: Date?
        var messageID = ""
        var snippet = ""
        var summary = ""
        var body = ""
        var accountMaildir: String?

        var templateContext: WorkflowTemplate.Context {
            .init(subject: subject, from: from, fromAddress: fromAddress, to: to,
                  date: date.map { WorkflowEngineFormat.iso.string(from: $0) } ?? "",
                  messageID: messageID, snippet: snippet, summary: summary, body: body)
        }
    }

    /// Everything a firing needs to render templates and write its receipt.
    /// The full message parse (for `{{snippet}}` / `{{to}}`) only happens when
    /// a template asks.
    func workflowMessageMeta(messageID: String, wantSnippet: Bool,
                             wantRecipient: Bool = false,
                             wantBody: Bool = false) async -> WorkflowMessageMeta {
        var meta = WorkflowMessageMeta()
        meta.messageID = messageID
        if let t = try? await notmuch.search(.freeText(NotmuchClient.idTerm(messageID)),
                                             limit: 1, includeSnoozed: true, lane: .background).first {
            meta.subject = t.subject
            meta.from = t.authors
            meta.date = t.date
        }
        // Several files, not one: a vaulted message's FIRST file can be its
        // Vault hardlink, which locates nowhere — the move action then failed
        // "couldn't find or create folder" for every retroactively-applied
        // message (field find 2026-08-01, the Chewy/Medium apply).
        if let files = try? await notmuch.files(matching: NotmuchClient.idTerm(messageID),
                                                limit: 8, lane: .background),
           let file = MaildirMessage.locatableFile(files) {
            meta.fromAddress = MailSender.address(file: file) ?? ""
            meta.accountMaildir = MaildirMessage.folderLocation(file)?.accountMaildir
        }
        if wantSnippet || wantRecipient || wantBody,
           let parsed = try? await notmuch.show(messageID: messageID, lane: .background) {
            if wantSnippet {
                meta.snippet = WorkflowTemplate.snippet(body: parsed.body, isHTML: parsed.isHTML)
            }
            if wantBody {
                meta.body = WorkflowTemplate.bodyText(body: parsed.body, isHTML: parsed.isHTML)
            }
            meta.to = parsed.to.map(\.address).joined(separator: ", ")
        }
        // The assistant's one-liner, if its detached scan already produced one
        // (usually not yet for a fresh arrival — the deferred-render path below
        // waits for it when a template asks).
        meta.summary = llmActivity.byMessage[messageID]?.summary ?? ""
        return meta
    }

    // MARK: - {{summary}} deferral

    /// How long a summary-bearing notify/webhook waits for the assistant
    /// before falling back (the chain's next value, or empty).
    static let workflowSummaryTimeout: TimeInterval = 45

    /// A notify/webhook should wait when its template asks for the summary,
    /// none exists yet, the assistant can actually produce one, and this is a
    /// LIVE arrival (batch origins — retroactive apply, scheduled runs — never
    /// wait: old mail was never scanned, and 2,000 × 45s is not a plan).
    func workflowSummaryPending(templates: [String], meta: WorkflowMessageMeta,
                                origin: WorkflowRunOrigin) -> Bool {
        guard origin.isLiveArrival, meta.summary.isEmpty,
              llm.isConfigured, llm.summaries else { return false }
        return templates.contains { WorkflowTemplate.references($0, anyOf: ["summary"]) }
    }

    /// Poll the assistant's activity log for this message's summary until it
    /// lands or the timeout passes. Returns "" on timeout — fallback chains
    /// ({{summary|snippet}}) then pick their next value.
    func awaitWorkflowSummary(messageID: String) async -> String {
        let deadline = Date().addingTimeInterval(Self.workflowSummaryTimeout)
        while Date() < deadline {
            if let summary = llmActivity.byMessage[messageID]?.summary, !summary.isEmpty {
                return summary
            }
            try? await Task.sleep(for: .seconds(1.5))
        }
        DebugLog.log("workflow: summary wait timed out for \(messageID) — rendering fallback")
        return ""
    }

    /// Resolve a folder/label for `move` / `addToFolder`, auto-creating it in the
    /// receiving account when the policy allows. Shared so the two verbs can't
    /// drift; appends to the run's receipts on either outcome.
    ///
    /// Auto-create makes the local maildir (so it shows in the sidebar at once)
    /// AND creates + subscribes it server-side; the op queue's `[TRYCREATE]`
    /// path is a fallback if the op races ahead. The hybrid picker's contract:
    /// a relative name means "this folder, wherever the mail landed, making it
    /// if needed".
    private func resolveWorkflowFolder(named name: String, template: String, verb: String,
                                       accountMaildir: String?,
                                       taken: inout [String],
                                       failures: inout [String]) -> MailFolder? {
        if let folder = workflowResolveFolder(named: name, accountMaildir: accountMaildir) {
            return folder
        }
        let wasTemplated = template.contains("{{")
        guard WorkflowFolderPolicy.autoCreateAllowed(name: name, wasTemplated: wasTemplated),
              let maildir = accountMaildir,
              let account = accounts.first(where: { $0.maildir == maildir }),
              let path = FolderStore.validatedFolderPath(name)
        else {
            failures.append(WorkflowFolderPolicy.refusal(verb: verb, name: name,
                                                         wasTemplated: wasTemplated))
            return nil
        }
        createFolder(in: account, named: path)
        // Construct the folder directly — the accountFolders cache warms ASYNC
        // (never scan on a miss; the 2026-07-08 launch crash), so a re-resolve
        // here would read stale truth.
        taken.append("created folder \(path) in \(account.address)")
        return MailFolder.classify(accountMaildir: maildir, relativePath: path)
    }

    /// Account-relative folder resolution for the `move` action — match on
    /// relative path first, then display name, case-insensitive (the MCP
    /// triage precedent). Human-readable names in config, by design.
    func workflowResolveFolder(named name: String, accountMaildir: String?) -> MailFolder? {
        guard let accountMaildir,
              let account = accounts.first(where: { $0.maildir == accountMaildir }) else { return nil }
        let scanned = folders(forAccountID: account.id)
        return scanned.first { $0.relativePath.caseInsensitiveCompare(name) == .orderedSame }
            ?? scanned.first { $0.display.caseInsensitiveCompare(name) == .orderedSame }
    }

    // MARK: - Preview / dry-run (the Datadog-style pane + MCP test_workflow)

    struct WorkflowPreviewItem: Identifiable {
        var id: String { thread.topMessageID }
        let thread: ThreadSummary
        /// The concrete plan, one line per action ("→ School · webhook
        /// hooks.slack.com · mark read"), template variables rendered from
        /// the real message.
        let planLines: [String]
    }

    struct WorkflowPreview {
        let totalMatches: Int
        let items: [WorkflowPreviewItem]
        /// Ceiling the display was capped at (items.count < totalMatches ⇒ capped).
        let displayLimit: Int
    }

    /// Live-evaluate a workflow's condition against the real store: what WOULD
    /// happen. No side effects — this is the review step for a pending
    /// MCP-created workflow, the Test button, and the gateway to retroactive
    /// apply, all one surface. `withinDays` bounds the window (MCP test);
    /// nil = the whole store (the preview pane / apply).
    func workflowPreview(for workflow: Workflow, withinDays days: Int? = nil,
                         displayLimit: Int = 50) async -> WorkflowPreview {
        let condition = days.map { "(\(workflow.condition)) newer:\($0)d" } ?? workflow.condition
        let scoped = Workflow(id: workflow.id, name: workflow.name,
                              trigger: workflow.trigger, condition: condition,
                              actions: workflow.actions)
        let selector = workflowMatchSelector(scoped)
        let total = (try? await notmuch.count(.freeText(selector), output: .messages,
                                              lane: .background)) ?? 0
        let threads = (try? await notmuch.search(.freeText(selector), limit: displayLimit,
                                                 lane: .background)) ?? []
        var items: [WorkflowPreviewItem] = []
        for t in threads {
            // Model outputs are never simulated (the pane is millisecond-cheap
            // by contract): the pre-seeded empties mean a downstream template
            // shows its fallback — "what you'd see if the model returned
            // nothing". The preview card carries a caption saying so.
            var context = WorkflowTemplate.Context(subject: t.subject, from: t.authors,
                                                   date: WorkflowEngineFormat.iso.string(from: t.date),
                                                   messageID: t.topMessageID)
            context.outputs = WorkflowTemplate.seedOutputs(for: workflow)
            let lines = workflow.actions.map { action -> String in
                switch action {
                case .notify(_, let body, _):
                    let rendered = WorkflowTemplate.render(body ?? "{{from}} — {{subject}}", context: context)
                    return "\(action.summary): “\(rendered)”"
                case .webhook(_, _, let body, _):
                    guard let body else { return action.summary }
                    return "\(action.summary): \(WorkflowTemplate.render(body, context: context))"
                default:
                    return action.summary
                }
            }
            items.append(WorkflowPreviewItem(thread: t, planLines: lines))
        }
        return WorkflowPreview(totalMatches: total, items: items, displayLimit: displayLimit)
    }

    struct WorkflowApplyOutcome {
        var applied = 0
        var failures = 0
        var webhooksCapped = false
        var truncated = false
        /// The scope-narrowed selector's TRUE match count, before the apply
        /// cap trims it to `applied` — MCP `apply_workflow`'s "matched 3,412,
        /// acting on first 2,000" disclosure (silent truncation is forbidden).
        /// 0 when the workflow was disabled (the guard below returns early).
        var matched = 0
        /// Per-action-summary tallies across the whole run ("move to
        /// School": 12, "webhook hooks.slack.com": 10, …) — the same strings
        /// `taken` feeds into `workflowActivity`, just summed over the run.
        /// MCP `apply_workflow`'s per-action breakdown.
        var actionTallies: [String: Int] = [:]
        /// Failure reasons tallied the same way ("move: no folder…": 2,
        /// "webhook hooks.slack.com: host not authorized…": 1, …) — MCP
        /// `apply_workflow`'s "skipped counts with reasons".
        var failureTallies: [String: Int] = [:]
    }

    /// Retroactive apply (§9.2): run the workflow over its EXISTING matches —
    /// optionally narrowed by an MCP `scope` (WORKFLOWS.md §MCP; `nil` is the
    /// preview pane's "everything the condition matches" button). Same engine
    /// path — logged, grouped-undoable, seen-set marked so arrival processing
    /// never double-fires. Webhooks are capped per run.
    func applyWorkflowRetroactively(_ workflow: Workflow,
                                    scope: WorkflowApplyScope? = nil) async -> WorkflowApplyOutcome {
        var outcome = WorkflowApplyOutcome()
        guard workflow.enabled else { return outcome }
        let selector = workflowScopedMatchSelector(workflow, scope: scope)
        let cap = min(scope?.maxMessages ?? Self.workflowApplyCap, Self.workflowApplyCap)
        outcome.matched = (try? await notmuch.count(.freeText(selector), output: .messages,
                                                     lane: .background)) ?? 0
        outcome.truncated = outcome.matched > cap
        if outcome.truncated {
            DebugLog.log("workflow: retroactive apply capped at \(cap) of \(outcome.matched) matches")
        }
        let run = (try? await notmuch.messageIDs(matching: selector, limit: cap,
                                                 lane: .background)) ?? []
        guard !run.isEmpty else { return outcome }

        // The apply must never race arrival processing on the same ids: make
        // sure the watermark exists, and mark every id seen as we go.
        if workflowState.watermark(for: workflow.id) == nil,
           let rev = (try? await notmuch.databaseRevision()) ?? nil {
            workflowState.prime(workflow.id, revision: rev.revision, dbUUID: rev.uuid)
        }

        let runID = UUID()
        let budget = WorkflowRunBudget(webhooks: Self.workflowApplyWebhookCap,
                                       llm: Self.workflowApplyLLMCap)
        await installRunOverlay(for: workflow, budget: budget,
                                selector: selector, count: run.count)
        // One batch for the whole apply → one coalesced "(+N more)" banner, not
        // N banners over the retroactive matches (the same restraint the webhook
        // cap gives egress; a retroactive apply never waits on summaries).
        let notify = WorkflowNotifyBatch()
        for mid in run {
            workflowState.markSeen([mid], workflow: workflow.id)
            let report = await executeWorkflow(workflow, on: mid, runID: runID,
                                               origin: .apply, budget: budget, notify: notify)
            outcome.applied += 1
            if !report.failures.isEmpty { outcome.failures += 1 }
            for taken in report.taken { outcome.actionTallies[taken, default: 0] += 1 }
            for failure in report.failures { outcome.failureTallies[failure, default: 0] += 1 }
        }
        let runOutputs = await finishWorkflowRunLLM(budget: budget, origin: .apply)
        await flushNotifyBatch(notify, runOutputs: runOutputs)
        outcome.webhooksCapped = budget.webhookCapHit
        DebugLog.log("workflow: retroactive apply “\(workflow.name)” → \(outcome.applied) message(s), \(outcome.failures) with failures")
        return outcome
    }
}

/// Shared formatter (ISO8601 for `{{date}}` and receipts).
enum WorkflowEngineFormat {
    static let iso = ISO8601DateFormatter()
}
