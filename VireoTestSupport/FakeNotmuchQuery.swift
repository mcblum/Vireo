import Foundation
@testable import Vireo

/// A deliberately small evaluator for the notmuch query language — just the
/// subset Vireo's engines emit — so `FakeNotmuchIndex` can answer real query
/// strings (including `NotmuchClient.excluding(...)`'s wrapping) without the
/// binary.
///
/// Supported: `*`; `tag:`, `folder:`, `path:` (`/**` = recursive), `id:`,
/// `thread:` (an id, or `thread:{<subquery>}`), `from:`, `to:` (To and Cc, as
/// notmuch does), `date:@a..b` (either bound optional); quoted values with
/// doubled internal quotes; `and`/`or`/`not` in either case, parentheses, and
/// implicit AND between adjacent terms. Precedence NOT > AND > OR.
///
/// Anything else THROWS rather than guessing — a fake that silently answers a
/// query it does not understand would let a test pass on a wrong answer.
indirect enum FakeNotmuchQuery: Hashable {
    case all
    case term(prefix: String, value: String)
    case threadOf(FakeNotmuchQuery)
    case not(FakeNotmuchQuery)
    case and([FakeNotmuchQuery])
    case or([FakeNotmuchQuery])

    struct Unsupported: Error, CustomStringConvertible {
        let query: String
        let reason: String
        var description: String { "FakeNotmuchQuery cannot evaluate \(reason) in: \(query)" }
    }

    private static let prefixes: Set<String> = ["tag", "folder", "path", "id", "thread", "from", "to", "date"]

    static func parse(_ text: String) throws -> FakeNotmuchQuery {
        let trimmed = text.trimmingCharacters(in: .whitespaces)
        if trimmed.isEmpty || trimmed == "*" { return .all }
        var parser = Parser(tokens: try tokenize(trimmed, source: text), source: text)
        let query = try parser.parseOr()
        guard parser.atEnd else { throw Unsupported(query: text, reason: "trailing tokens") }
        return query
    }

    // MARK: - Tokens

    enum Token: Equatable {
        case open, close, and, or, not, star
        case term(String, String)
        case threadQuery(String)
    }

    private static func tokenize(_ s: String, source: String) throws -> [Token] {
        var out: [Token] = []
        let chars = Array(s)
        var i = 0
        while i < chars.count {
            let c = chars[i]
            if c.isWhitespace { i += 1; continue }
            if c == "(" { out.append(.open); i += 1; continue }
            if c == ")" { out.append(.close); i += 1; continue }
            if c == "*" { out.append(.star); i += 1; continue }
            // A bare word or prefix:value.
            var word = ""
            while i < chars.count, !chars[i].isWhitespace, chars[i] != "(", chars[i] != ")", chars[i] != ":" {
                word.append(chars[i]); i += 1
            }
            if i < chars.count, chars[i] == ":" {
                i += 1
                let prefix = word.lowercased()
                guard prefixes.contains(prefix) else {
                    throw Unsupported(query: source, reason: "prefix '\(word):'")
                }
                if prefix == "thread", i < chars.count, chars[i] == "{" {
                    var depth = 0
                    var inner = ""
                    while i < chars.count {
                        let ch = chars[i]
                        if ch == "{" { depth += 1; if depth == 1 { i += 1; continue } }
                        if ch == "}" { depth -= 1; if depth == 0 { i += 1; break } }
                        inner.append(ch); i += 1
                    }
                    out.append(.threadQuery(inner))
                    continue
                }
                var value = ""
                if i < chars.count, chars[i] == "\"" {
                    i += 1
                    while i < chars.count {
                        if chars[i] == "\"" {
                            if i + 1 < chars.count, chars[i + 1] == "\"" { value.append("\""); i += 2; continue }
                            i += 1; break
                        }
                        value.append(chars[i]); i += 1
                    }
                } else {
                    while i < chars.count, !chars[i].isWhitespace, chars[i] != ")" {
                        value.append(chars[i]); i += 1
                    }
                }
                out.append(.term(prefix, value))
                continue
            }
            switch word.lowercased() {
            case "and": out.append(.and)
            case "or": out.append(.or)
            case "not": out.append(.not)
            default: throw Unsupported(query: source, reason: "free-text word '\(word)'")
            }
        }
        return out
    }

    private struct Parser {
        let tokens: [Token]
        let source: String
        var pos = 0

        init(tokens: [Token], source: String) { self.tokens = tokens; self.source = source }

        var atEnd: Bool { pos >= tokens.count }
        private var peek: Token? { atEnd ? nil : tokens[pos] }

        mutating func parseOr() throws -> FakeNotmuchQuery {
            var parts = [try parseAnd()]
            while peek == .or { pos += 1; parts.append(try parseAnd()) }
            return parts.count == 1 ? parts[0] : .or(parts)
        }

        mutating func parseAnd() throws -> FakeNotmuchQuery {
            var parts = [try parseUnary()]
            while let next = peek, next != .or, next != .close {
                if next == .and { pos += 1 }
                parts.append(try parseUnary())
            }
            return parts.count == 1 ? parts[0] : .and(parts)
        }

        mutating func parseUnary() throws -> FakeNotmuchQuery {
            guard let token = peek else { throw Unsupported(query: source, reason: "an unexpected end") }
            pos += 1
            switch token {
            case .not: return .not(try parseUnary())
            case .star: return .all
            case .open:
                let inner = try parseOr()
                guard peek == .close else { throw Unsupported(query: source, reason: "an unbalanced '('") }
                pos += 1
                return inner
            case .term(let prefix, let value): return .term(prefix: prefix, value: value)
            case .threadQuery(let inner): return .threadOf(try FakeNotmuchQuery.parse(inner))
            case .close, .and, .or: throw Unsupported(query: source, reason: "a misplaced operator")
            }
        }
    }

    // MARK: - Evaluation

    /// Whether `message` matches. `threadsMatching` resolves a `thread:{…}`
    /// subquery to the set of thread ids it touches.
    func matches(_ message: FakeNotmuchIndex.Message,
                 threadsMatching: (FakeNotmuchQuery) -> Set<String>) -> Bool {
        switch self {
        case .all: return true
        case .not(let q): return !q.matches(message, threadsMatching: threadsMatching)
        case .and(let qs): return qs.allSatisfy { $0.matches(message, threadsMatching: threadsMatching) }
        case .or(let qs): return qs.contains { $0.matches(message, threadsMatching: threadsMatching) }
        case .threadOf(let q): return threadsMatching(q).contains(message.threadID)
        case .term(let prefix, let value): return Self.term(prefix, value, message)
        }
    }

    private static func term(_ prefix: String, _ value: String, _ m: FakeNotmuchIndex.Message) -> Bool {
        switch prefix {
        case "tag": return m.tags.contains(value)
        case "id": return m.id == value
        case "thread": return m.threadID == value
        case "folder": return m.folders.contains(value)
        case "path":
            if value.hasSuffix("/**") {
                let root = String(value.dropLast(3))
                return m.folders.contains { $0 == root || $0.hasPrefix(root + "/") }
            }
            return m.folders.contains(value)
        case "from": return addressMatches(value, [m.from])
        case "to": return addressMatches(value, m.to + m.cc)
        case "date": return dateMatches(value, m.date)
        default: return false
        }
    }

    private static func addressMatches(_ value: String, _ addresses: [EmailAddress]) -> Bool {
        let needle = value.lowercased()
        return addresses.contains {
            $0.address.lowercased().contains(needle) || ($0.name?.lowercased().contains(needle) ?? false)
        }
    }

    /// `@from..to` in unix seconds, either side optional.
    private static func dateMatches(_ value: String, _ date: Date) -> Bool {
        let parts = value.components(separatedBy: "..")
        func bound(_ s: String?) -> TimeInterval? {
            guard let s, !s.isEmpty else { return nil }
            return TimeInterval(s.hasPrefix("@") ? String(s.dropFirst()) : s)
        }
        let t = date.timeIntervalSince1970
        if let lower = bound(parts.first), t < lower { return false }
        if parts.count > 1, let upper = bound(parts[1]), t > upper { return false }
        return true
    }
}
