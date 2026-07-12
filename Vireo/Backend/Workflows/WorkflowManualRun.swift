import Foundation

/// The manual "Run on selection" trigger (WORKFLOWS.md §3): a workflow
/// invoked from the message list's context menu against the messages
/// currently selected — the same retroactive-apply executor
/// (`applyWorkflowRetroactively`) pointed at a selection instead of the
/// condition's matches. Macro semantics throughout, all ruled in WORKFLOWS.md
/// §3 "manual":
///
/// - **The selection IS the scope.** The workflow's condition is never
///   re-evaluated — the user explicitly chose these messages, so a workflow
///   whose condition wouldn't match still runs its actions on them.
/// - **Every eligible workflow runs, enabled or not.** A disabled workflow
///   with actions is exactly "a macro that never auto-fires" — the pattern
///   this trigger exists for. Only parked (`needsNewerVireo`) and
///   zero-action workflows are excluded from the menu.
/// - **Runs are repeatable by design.** No seen-ring or watermark touch
///   (`WorkflowRunOrigin.marksSeenRing` is false for `.manual`) — the click
///   is the authority, and running the same workflow twice on the same
///   selection acts twice.
/// - **Caps, consent, and budget are unchanged.** Same webhook host consent
///   (an unauthorized host still fails closed with a receipt — no new
///   consent UI), the same apply-path caps (`workflowApplyCap`,
///   `workflowApplyWebhookCap`), and `origin: .manual` never waits on
///   `{{summary}}` (a synchronous user gesture, not a background sweep).
extension AppState {

    /// The workflows the "Run Workflow" context-menu submenu offers: not
    /// parked (an unknown trigger/schedule/action shape would misfire or
    /// simply can't run), and has at least one action (nothing to run
    /// otherwise). Enabled state is deliberately NOT a filter — see the type
    /// doc above.
    nonisolated static func eligibleForManualRun(_ workflows: [Workflow]) -> [Workflow] {
        workflows.filter { !$0.needsNewerVireo && !$0.actions.isEmpty }
    }

    /// The selector for a manual run's scope: every message belonging to any
    /// of the given threads. Deliberately the SAME resolution the other
    /// context-menu triage verbs use (`AppState.selector(threads:)`, private
    /// to the triage extension) — a thread selection expands to the whole
    /// thread's messages, not just the row's `topMessageID`. Never anded with
    /// the workflow's condition (the selection is the whole scope). `nil` for
    /// an empty selection — nothing to run.
    nonisolated static func manualRunSelector(threadIDs: [String]) -> String? {
        guard !threadIDs.isEmpty else { return nil }
        return "(" + threadIDs.map { "thread:\($0)" }.joined(separator: " or ") + ")"
    }

    /// Resolve a message-list selection (thread ids) to the concrete message
    /// ids a manual run acts on, newest first. A live user gesture — reads at
    /// `lane: .interactive` (unlike the arrival/scheduled/apply engine passes,
    /// which are all `.background`).
    func manualRunMessageIDs(threadIDs: [String]) async -> [String] {
        guard let selector = Self.manualRunSelector(threadIDs: threadIDs) else { return [] }
        return (try? await notmuch.messageIDs(matching: selector,
                                              limit: Self.workflowApplyCap + 1,
                                              lane: .interactive)) ?? []
    }

    /// Run a workflow against an explicit message-list selection. Same engine
    /// path as every other origin (logged, grouped-undoable via
    /// `MailEventSource.workflow`), but never marks the seen-ring — see the
    /// type doc. Returns the same outcome shape `applyWorkflowRetroactively`
    /// does; the caller's feedback is whatever that already gives (the
    /// affected rows updating via the normal mail-events reload, the grouped
    /// undo toast) — no new UI.
    @discardableResult
    func runWorkflowOnSelection(_ workflow: Workflow, threadIDs: [String]) async -> WorkflowApplyOutcome {
        var outcome = WorkflowApplyOutcome()
        let ids = await manualRunMessageIDs(threadIDs: threadIDs)
        outcome.truncated = ids.count > Self.workflowApplyCap
        if outcome.truncated {
            DebugLog.log("workflow: manual run “\(workflow.name)” capped at \(Self.workflowApplyCap) of \(ids.count)+ selected message(s)")
        }
        let run = Array(ids.prefix(Self.workflowApplyCap))
        guard !run.isEmpty else { return outcome }

        DebugLog.log("workflow: manual run “\(workflow.name)” firing on \(run.count) selected message(s)")
        let runID = UUID()   // one undo group for the whole run
        let budget = WorkflowRunBudget(webhooks: Self.workflowApplyWebhookCap,
                                       llm: Self.workflowApplyLLMCap)
        await installRunOverlay(for: workflow, budget: budget,
                                selector: Self.manualRunSelector(threadIDs: threadIDs),
                                count: run.count)
        // One batch for the whole run → one coalesced "(+N more)" notify
        // banner, the same restraint retroactive apply gives (§8 batching).
        let notify = WorkflowNotifyBatch()
        for mid in run {
            // No workflowState.markSeen(...) here — manual runs never touch
            // the seen-ring (repeatable by design; see the type doc).
            let report = await executeWorkflow(workflow, on: mid, runID: runID,
                                               origin: .manual, budget: budget, notify: notify)
            outcome.applied += 1
            if !report.failures.isEmpty { outcome.failures += 1 }
        }
        let runOutputs = await finishWorkflowRunLLM(budget: budget, origin: .manual)
        await flushNotifyBatch(notify, runOutputs: runOutputs)
        outcome.webhooksCapped = budget.webhookCapHit
        DebugLog.log("workflow: manual run “\(workflow.name)” → \(outcome.applied) message(s), \(outcome.failures) with failures")
        return outcome
    }
}
