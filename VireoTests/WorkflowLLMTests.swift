import XCTest
@testable import Vireo

/// The `llm` action's model shape: tolerant codable (§2 contract), dual-shape
/// fields, budget key, summaries.
final class WorkflowLLMActionModelTests: XCTestCase {

    func test_minimalLLMAction_decodesWithDefaults() throws {
        let json = #"[{"type": "llm", "prompt": "Is this urgent?\n\n{{body}}"}]"#
        let actions = try JSONDecoder().decode([WorkflowAction].self, from: Data(json.utf8))
        guard case let .llm(prompt, fields, output, gate, model, scope) = actions[0] else {
            return XCTFail("expected llm")
        }
        XCTAssertEqual(prompt, "Is this urgent?\n\n{{body}}")
        XCTAssertTrue(fields.isEmpty, "no fields = one free-text output")
        XCTAssertEqual(output, "llm")
        XCTAssertNil(gate)
        XCTAssertEqual(model, "", "empty = the assistant's model")
        XCTAssertEqual(scope, .message)
    }

    func test_llmAction_fullShape_roundTrips() throws {
        let action = WorkflowAction.llm(
            prompt: "From: {{from}}\n\n{{body}}",
            fields: [
                WorkflowLLMField(name: "amount", instruction: "total due; empty if none"),
                WorkflowLLMField(name: "category", instruction: "the kind of mail",
                                 oneOf: ["receipts", "travel", "other"]),
                WorkflowLLMField(name: "needsReply", instruction: "whether a reply is expected"),
            ],
            output: "invoice", gate: "needsReply", model: "qwen2.5:7b", scope: .run)
        let data = try JSONEncoder().encode([action])
        let back = try JSONDecoder().decode([WorkflowAction].self, from: data)
        XCTAssertEqual(back, [action], "fields are name-sorted on decode; sorted input round-trips exactly")
    }

    func test_llmFields_acceptBothShapes() throws {
        // Plain string instruction AND {instruction, oneOf} object — Amendment 1.
        let json = """
        [{"type": "llm", "prompt": "p", "fields": {
            "vendor": "the company billing you",
            "category": {"instruction": "kind of mail", "oneOf": ["a", "b"]}
        }}]
        """
        let actions = try JSONDecoder().decode([WorkflowAction].self, from: Data(json.utf8))
        guard case let .llm(_, fields, _, _, _, _) = actions[0] else { return XCTFail() }
        XCTAssertEqual(fields, [
            WorkflowLLMField(name: "category", instruction: "kind of mail", oneOf: ["a", "b"]),
            WorkflowLLMField(name: "vendor", instruction: "the company billing you"),
        ], "name-sorted, both shapes decoded")
    }

    func test_unknownScopeString_decodesAsMessage() throws {
        let json = #"[{"type": "llm", "prompt": "p", "scope": "galaxy"}]"#
        let actions = try JSONDecoder().decode([WorkflowAction].self, from: Data(json.utf8))
        guard case let .llm(_, _, _, _, _, scope) = actions[0] else { return XCTFail() }
        XCTAssertEqual(scope, .message, "an unrecognized scope is tolerated, never parked")
    }

