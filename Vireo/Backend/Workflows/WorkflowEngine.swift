import Foundation
import CryptoKit

/// The Workflows engine (WORKFLOWS.md): evaluates `messageReceived` workflows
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

    /// Mutable spend-tracking for one engine run (class so the per-message
    /// execution loop can decrement it without inout-across-await).
    final class WorkflowRunBudget {
        var webhooksRemaining: Int
        var webhookCapHit = false
        init(webhooks: Int) { webhooksRemaining = webhooks }
    }

    // MARK: - Arrival evaluation (the messageReceived trigger)

    /// One pass over the lastmod window for every enabled workflow. Called from
    /// `indexNewMail()` on changed passes (the NestNotifier cadence) and after
    /// a workflow is enabled (to prime its watermark). Self-guards overlap.
    func runWorkflows() async {
        guard !workflowRunInFlight else { return }
        workflowRunInFlight = true
        defer { workflowRunInFlight = false }

        workflowState.retain(ids: workflows.map(\.id))
        let active = workflows.filter { $0.enabled && !$0.needsNewerVireo && $0.trigger == .messageReceived }
        guard !active.isEmpty else { return }
        guard let rev = (try? await notmuch.databaseRevision()) ?? nil else { return }

        // Which messages are NEW to each workflow since its watermark.
        var freshByWorkflow: [UUID: [String]] = [:]
        for wf in active {
            guard let mark = workflowState.watermark(for: wf.id), mark.dbUUID == rev.uuid else {
                // First pass after enabling (or a rebuilt index) primes silently —
                // no retroactive storm; that path is explicit and user-confirmed.
                workflowState.prime(wf.id, revision: rev.revision, dbUUID: rev.uuid)
                DebugLog.log("workflow: primed “\(wf.name)” at lastmod \(rev.revision)")
                continue
            }
            guard rev.revision > mark.lastmod else { continue }
            let selector = "(\(workflowMatchSelector(wf))) and lastmod:\(mark.lastmod + 1)..\(rev.revision)"
            let ids = (try? await notmuch.messageIDs(matching: selector,
                                                     limit: Self.workflowArrivalCap,
                                                     lane: .background)) ?? []
            let fresh = ids.filter { !workflowState.hasSeen($0, workflow: wf.id) }
            if !fresh.isEmpty { freshByWorkflow[wf.id] = fresh }
        }

        // Per-message execution, workflows in array order, stopProcessing
        // short-circuiting (Mail.app rules semantics). A message skipped by a
        // stop is still marked seen — it was considered; it must not fire late.
        let matched = orderedUnion(active.compactMap { freshByWorkflow[$0.id] })
        if !matched.isEmpty {
            DebugLog.log("workflow: \(matched.count) fresh message(s) to process")
            let budget = WorkflowRunBudget(webhooks: Self.workflowTickWebhookCap)
            var runIDs: [UUID: UUID] = [:]   // one undo group per workflow per tick
            for wf in active { runIDs[wf.id] = UUID() }
            for mid in matched {
                var stopped = false
                for wf in active where freshByWorkflow[wf.id]?.contains(mid) == true {
                    workflowState.markSeen([mid], workflow: wf.id)
                    if stopped { continue }
                    await executeWorkflow(wf, on: mid, runID: runIDs[wf.id] ?? UUID(),
                                          retroactive: false, budget: budget)
                    if wf.stopProcessing { stopped = true }
                }
            }
        }

        for wf in active where workflowState.watermark(for: wf.id)?.dbUUID == rev.uuid {
            workflowState.advance(wf.id, to: rev.revision)
        }
    }

    /// The workflow's condition compiled to notmuch with the SEARCH BAR's
    /// semantics — same translator, same standard exclusions — so "paste the
    /// condition into the search bar and SEE what matches" stays literally true.
    func workflowMatchSelector(_ workflow: Workflow) -> String {
        let compiled = SearchQueryTranslator.translate(workflow.condition,
                                                       newsletterSenders: newsletterSenders)
        return NotmuchClient.excluding(.freeText(compiled))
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
    /// CONTINUES (a dead Slack hook must not strand the move). Publishes with
    /// `source: .workflow` so the undo log groups the batch and classifiers
    /// still train, and appends the activity receipt.
    @discardableResult
    func executeWorkflow(_ workflow: Workflow, on messageID: String, runID: UUID,
                         retroactive: Bool, budget: WorkflowRunBudget) async -> (taken: [String], failures: [String]) {
        let meta = await workflowMessageMeta(messageID: messageID,
                                             wantSnippet: WorkflowTemplate.usesSnippet(workflow),
                                             wantRecipient: WorkflowTemplate.usesRecipient(workflow),
                                             wantBody: WorkflowTemplate.uses(workflow, anyOf: ["body"]))
        let source = MailEventSource.workflow(name: workflow.name, runID: runID)
        var taken: [String] = []
        var failures: [String] = []

        for action in workflow.actions {
            switch action {
            case .move(let folderName):
                var folder = workflowResolveFolder(named: folderName, accountMaildir: meta.accountMaildir)
                // Relative move, folder absent in the receiving account →
                // AUTO-CREATE it there (top-level only). This makes the local
                // maildir so it shows in the sidebar at once; the SERVER mailbox
                // is created by the move itself when the op queue hits `[TRYCREATE]`
                // (IMAPClient.move). The hybrid picker's contract: a relative name
                // means "this folder, wherever the mail landed, making it if needed".
                if folder == nil, !folderName.contains("/"),
                   let maildir = meta.accountMaildir,
                   let account = accounts.first(where: { $0.maildir == maildir }) {
                    createFolder(in: account, named: folderName)
                    // Construct the folder directly — the accountFolders cache
                    // warms ASYNC (never scan on a miss; the 2026-07-08 launch
                    // crash), so a re-resolve here would read stale truth.
                    let trimmed = folderName.trimmingCharacters(in: .whitespaces)
                    if !trimmed.isEmpty {
                        folder = MailFolder.classify(accountMaildir: maildir, relativePath: trimmed)
                        taken.append("created folder \(trimmed) in \(account.address)")
                    }
                }
                if let folder {
                    move(messageID: messageID, to: folder, source: source)
                    taken.append(action.summary)
                } else {
                    failures.append(folderName.contains("/")
                        ? "move: no folder “\(folderName)” for this account (nested folders aren't auto-created)"
                        : "move: couldn't find or create folder “\(folderName)” for this account")
                }
            case .archive:
                archive(messageID: messageID, source: source)
                taken.append(action.summary)
            case .trash:
                trash(messageID: messageID, source: source)
                taken.append(action.summary)
            case .markSpam:
                markSpam(messageID: messageID, reason: "workflow “\(workflow.name)”", source: source)
                taken.append(action.summary)
            case .markRead:
                setUnread(false, messageID: messageID)
                taken.append(action.summary)
            case .flag:
                setFlag(true, messageID: messageID)
                taken.append(action.summary)
            case .tag(let add, let remove):
                setWorkflowTags(add: add, remove: remove, messageID: messageID)
                taken.append(action.summary)
            case .notify(let priority, let body):
                let template = body ?? "{{from}} — {{subject}}"
                if workflowSummaryPending(templates: [template], meta: meta, retroactive: retroactive) {
                    // Content over immediacy, per-workflow: the banner fires
                    // when the assistant's one-liner lands (or the timeout
                    // falls back). Detached — never stalls the engine loop.
                    let workflowName = workflow.name
                    let condition = workflow.condition
                    Task { @MainActor [weak self] in
                        guard let self else { return }
                        var context = meta.templateContext
                        context.summary = await self.awaitWorkflowSummary(messageID: messageID)
                        await NestNotifier.postWorkflow(named: workflowName,
                                                        body: WorkflowTemplate.render(template, context: context),
                                                        subtitle: meta.from, condition: condition,
                                                        messageID: messageID, priority: priority)
                    }
                    taken.append(action.summary + " (awaiting summary)")
                } else {
                    let rendered = WorkflowTemplate.render(template, context: meta.templateContext)
                    await NestNotifier.postWorkflow(named: workflow.name, body: rendered,
                                                    subtitle: meta.from, condition: workflow.condition,
                                                    messageID: messageID, priority: priority)
                    taken.append(action.summary)
                }
            case .setReminder(let after, let at):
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
                                                headers: headers, meta: meta, budget: budget,
                                                awaitSummary: workflowSummaryPending(templates: templated,
                                                                                     meta: meta,
                                                                                     retroactive: retroactive))
                switch outcome {
                case .sent:                taken.append(action.summary)
                case .deferred:            taken.append(action.summary + " (awaiting summary)")
                case .failed(let why):     failures.append("\(action.summary): \(why)")
                }
            case .unknown(let type):
                failures.append("\(type): needs a newer Vireo")
            }
        }

        workflowActivity.append(.init(date: Date(), workflowID: workflow.id,
                                      workflowName: workflow.name, messageID: messageID,
                                      subject: meta.subject, from: meta.from,
                                      actions: taken, failures: failures,
                                      retroactive: retroactive))
        if !failures.isEmpty {
            DebugLog.log("workflow: “\(workflow.name)” on \(messageID): \(failures.joined(separator: "; "))")
        }
        return (taken, failures)
    }

    private enum WebhookOutcome { case sent, deferred, failed(String) }

    /// The one egress. Consent is per-host, granted at enable time and stored
    /// in config (`authorizedWebhookHosts`) — an unauthorized host fails CLOSED
    /// and logs; nothing leaves the machine. First attempt runs inline (10s
    /// timeout); retries ride a detached task so a dead hook can't stall the
    /// engine. With `awaitSummary`, the guards and budget still run NOW (this
    /// receipt owns them) but transport defers until the assistant's summary
    /// lands or times out. Every firing is logged (activity + DebugLog).
    private func fireWebhook(workflow: Workflow, messageID: String,
                             urlString: String, method: String, body: String?,
                             headers: [String: String]?, meta: WorkflowMessageMeta,
                             budget: WorkflowRunBudget, awaitSummary: Bool = false) async -> WebhookOutcome {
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

        DebugLog.log("workflow: webhook → \(host) (“\(workflowName)”)\(awaitSummary ? " — deferred for summary" : "")")
        if awaitSummary {
            Task { @MainActor [weak self] in
                guard let self else { return }
                var context = meta.templateContext
                context.summary = await self.awaitWorkflowSummary(messageID: messageID)
                _ = await send(context)   // late failures reach the log via retryDetached
            }
            return .deferred
        }
        if let why = await send(meta.templateContext) { return .failed(why) }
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
        if let file = (try? await notmuch.files(matching: NotmuchClient.idTerm(messageID),
                                                limit: 1, lane: .background))?.first {
            meta.fromAddress = MailSender.address(file: file) ?? ""
            meta.accountMaildir = Self.folderLocation(file)?.accountMaildir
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
    /// LIVE arrival (retroactive applies never wait — old mail was never
    /// scanned, and 2,000 × 45s is not a plan).
    func workflowSummaryPending(templates: [String], meta: WorkflowMessageMeta,
                                retroactive: Bool) -> Bool {
        guard !retroactive, meta.summary.isEmpty,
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
        let scoped = Workflow(id: workflow.id, name: workflow.name, condition: condition,
                              actions: workflow.actions)
        let selector = workflowMatchSelector(scoped)
        let total = (try? await notmuch.count(.freeText(selector), output: .messages,
                                              lane: .background)) ?? 0
        let threads = (try? await notmuch.search(.freeText(selector), limit: displayLimit,
                                                 lane: .background)) ?? []
        var items: [WorkflowPreviewItem] = []
        for t in threads {
            let context = WorkflowTemplate.Context(subject: t.subject, from: t.authors,
                                                   date: WorkflowEngineFormat.iso.string(from: t.date),
                                                   messageID: t.topMessageID)
            let lines = workflow.actions.map { action -> String in
                switch action {
                case .notify(_, let body):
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

    /// Stable fingerprint of "this workflow over these messages" — the MCP
    /// apply handshake: the count the user approved is the count that runs.
    nonisolated static func workflowPlanHash(workflowID: UUID, actions: [WorkflowAction],
                                             messageIDs: [String]) -> String {
        let actionPart = actions.map(\.summary).joined(separator: "|")
        let idPart = messageIDs.sorted().joined(separator: "\n")
        let digest = SHA256.hash(data: Data("\(workflowID)#\(actionPart)#\(idPart)".utf8))
        return digest.prefix(16).map { String(format: "%02x", $0) }.joined()
    }

    struct WorkflowApplyOutcome {
        var applied = 0
        var failures = 0
        var webhooksCapped = false
        var truncated = false
    }

    /// Retroactive apply (§9.2): run the workflow over its EXISTING matches,
    /// after explicit confirmation upstream (the preview pane's button / the
    /// MCP confirm handshake). Same engine path — logged, grouped-undoable,
    /// seen-set marked so arrival processing never double-fires. Webhooks are
    /// capped per run.
    func applyWorkflowRetroactively(_ workflow: Workflow) async -> WorkflowApplyOutcome {
        var outcome = WorkflowApplyOutcome()
        guard workflow.enabled else { return outcome }
        let selector = workflowMatchSelector(workflow)
        let ids = (try? await notmuch.messageIDs(matching: selector,
                                                 limit: Self.workflowApplyCap + 1,
                                                 lane: .background)) ?? []
        outcome.truncated = ids.count > Self.workflowApplyCap
        if outcome.truncated {
            DebugLog.log("workflow: retroactive apply capped at \(Self.workflowApplyCap) of \(ids.count)+ matches")
        }
        let run = Array(ids.prefix(Self.workflowApplyCap))
        guard !run.isEmpty else { return outcome }

        // The apply must never race arrival processing on the same ids: make
        // sure the watermark exists, and mark every id seen as we go.
        if workflowState.watermark(for: workflow.id) == nil,
           let rev = (try? await notmuch.databaseRevision()) ?? nil {
            workflowState.prime(workflow.id, revision: rev.revision, dbUUID: rev.uuid)
        }

        let runID = UUID()
        let budget = WorkflowRunBudget(webhooks: Self.workflowApplyWebhookCap)
        for mid in run {
            workflowState.markSeen([mid], workflow: workflow.id)
            let report = await executeWorkflow(workflow, on: mid, runID: runID,
                                               retroactive: true, budget: budget)
            outcome.applied += 1
            if !report.failures.isEmpty { outcome.failures += 1 }
        }
        outcome.webhooksCapped = budget.webhookCapHit
        DebugLog.log("workflow: retroactive apply “\(workflow.name)” → \(outcome.applied) message(s), \(outcome.failures) with failures")
        return outcome
    }
}

/// Shared formatter (ISO8601 for `{{date}}` and receipts).
enum WorkflowEngineFormat {
    static let iso = ISO8601DateFormatter()
}
