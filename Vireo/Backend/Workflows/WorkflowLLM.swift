import Foundation

/// The assistant's engine seam: what every pass needs from a chat backend, as
/// a protocol so tests can substitute a fake — and so the ENGINE is swappable:
/// `LLMClient` (an Ollama-compatible API endpoint) and
/// `AppleIntelligenceClient` (on-device, FoundationModels) both conform.
protocol LLMChatting {
    func chat(system: String, user: String, jsonFormat: Bool,
              schema: [String: Any]?, timeout: TimeInterval) async throws -> String
    /// Logging identity: what ran the call ("qwen2.5:7b-instruct", "apple-intelligence").
    var model: String { get }
    /// Logging identity: where the call went ("ollama.example.com", "Apple Intelligence").
    var service: String { get }
    /// Reachability/availability probe; returns an installed-model count.
    func test() async throws -> Int
}

/// Defaults keep lightweight test fakes compiling with just `chat`.
extension LLMChatting {
    var model: String { "unknown" }
    var service: String { "unknown" }
    func test() async throws -> Int { 0 }
    /// The concrete clients' default arguments, restated for existential call
    /// sites (protocol requirements can't carry defaults).
    func chat(system: String, user: String,
              schema: [String: Any]? = nil) async throws -> String {
        try await chat(system: system, user: user, jsonFormat: true,
                       schema: schema, timeout: 60)
    }
}

extension LLMClient: LLMChatting {
    /// The endpoint host doubles as the service label in the call logs.
    var service: String { URL(string: baseURL)?.host ?? baseURL }
}

/// Pure helpers for the `llm` workflow action (WORKFLOWS.md §4.1): prompt and
/// schema construction, response parsing, output flattening, receipt lines,
/// validation, the model-routing guard, and run-scope prompt assembly.
/// **No I/O in this file** — the `LLMClient` call site lives in the engine
/// (WorkflowEngineLLM.swift), so everything here is unit-testable without a
/// model server.
enum WorkflowLLM {

    // MARK: - Limits (named, per the design)

    static let maxFields = 16
    static let maxChoices = 32
    static let maxChoiceLength = 64
    /// Receipt values are truncated to this many characters each.
    static let receiptValueCap = 60
    /// Run-scope digest assembly: per-message block cap and message ceiling.
    static let runBlockCap = 1_000
    static let runBlockLimit = 25

    // MARK: - Validation

    /// Field and output names: `[A-Za-z][A-Za-z0-9]*` — template-safe, no
    /// dots (the namespace separator), nothing to escape.
    static func isValidName(_ name: String) -> Bool {
        name.range(of: "^[A-Za-z][A-Za-z0-9]*$", options: .regularExpression) != nil
    }

