import Foundation
#if canImport(SwiftSoup)
import SwiftSoup
#endif

/// The MCP tool surface — what an agent can do to Vireo, defined over the same
/// seams the UI uses:
///   • search speaks the FRIENDLY search syntax (SearchQueryTranslator), never
///     raw notmuch — the agent gets `is:human` / `from:*acme.com` for free;
///   • triage verbs call AppState's own methods, so every action publishes on
///     the mailEvents bus (undo works, bogofilter trains, the assistant logs);
///   • compose only ever OPENS A DRAFT for the user to review — no tool sends.
@MainActor
enum MCPTools {

    // MARK: - Definitions (tools/list)

    static let definitions: [[String: Any]] = [
        [
            "name": "search_mail",
            "description": """
            Search the user's mail. Uses Vireo's friendly syntax (translated to notmuch): \
            bare words prefix-match; `from:`/`to:`/`subject:`/`tag:`/`folder:` fields; \
            `*` wildcards anywhere (from:*acme.com); `-` negates; `is:unread`, `is:flagged`, \
            `is:human` (a sender the user actually corresponds with), `is:stranger` \
            (human-shaped but unknown — cold mail and junk), `is:automated`, `is:newsletter`, \
            `has:attachment`; \
            `after:`/`before:` dates (2026-01-31 or 7d); `from:(a OR b)` groups; raw notmuch \
            syntax passes through. Returns matching conversations, newest first.
            """,
            "inputSchema": [
                "type": "object",
                "properties": [
                    "query": ["type": "string", "description": "the search query"],
                    "limit": ["type": "integer", "description": "max conversations to return (default 30)"],
                    "offset": ["type": "integer", "description": "pagination offset (default 0)"],
                ],
                "required": ["query"],
            ],
        ],
        [
            "name": "read_thread",
            "description": "Read a full conversation. Pass a message_id from search_mail; returns every message in its thread (oldest first) with headers and plain-text bodies.",
            "inputSchema": [
                "type": "object",
                "properties": [
                    "message_id": ["type": "string", "description": "a message id from search_mail results"],
                ],
                "required": ["message_id"],
            ],
        ],
        [
            "name": "triage",
            "description": """
            File mail the way the user would: archive, trash, flag/unflag, mark read/unread, \
            mark spam/not spam, or move to a folder. Acts on whole conversations by default \
            (scope "thread"); pass scope "message" to touch only the given messages. \
            All actions are undoable in Vireo (⌘Z) and train its filters, same as manual triage.
            """,
            "inputSchema": [
                "type": "object",
                "properties": [
                    "action": ["type": "string",
                               "enum": ["archive", "trash", "flag", "unflag", "mark_read",
                                        "mark_unread", "spam", "not_spam", "move"]],
                    "message_ids": ["type": "array", "items": ["type": "string"],
                                    "description": "message ids from search_mail/read_thread"],
                    "scope": ["type": "string", "enum": ["thread", "message"],
                              "description": "act on the whole conversation (default) or just these messages"],
                    "folder": ["type": "string",
                               "description": "for move: a folder path from list_mailboxes (e.g. matt_example_com/Receipts)"],
                ],
                "required": ["action", "message_ids"],
            ],
        ],
        [
            "name": "list_mailboxes",
            "description": "The user's accounts (with folders and unread counts), account groups, and Nests (saved searches). Folder `path` values are what triage's move action takes.",
            "inputSchema": ["type": "object", "properties": [String: Any]()],
        ],
        [
            "name": "save_nest",
            "description": "Pin a search to Vireo's sidebar as a Nest (saved search). Takes the same friendly syntax as search_mail.",
            "inputSchema": [
                "type": "object",
                "properties": [
                    "name": ["type": "string", "description": "sidebar label"],
                    "query": ["type": "string", "description": "the search to save (friendly syntax)"],
                ],
                "required": ["name", "query"],
            ],
        ],
        [
            "name": "compose_draft",
            "description": "Open a draft in Vireo's composer, prefilled, for the USER to review and send. This tool never sends mail — sending is always a human action in the app.",
            "inputSchema": [
                "type": "object",
                "properties": [
                    "to": ["type": "array", "items": ["type": "string"]],
                    "cc": ["type": "array", "items": ["type": "string"]],
                    "bcc": ["type": "array", "items": ["type": "string"]],
                    "subject": ["type": "string"],
                    "body": ["type": "string", "description": "plain-text body"],
                ],
                "required": ["to"],
            ],
        ],
        [
            "name": "list_workflows",
            "description": "The user's mail workflows (trigger → condition → actions): full definitions, enabled/pending-review state, and recent firing counts.",
            "inputSchema": ["type": "object", "properties": [String: Any]()],
        ],
        [
            "name": "upsert_workflow",
            "description": """
            Create or update a mail workflow. `workflow` is the full definition: \
            {name, condition, actions, trigger?, schedule?, stopProcessing?, id? (update)}. The trigger is \
            "messageReceived" (default — new incoming mail), "messageSent" (the user's own sent \
            copy lands: auto-file by recipient, or setReminder for follow-up tracking), "scheduled" \
            (re-evaluate the condition daily at schedule: {"kind": "daily", "at": "17:00"} — 24-hour local \
            time; retention sweeps like "archive read newsletters older than 7d" or digests, where notify \
            posts ONE batched banner for all matches; put the constraints in the condition, e.g. \
            is:unread date:..7d — a scheduled run sees the whole store), or "reminderFired" (a reminder \
            or snooze the user already set wakes on a message matching the condition — an escalation, \
            e.g. "a reminder on mail from the client fires → also hit the webhook that pages me"; scope \
            is that one message, never a schedule or the whole store, and it can fire again if the same \
            reminder is re-snoozed and wakes again later). The condition is \
            search_mail's friendly syntax; actions run in order, each \
            {"type": "move"|"archive"|"trash"|"markSpam"|"markRead"|"flag"|"tag"|"notify"|"setReminder"|"webhook"|"llm", …} \
            (move: folder; tag: add/remove arrays; notify: priority timeSensitive/standard/quiet + \
            templated body; setReminder: after "2h" or at "18:00"/"2026-07-20" (a date fires 09:00 local) \
            /ISO datetime; webhook: HTTPS url/method/body/headers, \
            templated with {{subject}} {{from}} {{fromAddress}} {{to}} {{date}} {{messageID}} {{snippet}} \
            {{summary}} (the assistant's one-liner; notify/webhook wait up to 45s for it on live arrivals) \
            and {{body}} (full plain text, capped ~8,000 chars) — {{sender}}/{{recipient}} are aliases, \
            {{summary|snippet}} chains fall back to the first non-empty value; double braces only, single \
            braces stay literal. Webhook bodies with a JSON content type (the default) get substituted \
            values JSON-escaped automatically. \
            llm: ONE call to the user's own assistant server — {"type": "llm", "prompt": templated user \
            content, "fields"?: {name: instruction | {instruction, oneOf: [allowed values]}}, "output"?: \
            binding namespace (default "llm"), "gate"?: one field name answered true/false (false/failed \
            skips the workflow's REMAINING actions — fail closed), "model"?: an installed model (same \
            server only), "scope"?: "message" (per match) or "run" (ONE digest call per scheduled run, \
            binding into the batched notify body)}. Later actions read {{llm}} / {{llm.field}} — so \
            move folders, tag names, notify/webhook bodies, and setReminder times can be model-directed. \
            HARD RULE: a move folder templated from an llm output must use a field with oneOf (the model \
            cannot invent folders); same for tag names unless that tag action sets "freeform": true. \
            Batched/scheduled runs also provide {{count}} (matches this run) and {{matches}} (their \
            subjects, capped 10). \
            The workflow is saved DISABLED and pending review — the user must enable it in Vireo's \
            Settings ▸ Workflows; webhook hosts are authorized there too, and llm actions run only after \
            the user grants a per-workflow daily model-call budget at enable (any upsert that adds or \
            changes llm actions clears an existing grant). Use test_workflow first to check the condition.
            """,
            "inputSchema": [
                "type": "object",
                "properties": [
                    "workflow": ["type": "object", "description": "the full workflow definition"],
                ],
                "required": ["workflow"],
            ],
        ],
        [
            "name": "delete_workflow",
            "description": "Delete a workflow this server created (source \"mcp\"). User-created workflows refuse — the user deletes those in Settings ▸ Workflows.",
            "inputSchema": [
                "type": "object",
                "properties": [
                    "id": ["type": "string", "description": "the workflow's id (from list_workflows)"],
                ],
                "required": ["id"],
            ],
        ],
        [
            "name": "test_workflow",
            "description": """
            Dry-run a workflow: evaluate its condition over the last N days and return what WOULD \
            have matched plus a per-message action plan. No side effects — this is your self-check \
            loop before upsert_workflow. Pass either an existing workflow's id or an inline \
            {condition, actions, name?} definition.
            """,
            "inputSchema": [
                "type": "object",
                "properties": [
                    "id": ["type": "string", "description": "an existing workflow's id"],
                    "workflow": ["type": "object", "description": "or an inline definition to test"],
                    "days": ["type": "integer", "description": "window in days (default 7)"],
                ],
            ],
        ],
        [
            "name": "apply_workflow",
            "description": """
            Retroactively run an ALREADY-ENABLED workflow over its existing matches. Two-step: \
            the first call returns the plan (match count + a plan_hash); call again with \
            confirm=true and that plan_hash to run it. The count staged is the count that runs — \
            if mail changed in between, the hash mismatches and you re-stage. Refuses workflows \
            the user hasn't enabled.
            """,
            "inputSchema": [
                "type": "object",
                "properties": [
                    "id": ["type": "string", "description": "the workflow's id (from list_workflows)"],
                    "confirm": ["type": "boolean", "description": "true to execute a previously staged plan"],
                    "plan_hash": ["type": "string", "description": "the hash returned by the staging call"],
                ],
                "required": ["id"],
            ],
        ],
    ]