    func test_llmBudget_absentMeansNil_roundTripsWhenSet() throws {
        let bare = try JSONDecoder().decode(Workflow.self, from: Data(
            #"{"name": "w", "condition": "is:unread"}"#.utf8))
        XCTAssertNil(bare.llmBudget, "no budget key = consent never granted = fails closed")

        var wf = Workflow(name: "w", condition: "is:unread",
                          actions: [.llm(prompt: "p", fields: [], output: "llm",
                                         gate: nil, model: "", scope: .message)])
        wf.llmBudget = 50
        let back = try JSONDecoder().decode(Workflow.self, from: try JSONEncoder().encode(wf))
        XCTAssertEqual(back.llmBudget, 50)
        XCTAssertEqual(back, wf)
    }

    func test_hasLLMActions_andOutputNames() {
        let wf = Workflow(name: "w", condition: "q", actions: [
            .archive,
            .llm(prompt: "p", fields: [], output: "llm", gate: nil, model: "", scope: .message),
            .llm(prompt: "p2", fields: [], output: "digest", gate: nil, model: "", scope: .run),
        ])
        XCTAssertTrue(wf.hasLLMActions)
        XCTAssertEqual(wf.llmOutputNames, ["llm", "digest"])
        XCTAssertFalse(Workflow(name: "w", condition: "q", actions: [.archive]).hasLLMActions)
    }

    func test_summary_freeText_fields_gate_choices() {
        XCTAssertEqual(WorkflowAction.llm(prompt: "p", fields: [], output: "llm",
                                          gate: nil, model: "", scope: .message).summary,
                       "ask model")
        let fields = [WorkflowLLMField(name: "vendor", instruction: "i"),
                      WorkflowLLMField(name: "amount", instruction: "i")]
        XCTAssertEqual(WorkflowAction.llm(prompt: "p", fields: fields, output: "llm",
                                          gate: nil, model: "", scope: .message).summary,
                       "ask model → vendor, amount")
        let gated = [WorkflowLLMField(name: "needsReply", instruction: "i")]
        XCTAssertEqual(WorkflowAction.llm(prompt: "p", fields: gated, output: "llm",
                                          gate: "needsReply", model: "", scope: .message).summary,
                       "ask model → needsReply? (gates later actions)")
        let choice = [WorkflowLLMField(name: "category", instruction: "i",
                                       oneOf: ["receipts", "travel", "school", "other"])]
        XCTAssertEqual(WorkflowAction.llm(prompt: "p", fields: choice, output: "llm",
                                          gate: nil, model: "", scope: .message).summary,
                       "ask model → category (receipts|travel|school|other)")
    }

    func test_tagFreeform_defaultsFalse_roundTripsWhenSet() throws {
        let plain = try JSONDecoder().decode([WorkflowAction].self, from: Data(
            #"[{"type": "tag", "add": ["x"]}]"#.utf8))
        XCTAssertEqual(plain, [.tag(add: ["x"], remove: [], freeform: false)])
        let action = WorkflowAction.tag(add: ["{{llm.label}}"], remove: [], freeform: true)
        let back = try JSONDecoder().decode([WorkflowAction].self,
                                            from: try JSONEncoder().encode([action]))
        XCTAssertEqual(back, [action])
    }
}

/// Dotted output tokens, pre-seeded empties, run-level variables — the
/// template system's llm re-entry (design §3 + Amendment 2).
final class WorkflowTemplateLLMTests: XCTestCase {

    func test_render_dottedOutputs() {
        var ctx = WorkflowTemplate.Context(subject: "Invoice")
        ctx.outputs = ["llm": "vendor: Acme", "llm.vendor": "Acme", "llm.amount": "$12.50"]
        XCTAssertEqual(WorkflowTemplate.render("{{llm.vendor}} owes {{llm.amount}}", context: ctx),
                       "Acme owes $12.50")
        XCTAssertEqual(WorkflowTemplate.render("{{llm}}", context: ctx), "vendor: Acme")
    }

    func test_render_emptySeededOutput_fallsThroughChain() {
        var ctx = WorkflowTemplate.Context(subject: "Invoice", snippet: "Dear…")
        ctx.outputs = ["llm.summary": ""]   // pre-seeded, call failed/skipped
        XCTAssertEqual(WorkflowTemplate.render("{{llm.summary|snippet}}", context: ctx),
                       "Dear…", "known-but-empty picks the chain's next value")
        XCTAssertEqual(WorkflowTemplate.render("{{llm.summary}}", context: ctx), "")
    }

    func test_render_undeclaredDottedName_staysLiteral() {
        var ctx = WorkflowTemplate.Context(subject: "s")
        ctx.outputs = ["llm.vendor": "Acme"]
        XCTAssertEqual(WorkflowTemplate.render("{{llm.venodr}}", context: ctx),
                       "{{llm.venodr}}", "typos stay visible — same as today")
    }

    func test_builtinsWin_overOutputCollisions() {
        var ctx = WorkflowTemplate.Context(subject: "Real subject")
        ctx.outputs = ["subject": "model-injected"]
        XCTAssertEqual(WorkflowTemplate.render("{{subject}}", context: ctx), "Real subject")
    }

    func test_outputs_areJSONEscaped_likeAnyValue() throws {
        var ctx = WorkflowTemplate.Context()
        ctx.outputs = ["llm.note": "He said \"pay\"\nnow"]
        let rendered = WorkflowTemplate.render(#"{"note": "{{llm.note}}"}"#,
                                               context: ctx, escaping: .json)
        let obj = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(rendered.utf8)) as? [String: String])
        XCTAssertEqual(obj["note"], "He said \"pay\"\nnow")
    }

    func test_seedOutputs_coversOutputAndFields() {
        let wf = Workflow(name: "w", condition: "q", actions: [
            .llm(prompt: "p",
                 fields: [WorkflowLLMField(name: "vendor", instruction: "i"),
                          WorkflowLLMField(name: "amount", instruction: "i")],
                 output: "invoice", gate: nil, model: "", scope: .message),
            .llm(prompt: "p", fields: [], output: "answer", gate: nil, model: "", scope: .message),
        ])
        XCTAssertEqual(WorkflowTemplate.seedOutputs(for: wf),
                       ["invoice": "", "invoice.vendor": "", "invoice.amount": "", "answer": ""])
    }

    func test_llmPrompt_drivesUses_bodyGatesTheFullFetch() {
        func workflow(prompt: String) -> Workflow {
            Workflow(name: "w", condition: "q", actions: [
                .llm(prompt: prompt, fields: [], output: "llm", gate: nil, model: "", scope: .message)])
        }
        XCTAssertTrue(WorkflowTemplate.uses(workflow(prompt: "{{subject}}\n{{body}}"), anyOf: ["body"]))
        XCTAssertFalse(WorkflowTemplate.uses(workflow(prompt: "{{subject}} only"), anyOf: ["body"]),
                       "a prompt that doesn't name {{body}} never triggers the full-text fetch")
        XCTAssertFalse(WorkflowTemplate.uses(workflow(prompt: "{{llm.body}}"), anyOf: ["body"]),
                       "a dotted output named *.body is NOT a {{body}} reference")
    }

    func test_templatedMoveTagReminder_participateInUses() {
        let wf = Workflow(name: "w", condition: "q", actions: [
            .move(folder: "{{llm.folder}}"),
            .tag(add: ["{{llm.label}}"], remove: [], freeform: true),
            .setReminder(after: nil, at: "{{llm.dueDate}}"),
        ])
        XCTAssertEqual(Set(WorkflowTemplate.templatedStrings(of: wf)),
                       ["{{llm.folder}}", "{{llm.label}}", "{{llm.dueDate}}"])
    }

    func test_runLevelVariables_renderAndChain() {
        var ctx = WorkflowTemplate.Context()
        ctx.count = "7"
        ctx.matches = "A\nB"
        XCTAssertEqual(WorkflowTemplate.render("{{count}} unread:\n{{matches}}", context: ctx),
                       "7 unread:\nA\nB")
        let empty = WorkflowTemplate.Context(subject: "s")
        XCTAssertEqual(WorkflowTemplate.render("{{count|subject}}", context: empty), "s",
                       "count/matches are KNOWN variables — empty outside batch runs, chains apply")
    }

    func test_matchesList_capsWithOverflowVoice() {
        let subjects = (1...12).map { "Subject \($0)" }
        let list = WorkflowTemplate.matchesList(subjects: subjects)
        XCTAssertTrue(list.hasPrefix("Subject 1\nSubject 2"))
        XCTAssertTrue(list.hasSuffix("… and 2 more"))
        XCTAssertEqual(WorkflowTemplate.matchesList(subjects: ["One", ""]), "One\n(no subject)")
    }

    func test_references_chainComposition_dottedNamesDontShadowBuiltins() {
        // The uses() lookaround under COMPOSITION: a chain link that IS the
        // built-in claims it, whichever side of the pipe it sits on; a dotted
        // llm output merely ENDING in the built-in's name never does. This is
        // what keeps {{llm.body|body}} triggering the full-text fetch (and the
        // SECURITY.md egress claim) while {{llm.body}} alone stays free.
        XCTAssertTrue(WorkflowTemplate.references("{{llm.body|body}}", anyOf: ["body"]))
        XCTAssertTrue(WorkflowTemplate.references("{{body||llm.body}}", anyOf: ["body"]))
        XCTAssertFalse(WorkflowTemplate.references("{{llm.body|llm.summary}}", anyOf: ["body", "summary"]),
                       "two dotted links, no bare built-in — no claim")
        XCTAssertTrue(WorkflowTemplate.references("{{summary|llm.note}}", anyOf: ["summary"]))
        XCTAssertFalse(WorkflowTemplate.references("{{llm.summary}}", anyOf: ["summary"]),
                       "a dotted *.summary output is NOT a {{summary}} reference — it must not arm the deferred-summary wait")
    }

    func test_render_chain_dottedField_andRunLevel_inOneTemplate() {
        // The digest banner's natural shape — run-level {{count}}/{{matches}},
        // a dotted llm field with a chain fallback, and a built-in — all in
        // one pass. Seeded-empty (model never answered) falls through the
        // chain; a bound output wins.
        let template = "{{count}} unread — {{digest.headline|subject}}\n{{matches}}"
        var seeded = WorkflowTemplate.Context(subject: "Fallback subject")
        seeded.count = "3"
        seeded.matches = "A\nB\nC"
        seeded.outputs = ["digest": "", "digest.headline": ""]
        XCTAssertEqual(WorkflowTemplate.render(template, context: seeded),
                       "3 unread — Fallback subject\nA\nB\nC")

        var answered = seeded
        answered.outputs["digest.headline"] = "Storms tonight"
        XCTAssertEqual(WorkflowTemplate.render(template, context: answered),
                       "3 unread — Storms tonight\nA\nB\nC")
    }

    func test_jsonEscaping_appliesToChainResolvedModelOutput() throws {
        // A webhook body pulling a model output through a CHAIN still escapes
        // whatever value the chain resolves to — quotes/newlines in the
        // model's answer can't corrupt the JSON payload, and the fallback
        // value is escaped the same way when the chain falls through.
        var ctx = WorkflowTemplate.Context(snippet: "plain \"quoted\" snippet")
        ctx.outputs = ["llm.note": "line one\nsays \"done\"", "llm.empty": ""]
        let rendered = WorkflowTemplate.render(
            #"{"note": "{{llm.note|snippet}}", "fallback": "{{llm.empty|snippet}}"}"#,
            context: ctx, escaping: .json)
        let obj = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(rendered.utf8)) as? [String: String])
        XCTAssertEqual(obj["note"], "line one\nsays \"done\"")
        XCTAssertEqual(obj["fallback"], "plain \"quoted\" snippet",
                       "the chain's FALLBACK value is escaped too — escaping follows the resolved value, not the first link")
    }
}

