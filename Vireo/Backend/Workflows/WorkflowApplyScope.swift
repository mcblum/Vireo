import Foundation

/// A narrowing scope for the MCP `test_workflow` / `apply_workflow` tools
/// (WORKFLOWS.md §MCP): Matt's ruling — "ask Claude what would be affected,
/// then ask for a preview, then let it run the workflow" — needs the count
/// Claude previews and the count it applies to be the SAME slice, named
/// explicitly rather than "whatever currently matches" drifting between the
/// two calls. Three independent bounds, freely combined, that compose with
/// the workflow's own condition via AND — a scope can only narrow what a
/// real firing would see, never widen it:
///   - `messageIDs`   an explicit list (e.g. from a `test_workflow` sample)
///   - `newerThanDays` folds into the friendly-syntax condition, the same
///     `newer:Nd` sugar `SearchQueryTranslator` already gives the search bar
///   - `maxMessages`  a ceiling on how many of the resulting matches run,
///     hard-capped at `AppState.workflowApplyCap` (2,000)
struct WorkflowApplyScope: Equatable {
    var maxMessages: Int?
    var newerThanDays: Int?
    var messageIDs: [String]?

    var isEmpty: Bool {
        maxMessages == nil && newerThanDays == nil && (messageIDs?.isEmpty ?? true)
    }

    /// Fold `newerThanDays` into a friendly-syntax condition (pure, no
    /// notmuch/AppState needed): the same `newer:Nd` sugar
    /// `SearchQueryTranslator` already gives the search bar, applied BEFORE
    /// compiling so it rides the translator like any other condition term.
    /// Unchanged when the scope names no day bound.
    static func conditionedCondition(_ condition: String, scope: WorkflowApplyScope?) -> String {
        guard let days = scope?.newerThanDays else { return condition }
        return "(\(condition)) newer:\(days)d"
    }

    /// AND an explicit `messageIDs` clause onto an already-COMPILED selector
    /// (pure): an explicit list still has to pass the condition — a scope
    /// can only narrow, never widen, what a real firing (or apply_workflow)
    /// would act on. Unchanged when the scope names no id list.
    static func narrowed(_ selector: String, scope: WorkflowApplyScope?) -> String {
        guard let ids = scope?.messageIDs, !ids.isEmpty else { return selector }
        let idClause = "(" + ids.map { NotmuchClient.idTerm($0) }.joined(separator: " or ") + ")"
        return "(\(selector)) and \(idClause)"
    }
}

extension AppState {
    /// Compose a workflow's match selector with an optional scope: the SAME
    /// selector a real firing would evaluate (`workflowMatchSelector`),
    /// narrowed by the two selector-level scope pieces above. `maxMessages`
    /// is deliberately NOT part of the selector — it's a ceiling the caller
    /// applies to the query's `limit`, not a filter on which messages match.
    func workflowScopedMatchSelector(_ workflow: Workflow, scope: WorkflowApplyScope?) -> String {
        let conditioned = WorkflowApplyScope.conditionedCondition(workflow.condition, scope: scope)
        let base = conditioned == workflow.condition ? workflow
            : Workflow(id: workflow.id, name: workflow.name, trigger: workflow.trigger,
                      condition: conditioned, actions: workflow.actions)
        return WorkflowApplyScope.narrowed(workflowMatchSelector(base), scope: scope)
    }
}
