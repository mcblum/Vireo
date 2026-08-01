import Foundation

/// The ONE rulebook for "what stands between this workflow and its enable
/// toggle" — the exact guard chain Settings ▸ Workflows' `setEnabled` has
/// always run, extracted so the MCP `enable_workflow` tool consults the same
/// decision instead of growing a second, drifting copy.
///
/// Pure (a workflow + the authorized-host list in, blockers out), so the
/// decision is unit-tested without a live AppState/notmuch harness — the
/// `applyWorkflowRefusal` / `carriedLLMBudget` habit.
struct WorkflowEnableRule {

    /// Everything currently blocking an enable, in one value:
    ///   • `missingHosts` / `needsLLMBudget` are CONSENT blockers — Settings
    ///     clears them through its consent alert (the human sees exactly what
    ///     would leave the machine); MCP can only report them.
    ///   • `emptyActions` / `needsNewerVireo` are HARD blockers — nothing to
    ///     run, or config a newer Vireo wrote that this one can't faithfully
    ///     execute. No surface enables these.
    struct Blockers {
        var missingHosts: [String]
        var needsLLMBudget: Bool
        var emptyActions: Bool
        var needsNewerVireo: Bool

        /// Nothing in the way: the workflow can flip on with no new grant.
        var isClear: Bool {
            missingHosts.isEmpty && !needsLLMBudget && !emptyActions && !needsNewerVireo
        }

        /// The enable needs a consent grant (webhook host and/or model
        /// budget) — only Settings' alert can make those grants.
        var needsConsent: Bool { !missingHosts.isEmpty || needsLLMBudget }
    }

    /// The Settings guard chain, verbatim: empty actions and needs-newer-Vireo
    /// block outright; each webhook host not yet authorized needs a grant;
    /// llm actions with no stored budget need the model grant (budget
    /// presence IS consent — same trust model as `authorizedWebhookHosts`).
    static func blockers(for workflow: Workflow, authorizedHosts: [String]) -> Blockers {
        Blockers(
            missingHosts: workflow.webhookHosts.filter { !authorizedHosts.contains($0) },
            needsLLMBudget: workflow.hasLLMActions && workflow.llmBudget == nil,
            emptyActions: workflow.actions.isEmpty,
            needsNewerVireo: workflow.needsNewerVireo)
    }
}