/// The pure llm helpers: validation, routing guard, schema, parse, outputs,
/// receipts, run-scope assembly, tag sanitizing (WorkflowLLM.swift — no I/O).
final class WorkflowLLMHelperTests: XCTestCase {

    private let plainFields = [WorkflowLLMField(name: "vendor", instruction: "who bills you"),
                               WorkflowLLMField(name: "needsReply", instruction: "reply expected?")]

    // MARK: Validation

    func test_validationProblem_catchesEachRule() {
        func problem(prompt: String = "p", fields: [WorkflowLLMField] = [],
                     output: String = "llm", gate: String? = nil,
                     scope: WorkflowLLMScope = .message) -> String? {
            WorkflowLLM.validationProblem(prompt: prompt, fields: fields,
                                          output: output, gate: gate, scope: scope)
        }
        XCTAssertNil(problem())
        XCTAssertNotNil(problem(prompt: "  "))
        XCTAssertNotNil(problem(fields: [WorkflowLLMField(name: "2bad", instruction: "i")]))
        XCTAssertNotNil(problem(fields: [WorkflowLLMField(name: "dot.ted", instruction: "i")]))
        XCTAssertNotNil(problem(fields: [WorkflowLLMField(name: "a", instruction: "i"),
                                         WorkflowLLMField(name: "a", instruction: "i")]))
        XCTAssertNotNil(problem(fields: (0...16).map { WorkflowLLMField(name: "f\($0)", instruction: "i") }),
                        "more than 16 fields")
        XCTAssertNotNil(problem(output: "sub ject"))
        XCTAssertNotNil(problem(output: "subject"), "shadowing a built-in")
        XCTAssertNotNil(problem(output: "sender"), "aliases are reserved too")
        XCTAssertNotNil(problem(output: "count"), "run-level variables are reserved")
        XCTAssertNotNil(problem(gate: "nope"), "gate must name a declared field")
        XCTAssertNil(problem(fields: plainFields, gate: "needsReply"))
        XCTAssertNotNil(problem(fields: plainFields, gate: "needsReply", scope: .run),
                        "gate is meaningless at run scope")
        XCTAssertNotNil(problem(fields: [WorkflowLLMField(name: "c", instruction: "i", oneOf: ["a", "a"])]),
                        "duplicate allowed values")
        XCTAssertNotNil(problem(fields: [WorkflowLLMField(name: "c", instruction: "i", oneOf: [" "])]),
                        "empty allowed value")
        XCTAssertNil(problem(fields: [WorkflowLLMField(name: "c", instruction: "i", oneOf: ["a", "b"])]))
    }