    // MARK: - Execution (tools/call)

    static func call(_ name: String, arguments args: [String: Any], state: AppState) async throws -> String {
        switch name {
        case "search_mail":    return try await searchMail(args, state: state)
        case "read_thread":    return try await readThread(args, state: state)
        case "triage":         return try await triage(args, state: state)
        case "list_mailboxes": return try listMailboxes(state: state)
        case "save_nest":      return try saveNest(args, state: state)
        case "compose_draft":  return try composeDraft(args, state: state)
        case "list_workflows":  return try listWorkflows(state: state)
        case "upsert_workflow": return try await upsertWorkflow(args, state: state)
        case "delete_workflow": return try deleteWorkflow(args, state: state)
        case "test_workflow":   return try await testWorkflow(args, state: state)
        case "apply_workflow":  return try await applyWorkflow(args, state: state)
        default: throw MCPToolError("unknown tool: \(name)")
        }
    }

    /// "Jane Doe <jane@x.com>" — agents need the address, not just the name.
    private static func rfc(_ a: EmailAddress) -> String {
        if let name = a.name, !name.isEmpty { return "\(name) <\(a.address)>" }
        return a.address
    }

    private static let iso: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        return f
    }()

    private static func searchMail(_ args: [String: Any], state: AppState) async throws -> String {
        guard let query = args["query"] as? String, !query.isEmpty else {
            throw MCPToolError("query is required")
        }
        let limit = min(args["limit"] as? Int ?? 30, 200)
        let offset = args["offset"] as? Int ?? 0
        let translated = SearchQueryTranslator.translate(query, newsletterSenders: state.newsletterSenders)
        let threads = try await state.notmuch.search(.freeText(translated), limit: limit, offset: offset, includeSnoozed: true)
        let rows: [[String: Any]] = threads.map { t in
            [
                "message_id": t.topMessageID,
                "thread_id": t.threadID,
                "date": iso.string(from: t.date),
                "authors": t.authors,
                "subject": t.subject,
                "tags": t.tags,
                "messages_in_thread": t.total,
            ]
        }
        return json(["query_translated": translated, "count": rows.count, "conversations": rows])
    }

    private static func readThread(_ args: [String: Any], state: AppState) async throws -> String {
        guard let id = args["message_id"] as? String, !id.isEmpty else {
            throw MCPToolError("message_id is required")
        }
        let messages = try await state.notmuch.showThread(messageID: id)
        guard !messages.isEmpty else { throw MCPToolError("no thread found for message id \(id)") }
        let rows: [[String: Any]] = messages.map { m in
            [
                "message_id": m.id,
                "from": rfc(m.from),
                "to": m.to.map(rfc),
                "cc": m.cc.map(rfc),
                "date": iso.string(from: m.date),
                "subject": m.subject,
                "tags": m.tags,
                "body": plainText(of: m),
            ]
        }
        return json(["messages": rows])
    }

    /// The display body as agent-readable plain text, capped — an agent never
    /// needs 200KB of styled newsletter markup.
    private static func plainText(of m: ParsedMessage) -> String {
        var text = m.body
        #if canImport(SwiftSoup)
        if m.isHTML, let doc = try? SwiftSoup.parse(m.body), let t = try? doc.text() {
            text = t
        }
        #endif
        if text.count > 8000 {
            text = String(text.prefix(8000)) + "\n[… truncated]"
        }
        return text
    }

    private static func triage(_ args: [String: Any], state: AppState) async throws -> String {
        guard let action = args["action"] as? String else { throw MCPToolError("action is required") }
        guard let ids = args["message_ids"] as? [String], !ids.isEmpty else {
            throw MCPToolError("message_ids is required")
        }
        let wholeThread = (args["scope"] as? String ?? "thread") == "thread"

        var folder: MailFolder?
        if action == "move" {
            guard let path = args["folder"] as? String, !path.isEmpty else {
                throw MCPToolError("move needs a folder (a path from list_mailboxes)")
            }
            let all = state.accounts.flatMap { state.folders(forAccountID: $0.id) }
            folder = all.first { $0.notmuchPath == path }
                ?? all.first { $0.display.caseInsensitiveCompare(path) == .orderedSame }
            guard folder != nil else { throw MCPToolError("no folder matches \"\(path)\" — use a path from list_mailboxes") }
        }

        for id in ids {
            switch action {
            case "archive":     wholeThread ? state.archiveThread(messageID: id) : state.archive(messageID: id)
            case "trash":       wholeThread ? state.trashThread(messageID: id) : state.trash(messageID: id)
            case "move":        wholeThread ? state.moveThread(messageID: id, to: folder!)
                                            : state.move(messageID: id, to: folder!)
            case "flag":        state.setFlag(true, messageID: id)
            case "unflag":      state.setFlag(false, messageID: id)
            case "mark_read":   state.setUnread(false, messageID: id)
            case "mark_unread": state.setUnread(true, messageID: id)
            case "spam":        state.markSpam(messageID: id)
            case "not_spam":    state.markNotSpam(messageID: id)
            default: throw MCPToolError("unknown action: \(action)")
            }
        }
        let unit = wholeThread && ["archive", "trash", "move"].contains(action)
            ? "conversation(s)" : "message(s)"
        return "\(action): \(ids.count) \(unit) done. The user can undo with ⌘Z in Vireo."
    }

    private static func listMailboxes(state: AppState) throws -> String {
        let accounts: [[String: Any]] = state.accounts.map { account in
            [
                "id": account.id,
                "address": account.address,
                "unread_inbox": state.accountUnread[account.id] ?? 0,
                "folders": state.folders(forAccountID: account.id).map { f -> [String: Any] in
                    var row: [String: Any] = ["path": f.notmuchPath, "name": f.display]
                    if let role = f.common?.rawValue { row["role"] = role }
                    return row
                },
            ]
        }
        let groups: [[String: Any]] = state.groups.map {
            ["name": $0.name, "accounts": $0.accounts, "unread_inbox": state.groupUnread[$0.name] ?? 0]
        }
        let nests: [[String: Any]] = state.savedSearches.map {
            ["name": $0.name, "query": $0.query, "inbox_only": $0.inboxOnly,
             "unread": state.savedSearchUnread[$0.name] ?? 0]
        }
        return json(["accounts": accounts, "groups": groups, "nests": nests])
    }

    private static func saveNest(_ args: [String: Any], state: AppState) throws -> String {
        guard let name = (args["name"] as? String)?.trimmingCharacters(in: .whitespaces), !name.isEmpty
        else { throw MCPToolError("name is required") }
        guard let query = args["query"] as? String, !query.isEmpty else {
            throw MCPToolError("query is required")
        }
        guard !state.savedSearches.contains(where: { $0.name == name }) else {
            throw MCPToolError("a Nest named \"\(name)\" already exists")
        }
        let compiled = SearchQueryTranslator.translate(query, newsletterSenders: state.newsletterSenders)
        // Stored with the friendly text as the editable definition (like a
        // legacy/raw entry): selecting the nest puts the query in the bar.
        state.savedSearches.append(SavedSearch(name: name, query: compiled, text: query))
        state.saveConfig()
        state.refreshUnreadCounts()
        return "Saved Nest \"\(name)\" (\(compiled)). It's now in Vireo's sidebar."
    }

    private static func composeDraft(_ args: [String: Any], state: AppState) throws -> String {
        guard let to = args["to"] as? [String], !to.isEmpty else { throw MCPToolError("to is required") }
        guard !state.accounts.isEmpty else { throw MCPToolError("Vireo has no accounts configured") }
        // Reuses the mailto: path (same prefill rules as clicking a mail link).
        var comps = URLComponents()
        comps.scheme = "mailto"
        comps.path = to.joined(separator: ",")
        var items: [URLQueryItem] = []
        if let cc = args["cc"] as? [String], !cc.isEmpty {
            items.append(URLQueryItem(name: "cc", value: cc.joined(separator: ",")))
        }
        if let bcc = args["bcc"] as? [String], !bcc.isEmpty {
            items.append(URLQueryItem(name: "bcc", value: bcc.joined(separator: ",")))
        }
        if let subject = args["subject"] as? String, !subject.isEmpty {
            items.append(URLQueryItem(name: "subject", value: subject))
        }
        if let body = args["body"] as? String, !body.isEmpty {
            items.append(URLQueryItem(name: "body", value: body))
        }
        if !items.isEmpty { comps.queryItems = items }
        guard let url = comps.url else { throw MCPToolError("could not build the draft") }
        state.openMailto(url)
        return "Draft opened in Vireo's composer. The user reviews and sends it — this tool cannot send."
    }

    // MARK: - Workflows (WORKFLOWS.md §6 — agents propose, the user disposes)

    private static func listWorkflows(state: AppState) throws -> String {
        let rows: [[String: Any]] = state.workflows.map { wf in
            var row = encodedDictionary(wf)
            row["summary"] = wf.summary
            row["recent_firings"] = state.workflowActivity.count(for: wf.id)
            if wf.needsNewerVireo { row["needs_newer_vireo"] = true }
            let unauthorized = wf.webhookHosts.filter { !state.authorizedWebhookHosts.contains($0) }
            if !unauthorized.isEmpty { row["unauthorized_webhook_hosts"] = unauthorized }
            if wf.hasLLMActions {
                // Mirrors unauthorized_webhook_hosts: the model grant's state.
                if let budget = wf.llmBudget {
                    row["llm_budget"] = budget
                    row["llm_calls_today"] = state.workflowState.llmCallsToday(wf.id)
                } else {
                    row["llm_unapproved"] = true
                }
            }
            return row
        }
        return json(["workflows": rows,
                     "authorized_webhook_hosts": state.authorizedWebhookHosts])
    }

    private static func upsertWorkflow(_ args: [String: Any], state: AppState) async throws -> String {
        guard let dict = args["workflow"] as? [String: Any] else {
            throw MCPToolError("workflow (an object) is required")
        }
        var workflow = try decodeWorkflow(dict)
        guard !workflow.name.trimmingCharacters(in: .whitespaces).isEmpty else {
            throw MCPToolError("workflow.name is required")
        }
        guard !workflow.condition.trimmingCharacters(in: .whitespaces).isEmpty else {
            throw MCPToolError("workflow.condition is required")
        }
        guard !workflow.actions.isEmpty else { throw MCPToolError("workflow.actions must not be empty") }
        if case .unknown(let raw) = workflow.trigger {
            throw MCPToolError("unknown trigger \"\(raw)\" — this Vireo supports: messageReceived, messageSent, scheduled, reminderFired")
        }
        if workflow.trigger == .scheduled {
            switch workflow.effectiveSchedule {
            case .unknown(let kind):
                throw MCPToolError("unknown schedule kind \"\(kind)\" — this Vireo supports: daily")
            case .daily(let at):
                guard WorkflowSchedule.parseTime(at) != nil else {
                    throw MCPToolError("schedule.at must be a 24-hour time like \"17:00\", got \"\(at)\"")
                }
            }
        }
        for action in workflow.actions {
            if case .unknown(let type) = action {
                throw MCPToolError("unknown action type \"\(type)\"")
            }
            if case .webhook(let url, _, _, _) = action {
                guard let u = URL(string: url), u.scheme?.lowercased() == "https", u.host != nil else {
                    throw MCPToolError("webhook url must be a valid HTTPS URL: \(url)")
                }
            }
            if case let .llm(prompt, fields, output, gate, _, scope) = action {
                if let problem = WorkflowLLM.validationProblem(prompt: prompt, fields: fields,
                                                               output: output, gate: gate,
                                                               scope: scope) {
                    throw MCPToolError("llm action: \(problem)")
                }
            }
        }
        // Cross-action llm rules (one rulebook with the editor): duplicate
        // output names, and the model-routing guard — a move folder (or
        // non-freeform tag) templated from an llm output must name a
        // choice field (`oneOf`), so a hallucinated folder is impossible.
        if let routing = WorkflowLLM.routingProblem(actions: workflow.actions) {
            throw MCPToolError(routing)
        }
        // The condition must actually execute — notmuch is the validator.
        let compiled = state.workflowMatchSelector(workflow)
        do { _ = try await state.notmuch.count(.freeText(compiled), output: .messages, lane: .background) }
        catch { throw MCPToolError("condition does not compile to a runnable query: \(error)") }

        var warnings: [String] = []
        for action in workflow.actions {
            if case .move(let folderName) = action {
                let anyAccountHasIt = state.accounts.contains {
                    state.workflowResolveFolder(named: folderName, accountMaildir: $0.maildir) != nil
                }
                if !anyAccountHasIt {
                    warnings.append(folderName.contains("/")
                        ? "no account has a folder named \"\(folderName)\", and nested folders aren't auto-created — the move will fail until one exists"
                        : "no account has a folder named \"\(folderName)\" yet — it will be created in the receiving account the first time the workflow fires")
                }
            }
        }
        let unauthorized = workflow.webhookHosts.filter { !state.authorizedWebhookHosts.contains($0) }

        // Agents propose, the user disposes: MCP-created/updated workflows are
        // ALWAYS disabled + pending review, whatever the payload said.
        workflow.enabled = false
        workflow.pendingReview = true
        workflow.source = .mcp

        // The model grant can NEVER arrive through this tool: the payload's
        // llmBudget is discarded; a stored budget carries forward only when
        // the upsert leaves every llm action untouched. Adding or CHANGING
        // any llm action (a rewritten prompt = different data sent to the
        // model) clears it — the human re-grants at enable.
        let existing = state.workflows.first { $0.id == workflow.id }
            ?? state.workflows.first { $0.name == workflow.name && $0.source == .mcp }
        workflow.llmBudget = Self.carriedLLMBudget(new: workflow, existing: existing)
        let llmChanged = workflow.llmActions != (existing?.llmActions ?? [])

        let verb: String
        if let existing {
            workflow.id = existing.id
            state.updateWorkflow(workflow)
            verb = "updated"
        } else {
            state.addWorkflow(workflow)
            verb = "created"
        }

        var result: [String: Any] = [
            "status": "\(verb) — DISABLED, pending the user's review",
            "id": workflow.id.uuidString,
            "summary": workflow.summary,
            "next_step": "Tell the user to review and enable it in Vireo → Settings → Workflows.",
        ]
        if !warnings.isEmpty { result["warnings"] = warnings }
        if !unauthorized.isEmpty {
            result["webhook_consent_needed"] = unauthorized
            result["webhook_note"] = "The user will be asked to authorize these hosts when enabling."
        }
        if workflow.hasLLMActions, workflow.llmBudget == nil {
            result["llm_consent_needed"] = true
            result["llm_note"] = "This workflow's llm actions \(llmChanged && existing?.llmBudget != nil ? "changed, so its model-call approval was cleared — " : "")run only after the user approves model use (a per-workflow daily call budget) when enabling in Settings ▸ Workflows."
        }
        return json(result)
    }

    private static func deleteWorkflow(_ args: [String: Any], state: AppState) throws -> String {
        guard let idString = args["id"] as? String, let id = UUID(uuidString: idString) else {
            throw MCPToolError("id (a workflow UUID from list_workflows) is required")
        }
        guard let workflow = state.workflows.first(where: { $0.id == id }) else {
            throw MCPToolError("no workflow with id \(idString)")
        }
        guard workflow.source == .mcp else {
            throw MCPToolError("\"\(workflow.name)\" was created by the user — only they can delete it (Settings ▸ Workflows)")
        }
        state.removeWorkflow(id)
        return "Deleted workflow \"\(workflow.name)\"."
    }

    private static func testWorkflow(_ args: [String: Any], state: AppState) async throws -> String {
        let workflow: Workflow
        if let idString = args["id"] as? String, let id = UUID(uuidString: idString) {
            guard let existing = state.workflows.first(where: { $0.id == id }) else {
                throw MCPToolError("no workflow with id \(idString)")
            }
            workflow = existing
        } else if let dict = args["workflow"] as? [String: Any] {
            var inline = dict
            if inline["name"] == nil { inline["name"] = "test" }
            workflow = try decodeWorkflow(inline)
        } else {
            throw MCPToolError("pass an existing workflow's id or an inline workflow definition")
        }
        let days = max(1, min(args["days"] as? Int ?? 7, 365))
        let preview = await state.workflowPreview(for: workflow, withinDays: days, displayLimit: 30)
        let rows: [[String: Any]] = preview.items.map { item in
            [
                "message_id": item.thread.topMessageID,
                "date": iso.string(from: item.thread.date),
                "from": item.thread.authors,
                "subject": item.thread.subject,
                "plan": item.planLines,
            ]
        }
        return json([
            "window_days": days,
            "total_matches": preview.totalMatches,
            "shown": rows.count,
            "matches": rows,
            "note": "Dry run — nothing was changed.",
        ])
    }

    private static func applyWorkflow(_ args: [String: Any], state: AppState) async throws -> String {
        guard let idString = args["id"] as? String, let id = UUID(uuidString: idString) else {
            throw MCPToolError("id (a workflow UUID from list_workflows) is required")
        }
        guard let workflow = state.workflows.first(where: { $0.id == id }) else {
            throw MCPToolError("no workflow with id \(idString)")
        }
        guard workflow.enabled else {
            throw MCPToolError("\"\(workflow.name)\" is not enabled — the user must enable it in Settings ▸ Workflows before a retroactive apply")
        }
        let selector = state.workflowMatchSelector(workflow)
        let ids = (try? await state.notmuch.messageIDs(matching: selector,
                                                       limit: AppState.workflowApplyCap,
                                                       lane: .background)) ?? []
        let hash = AppState.workflowPlanHash(workflowID: workflow.id,
                                             actions: workflow.actions, messageIDs: ids)

        let confirmed = args["confirm"] as? Bool ?? false
        guard confirmed else {
            return json([
                "staged": true,
                "workflow": workflow.name,
                "message_count": ids.count,
                "plan": workflow.actions.map(\.summary),
                "plan_hash": hash,
                "next_step": "Show the user this count. To run it, call apply_workflow again with confirm=true and this plan_hash.",
            ])
        }
        guard (args["plan_hash"] as? String) == hash else {
            throw MCPToolError("plan_hash mismatch — the mailbox changed since staging. Re-stage (call without confirm) and confirm the new count.")
        }
        let outcome = await state.applyWorkflowRetroactively(workflow)
        var result: [String: Any] = [
            "applied": outcome.applied,
            "with_failures": outcome.failures,
            "undo": "The user can undo the whole batch with ⌘Z in Vireo.",
        ]
        if outcome.webhooksCapped { result["webhooks_capped_at"] = AppState.workflowApplyWebhookCap }
        return json(result)
    }

    /// The model grant an MCP upsert may carry forward (pure, tested): the
    /// stored budget survives ONLY when every llm action is byte-identical to
    /// the existing workflow's — an agent can propose or rewrite prompts, but
    /// any change to what would be sent to the model routes the human back
    /// through the consent alert at enable. The payload's own llmBudget is
    /// never consulted: agents cannot self-grant.
    nonisolated static func carriedLLMBudget(new: Workflow, existing: Workflow?) -> Int? {
        new.llmActions == (existing?.llmActions ?? []) ? existing?.llmBudget : nil
    }

    /// Decode a workflow from a tools/call JSON object via the same tolerant
    /// Codable path config.json uses — one schema, one truth.
    private static func decodeWorkflow(_ dict: [String: Any]) throws -> Workflow {
        let data = try JSONSerialization.data(withJSONObject: dict)
        do { return try JSONDecoder().decode(Workflow.self, from: data) }
        catch { throw MCPToolError("workflow does not decode: \(error)") }
    }

    private static func encodedDictionary(_ workflow: Workflow) -> [String: Any] {
        guard let data = try? JSONEncoder().encode(workflow),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return [:] }
        return obj
    }

    /// Pretty JSON for tool output — structured enough for agents, readable
    /// enough for humans eyeballing a transcript.
    private static func json(_ object: [String: Any]) -> String {
        guard let data = try? JSONSerialization.data(withJSONObject: object,
                                                     options: [.prettyPrinted, .sortedKeys]),
              let s = String(data: data, encoding: .utf8) else { return "{}" }
        return s
    }
}
