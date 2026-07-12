import Foundation

/// The `scheduled` trigger's wake source (WORKFLOWS.md §3): timing math kept
/// pure (injected clock/calendar — every rule below is unit-tested), one
/// engine-level timer armed for the earliest next fire, and a run executor
/// that is the retroactive-apply path pointed at the condition's CURRENT
/// matches. Never rides the index tick (`WorkflowTrigger.isIndexDriven` is
/// false) — a sweep's whole point is re-matching mail that arrived long ago.

// MARK: - Pure timing math

extension WorkflowSchedule {
    /// "17:00" → (17, 0). nil for anything that isn't a valid 24-hour time —
    /// the UI and MCP validate on the way in, and an invalid time that sneaks
    /// through config simply never fires (nextFire/lastSlot return nil).
    static func parseTime(_ string: String) -> (hour: Int, minute: Int)? {
        let parts = string.split(separator: ":").compactMap { Int($0) }
        guard parts.count == 2, (0..<24).contains(parts[0]), (0..<60).contains(parts[1]) else { return nil }
        return (parts[0], parts[1])
    }

    /// The next occurrence STRICTLY after `now` — what the engine's timer arms
    /// for. nil = this schedule can never fire (unknown shape, invalid time).
    func nextFire(after now: Date, calendar: Calendar = .current) -> Date? {
        guard let today = occurrence(onDayOf: now, calendar: calendar) else { return nil }
        return today > now ? today : calendar.date(byAdding: .day, value: 1, to: today)
    }

    /// The most recent occurrence AT OR BEFORE `now` — the window a run is
    /// deduped by.
    func lastSlot(at now: Date, calendar: Calendar = .current) -> Date? {
        guard let today = occurrence(onDayOf: now, calendar: calendar) else { return nil }
        return today <= now ? today : calendar.date(byAdding: .day, value: -1, to: today)
    }

    private func occurrence(onDayOf now: Date, calendar: Calendar) -> Date? {
        guard case .daily(let at) = self, let time = Self.parseTime(at) else { return nil }
        var comps = calendar.dateComponents([.year, .month, .day], from: now)
        comps.hour = time.hour
        comps.minute = time.minute
        comps.second = 0
        return calendar.date(from: comps)
    }
}

/// The when-to-run rules, shared verbatim by the live timer wake and the
/// launch/sleep catch-up — one predicate, one behavior.
enum WorkflowScheduleRule {
    /// The missed-fire rule (v1, documented in WORKFLOWS.md §3): a fire missed
    /// while the app was closed or the Mac asleep still runs on wake if it is
    /// at most this stale; anything older is skipped and the next scheduled
    /// time fires normally. At most ONE catch-up run per workflow — only the
    /// latest slot is considered, windows never stack.
    static let missedFireGrace: TimeInterval = 12 * 3600

    /// The slot to run NOW, or nil. Due ⇔ the most recent slot at-or-before
    /// `now` is newer than the last run's slot AND within the grace window.
    /// `lastFire == nil` means "never primed" — never due; enabling primes the
    /// stamp to "now", so the first fire is the next scheduled time (a fresh
    /// enable must not storm the store).
    static func dueSlot(schedule: WorkflowSchedule, lastFire: Date?, now: Date,
                        calendar: Calendar = .current) -> Date? {
        guard let lastFire,
              let slot = schedule.lastSlot(at: now, calendar: calendar),
              slot > lastFire,
              now.timeIntervalSince(slot) <= missedFireGrace else { return nil }
        return slot
    }
}

// MARK: - Engine wiring (timer + executor)

extension AppState {

    /// Every workflow the scheduler owns. Parked (`needsNewerVireo`) ones —
    /// unknown schedule shapes included — never arm or fire.
    private var scheduledWorkflows: [Workflow] {
        workflows.filter { $0.enabled && !$0.needsNewerVireo && $0.trigger == .scheduled }
    }

    /// Start the scheduler: one launch catch-up pass (the missed-fire rule),
    /// then arm for the next fire. Called once from `startAutoSync()`, AFTER
    /// its test-host/`--smoke` guards — tests never tick a live timer.
    func startWorkflowScheduler() {
        guard !workflowSchedulerActive else { return }
        workflowSchedulerActive = true
        Task { await workflowSchedulerTick() }
    }

    /// Re-arm after anything that changes the schedule landscape — workflow
    /// save/enable/delete, config JSON apply. No-op unless the scheduler is
    /// running (the `rescheduleAutoSync` idiom), so tests/`--smoke` never spin
    /// up a timer through the save paths.
    func rescheduleWorkflowTimer() {
        guard workflowSchedulerActive else { return }
        armWorkflowTimer()
    }

