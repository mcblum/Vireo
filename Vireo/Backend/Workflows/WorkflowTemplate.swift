import Foundation
#if canImport(SwiftSoup)
import SwiftSoup
#endif

/// Template variables for workflow string fields (`notify` bodies, `webhook`
/// bodies/headers): `{{subject}}`, `{{from}}`, `{{fromAddress}}`, `{{to}}`,
/// `{{date}}`, `{{messageID}}`, `{{snippet}}`, `{{summary}}` (the assistant's
/// one-liner) — plus the names people naturally type: `{{sender}}` = from,
/// `{{recipient}}` = to. FALLBACK CHAINS pick the first non-empty value:
/// `{{summary|snippet}}` renders the summary when the assistant produced one,
/// the snippet otherwise. Double braces ONLY (Matt's ruling 2026-07-08:
/// single braces stay literal so plain-JSON webhook bodies survive).
/// Straight substitution — no arbitrary code, no shell, no nesting.
enum WorkflowTemplate {
    struct Context {
        var subject = ""
        var from = ""
        var fromAddress = ""
        var to = ""
        var date = ""
        var messageID = ""
        var snippet = ""
        var summary = ""
        var body = ""
        /// Run-level variables (Amendment 2): how many messages this engine
        /// run matched, and their subjects one per line (capped). Model-free —
        /// populated for batched/scheduled runs, empty otherwise (chains apply).
        var count = ""
        var matches = ""
        /// Dynamic outputs of earlier `llm` actions, flattened: `"llm"` (the
        /// whole answer) and `"llm.vendor"`-style names. Known-but-empty beats
        /// literal: a workflow's output names are PRE-SEEDED as "" before the
        /// call (`seedOutputs`), so a failed/timed-out/budget-skipped call
        /// renders "" and fallback chains pick their next value — the exact
        /// `{{summary}}` timeout contract. Built-in names always win a
        /// collision (the editor forbids shadowing anyway).
        var outputs: [String: String] = [:]
    }

    static let variableNames = ["subject", "from", "fromAddress", "to", "date", "messageID", "snippet", "summary", "body", "count", "matches"]
    /// Everything an llm action's `output` may not shadow: the variables above
    /// plus their people-say-it-this-way aliases.
    static let reservedNames = variableNames + ["sender", "recipient"]

    /// How substituted VALUES are escaped. `.json` (webhook bodies whose
    /// effective Content-Type is JSON) string-escapes quotes, backslashes,
    /// and control characters so a subject like `Re: "urgent"` — or a whole
    /// email body — can sit inside a JSON string without corrupting it.
    enum Escaping { case none, json }

    private static func values(for context: Context) -> [String: String] {
        var map = ["subject": context.subject, "fromAddress": context.fromAddress,
                   "from": context.from, "sender": context.from,
                   "to": context.to, "recipient": context.to,
                   "date": context.date, "messageID": context.messageID,
                   "snippet": context.snippet, "summary": context.summary,
                   "body": context.body,
                   "count": context.count, "matches": context.matches]
        for (name, value) in context.outputs where map[name] == nil {
            map[name] = value
        }
        return map
    }

    /// `{{name}}` or a chain (first non-empty wins) — `{{a|b}}` and `{{a||b}}`
    /// both work (`||` reads as "or else"; the splitter drops the empty part).
    /// Names may be dotted (`{{llm.vendor}}` — llm-action outputs). Whitespace
    /// inside the braces is tolerated. A token naming anything unknown stays
    /// LITERAL — same rule as before chains existed (a typoed field name stays
    /// visible). Output is assembled by hand (no regex replacement templates),
    /// so `$` in mail subjects is safe.
    private static let tokenRegex = try? NSRegularExpression(
        pattern: "\\{\\{\\s*([A-Za-z][A-Za-z0-9.]*(?:\\s*\\|{1,2}\\s*[A-Za-z][A-Za-z0-9.]*)*)\\s*\\}\\}")

    static func render(_ template: String, context: Context,
                       escaping: Escaping = .none) -> String {
        guard template.contains("{{"), let regex = tokenRegex else { return template }
        let map = values(for: context)
        let ns = template as NSString
        var out = ""
        var cursor = 0
        for match in regex.matches(in: template, range: NSRange(location: 0, length: ns.length)) {
            out += ns.substring(with: NSRange(location: cursor, length: match.range.location - cursor))
            let names = ns.substring(with: match.range(at: 1))
                .split(separator: "|")
                .map { $0.trimmingCharacters(in: .whitespaces) }
            if names.allSatisfy({ map[$0] != nil }) {
                let value = names.lazy.compactMap { map[$0] }.first { !$0.isEmpty } ?? ""
                out += escaping == .json ? jsonEscaped(value) : value
            } else {
                out += ns.substring(with: match.range)   // unknown name → literal
            }
            cursor = match.range.location + match.range.length
        }
        out += ns.substring(from: cursor)
        return out
    }

