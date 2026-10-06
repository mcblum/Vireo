import Foundation

/// Lexical scan for synchronous file I/O on the main actor (GitLab #21).
///
/// Pure Foundation — no XCTest, no app types — so `MainActorIOLintTests` can
/// run it over the `Vireo/` tree, and so it can be compiled on its own with
/// `swiftc` to print the current inventory while auditing.
///
/// It is a lexer plus a brace-scope tracker, not a type checker. Each `{`
/// opens a scope whose isolation is decided from its opening line:
/// - **main**: `@MainActor` on the declaration (or its attribute lines), a
///   type conforming to a main-actor UI protocol (`View`, `App`, `NSView`, …),
///   or an `extension` of a type known to be main-actor from the first pass.
/// - **off main**: `actor` types, `nonisolated` members, `Task.detached`,
///   `Thread.detachNewThread`, and `.async` hops onto a queue other than main.
/// - a nested **type** starts nonisolated (Swift does not inherit isolation
///   into nested types); everything else (members, closures, `if`/`for`…)
///   inherits its parent. A callback closure that really runs elsewhere is
///   therefore reported conservatively — justify it at the call site.
///
/// A hit is allowed when its line, or the comment-only line directly above
/// it, carries `// main-actor I/O: <reason>`.
enum MainActorIOScanner {

    struct Hit: Equatable, CustomStringConvertible {
        let file: String
        let line: Int
        let code: String
        let justified: Bool
        var description: String { "\(file):\(line): \(code)" }
    }