    // MARK: Routing guard (Amendment 1)

    private func llmAction(fields: [WorkflowLLMField], output: String = "llm") -> WorkflowAction {
        .llm(prompt: "p", fields: fields, output: output, gate: nil, model: "", scope: .message)
    }

    func test_moveTarget_mustBeChoiceField() {
        let freeText = [llmAction(fields: [WorkflowLLMField(name: "folder", instruction: "i")]),
                        WorkflowAction.move(folder: "{{llm.folder}}")]
        XCTAssertNotNil(WorkflowLLM.routingProblem(actions: freeText),
                        "a hallucinated folder name must be impossible")
        let choice = [llmAction(fields: [WorkflowLLMField(name: "folder", instruction: "i",
                                                          oneOf: ["School", "Receipts"])]),
                      WorkflowAction.move(folder: "{{llm.folder}}")]
        XCTAssertNil(WorkflowLLM.routingProblem(actions: choice))
        let wholeOutput = [llmAction(fields: []),
                           WorkflowAction.move(folder: "{{llm}}")]
        XCTAssertNotNil(WorkflowLLM.routingProblem(actions: wholeOutput),
                        "the free-text answer can never be a move target")
        let staticFolder = [llmAction(fields: []), WorkflowAction.move(folder: "School")]
        XCTAssertNil(WorkflowLLM.routingProblem(actions: staticFolder))
    }

