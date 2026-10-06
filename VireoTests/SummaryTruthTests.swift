import XCTest
@testable import Vireo

/// A summary must say what the message says — three field reports (0.0.86):
///  - an email of just "Hi ," previewed as "response format in json": nothing
///    to summarize, so Apple Intelligence echoed its format instructions;
///  - an $879.07 receipt previewed as "$142.60 due July 28" — the prompt's own
///    worked example — because the html part the model was handed had been cut
///    off by the 48 KB read before any item or total;
///  - whole-body base64 order notices reached the model as base64 noise.
/// What these pin: the body the model sees is the real one, an empty body gets
/// no summary, and a summary never states a figure the message doesn't.
@MainActor
final class SummaryTruthTests: XCTestCase {

    private var tempSupport: URL!

    override func setUp() {
        super.setUp()
        tempSupport = FileManager.default.temporaryDirectory
            .appendingPathComponent("summary-truth-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: tempSupport, withIntermediateDirectories: true)
        BundledTools.supportDirectoryOverride = tempSupport
    }

    override func tearDown() {
        BundledTools.supportDirectoryOverride = nil
        if let tempSupport { try? FileManager.default.removeItem(at: tempSupport) }
        super.tearDown()
    }

    private func write(_ eml: String) throws -> String {
        let path = tempSupport.appendingPathComponent("\(UUID().uuidString).eml").path
        try eml.write(toFile: path, atomically: true, encoding: .utf8)
        return path
    }

    // MARK: - The body the model sees

    func test_extract_decodesWholeBodyBase64() throws {
        let html = "<html><body><p>Your order is ready for pickup at the Dallas store.</p></body></html>"
        let b64 = Data(html.utf8).base64EncodedString(options: .lineLength76Characters)
        let file = try write("""
        From: Shop <orders@shop.example>
        Subject: Order Received
        Content-Type: text/html; charset="utf-8"
        Content-Transfer-Encoding: base64

        \(b64)
        """)

        let msg = try XCTUnwrap(LLMClassifier.extract(file))

        XCTAssertEqual(msg.snippet, "Your order is ready for pickup at the Dallas store.")
    }

    func test_singlePartBody_leavesMultipartAlone() {
        let body = "--b1\nContent-Type: text/plain\n\nhello\n--b1--"
        XCTAssertEqual(LLMClassifier.singlePartBody(
            body, headers: "Content-Type: multipart/alternative; boundary=b1\nContent-Transfer-Encoding: base64"),
            body)
    }

    func test_cleanBody_cutHtmlPartYieldsToCompletePlainPart() {
        // text/plain first and complete; the html after it has no closing
        // boundary — the read stopped mid-part, before the items.
        let raw = """
        --b1
        Content-Type: text/plain; charset=utf-8

        Thank you for shopping with us! Mini PC 1 $699.99 Portable SSD 1 $109.99 TOTAL $879.07
        --b1
        Content-Type: text/html; charset=utf-8

        <html><body><p>View your items, payment total, and store details</p><table width="100%" border="0" cellp
        """

        let out = LLMClassifier.cleanBody(raw)

        XCTAssertTrue(out.contains("TOTAL $879.07"), "the complete plain part must win: \(out)")
        XCTAssertFalse(out.contains("<table"))
    }

    func test_cleanBody_cutHtmlPartStillUsedWithNoPlainSibling() {
        let raw = """
        --b1
        Content-Type: text/html; charset=utf-8

        <html><body><p>Your membership renews on 09/30/2026.</p><table width="100%" cellp
        """

        let out = LLMClassifier.cleanBody(raw)

        XCTAssertEqual(out, "Your membership renews on 09/30/2026.")
    }

    func test_cleanText_dropsATagCutInHalf() {
        XCTAssertEqual(LLMClassifier.cleanText(#"Total below <table width="100%" border="0" cellp"#),
                       "Total below")
        XCTAssertEqual(LLMClassifier.cleanText("I <3 this"), "I <3 this")
    }

    // MARK: - Nothing to summarize

    func test_hasSummarizableBody() {
        XCTAssertFalse(LLMClassifier.hasSummarizableBody("Hi ,"))
        XCTAssertFalse(LLMClassifier.hasSummarizableBody("Thanks!"))
        XCTAssertFalse(LLMClassifier.hasSummarizableBody("   "))
        XCTAssertTrue(LLMClassifier.hasSummarizableBody("See you at 6pm"))
    }

    func test_summaryEchoesInstructions() {
        XCTAssertTrue(LLMClassifier.summaryEchoesInstructions("response format in json"))
        XCTAssertTrue(LLMClassifier.summaryEchoesInstructions("Reply with a JSON object"))
        XCTAssertTrue(LLMClassifier.summaryEchoesInstructions("Output format: one-line preview"))
        XCTAssertNil(LLMClassifier.cleanSummary(#"{"response format in json"}"#))
        XCTAssertFalse(LLMClassifier.summaryEchoesInstructions("API now returns JSON for every order"))
        XCTAssertFalse(LLMClassifier.summaryEchoesInstructions("Class tonight 8:30; arrive 10 min early"))
    }

    // MARK: - The prompts' worked examples

    /// The only figures a summary prompt may carry are its length budget. A
    /// worked example with a value in it ("Energy bill $142.60 due July 28") is
    /// a fact a model with nothing to report copies verbatim — and since 0.0.86
    /// the grounding check then drops it, so the message got no summary at all.
    func test_summaryPrompts_carryNoCopyableFigures() {
        let budget: Set<String> = ["8", "12", "15", "20"]
        for (name, prompt) in [("inline", LLMClassifier.summaryInstruction),
                               ("summary-only", LLMClassifier.summarySystem),
                               ("metadata", LLMClassifier.summaryRules)] {
            let stray = LLMClassifier.figures(in: prompt).subtracting(budget)
            XCTAssertTrue(stray.isEmpty, "the \(name) summary prompt states figures \(stray.sorted())")
        }
    }

    func test_summaryInstruction_keepsTheAnalysisFirewall() {
        let prompt = LLMClassifier.summaryInstruction
        XCTAssertTrue(prompt.contains("The summary describes what the MESSAGE SAYS — never your analysis of it."))
        XCTAssertTrue(prompt.contains(#"NOT "Mismatch; energy bill due <date>""#),
                      "the counter-example that teaches the firewall stays")
    }

    func test_aPlaceholderReturnedAsTheSummaryIsDropped() {
        XCTAssertNil(LLMClassifier.cleanSummary("Energy bill <amount> due <date>"))
        XCTAssertTrue(LLMClassifier.summaryEchoesInstructions("Class tonight <time>; arrive early"))
        XCTAssertFalse(LLMClassifier.summaryEchoesInstructions("Rate under 5% < last year's; renews Friday"))
    }

    // MARK: - Figures must come from the message

    private func msg(_ snippet: String, subject: String = "Receipt") -> LLMClassifier.Extracted {
        .init(from: "Shop <s@shop.example>", subject: subject, snippet: snippet)
    }

    func test_grounded_dropsTheCopiedPromptExample() {
        let receipt = msg("Mini PC 1 $699.99 Portable SSD 1 $109.99 TOTAL $879.07")
        XCTAssertNil(LLMClassifier.grounded("Order #045; $142.60 due July 28", in: receipt, context: nil))
    }

    func test_grounded_keepsFiguresTheMessageStates() {
        let receipt = msg("Mini PC 1 $699.99 TOTAL $1,879.07 picked up 10/05/2026",
                          subject: "Thank you - Ref. 045-WP-11360572")
        for summary in ["Ref 045-WP-11360572: Mini PC $699.99; total $1879.07",
                        "Total $1,879; picked up Oct 5",
                        "Mini PC and SSD purchased; receipt attached"] {
            XCTAssertEqual(LLMClassifier.grounded(summary, in: receipt, context: nil), summary)
        }
    }

    func test_grounded_admitsFiguresFromTheThreadItWasShown() {
        let reply = msg("Works for me, see you then", subject: "Re: dinner")
        XCTAssertNil(LLMClassifier.grounded("Dinner Friday 7pm confirmed", in: reply, context: nil))
        XCTAssertEqual(LLMClassifier.grounded("Dinner Friday 7pm confirmed", in: reply,
                                              context: "From: Ann\nDinner Friday at 7pm?"),
                       "Dinner Friday 7pm confirmed")
    }

    // MARK: - End to end through classify

    /// Votes ham with whatever inline summary it's given; counts summary-only calls.
    private final class FixedJudgeChat: LLMChatting, @unchecked Sendable {
        let inlineSummary: String
        private(set) var summaryOnlyCalls = 0
        init(inlineSummary: String) { self.inlineSummary = inlineSummary }
        var model: String { "test-model" }
        var service: String { "Test" }
        func chat(system: String, user: String, jsonFormat: Bool,
                  schema: [String: Any]?, timeout: TimeInterval) async throws -> String {
            let props = (schema?["properties"] as? [String: Any]) ?? [:]
            if props["spam"] != nil {
                return """
                {"spam": false, "confidence": 0.7, "reason": "personal note", \
                "kind": "personal", "summary": "\(inlineSummary)"}
                """
            }
            summaryOnlyCalls += 1
            return #"{"summary": "Karl says hello"}"#
        }
        func test() async throws -> Int { 1 }
    }

    private func classify(body: String, inlineSummary: String, id: String) async throws -> LLMActivity? {
        let log = LLMActivityLog()
        var c = LLMClassifier(client: FixedJudgeChat(inlineSummary: inlineSummary), log: log)
        c.mode = .previewOnly
        c.summaries = true
        let file = try write("""
        From: Karl <karl@karl.example>
        Subject: Demo
        Message-ID: <\(id)>
        Date: Mon, 5 Oct 2026 12:00:00 +0000

        \(body)
        """)
        _ = await c.classify(file: file)
        return log.byMessage[id]
    }

    func test_classify_storesNoSummaryForAnEmptyBody() async throws {
        let entry = try await classify(body: "Hi ,", inlineSummary: "Karl says hello about the demo", id: "hi@vireo.test")
        XCTAssertEqual(entry?.verdict, "ham", "the message is still judged and filed")
        XCTAssertNil(entry?.summary)
    }

    func test_classify_dropsAnInventedAmount() async throws {
        let entry = try await classify(body: "Thanks for shopping with us! Your items and total are below.",
                                       inlineSummary: "Order placed; $142.60 due July 28", id: "receipt@vireo.test")
        XCTAssertNil(entry?.summary)
    }

    func test_classify_keepsAGroundedSummary() async throws {
        let entry = try await classify(body: "Mini PC $699.99 and SSD $109.99; total $879.07, paid by Visa.",
                                       inlineSummary: "Mini PC and SSD; total $879.07", id: "real@vireo.test")
        XCTAssertEqual(entry?.summary, "Mini PC and SSD; total $879.07")
    }
}