    /// The synchronous I/O calls the audit covers: the #21 inventory grep,
    /// plus `String(contentsOf`, any `FileManager.default` (so a
    /// `let fm = FileManager.default` alias is caught where it's taken), and
    /// the store writer's blocking entry points (a synchronous read through
    /// the writer is still a read on main).
    static let ioPattern = try! NSRegularExpression(
        pattern: #"Data\(contentsOf|String\(contentsOf|\.write\(to|JSONEncoder\(\)\.encode|JSONDecoder\(\)\.decode|FileManager\.default\b|Process\(\)|\.readSynchronously\(|\.drainSynchronously\("#)

    static let justificationMarker = "// main-actor I/O:"

    private static let mainActorConformances: Set<String> = [
        "View", "App", "Scene", "Commands", "ViewModifier", "NSViewRepresentable",
        "NSViewControllerRepresentable", "NSView", "NSViewController", "NSWindowController",
        "NSWindow", "NSTextView", "NSTableView", "NSOutlineView", "NSScrollView",
        "NSApplicationDelegate", "NSWindowDelegate", "NSHostingView", "NSHostingController",
    ]

    // MARK: - Tree scan

    /// Every I/O hit inside a main-actor scope, across all `.swift` files under
    /// `root`. Paths in the result are relative to `root`'s parent.
    static func scan(root: URL) -> [Hit] {
        let files = swiftFiles(under: root)
        let sources = files.compactMap { url -> (String, String)? in
            guard let text = try? String(contentsOf: url, encoding: .utf8) else { return nil }
            let rel = url.path.replacingOccurrences(of: root.deletingLastPathComponent().path + "/", with: "")
            return (rel, text)
        }
        let blanked = sources.map { ($0.0, $0.1, blank($0.1)) }
        var mainTypes = Set<String>()
        for (_, _, code) in blanked { mainTypes.formUnion(mainActorTypeNames(in: code)) }
        return blanked.flatMap { scan(file: $0.0, source: $0.1, blanked: $0.2, mainTypes: mainTypes) }
            .sorted { ($0.file, $0.line) < ($1.file, $1.line) }
    }

    /// One file. `mainTypes` names types declared main-actor anywhere in the
    /// tree, so `extension AppState {` scopes are main.
    static func scan(file: String, source: String, mainTypes: Set<String> = []) -> [Hit] {
        let code = blank(source)
        return scan(file: file, source: source, blanked: code,
                    mainTypes: mainTypes.union(mainActorTypeNames(in: code)))
    }

    private static func scan(file: String, source: String, blanked: String, mainTypes: Set<String>) -> [Hit] {
        let rawLines = source.components(separatedBy: "\n")
        let lines = blanked.components(separatedBy: "\n")
        let scopes = lineScopes(lines: lines, rawLines: rawLines, mainTypes: mainTypes)
        var hits: [Hit] = []
        for (i, line) in lines.enumerated() where scopes[i].isMain {
            let range = NSRange(line.startIndex..., in: line)
            guard ioPattern.firstMatch(in: line, range: range) != nil else { continue }
            hits.append(Hit(file: file, line: i + 1,
                            code: rawLines[i].trimmingCharacters(in: .whitespaces),
                            justified: scopes[i].justified || carriesMarker(rawLines, i)))
        }
        return hits
    }

    /// The line itself, or the comment-only line directly above it, carries
    /// the `// main-actor I/O:` justification.
    private static func carriesMarker(_ rawLines: [String], _ i: Int) -> Bool {
        if rawLines[i].contains(justificationMarker) { return true }
        guard i > 0 else { return false }
        let above = rawLines[i - 1].trimmingCharacters(in: .whitespaces)
        return above.hasPrefix("//") && above.contains(justificationMarker)
    }

    // MARK: - Scope tracking

    struct LineScope: Equatable {
        /// The line's code runs in a main-actor scope.
        var isMain: Bool
        /// …inside a scope whose opener carries the justification — a
        /// `// main-actor I/O:` comment above a `func` covers its whole body.
        var justified: Bool
    }

    /// Per line: the isolation in force where the line STARTS, refined by the
    /// first scope it opens (so a one-line `Task.detached { … }` is off main).
    static func lineScopes(lines: [String], rawLines: [String], mainTypes: Set<String>) -> [LineScope] {
        var stack: [LineScope] = [LineScope(isMain: false, justified: false)]   // file scope
        var result: [LineScope] = []
        for (i, line) in lines.enumerated() {
            var scope = stack.last!
            var sawOpener = false
            for ch in line {
                if ch == "{" {
                    let parent = stack.last!
                    let (opener, start) = openerSpan(lines: lines, index: i, upTo: line)
                    let opened = LineScope(
                        isMain: scopeIsolation(opener: opener, parent: parent.isMain, mainTypes: mainTypes),
                        justified: parent.justified || carriesMarker(rawLines, i)
                            || carriesMarker(rawLines, start))
                    stack.append(opened)
                    if !sawOpener { scope = opened; sawOpener = true }
                } else if ch == "}" {
                    if stack.count > 1 { stack.removeLast() }
                }
            }
            result.append(scope)
        }
        return result
    }

    /// The declaration text a `{` belongs to: its own line up to the brace,
    /// plus attribute-only lines above it and wrapped-signature lines.
    private static func openerText(lines: [String], index: Int, upTo line: String) -> String {
        openerSpan(lines: lines, index: index, upTo: line).text
    }

    /// `openerText` plus the index of its first line (where a justification
    /// comment above a wrapped signature belongs).
    private static func openerSpan(lines: [String], index: Int, upTo line: String) -> (text: String, start: Int) {
        var text = line
        var j = index - 1
        var budget = 8
        while j >= 0, budget > 0 {
            let prev = lines[j].trimmingCharacters(in: .whitespaces)
            let current = text.trimmingCharacters(in: .whitespaces)
            let continues = prev.hasSuffix(",") || prev.hasSuffix("(") || prev.hasSuffix("->")
                || current.hasPrefix(")") || current.hasPrefix(".") || current.hasPrefix("->")
                || current.hasPrefix("where ") || current.hasPrefix("throws") || current.hasPrefix("async")
            let isAttribute = prev.hasPrefix("@") && !prev.contains("{") && !prev.contains("}")
            guard continues || isAttribute else { break }
            text = lines[j] + "\n" + text
            j -= 1; budget -= 1
        }
        return (text, j + 1)
    }

    private static let typeDecl = try! NSRegularExpression(
        pattern: #"\b(class|struct|enum|protocol|extension|actor)\s+([A-Za-z_][A-Za-z0-9_.]*)"#)

    static func scopeIsolation(opener: String, parent: Bool, mainTypes: Set<String>) -> Bool {
        if opener.contains("Task.detached") || opener.contains("detachNewThread")
            || opener.contains("StoreWriter.shared.perform")
            || opener.range(of: #"\.detached\s*[({]"#, options: .regularExpression) != nil {
            return false
        }
        if opener.range(of: #"\.async(AfterDeadline\([^)]*\))?\s*(\([^)]*\))?\s*\{"#, options: .regularExpression) != nil {
            return opener.contains("DispatchQueue.main") || opener.contains("RunLoop.main")
        }
        let range = NSRange(opener.startIndex..., in: opener)
        if let m = typeDecl.matches(in: opener, range: range).last,
           let kindRange = Range(m.range(at: 1), in: opener),
           let nameRange = Range(m.range(at: 2), in: opener) {
            let kind = String(opener[kindRange])
            let name = String(opener[nameRange])
            if kind == "actor" { return false }
            if opener.contains("@MainActor") { return true }
            if kind == "extension", mainTypes.contains(name) { return true }
            return conformsToMainActorProtocol(opener)
        }
        if opener.range(of: #"\bnonisolated\b"#, options: .regularExpression) != nil { return false }
        if opener.contains("@MainActor") { return true }
        return parent
    }

    private static func conformsToMainActorProtocol(_ opener: String) -> Bool {
        guard let colon = opener.firstIndex(of: ":") else { return false }
        let tail = opener[opener.index(after: colon)...]
        let names = tail.split(whereSeparator: { !$0.isLetter && !$0.isNumber && $0 != "_" }).map(String.init)
        return names.contains(where: mainActorConformances.contains)
    }

    /// Names of types declared `@MainActor` (or with a main-actor UI
    /// conformance) in already-blanked code — for `extension X` scopes.
    static func mainActorTypeNames(in code: String) -> Set<String> {
        let lines = code.components(separatedBy: "\n")
        var names = Set<String>()
        for (i, line) in lines.enumerated() {
            let range = NSRange(line.startIndex..., in: line)
            guard let m = typeDecl.firstMatch(in: line, range: range),
                  let kindRange = Range(m.range(at: 1), in: line),
                  let nameRange = Range(m.range(at: 2), in: line) else { continue }
            let kind = line[kindRange]
            guard kind == "class" || kind == "struct" || kind == "enum" else { continue }
            let opener = openerText(lines: lines, index: i, upTo: line)
            if opener.contains("@MainActor") || conformsToMainActorProtocol(String(line[nameRange.upperBound...])) {
                names.insert(String(line[nameRange]))
            }
        }
        return names
    }

    // MARK: - Lexing

    /// The source with comments and string-literal contents replaced by
    /// spaces, line structure preserved — so braces and keywords are only
    /// ever seen in code.
    static func blank(_ source: String) -> String {
        var out: [Character] = []
        out.reserveCapacity(source.count)
        let chars = Array(source)
        var i = 0
        lexCode(chars, &i, &out, untilCloseParen: false)
        return String(out)
    }

    private static func put(_ c: Character, _ out: inout [Character]) {
        out.append(c == "\n" ? "\n" : " ")
    }

    private static func lexCode(_ s: [Character], _ i: inout Int, _ out: inout [Character], untilCloseParen: Bool) {
        var depth = 0
        while i < s.count {
            let c = s[i]
            if untilCloseParen {
                if c == "(" { depth += 1 }
                if c == ")" {
                    if depth == 0 { return }
                    depth -= 1
                }
            }
            if c == "/", i + 1 < s.count, s[i + 1] == "/" {
                while i < s.count, s[i] != "\n" { put(s[i], &out); i += 1 }
                continue
            }
            if c == "/", i + 1 < s.count, s[i + 1] == "*" {
                var nest = 0
                while i < s.count {
                    if s[i] == "/", i + 1 < s.count, s[i + 1] == "*" { nest += 1; put(s[i], &out); put(s[i + 1], &out); i += 2; continue }
                    if s[i] == "*", i + 1 < s.count, s[i + 1] == "/" {
                        nest -= 1; put(s[i], &out); put(s[i + 1], &out); i += 2
                        if nest == 0 { break }
                        continue
                    }
                    put(s[i], &out); i += 1
                }
                continue
            }
            if c == "#" || c == "\"" {
                var hashes = 0
                var j = i
                while j < s.count, s[j] == "#" { hashes += 1; j += 1 }
                if j < s.count, s[j] == "\"" {
                    lexString(s, &i, &out, hashes: hashes)
                    continue
                }
            }
            out.append(c); i += 1
        }
    }

    private static func lexString(_ s: [Character], _ i: inout Int, _ out: inout [Character], hashes: Int) {
        // Opening delimiter: `#…#"` or `#…#"""`.
        for _ in 0..<hashes { out.append(" "); i += 1 }
        let multiline = i + 2 < s.count && s[i] == "\"" && s[i + 1] == "\"" && s[i + 2] == "\""
        let quoteCount = multiline ? 3 : 1
        for _ in 0..<quoteCount { out.append("\""); i += 1 }
        let closing = String(repeating: "\"", count: quoteCount) + String(repeating: "#", count: hashes)
        let escape = "\\" + String(repeating: "#", count: hashes)
        while i < s.count {
            if matches(s, i, closing) {
                for _ in 0..<closing.count { out.append(s[i] == "\"" ? "\"" : " "); i += 1 }
                return
            }
            if matches(s, i, escape) {
                let after = i + escape.count
                if after < s.count, s[after] == "(" {
                    for _ in 0...escape.count { put(s[i], &out); i += 1 }
                    var inner: [Character] = []
                    lexCode(s, &i, &inner, untilCloseParen: true)
                    out.append(contentsOf: inner.map { $0 == "\n" ? "\n" : " " })
                    if i < s.count { put(s[i], &out); i += 1 }   // the `)`
                    continue
                }
                for _ in 0..<min(escape.count + 1, s.count - i) { put(s[i], &out); i += 1 }
                continue
            }
            if !multiline, s[i] == "\n" { return }   // unterminated — bail at EOL
            put(s[i], &out); i += 1
        }
    }

    private static func matches(_ s: [Character], _ i: Int, _ needle: String) -> Bool {
        var k = i
        for ch in needle {
            guard k < s.count, s[k] == ch else { return false }
            k += 1
        }
        return true
    }

    private static func swiftFiles(under dir: URL) -> [URL] {
        guard let e = FileManager.default.enumerator(at: dir, includingPropertiesForKeys: nil,
                                                     options: [.skipsHiddenFiles]) else { return [] }
        return e.compactMap { $0 as? URL }.filter { $0.pathExtension == "swift" }
            .sorted { $0.path < $1.path }
    }
}
