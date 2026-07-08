import Foundation
#if canImport(SwiftSoup)
import SwiftSoup
#endif

/// Template variables for workflow string fields (`notify` bodies, `webhook`
/// bodies/headers): `{{subject}}`, `{{from}}`, `{{fromAddress}}`, `{{date}}`,
/// `{{messageID}}`, `{{snippet}}`. Straight substitution — no arbitrary code,
/// no shell, no nesting.
enum WorkflowTemplate {
    struct Context {
        var subject = ""
        var from = ""
        var fromAddress = ""
        var date = ""
        var messageID = ""
        var snippet = ""
    }

    static let variableNames = ["subject", "from", "fromAddress", "date", "messageID", "snippet"]

    static func render(_ template: String, context: Context) -> String {
        guard template.contains("{{") else { return template }
        var out = template
        let values: [(String, String)] = [
            ("subject", context.subject), ("from", context.from),
            ("fromAddress", context.fromAddress), ("date", context.date),
            ("messageID", context.messageID), ("snippet", context.snippet),
        ]
        for (name, value) in values {
            // Tolerate whitespace inside the braces: {{ subject }} == {{subject}}.
            // The replacement must be template-escaped or `$` in mail subjects
            // becomes a capture-group reference.
            out = out.replacingOccurrences(of: "\\{\\{\\s*\(name)\\s*\\}\\}",
                                           with: NSRegularExpression.escapedTemplate(for: value),
                                           options: .regularExpression)
        }
        return out
    }

    /// Whether any of the workflow's templated strings reference `{{snippet}}` —
    /// the one variable that costs a full message parse, so the engine only
    /// fetches the body when something actually asks for it.
    static func usesSnippet(_ workflow: Workflow) -> Bool {
        templatedStrings(of: workflow).contains { $0.range(of: "\\{\\{\\s*snippet\\s*\\}\\}", options: .regularExpression) != nil }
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
