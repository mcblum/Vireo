import Foundation

/// §8: a `NotificationPipeline` IS a workflow — `trigger: messageReceived` with
/// a single `notify` action. The pipelines UI stays as a simple lens over these
/// workflows (`Workflow.isPipelineShaped`), but there is ONE stored type and one
/// engine path. This file is the whole bridge: the one-time config migration and
/// the two projections it (and the lens) rely on.
///
/// The migration is deliberately boring — a pipeline has no unknown-action
/// surface, so nothing here can park a workflow; the tolerance that matters is
/// the model's (`Workflow`/`WorkflowAction` decode). What this guards is
/// idempotency and "active stays active".
enum PipelineWorkflowMigration {

    /// Fold stored pipelines into the workflows array, once. Returns the merged
    /// workflows and whether anything was consumed — the caller drops
    /// `config.pipelines` (writes `[]`) whenever `changed`, so a second run sees
    /// no pipelines and is a no-op. Re-running in one session is also safe: a
    /// pipeline whose id already exists as a workflow is skipped (never
    /// duplicated). An enabled pipeline becomes an ENABLED workflow — no
    /// user-visible change; the engine primes its watermark silently on first
    /// tick exactly like any enable (never a retroactive storm).
    static func migrate(pipelines: [NotificationPipeline],
                        into workflows: [Workflow]) -> (workflows: [Workflow], changed: Bool) {
        guard !pipelines.isEmpty else { return (workflows, false) }
        var result = workflows
        var known = Set(workflows.map(\.id))
        for pipeline in pipelines where !known.contains(pipeline.id) {
            result.append(Workflow(pipeline: pipeline))
            known.insert(pipeline.id)
        }
        // Non-empty pipelines always count as changed: even if every id already
        // existed (a re-run), the caller must still clear the stored array.
        return (result, true)
    }
}

extension Workflow {
    /// A pipeline as its workflow twin: notify-only, arrival-triggered, id
    /// preserved (so the lens round-trips and the engine watermark is stable).
    /// The banner body is `{{subject}}` — the pipeline banner has always shown
    /// the subject, so a single-message notify renders identically.
    init(pipeline p: NotificationPipeline) {
        self.init(id: p.id, name: p.name, enabled: p.enabled,
                  source: .user, presentation: .pipeline,
                  condition: p.query,
                  actions: [.notify(priority: p.priority, body: "{{subject}}", sound: p.sound)])
    }

    /// Re-apply a lens edit onto the stored workflow, preserving everything the
    /// lens doesn't own (id, presentation, structured chips if any).
    func applying(pipeline p: NotificationPipeline) -> Workflow {
        var updated = self
        updated.name = p.name
        updated.enabled = p.enabled
        updated.condition = p.query
        // The lens only edits raw text, so a lens-owned workflow has no chips;
        // clear any so the compiled condition stays the source of truth.
        updated.chips = []
        updated.text = ""
        updated.groupOps = [:]
        updated.actions = [.notify(priority: p.priority, body: "{{subject}}", sound: p.sound)]
        return updated
    }
}

extension NotificationPipeline {
    /// Project a pipeline-shaped workflow back to the lens type. `nil` for any
    /// workflow that isn't a notify-only pipeline (those belong in Settings ▸
    /// Workflows), so the two UIs never show the same rule twice.
    init?(workflow w: Workflow) {
        guard w.isPipelineShaped, case let .notify(priority, _, sound) = w.actions[0] else { return nil }
        self.init(id: w.id, name: w.name, query: w.condition,
                  enabled: w.enabled, priority: priority, sound: sound)
    }
}