    /// JSON string-escape (the value goes INSIDE quotes the template already
    /// has — we escape content, never add quoting).
    static func jsonEscaped(_ s: String) -> String {
        var out = ""
        out.reserveCapacity(s.count)
        for scalar in s.unicodeScalars {
            switch scalar {
            case "\"": out += "\\\""
            case "\\": out += "\\\\"
            case "\n": out += "\\n"
            case "\r": out += "\\r"
            case "\t": out += "\\t"
            default:
                if scalar.value < 0x20 {
                    out += String(format: "\\u%04x", scalar.value)
                } else {
                    out.unicodeScalars.append(scalar)
                }
            }
        }
        return out
    }

    /// Whether `template` references one of `names` (any alias, alone or
    /// inside a fallback chain). The lookarounds keep dotted llm-output names
    /// from false-matching a built-in ({{llm.body}} is NOT a {{body}}
    /// reference — it must not trigger the full-text fetch or the egress claim).
    static func references(_ template: String, anyOf names: [String]) -> Bool {
        let escaped = names.map(NSRegularExpression.escapedPattern(for:))
        let pattern = "\\{\\{[^{}]*(?<![A-Za-z0-9.])(\(escaped.joined(separator: "|")))(?![A-Za-z0-9.])[^{}]*\\}\\}"
        return template.range(of: pattern, options: .regularExpression) != nil
    }

    /// Whether any of the workflow's templated strings reference one of
    /// `names` — the engine only pays for metadata a template asks for.
    static func uses(_ workflow: Workflow, anyOf names: [String]) -> Bool {
        templatedStrings(of: workflow).contains { references($0, anyOf: names) }
    }

    /// `{{snippet}}` costs a full message parse — only fetched when asked for.
    static func usesSnippet(_ workflow: Workflow) -> Bool {
        uses(workflow, anyOf: ["snippet"])
    }

    /// `{{to}}`/`{{recipient}}` need the parsed headers too.
    static func usesRecipient(_ workflow: Workflow) -> Bool {
        uses(workflow, anyOf: ["to", "recipient"])
    }

    /// Every user-authored string the engine renders through the template
    /// system — what `uses(_:anyOf:)` scans so the engine only pays for
    /// metadata a template asks for. An llm PROMPT participates like a webhook
    /// body: a prompt that names `{{body}}` triggers the full-text parse (and
    /// the SECURITY.md egress claim); one that doesn't, doesn't. `move`
    /// folders, `tag` names, and `setReminder` times are templated too
    /// (model-directed routing / extracted dates).
    static func templatedStrings(of workflow: Workflow) -> [String] {
        workflow.actions.flatMap { action -> [String] in
            switch action {
            case let .notify(_, body, _):           return [body].compactMap { $0 }
            case let .webhook(_, _, body, headers): return [body].compactMap { $0 } + (headers.map(Array.init)?.map(\.value) ?? [])
            case let .llm(prompt, _, _, _, _, _):   return [prompt]
            case let .move(folder):                 return [folder]
            case let .tag(add, remove, _):          return add + remove
            case let .setReminder(after, at):       return [after, at].compactMap { $0 }
            default:                                return []
            }
        }
    }

    /// Pre-seed every llm output name (and each declared field) as "" —
    /// installed into the context BEFORE any call runs, so actions ABOVE an
    /// llm action (and failed calls) render empty instead of leaking literal
    /// `{{llm.vendor}}` tokens, while an UNDECLARED name stays literal (typos
    /// stay visible).
    static func seedOutputs(for workflow: Workflow) -> [String: String] {
        var out: [String: String] = [:]
        for action in workflow.actions {
            guard case let .llm(_, fields, output, _, _, _) = action else { continue }
            out[output] = ""
            for field in fields { out["\(output).\(field.name)"] = "" }
        }
        return out
    }

    /// The `{{matches}}` value: matched subjects one per line, capped, with
    /// the overflow noted — the same capping voice the llm run-scope prompt
    /// assembly uses. `total` covers callers that fetched only the first page
    /// of a bigger run.
    static func matchesList(subjects: [String], total: Int? = nil, cap: Int = 10) -> String {
        let shown = subjects.prefix(cap).map { $0.isEmpty ? "(no subject)" : $0 }
        var out = shown.joined(separator: "\n")
        let all = max(total ?? subjects.count, subjects.count)
        if all > shown.count {
            out += "\n… and \(all - shown.count) more"
        }
        return out
    }

    /// The whole message as plain text for `{{body}}` (HTML stripped), capped —
    /// an LLM prompt or automation payload never needs 200KB of styled
    /// newsletter markup (the MCP read_thread cap, same reasoning). Unlike
    /// `snippet`, newlines are preserved.
    static func bodyText(body: String, isHTML: Bool, limit: Int = 8000) -> String {
        var text = body
        if isHTML {
            #if canImport(SwiftSoup)
            text = HTMLGate.locked { (try? SwiftSoup.parse(body).text()) ?? body }
            #endif
        }
        if text.count > limit {
            text = String(text.prefix(limit)) + "\n[… truncated]"
        }
        return text
    }