    func test_tagGuard_appliesByDefault_freeformOptsOut() {
        let field = WorkflowLLMField(name: "label", instruction: "i")
        let guarded: [WorkflowAction] = [llmAction(fields: [field]),
                                         .tag(add: ["{{llm.label}}"], remove: [], freeform: false)]
        XCTAssertNotNil(WorkflowLLM.routingProblem(actions: guarded))
        let optedOut: [WorkflowAction] = [llmAction(fields: [field]),
                                          .tag(add: ["{{llm.label}}"], remove: [], freeform: true)]
        XCTAssertNil(WorkflowLLM.routingProblem(actions: optedOut))
    }

    func test_duplicateOutputNames_acrossLLMActions_areAProblem() {
        let dup = [llmAction(fields: []), llmAction(fields: [])]
        XCTAssertNotNil(WorkflowLLM.routingProblem(actions: dup))
        let distinct = [llmAction(fields: []), llmAction(fields: [], output: "second")]
        XCTAssertNil(WorkflowLLM.routingProblem(actions: distinct))
    }

    func test_orderingWarnings_flagEarlyReads() {
        let actions: [WorkflowAction] = [
            .notify(priority: .standard, body: "{{llm.vendor}}", sound: true),
            llmAction(fields: [WorkflowLLMField(name: "vendor", instruction: "i")]),
        ]
        XCTAssertEqual(WorkflowLLM.orderingWarnings(actions: actions).count, 1)
        XCTAssertTrue(WorkflowLLM.orderingWarnings(actions: actions.reversed()).isEmpty,
                      "reads BELOW the producer are the intended shape")
    }

