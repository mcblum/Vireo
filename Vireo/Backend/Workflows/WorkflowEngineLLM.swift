import Foundation

/// The `llm` action's engine wiring (WORKFLOWS.md §4.1): the per-message
/// executor with its four-guard consent chain, and the per-run flush that
/// makes run-scoped (digest) calls. Pure prompt/schema/parse logic lives in
/// WorkflowLLM.swift — this file owns the I/O: the `LLMClient` call, the
/// spend counter, `LLMCallLog`, and receipts.
///
/// **Inline, not deferred.** Downstream actions consume the outputs, so the
/// call runs inline in `executeWorkflow` — detaching would fork the action
/// chain (the 0.0.37 deferred-summary transport exists because notify/webhook
/// are LEAF actions). Storm risk is handled where it belongs: the daily
/// budget and per-run caps, not a second deferral machinery. The engine runs
/// off the sync tick (`lane: .background` reads), so an inline call blocks
/// only the workflow pass, never the UI.
extension AppState {

    /// Hard per-call timeout. The client's 90s `timeoutIntervalForResource`
    /// remains the absolute backstop (the 49-minute-hang lesson lives there).
    static let workflowLLMTimeout: TimeInterval = 30
    /// llm calls across ALL workflows in one arrival tick (the webhook-cap
    /// discipline: a burst stays bounded even inside a generous daily budget).
    static let workflowTickLLMCap = 25
    /// llm calls in one retroactive apply / scheduled run / manual run
    /// (matches `workflowApplyWebhookCap`; an apply over 2,000 messages runs
    /// 20 model calls, the rest skip with receipts — the confirm alert says so).
    static let workflowApplyLLMCap = 20

    struct WorkflowLLMActionResult {
        var taken: [String] = []
        var failure: String? = nil
        var outputs: [String: String] = [:]
        /// Gate said no (or couldn't say yes): the workflow's REMAINING
        /// actions skip for this message — fail closed.
        var skipRemaining = false
        var skipNote: String? = nil
    }

    /// One per-message llm action. Returns outputs to merge into the render
    /// context (empty on any failure — the pre-seeded "" values then rule).
    func executeLLMAction(prompt: String, fields: [WorkflowLLMField], output: String,
                          gate: String?, modelOverride: String, scope: WorkflowLLMScope,
                          actionIndex: Int, workflow: Workflow,
                          meta: WorkflowMessageMeta, context: WorkflowTemplate.Context,
                          budget: WorkflowRunBudget) async -> WorkflowLLMActionResult {
        var result = WorkflowLLMActionResult()

        if scope == .run {
            // Digest scope: nothing executes now — collect this message's
            // rendered prompt block; the ONE call happens at flush
            // (`finishWorkflowRunLLM`). Outputs stay pre-seeded "" for
            // per-message renders; the run-level overlay binds at flush.
            budget.collectRunScope(workflow: workflow, actionIndex: actionIndex,
                                   fields: fields, output: output, model: modelOverride,
                                   block: WorkflowTemplate.render(prompt, context: context))
            result.taken.append("ask model (once, at end of run)")
            return result
        }

        var gateValue: Bool?
        if let guardFailure = llmGuardFailure(workflow: workflow, budget: budget) {
            result.failure = guardFailure
        } else {
            budget.llmRemaining -= 1
            workflowState.recordLLMSpend(workflow.id)   // an attempt spends — fail-closed accounting
            let model = modelOverride.isEmpty ? llm.model : modelOverride
            let rendered = WorkflowTemplate.render(prompt, context: context)
            let start = Date()
            let chatClient = workflowLLMClient(model: model)
            do {
                let raw = try await chatClient.chat(
                    system: WorkflowLLM.systemPrompt(fields: fields, gate: gate),
                    user: rendered, jsonFormat: !fields.isEmpty,
                    schema: WorkflowLLM.schema(fields: fields, gate: gate),
                    timeout: Self.workflowLLMTimeout)
                let seconds = Date().timeIntervalSince(start)
                LLMCallLog.record(.init(date: start, model: chatClient.model, service: chatClient.service, messageID: meta.messageID,
                                        from: meta.from, subject: meta.subject,
                                        latencyMs: Int(seconds * 1000), verdict: "workflow",
                                        request: rendered, response: raw))
                let parsed = WorkflowLLM.parse(raw, fields: fields, gate: gate)
                result.outputs = WorkflowLLM.outputs(namespace: output, parsed: parsed, fields: fields)
                result.taken.append(WorkflowLLM.receiptLine(model: model, seconds: seconds,
                                                            parsed: parsed, fields: fields))
                gateValue = parsed.gate
            } catch {
                LLMCallLog.record(.init(date: start, model: chatClient.model, service: chatClient.service, messageID: meta.messageID,
                                        from: meta.from, subject: meta.subject,
                                        latencyMs: Int(Date().timeIntervalSince(start) * 1000),
                                        verdict: "workflow",
                                        request: rendered, response: "error: \(error)"))
                result.failure = Self.llmFailureLine(error)
            }
        }

        if let gate {
            // Fail-closed is the only sane default for "move/tag/notify only
            // if the model says so": an unreachable model must not degrade
            // into "route everything".
            let open = result.failure == nil && gateValue == true
            if !open {
                result.skipRemaining = true
                let why = (result.failure != nil || gateValue == nil) ? "unavailable" : "false"
                result.skipNote = "later actions skipped (gate \(gate): \(why))"
            }
        }
        return result
    }

