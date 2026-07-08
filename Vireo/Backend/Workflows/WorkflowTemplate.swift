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
    }

    static let variableNames = ["subject", "from", "fromAddress", "to", "date", "messageID", "snippet", "summary", "body"]

    /// How substituted VALUES are escaped. `.json` (webhook bodies whose
    /// effective Content-Type is JSON) string-escapes quotes, backslashes,
    /// and control characters so a subject like `Re: "urgent"` — or a whole
    /// email body — can sit inside a JSON string without corrupting it.
    enum Escaping { case none, json }

    private static func values(for context: Context) -> [String: String] {
        ["subject": context.subject, "fromAddress": context.fromAddress,
         "from": context.from, "sender": context.from,
         "to": context.to, "recipient": context.to,
         "date": context.date, "messageID": context.messageID,
         "snippet": context.snippet, "summary": context.summary,
         "body": context.body]
    }

    /// `{{name}}` or a chain (first non-empty wins) — `{{a|b}}` and `{{a||b}}`
    /// both work (`||` reads as "or else"; the splitter drops the empty part).
    /// Whitespace inside the braces is tolerated. A token naming anything
    /// unknown stays LITERAL — same rule as before chains existed. Output is
    /// assembled by hand (no regex replacement templates), so `$` in mail
    /// subjects is safe.
    private static let tokenRegex = try? NSRegularExpression(
        pattern: "\\{\\{\\s*([A-Za-z]+(?:\\s*\\|{1,2}\\s*[A-Za-z]+)*)\\s*\\}\\}")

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
    /// inside a fallback chain).
    static func references(_ template: String, anyOf names: [String]) -> Bool {
        let pattern = "\\{\\{[^{}]*\\b(\(names.joined(separator: "|")))\\b[^{}]*\\}\\}"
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

    static func templatedStrings(of workflow: Workflow) -> [String] {
        workflow.actions.flatMap { action -> [String] in
            switch action {
            case let .notify(_, body):              return [body].compactMap { $0 }
            case let .webhook(_, _, body, headers): return [body].compactMap { $0 } + (headers.map(Array.init)?.map(\.value) ?? [])
            default:                                return []
            }
        }
    }

    /// The whole message as plain text for `{{body}}` (HTML stripped), capped —
    /// an LLM prompt or automation payload never needs 200KB of styled
    /// newsletter markup (the MCP read_thread cap, same reasoning). Unlike
    /// `snippet`, newlines are preserved.
    static func bodyText(body: String, isHTML: Bool, limit: Int = 8000) -> String {
        var text = body
        if isHTML {
            #if canImport(SwiftSoup)
            text = (try? SwiftSoup.parse(body).text()) ?? body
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
            text = (try? SwiftSoup.parse(body).text()) ?? body
            #endif
        }
        let collapsed = text.components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
        return String(collapsed.prefix(limit))
    }
}

/// Parses a `setReminder` action's timing into a concrete fire date.
/// `after: "2h"` → now + 2 hours (`m`/`h`/`d` units); `at: "18:00"` → today at
/// 18:00, or tomorrow if that's already past. Pure for tests.
enum WorkflowReminderTime {
    static func fireDate(after: String? = nil, at: String? = nil,
                         now: Date = Date(), calendar: Calendar = .current) -> Date? {
        if let after, let interval = interval(after: after) {
            return now.addingTimeInterval(interval)
        }
        if let at {
            let parts = at.split(separator: ":").compactMap { Int($0) }
            guard parts.count == 2, (0..<24).contains(parts[0]), (0..<60).contains(parts[1]) else { return nil }
            var comps = calendar.dateComponents([.year, .month, .day], from: now)
            comps.hour = parts[0]
            comps.minute = parts[1]
            guard let today = calendar.date(from: comps) else { return nil }
            return today > now ? today : calendar.date(byAdding: .day, value: 1, to: today)
        }
        return nil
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