    // MARK: Schema + parse

    func test_schema_stringFields_booleanGate_enumChoices() throws {
        let fields = [WorkflowLLMField(name: "vendor", instruction: "i"),
                      WorkflowLLMField(name: "category", instruction: "i", oneOf: ["a", "b"]),
                      WorkflowLLMField(name: "needsReply", instruction: "i")]
        let schema = try XCTUnwrap(WorkflowLLM.schema(fields: fields, gate: "needsReply"))
        XCTAssertEqual(schema["type"] as? String, "object")
        let props = try XCTUnwrap(schema["properties"] as? [String: Any])
        XCTAssertEqual((props["vendor"] as? [String: Any])?["type"] as? String, "string")
        XCTAssertEqual((props["needsReply"] as? [String: Any])?["type"] as? String, "boolean")
        XCTAssertEqual((props["category"] as? [String: Any])?["enum"] as? [String], ["a", "b"])
        XCTAssertEqual(schema["required"] as? [String], ["vendor", "category", "needsReply"])
        XCTAssertNil(WorkflowLLM.schema(fields: [], gate: nil), "free-text mode sends no schema")
    }

    func test_parse_goodResponse() {
        let parsed = WorkflowLLM.parse(#"{"vendor": "Acme", "needsReply": true}"#,
                                       fields: plainFields, gate: "needsReply")
        XCTAssertEqual(parsed.values["vendor"], "Acme")
        XCTAssertEqual(parsed.gate, true)
    }