    /// The §5 guard chain, in order — each miss is its own receipt reason,
    /// all four fail CLOSED (empty outputs; a gate skips downstream).
    private func llmGuardFailure(workflow: Workflow, budget: WorkflowRunBudget) -> String? {
        guard llm.isConfigured else { return "llm: assistant not configured" }
        guard let daily = workflow.llmBudget else {
            return "llm: not approved — re-enable the workflow to approve model use"
        }
        guard workflowState.llmCallsToday(workflow.id) < daily else {
            logLLMExhaustionOnce(workflow, budget: daily)
            return "llm: daily budget (\(daily)) reached — skipped"
        }
        guard budget.llmRemaining > 0 else {
            if !budget.llmCapHit {
                budget.llmCapHit = true
                DebugLog.log("workflow: llm run cap (\(budget.llmCap)) reached — further calls skip this run")
            }
            return "llm: run cap (\(budget.llmCap)) reached"
        }
        return nil
    }

    /// Exhaustion is silent by design (skip + receipt + the row badge, no
    /// banner) — DebugLog notes it once per workflow per day.
    private func logLLMExhaustionOnce(_ workflow: Workflow, budget: Int) {
        let today = WorkflowStateStore.day()
        guard workflowLLMExhaustionLogged[workflow.id] != today else { return }
        workflowLLMExhaustionLogged[workflow.id] = today
        DebugLog.log("workflow: “\(workflow.name)” hit its daily model budget (\(budget)) — llm actions skip until tomorrow")
    }

    /// The one client construction point — same server, same `LLMClient` as
    /// the assistant; only the model name may differ. The override is the
    /// test seam (a fake `LLMChatting`).
    func workflowLLMClient(model: String) -> LLMChatting {
        workflowLLMChatOverride?(model) ?? llm.makeWorkflowClient(model: model)
    }

    static func llmFailureLine(_ error: Error) -> String {
        if let urlError = error as? URLError, urlError.code == .timedOut {
            return "llm: timeout after \(Int(workflowLLMTimeout))s"
        }
        if let llmError = error as? LLMClient.LLMError {
            return "llm: \(llmError.localizedDescription)"
        }
        return "llm: \(error.localizedDescription)"
    }

    // MARK: - Run scope (digest synthesis) — the flush