    /// Why this llm action can't run yet — user-facing, nil when valid.
    /// Shared verbatim by the editor's draft `problem` and the MCP upsert
    /// validation (one rulebook, two doors).
    static func validationProblem(prompt: String, fields: [WorkflowLLMField],
                                  output: String, gate: String?,
                                  scope: WorkflowLLMScope) -> String? {
        if prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return "the model needs a prompt"
        }
        if fields.count > maxFields {
            return "at most \(maxFields) fields"
        }
        var seen = Set<String>()
        for field in fields {
            guard isValidName(field.name) else {
                return field.name.isEmpty ? "every field needs a name"
                    : "field name “\(field.name)” — letters and digits only, starting with a letter"
            }
            guard !seen.contains(field.name) else { return "duplicate field name “\(field.name)”" }
            seen.insert(field.name)
            if let oneOf = field.oneOf, !oneOf.isEmpty {
                if oneOf.count > maxChoices { return "field “\(field.name)”: at most \(maxChoices) allowed values" }
                if oneOf.contains(where: { $0.trimmingCharacters(in: .whitespaces).isEmpty }) {
                    return "field “\(field.name)”: allowed values can't be empty"
                }
                if oneOf.contains(where: { $0.count > maxChoiceLength }) {
                    return "field “\(field.name)”: allowed values cap at \(maxChoiceLength) characters"
                }
                if Set(oneOf).count != oneOf.count {
                    return "field “\(field.name)”: allowed values must be unique"
                }
            }
        }
        guard isValidName(output) else {
            return "output name — letters and digits only, starting with a letter"
        }
        if WorkflowTemplate.reservedNames.contains(output) {
            return "output name “\(output)” shadows a built-in variable"
        }
        if let gate {
            guard fields.contains(where: { $0.name == gate }) else {
                return "gate “\(gate)” isn't a declared field"
            }
            if scope == .run { return "a gate can't be used with the per-run scope" }
        }
        return nil
    }

    /// Cross-action rules over a whole workflow, in array order. Returns the
    /// first problem (blocks Save / MCP upsert), nil when clean:
    /// - two llm actions may not share an output name;
    /// - **the move-target guard**: a `move` folder template referencing an
    ///   llm output must name a CHOICE field (enum-constrained) — move
    ///   auto-creates folders server-side, so a hallucinated name must be
    ///   impossible by schema;
    /// - the same rule for `tag` names, unless that action opted out
    ///   (`freeform` — a stray tag is recoverable; a stray folder is not).
    static func routingProblem(actions: [WorkflowAction]) -> String? {
        var outputs: [String: [WorkflowLLMField]] = [:]   // namespace → fields
        for action in actions {
            guard case let .llm(_, fields, output, _, _, _) = action else { continue }
            if outputs[output] != nil {
                return "two “Ask model” actions share the output name “\(output)”"
            }
            outputs[output] = fields
        }
        guard !outputs.isEmpty else { return nil }

        func modelSuppliedProblem(template: String, what: String) -> String? {
            for name in referencedNames(template) {
                if outputs[name] != nil {
                    return "\(what) can't use the model's free-text answer “{{\(name)}}” — extract a field with allowed values instead"
                }
                let parts = name.split(separator: ".", maxSplits: 1).map(String.init)
                guard parts.count == 2, let fields = outputs[parts[0]] else { continue }
                guard let field = fields.first(where: { $0.name == parts[1] }) else { continue }
                if !field.isChoice {
                    return "\(what) uses the model field “{{\(name)}}” — give that field allowed values so the model can't invent one"
                }
            }
            return nil
        }

        for action in actions {
            switch action {
            case let .move(folder):
                if let problem = modelSuppliedProblem(template: folder, what: "the move folder") {
                    return problem
                }
            // Labels get the SAME rule as a move, and there is no `freeform`
            // escape hatch like `.tag` has. A stray tag is recoverable; a
            // hallucinated label name either conjures a folder server-side
            // (addToFolder auto-creates) or, worse, resolves to a real label and
            // removeFromFolder expunges a copy of the message. Neither is a mistake
            // the user can take back.
            case let .addToFolder(label):
                if let problem = modelSuppliedProblem(template: label, what: "the label") {
                    return problem
                }
            case let .removeFromFolder(label):
                if let problem = modelSuppliedProblem(template: label, what: "the label to remove") {
                    return problem
                }
            case let .tag(add, remove, freeform):
                guard !freeform else { continue }
                for name in add + remove {
                    if let problem = modelSuppliedProblem(template: name, what: "a tag name") {
                        return problem + " (or allow free-form tag names on that action)"
                    }
                }
            default:
                continue
            }
        }
        return nil
    }

    /// Non-blocking editor warnings: an action ABOVE an llm action referencing
    /// its outputs renders "" (pre-seeded) — legal, probably not what was
    /// meant mid-reorder.
    static func orderingWarnings(actions: [WorkflowAction]) -> [String] {
        var warnings: [String] = []
        var producedSoFar = Set<String>()
        // Everything any llm action in the workflow will produce…
        var allProduced = Set<String>()
        for action in actions {
            if case let .llm(_, fields, output, _, _, _) = action {
                allProduced.insert(output)
                for field in fields { allProduced.insert("\(output).\(field.name)") }
            }
        }
        for (index, action) in actions.enumerated() {
            let notYet = allProduced.subtracting(producedSoFar)
            if !notYet.isEmpty {
                let templates = WorkflowTemplate.templatedStrings(of:
                    Workflow(name: "", condition: "", actions: [action]))
                for template in templates {
                    let early = referencedNames(template).filter { notYet.contains($0) }
                    if let name = early.first {
                        warnings.append("Action \(index + 1) reads {{\(name)}} before the model produces it — it renders empty there")
                    }
                }
            }
            if case let .llm(_, fields, output, _, _, _) = action {
                producedSoFar.insert(output)
                for field in fields { producedSoFar.insert("\(output).\(field.name)") }
            }
        }
        return warnings
    }

    /// Every name a template's `{{…}}` tokens reference (chain parts included,
    /// dotted names intact) — the guard and warning helpers read routing intent
    /// from this.
    static func referencedNames(_ template: String) -> [String] {
        guard template.contains("{{") else { return [] }
        let pattern = "\\{\\{\\s*([A-Za-z][A-Za-z0-9.]*(?:\\s*\\|{1,2}\\s*[A-Za-z][A-Za-z0-9.]*)*)\\s*\\}\\}"
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return [] }
        let ns = template as NSString
        var names: [String] = []
        for match in regex.matches(in: template, range: NSRange(location: 0, length: ns.length)) {
            let chain = ns.substring(with: match.range(at: 1))
            for part in chain.split(separator: "|") {
                let name = part.trimmingCharacters(in: .whitespaces)
                if !name.isEmpty, !names.contains(name) { names.append(name) }
            }
        }
        return names
    }

    // MARK: - Prompt + schema construction

    /// The system prompt for one call. With fields, the per-field instructions
    /// ride here alongside the structured-output schema; free-text mode just
    /// frames the job.
    static func systemPrompt(fields: [WorkflowLLMField], gate: String?) -> String {
        var lines = ["You are an automation step inside the user's mail client, processing one email."]
        if fields.isEmpty {
            lines.append("Follow the instructions in the message and answer concisely in plain text — no preamble, no markdown.")
        } else {
            lines.append("Answer ONLY with a JSON object containing exactly these keys:")
            for field in fields {
                if field.name == gate {
                    lines.append("- \(field.name) (true/false): \(field.instruction)")
                } else if let oneOf = field.oneOf, !oneOf.isEmpty {
                    lines.append("- \(field.name) (one of: \(oneOf.joined(separator: ", "))): \(field.instruction)")
                } else {
                    lines.append("- \(field.name): \(field.instruction)")
                }
            }
            lines.append("Use \"\" for anything the email doesn't answer.")
        }
        return lines.joined(separator: "\n")
    }

    /// The Ollama structured-output schema (`format:` object): every declared
    /// field is a string — or an enum when it carries allowed values — except
    /// the gate field, which is boolean. nil in free-text mode (no fields).
    static func schema(fields: [WorkflowLLMField], gate: String?) -> [String: Any]? {
        guard !fields.isEmpty else { return nil }
        var properties: [String: Any] = [:]
        for field in fields {
            if field.name == gate {
                properties[field.name] = ["type": "boolean"]
            } else if let oneOf = field.oneOf, !oneOf.isEmpty {
                properties[field.name] = ["type": "string", "enum": oneOf]
            } else {
                properties[field.name] = ["type": "string"]
            }
        }
        return ["type": "object",
                "properties": properties,
                "required": fields.map(\.name)]
    }

    // MARK: - Response parsing

    struct ParsedResponse {
        /// Declared-field values, "" for anything missing/wrong-typed/out-of-enum.
        var values: [String: String] = [:]
        /// The gate field's boolean, nil when unavailable (missing, garbage,
        /// or the call itself failed) — nil fails CLOSED at the gate check.
        var gate: Bool? = nil
        /// Free-text mode: the whole (trimmed) answer.
        var text = ""
    }

    /// Tolerant parse of the model's answer. Fields mode expects the schema'd
    /// JSON object but survives garbage: missing keys ⇒ "", non-strings are
    /// stringified, an out-of-enum answer on a choice field is REJECTED to ""
    /// (the schema makes this near-impossible; the parse is the belt to that
    /// suspender). Free-text mode returns the trimmed content.
    static func parse(_ raw: String, fields: [WorkflowLLMField], gate: String?) -> ParsedResponse {
        var out = ParsedResponse()
        if fields.isEmpty {
            out.text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            return out
        }
        let object = (try? JSONSerialization.jsonObject(with: Data(raw.utf8))) as? [String: Any] ?? [:]
        for field in fields {
            let value = object[field.name]
            if field.name == gate {
                if let b = value as? Bool {
                    out.gate = b
                } else if let s = value as? String, ["true", "false"].contains(s.lowercased()) {
                    out.gate = s.lowercased() == "true"
                }
                out.values[field.name] = out.gate.map(String.init) ?? ""
                continue
            }
            var string: String
            switch value {
            case let s as String:   string = s
            case let n as NSNumber: string = n.stringValue
            default:                string = ""
            }
            string = string.trimmingCharacters(in: .whitespacesAndNewlines)
            if let oneOf = field.oneOf, !oneOf.isEmpty, !oneOf.contains(string) {
                string = ""   // out-of-list answers never route anything
            }
            out.values[field.name] = string
        }
        return out
    }

    /// Flatten a parsed response into the template-output map under the
    /// action's namespace: `output` = the free text (or, with fields, every
    /// "name: value" joined one per line — the receipts shape), plus
    /// `output.field` per declared field.
    static func outputs(namespace: String, parsed: ParsedResponse,
                        fields: [WorkflowLLMField]) -> [String: String] {
        var map: [String: String] = [:]
        if fields.isEmpty {
            map[namespace] = parsed.text
            return map
        }
        map[namespace] = fields.map { "\($0.name): \(parsed.values[$0.name] ?? "")" }
            .joined(separator: "\n")
        for field in fields {
            map["\(namespace).\(field.name)"] = parsed.values[field.name] ?? ""
        }
        return map
    }

    // MARK: - Receipts

    /// The taken line: `llm (qwen2.5:7b, 2.3s): vendor=Acme · amount=$12.50`,
    /// values truncated; free-text answers show truncated text.
    static func receiptLine(model: String, seconds: Double, parsed: ParsedResponse,
                            fields: [WorkflowLLMField]) -> String {
        let head = "llm (\(model), \(String(format: "%.1f", seconds))s)"
        func cap(_ s: String) -> String {
            s.count > receiptValueCap ? String(s.prefix(receiptValueCap)) + "…" : s
        }
        if fields.isEmpty {
            return "\(head): \(cap(parsed.text.replacingOccurrences(of: "\n", with: " ")))"
        }
        let parts = fields.map { "\($0.name)=\(cap(parsed.values[$0.name] ?? ""))" }
        return "\(head): \(parts.joined(separator: " · "))"
    }

    // MARK: - Run scope (digest synthesis)

    /// The digest call's system prompt: the per-message instructions plus what
    /// the blocks are.
    static func runSystemPrompt(fields: [WorkflowLLMField], messageCount: Int) -> String {
        var lines = ["You are an automation step inside the user's mail client, summarizing a batch of \(messageCount) emails from one run."]
        if fields.isEmpty {
            lines.append("Follow the instructions and answer concisely in plain text over the WHOLE batch — no preamble, no markdown.")
        } else {
            lines.append("Considering the WHOLE batch, answer ONLY with a JSON object containing exactly these keys:")
            for field in fields {
                if let oneOf = field.oneOf, !oneOf.isEmpty {
                    lines.append("- \(field.name) (one of: \(oneOf.joined(separator: ", "))): \(field.instruction)")
                } else {
                    lines.append("- \(field.name): \(field.instruction)")
                }
            }
            lines.append("Use \"\" for anything the emails don't answer.")
        }
        return lines.joined(separator: "\n")
    }

    /// Assemble the ONE user-content payload for a run-scoped call: the
    /// collected per-message blocks (each already rendered from the action's
    /// prompt template and capped at `runBlockCap` chars), newest first,
    /// at most `runBlockLimit` — overflow noted in the prompt itself.
    static func runPrompt(blocks: [String], totalMatches: Int) -> String {
        let shown = blocks.prefix(runBlockLimit).enumerated().map { index, block in
            "--- Message \(index + 1) ---\n\(String(block.prefix(runBlockCap)))"
        }
        var out = shown.joined(separator: "\n\n")
        if totalMatches > shown.count {
            out += "\n\n… and \(totalMatches - shown.count) more messages not shown."
        }
        return out
    }

    // MARK: - Tag sanitizing (the freeform opt-out's safety net)

    /// Free-form model output used as a notmuch tag gets normalized to the
    /// app's tag shape: lowercased, whitespace → "-", anything outside
    /// [a-z0-9._+-] dropped, capped at 64 chars. Empty after sanitizing means
    /// the tag is skipped (with a receipt).
    static func sanitizedTag(_ raw: String) -> String {
        let lowered = raw.lowercased()
        var out = ""
        for ch in lowered {
            if ch.isWhitespace { out.append("-") }
            else if ch.isLetter && ch.isASCII || ch.isNumber && ch.isASCII { out.append(ch) }
            else if "._+-".contains(ch) { out.append(ch) }
        }
        while out.contains("--") { out = out.replacingOccurrences(of: "--", with: "-") }
        out = out.trimmingCharacters(in: CharacterSet(charactersIn: "-"))
        return String(out.prefix(64))
    }
}