    /// First ~200 chars of the message as plain text (HTML stripped when the
    /// body is HTML and SwiftSoup is available), whitespace collapsed.
    static func snippet(body: String, isHTML: Bool, limit: Int = 200) -> String {
        var text = body
        if isHTML {
            #if canImport(SwiftSoup)
            text = HTMLGate.locked { (try? SwiftSoup.parse(body).text()) ?? body }
            #endif
        }
        let collapsed = text.components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
        return String(collapsed.prefix(limit))
    }
}

/// Parses a `setReminder` action's timing into a concrete fire date.
/// `after: "2h"` → now + 2 hours (`m`/`h`/`d` units); `at:` takes THREE shapes:
/// `"18:00"` → today at 18:00 (tomorrow if past); `"2026-07-20"` → 09:00 local
/// that day (an llm-extracted due date; a past date falls to the NEXT 09:00 —
/// the existing past-time posture); a full ISO 8601 datetime → that instant
/// (past → next 09:00 too). Anything unparseable returns nil and the action
/// fails with the existing receipt path. Pure for tests.
enum WorkflowReminderTime {
    /// Where a date-only reminder lands within its day.
    static let dateOnlyHour = 9

    static func fireDate(after: String? = nil, at: String? = nil,
                         now: Date = Date(), calendar: Calendar = .current) -> Date? {
        if let after, let interval = interval(after: after) {
            return now.addingTimeInterval(interval)
        }
        if let at {
            let trimmed = at.trimmingCharacters(in: .whitespaces)
            if let clock = clockDate(trimmed, now: now, calendar: calendar) { return clock }
            if let day = dateOnly(trimmed, now: now, calendar: calendar) { return day }
            if let instant = isoDate(trimmed) {
                return instant > now ? instant : nextNineAM(after: now, calendar: calendar)
            }
        }
        return nil
    }

    /// "18:00" → today at that time, or tomorrow if already past.
    private static func clockDate(_ at: String, now: Date, calendar: Calendar) -> Date? {
        guard at.range(of: "^\\d{1,2}:\\d{2}$", options: .regularExpression) != nil else { return nil }
        let parts = at.split(separator: ":").compactMap { Int($0) }
        guard parts.count == 2, (0..<24).contains(parts[0]), (0..<60).contains(parts[1]) else { return nil }
        var comps = calendar.dateComponents([.year, .month, .day], from: now)
        comps.hour = parts[0]
        comps.minute = parts[1]
        guard let today = calendar.date(from: comps) else { return nil }
        return today > now ? today : calendar.date(byAdding: .day, value: 1, to: today)
    }

    /// "2026-07-20" → 09:00 local that day; a past date → the next 09:00.
    private static func dateOnly(_ at: String, now: Date, calendar: Calendar) -> Date? {
        guard at.range(of: "^\\d{4}-\\d{2}-\\d{2}$", options: .regularExpression) != nil else { return nil }
        let parts = at.split(separator: "-").compactMap { Int($0) }
        guard parts.count == 3, (1...12).contains(parts[1]), (1...31).contains(parts[2]) else { return nil }
        var comps = DateComponents()
        comps.year = parts[0]
        comps.month = parts[1]
        comps.day = parts[2]
        comps.hour = dateOnlyHour
        guard let date = calendar.date(from: comps) else { return nil }
        // Reject a non-existent date the calendar silently rolled over
        // (2026-02-31 → March 3) — garbage from the model must fail loud.
        let check = calendar.dateComponents([.year, .month, .day], from: date)
        guard check.year == parts[0], check.month == parts[1], check.day == parts[2] else { return nil }
        return date > now ? date : nextNineAM(after: now, calendar: calendar)
    }

    /// Full ISO 8601 datetime ("2026-07-20T15:00:00Z" and offset forms).
    private static func isoDate(_ at: String) -> Date? {
        guard at.contains("T") else { return nil }
        return ISO8601DateFormatter().date(from: at)
    }

    private static func nextNineAM(after now: Date, calendar: Calendar) -> Date? {
        var comps = calendar.dateComponents([.year, .month, .day], from: now)
        comps.hour = dateOnlyHour
        comps.minute = 0
        guard let today = calendar.date(from: comps) else { return nil }
        return today > now ? today : calendar.date(byAdding: .day, value: 1, to: today)
    }

    private static func interval(after: String) -> TimeInterval? {
        let trimmed = after.trimmingCharacters(in: .whitespaces).lowercased()
        guard let unit = trimmed.last, let value = Double(trimmed.dropLast()), value > 0 else { return nil }
        switch unit {
        case "m": return value * 60
        case "h": return value * 3600
        case "d": return value * 86400
        default:  return nil
        }
    }
}
