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

    /// Pretty JSON for tool output — structured enough for agents, readable
    /// enough for humans eyeballing a transcript.
    private static func json(_ object: [String: Any]) -> String {
        guard let data = try? JSONSerialization.data(withJSONObject: object,
                                                     options: [.prettyPrinted, .sortedKeys]),
              let s = String(data: data, encoding: .utf8) else { return "{}" }
        return s
    }
}