    func test_parse_garbageAndPartial_failSoftAndClosed() {
        let garbage = WorkflowLLM.parse("I'm sorry, I can't do that",
                                        fields: plainFields, gate: "needsReply")
        XCTAssertEqual(garbage.values["vendor"], "")
        XCTAssertNil(garbage.gate, "no boolean = gate unavailable = fails closed")

        let partial = WorkflowLLM.parse(#"{"vendor": 42}"#, fields: plainFields, gate: "needsReply")
        XCTAssertEqual(partial.values["vendor"], "42", "numbers stringify")
        XCTAssertNil(partial.gate)

        let stringBool = WorkflowLLM.parse(#"{"needsReply": "TRUE"}"#,
                                           fields: plainFields, gate: "needsReply")
        XCTAssertEqual(stringBool.gate, true, "a stringly-typed boolean still counts")
    }

    func test_parse_outOfEnumAnswer_rejectsToEmpty() {
        let fields = [WorkflowLLMField(name: "category", instruction: "i", oneOf: ["a", "b"])]
        let parsed = WorkflowLLM.parse(#"{"category": "c"}"#, fields: fields, gate: nil)
        XCTAssertEqual(parsed.values["category"], "",
                       "an out-of-list answer must never route anything")
    }

    func test_parse_freeText_trims() {
        let parsed = WorkflowLLM.parse("  A concise answer.\n", fields: [], gate: nil)
        XCTAssertEqual(parsed.text, "A concise answer.")
    }

    func test_outputs_flattenUnderNamespace() {
        var parsed = WorkflowLLM.ParsedResponse()
        parsed.values = ["vendor": "Acme", "needsReply": "true"]
        let map = WorkflowLLM.outputs(namespace: "invoice", parsed: parsed, fields: plainFields)
        XCTAssertEqual(map["invoice.vendor"], "Acme")
        XCTAssertEqual(map["invoice"], "vendor: Acme\nneedsReply: true")

        var free = WorkflowLLM.ParsedResponse()
        free.text = "the answer"
        XCTAssertEqual(WorkflowLLM.outputs(namespace: "llm", parsed: free, fields: []),
                       ["llm": "the answer"])
    }

    func test_receiptLine_truncatesValues() {
        var parsed = WorkflowLLM.ParsedResponse()
        parsed.values = ["vendor": String(repeating: "x", count: 100), "needsReply": "false"]
        let line = WorkflowLLM.receiptLine(model: "qwen2.5:7b", seconds: 2.34,
                                           parsed: parsed, fields: plainFields)
        XCTAssertTrue(line.hasPrefix("llm (qwen2.5:7b, 2.3s): vendor="))
        XCTAssertTrue(line.contains("…"), "long values truncate")
        XCTAssertTrue(line.contains("needsReply=false"))
    }

    // MARK: Run scope

    func test_runPrompt_capsBlocksAndNotesOverflow() {
        let blocks = (1...30).map { "Block \($0) " + String(repeating: "y", count: 1_200) }
        let prompt = WorkflowLLM.runPrompt(blocks: blocks, totalMatches: 40)
        XCTAssertTrue(prompt.contains("--- Message 25 ---"))
        XCTAssertFalse(prompt.contains("--- Message 26 ---"), "25 messages max")
        XCTAssertTrue(prompt.hasSuffix("… and 15 more messages not shown."))
        // Each block capped at 1,000 chars.
        let first = prompt.components(separatedBy: "--- Message 2 ---")[0]
        XCTAssertLessThan(first.count, 1_100)
    }

    // MARK: Tag sanitizing

    func test_sanitizedTag_normalizesModelOutput() {
        XCTAssertEqual(WorkflowLLM.sanitizedTag("School Trip!"), "school-trip")
        XCTAssertEqual(WorkflowLLM.sanitizedTag("  Fancy — Tag  "), "fancy-tag")
        XCTAssertEqual(WorkflowLLM.sanitizedTag("ok_tag.v2+x"), "ok_tag.v2+x")
        XCTAssertEqual(WorkflowLLM.sanitizedTag("🎉🎉"), "", "empty after sanitize = skip the tag")
        XCTAssertEqual(WorkflowLLM.sanitizedTag(String(repeating: "a", count: 100)).count, 64)
    }
}

/// MCP consent hygiene: an upsert carries a stored model grant forward ONLY
/// when it leaves every llm action untouched (pure seam, `carriedLLMBudget`).
final class MCPWorkflowLLMBudgetTests: XCTestCase {

    private func workflow(prompt: String, budget: Int? = nil,
                          extra: [WorkflowAction] = []) -> Workflow {
        Workflow(name: "w", condition: "is:unread", llmBudget: budget,
                 actions: [.llm(prompt: prompt, fields: [], output: "llm",
                                gate: nil, model: "", scope: .message)] + extra)
    }

    func test_unchangedLLMActions_carryTheBudgetForward() {
        let existing = workflow(prompt: "p", budget: 50)
        let update = workflow(prompt: "p", extra: [.markRead])   // non-llm edits are fine
        XCTAssertEqual(MCPTools.carriedLLMBudget(new: update, existing: existing), 50)
    }

    func test_changedPrompt_clearsTheBudget() {
        let existing = workflow(prompt: "p", budget: 50)
        let update = workflow(prompt: "p2 — now with {{body}}")
        XCTAssertNil(MCPTools.carriedLLMBudget(new: update, existing: existing),
                     "a rewritten prompt = different data sent to the model = re-consent")
    }

    func test_newWorkflow_orFirstLLMAction_neverArrivesGranted() {
        let new = workflow(prompt: "p", budget: 999)   // payload budget is never consulted
        XCTAssertNil(MCPTools.carriedLLMBudget(new: new, existing: nil))
        let existingNoLLM = Workflow(name: "w", condition: "q", llmBudget: 50, actions: [.archive])
        XCTAssertNil(MCPTools.carriedLLMBudget(new: new, existing: existingNoLLM))
    }

    func test_noLLMActions_meansNoBudget() {
        let existing = workflow(prompt: "p", budget: 50)
        let update = Workflow(name: "w", condition: "q", actions: [.archive])
        XCTAssertNil(MCPTools.carriedLLMBudget(new: update, existing: existing),
                     "dropping the llm actions drops the grant")
    }
}

/// `setReminder at:` grows two shapes for llm-extracted dates (design §3).
final class WorkflowReminderTimeLLMTests: XCTestCase {
    private var cal: Calendar = {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = TimeZone(identifier: "America/Chicago")!
        return c
    }()

    func test_dateOnly_firesAtNineLocal() throws {
        let now = cal.date(from: DateComponents(year: 2026, month: 7, day: 12, hour: 10))!
        let fire = try XCTUnwrap(WorkflowReminderTime.fireDate(at: "2026-07-20", now: now, calendar: cal))
        XCTAssertEqual(cal.dateComponents([.year, .month, .day, .hour, .minute], from: fire),
                       DateComponents(year: 2026, month: 7, day: 20, hour: 9, minute: 0))
    }

    func test_pastDate_fallsToNextNineAM() throws {
        // 10:00 on the 12th, due date already past → tomorrow 09:00.
        let midMorning = cal.date(from: DateComponents(year: 2026, month: 7, day: 12, hour: 10))!
        let fire = try XCTUnwrap(WorkflowReminderTime.fireDate(at: "2026-07-01", now: midMorning, calendar: cal))
        XCTAssertEqual(cal.dateComponents([.day, .hour], from: fire),
                       DateComponents(day: 13, hour: 9))
        // 07:00 → today's 09:00 is still ahead.
        let early = cal.date(from: DateComponents(year: 2026, month: 7, day: 12, hour: 7))!
        let sameDay = try XCTUnwrap(WorkflowReminderTime.fireDate(at: "2026-07-01", now: early, calendar: cal))
        XCTAssertEqual(cal.dateComponents([.day, .hour], from: sameDay),
                       DateComponents(day: 12, hour: 9))
    }

    func test_isoDatetime_futureHonored_pastFallsForward() throws {
        let now = cal.date(from: DateComponents(year: 2026, month: 7, day: 12, hour: 10))!
        let fire = try XCTUnwrap(WorkflowReminderTime.fireDate(at: "2026-07-20T15:30:00Z",
                                                               now: now, calendar: cal))
        XCTAssertEqual(fire, ISO8601DateFormatter().date(from: "2026-07-20T15:30:00Z"))
        let past = try XCTUnwrap(WorkflowReminderTime.fireDate(at: "2020-01-01T00:00:00Z",
                                                               now: now, calendar: cal))
        XCTAssertEqual(cal.dateComponents([.day, .hour], from: past),
                       DateComponents(day: 13, hour: 9))
    }

    func test_garbageDates_reject() {
        XCTAssertNil(WorkflowReminderTime.fireDate(at: "2026-02-31", calendar: cal),
                     "non-existent dates must not roll over silently")
        XCTAssertNil(WorkflowReminderTime.fireDate(at: "someday", calendar: cal))
        XCTAssertNil(WorkflowReminderTime.fireDate(at: "2026-7-1", calendar: cal))
        XCTAssertNil(WorkflowReminderTime.fireDate(at: "2026-07-20T", calendar: cal))
    }

    func test_clockShape_stillWorks() throws {
        let now = cal.date(from: DateComponents(year: 2026, month: 7, day: 12, hour: 10))!
        let fire = try XCTUnwrap(WorkflowReminderTime.fireDate(at: "18:00", now: now, calendar: cal))
        XCTAssertEqual(cal.dateComponents([.day, .hour], from: fire),
                       DateComponents(day: 12, hour: 18))
    }
}