    /// Make the ONE call per collected run-scoped action, binding outputs into
    /// a run-level overlay consumed when the batched banners render
    /// (`flushNotifyBatch(_:runOutputs:)`). Same guard chain, spends 1 call.
    /// Runs before the notify flush in every origin's executor.
    func finishWorkflowRunLLM(budget: WorkflowRunBudget,
                              origin: WorkflowRunOrigin) async -> [UUID: [String: String]] {
        var out: [UUID: [String: String]] = [:]
        for key in budget.runScopeOrder {
            guard let entry = budget.runScope[key], !entry.blocks.isEmpty else { continue }

            var guardFailure: String?
            if !llm.isConfigured {
                guardFailure = "llm: assistant not configured"
            } else if entry.llmBudget == nil {
                guardFailure = "llm: not approved — re-enable the workflow to approve model use"
            } else if workflowState.llmCallsToday(entry.workflowID) >= entry.llmBudget! {
                guardFailure = "llm: daily budget (\(entry.llmBudget!)) reached — skipped"
            } else if budget.llmRemaining <= 0 {
                guardFailure = "llm: run cap (\(budget.llmCap)) reached"
            }
            if let guardFailure {
                workflowActivity.append(.init(date: Date(), workflowID: entry.workflowID,
                                              workflowName: entry.workflowName, messageID: "",
                                              subject: "(run digest — \(entry.total) message\(entry.total == 1 ? "" : "s"))",
                                              from: "", actions: [], failures: [guardFailure],
                                              origin: origin.rawValue))
                continue   // renders fall back to the pre-seeded "" outputs
            }

            budget.llmRemaining -= 1
            workflowState.recordLLMSpend(entry.workflowID)
            let model = entry.model.isEmpty ? llm.model : entry.model
            let user = WorkflowLLM.runPrompt(blocks: entry.blocks, totalMatches: entry.total)
            let start = Date()
            var actions: [String] = []
            var failures: [String] = []
            let chatClient = workflowLLMClient(model: model)
            do {
                let raw = try await chatClient.chat(
                    system: WorkflowLLM.runSystemPrompt(fields: entry.fields, messageCount: entry.total),
                    user: user, jsonFormat: !entry.fields.isEmpty,
                    schema: WorkflowLLM.schema(fields: entry.fields, gate: nil),
                    timeout: Self.workflowLLMTimeout)
                let seconds = Date().timeIntervalSince(start)
                LLMCallLog.record(.init(date: start, model: chatClient.model, service: chatClient.service, messageID: nil,
                                        from: "", subject: "workflow run digest (\(entry.workflowName))",
                                        latencyMs: Int(seconds * 1000), verdict: "workflow",
                                        request: user, response: raw))
                let parsed = WorkflowLLM.parse(raw, fields: entry.fields, gate: nil)
                out[entry.workflowID, default: [:]]
                    .merge(WorkflowLLM.outputs(namespace: entry.output, parsed: parsed,
                                               fields: entry.fields)) { _, new in new }
                actions.append(WorkflowLLM.receiptLine(model: model, seconds: seconds,
                                                       parsed: parsed, fields: entry.fields))
            } catch {
                LLMCallLog.record(.init(date: start, model: chatClient.model, service: chatClient.service, messageID: nil,
                                        from: "", subject: "workflow run digest (\(entry.workflowName))",
                                        latencyMs: Int(Date().timeIntervalSince(start) * 1000),
                                        verdict: "workflow", request: user,
                                        response: "error: \(error)"))
                failures.append(Self.llmFailureLine(error))
            }
            workflowActivity.append(.init(date: Date(), workflowID: entry.workflowID,
                                          workflowName: entry.workflowName, messageID: "",
                                          subject: "(run digest — \(entry.total) message\(entry.total == 1 ? "" : "s"))",
                                          from: "", actions: actions, failures: failures,
                                          origin: origin.rawValue))
        }
        return out
    }

    /// The `{{matches}}` value for a run: the newest matched subjects via one
    /// cheap search, capped in `matchesList`'s voice. Callers only pay for
    /// this when a template actually references `matches`.
    func workflowRunMatches(selector: String, total: Int) async -> String {
        let threads = (try? await notmuch.search(.freeText(selector), limit: 10,
                                                 includeSnoozed: true, lane: .background)) ?? []
        return WorkflowTemplate.matchesList(subjects: threads.map(\.subject), total: total)
    }

    /// Install the run-level template overlay for a single-workflow batch run
    /// (apply / scheduled / manual / reminder): `{{count}}` always,
    /// `{{matches}}` only when one of the workflow's templates references it
    /// (the subjects cost a search).
    func installRunOverlay(for workflow: Workflow, budget: WorkflowRunBudget,
                           selector: String?, count: Int) async {
        var matches = ""
        if let selector, WorkflowTemplate.uses(workflow, anyOf: ["matches"]) {
            matches = await workflowRunMatches(selector: selector, total: count)
        }
        budget.runOverlay[workflow.id] = .init(count: String(count), matches: matches)
    }
}