    /// Stamp any enabled scheduled workflow that has no schedule state yet —
    /// the enable path's prime, and the self-heal for a hand-edited config or
    /// a lost state file. First fire is always the NEXT scheduled time.
    func primeScheduledWorkflowState(now: Date = Date()) {
        for wf in scheduledWorkflows where workflowState.lastScheduledFire(for: wf.id) == nil {
            workflowState.primeSchedule(wf.id, at: now)
            DebugLog.log("workflow: scheduled “\(wf.name)” primed — first run at the next scheduled time")
        }
    }

    /// One scheduler pass: run every workflow whose slot is due (live fire and
    /// stale catch-up use the same rule), then re-arm for the earliest next
    /// fire. The timer calls back into this, so the loop re-arms itself.
    func workflowSchedulerTick() async {
        let now = Date()
        primeScheduledWorkflowState(now: now)
        for wf in scheduledWorkflows {
            guard let slot = WorkflowScheduleRule.dueSlot(schedule: wf.effectiveSchedule,
                                                          lastFire: workflowState.lastScheduledFire(for: wf.id),
                                                          now: now) else { continue }
            await runScheduledWorkflow(wf, slot: slot)
        }
        armWorkflowTimer()
    }

    /// One shot at the earliest next fire across every scheduled workflow —
    /// re-armed after each tick and each save. Padded a beat past the slot so
    /// `lastSlot(at: now)` is unambiguously at-or-before; generous tolerance,
    /// a mail sweep is not a metronome. A Mac asleep at fire time delivers the
    /// timer on wake, where the grace rule decides (≤12h → run, else skip).
    private func armWorkflowTimer() {
        workflowScheduleTimer?.invalidate()
        workflowScheduleTimer = nil
        let now = Date()
        guard let next = scheduledWorkflows
            .compactMap({ $0.effectiveSchedule.nextFire(after: now) })
            .min() else { return }
        let timer = Timer(fire: next.addingTimeInterval(1), interval: 0, repeats: false) { [weak self] _ in
            Task { @MainActor in await self?.workflowSchedulerTick() }
        }
        timer.tolerance = 30
        RunLoop.main.add(timer, forMode: .common)
        workflowScheduleTimer = timer
    }

    /// One scheduled run — the retroactive-apply executor pointed at the
    /// condition's current matches (`.scheduled`'s scope is the FULL store;
    /// the condition itself carries the constraints — `is:unread`,
    /// `date:..7d`). Window recorded and acted-ring reset BEFORE acting
    /// (at-most-once per window across relaunch/refire); one coalesced
    /// notify banner per run (§8 batching — the digest shape); same caps as
    /// retroactive apply. All reads `lane: .background`.
    func runScheduledWorkflow(_ workflow: Workflow, slot: Date) async {
        workflowState.beginScheduledRun(workflow.id, at: slot)

        let selector = workflowMatchSelector(workflow)
        let ids = (try? await notmuch.messageIDs(matching: selector,
                                                 limit: Self.workflowApplyCap + 1,
                                                 lane: .background)) ?? []
        if ids.count > Self.workflowApplyCap {
            DebugLog.log("workflow: scheduled run “\(workflow.name)” capped at \(Self.workflowApplyCap) of \(ids.count)+ matches")
        }
        let run = Array(ids.prefix(Self.workflowApplyCap))
        guard !run.isEmpty else { return }

        DebugLog.log("workflow: scheduled “\(workflow.name)” firing on \(run.count) match(es)")
        let runID = UUID()   // one undo group per run
        let budget = WorkflowRunBudget(webhooks: Self.workflowApplyWebhookCap,
                                       llm: Self.workflowApplyLLMCap)
        await installRunOverlay(for: workflow, budget: budget,
                                selector: selector, count: run.count)
        let notify = WorkflowNotifyBatch()
        for mid in run where !workflowState.hasSeen(mid, workflow: workflow.id) {
            workflowState.markSeen([mid], workflow: workflow.id)
            await executeWorkflow(workflow, on: mid, runID: runID,
                                  origin: .scheduled, budget: budget, notify: notify)
        }
        // Run-scoped llm actions (digest synthesis) make their ONE call here,
        // binding into the batched banner render below.
        let runOutputs = await finishWorkflowRunLLM(budget: budget, origin: .scheduled)
        await flushNotifyBatch(notify, runOutputs: runOutputs)
    }
}
