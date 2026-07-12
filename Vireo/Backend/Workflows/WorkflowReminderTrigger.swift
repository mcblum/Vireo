import Foundation

/// The `reminderFired` trigger's wake source (WORKFLOWS.md §3): "a
/// reminder/snooze wake matches the condition" — the escalation trigger
/// ("a reminder on mail from the client fires → also hit the webhook that
/// pages me"). Never rides the index tick (`WorkflowTrigger.isIndexDriven` is
/// false) — the wake is `AppState.wake(_:cancelBanner:)`, the single
/// implementation both the precise pre-banner timer and the launch/sweep
/// catch-up already share, so a reminderFired workflow escalates regardless
/// of which path woke the reminder.
///
/// Unlike every other trigger, the scope here is ONE message — the one the
/// fired reminder was set on — and the condition IS evaluated against it
/// (unlike a manual run, which never re-asks the condition at all). At-most-
/// once is per FIRING, not per message forever: a reminder-fired run never
/// touches `WorkflowStateStore` (the arrival watermark/seen-ring), so a
/// re-snoozed reminder that wakes again later can run its matching workflows
/// again — an intentional escalation semantic, not a bug (WORKFLOWS.md §3).
extension AppState {

    /// Every enabled, unparked `.reminderFired` workflow — the same "not
    /// parked" filter every trigger applies before its wake source touches it.
    nonisolated static func activeReminderWorkflows(_ workflows: [Workflow]) -> [Workflow] {
        workflows.filter { $0.enabled && !$0.needsNewerVireo && $0.trigger == .reminderFired }
    }

    /// Mail.app rules semantics applied to ONE fired message (pure/tested):
    /// given every active `.reminderFired` workflow in config order and which
    /// ones' conditions matched the fired message, the workflows that
    /// actually run — later workflows skip once an earlier `stopProcessing`
    /// workflow already matched. The caller supplies the match set (from
    /// notmuch); this stays a pure decision seam so it's testable without a
    /// notmuch integration harness (the style `WorkflowScheduleRule.dueSlot`
    /// and `WorkflowManualRun`'s eligibility/selector helpers already use).
    nonisolated static func reminderFiredRunList(_ ordered: [Workflow],
                                                 matching matched: Set<UUID>) -> [Workflow] {
        var run: [Workflow] = []
        for wf in ordered where matched.contains(wf.id) {
            run.append(wf)
            if wf.stopProcessing { break }
        }
        return run
    }

    /// One workflow's condition, scoped to exactly the fired message — the
    /// "scope = the fired message, condition IS evaluated" half of the
    /// contract. Same translate+scope+exclude composition
    /// `workflowMatchSelector` uses for every other trigger, ANDed with the
    /// specific message id so a cheap single-message query decides the match.
    func reminderFiredMatchSelector(_ workflow: Workflow, messageID: String) -> String {
        "(\(workflowMatchSelector(workflow))) and \(NotmuchClient.idTerm(messageID))"
    }

    /// The reminderFired wake: called from `AppState.wake(_:cancelBanner:)`
    /// for EVERY reminder/snooze wake (after that function's own tag writes
    /// land, so an `is:unread` condition sees the post-wake state), whether it
    /// fired via the precise pre-banner timer or the launch/sweep catch-up.
    /// Evaluates each active workflow's condition against just this ONE
    /// message, runs the ones that match (`stopProcessing` short-circuiting,
    /// same array-order semantics every other trigger honors), and posts one
    /// coalesced notify batch — never touching `WorkflowStateStore` (see the
    /// type doc: this origin is an escalation, not an arrival guard).
    func runReminderFiredWorkflows(for reminder: MailReminder) async {
        let active = Self.activeReminderWorkflows(workflows)
        guard !active.isEmpty else { return }

        var matched: Set<UUID> = []
        for wf in active {
            let selector = reminderFiredMatchSelector(wf, messageID: reminder.messageID)
            let count = (try? await notmuch.count(.freeText(selector), output: .messages,
                                                   lane: .background)) ?? 0
            if count > 0 { matched.insert(wf.id) }
        }
        let run = Self.reminderFiredRunList(active, matching: matched)
        guard !run.isEmpty else { return }

        DebugLog.log("workflow: reminder wake on \(reminder.messageID) → \(run.count) workflow(s) matched")
        let runID = UUID()   // one undo group for this firing
        let budget = WorkflowRunBudget(webhooks: Self.workflowApplyWebhookCap,
                                       llm: Self.workflowApplyLLMCap)
        // Scope is always the ONE fired message: {{count}} = 1 by definition.
        for wf in run {
            await installRunOverlay(for: wf, budget: budget,
                                    selector: NotmuchClient.idTerm(reminder.messageID), count: 1)
        }
        // One message, so batching only matters across a workflow's own
        // notify actions of differing priority/sound — the same §8 machinery
        // every other origin uses, kept for consistency rather than need.
        let notify = WorkflowNotifyBatch()
        for wf in run {
            // No workflowState.markSeen(...) here — a reminder-fired run never
            // touches the seen-ring (see the type doc): each firing is its own
            // escalation, not an arrival to be deduped forever.
            await executeWorkflow(wf, on: reminder.messageID, runID: runID,
                                  origin: .reminder, budget: budget, notify: notify)
        }
        let runOutputs = await finishWorkflowRunLLM(budget: budget, origin: .reminder)
        await flushNotifyBatch(notify, runOutputs: runOutputs)
    }
}
