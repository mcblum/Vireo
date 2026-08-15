import SwiftUI
import XCTest
@testable import Vireo

/// Compose assist: prompt-building and output-hygiene pins, the engine's
/// phase machine against a fake chat client, the compose-engine config
/// fallbacks, and the range clamp Apply relies on. No model, no network —
/// the `LLMChatting` seam carries everything.
final class ComposeAssistTests: XCTestCase {

    // MARK: - Prompts

    private let context = ComposeAssistEngine.Context(
        senderName: "Matt", recipientName: "Priya", subject: "Q3 metrics")

    func testDraftPromptCarriesInstructionAsUserTurn() {
        let (system, user) = ComposeAssistEngine.prompts(
            for: .draft("ask to move the review"), text: "", context: context)
        XCTAssertEqual(user, "ask to move the review")
        XCTAssertTrue(system.contains("no subject line"))
        XCTAssertTrue(system.contains("Never write a placeholder like [Your Name]"))
    }

    func testRewritePromptCarriesInputAsUserTurn() {
        let (_, user) = ComposeAssistEngine.prompts(
            for: .firmer, text: "please maybe pay the invoice", context: context)
        XCTAssertEqual(user, "please maybe pay the invoice")
    }

    func testShorterPromptDemandsHalfTheWords() {
        let (system, _) = ComposeAssistEngine.prompts(for: .shorter, text: "x", context: context)
        XCTAssertTrue(system.contains("no more than half the input's word count"))
    }

    func testDraftPromptCarriesOriginalMessage() {
        var ctx = context
        ctx.original = "From: Priya\nSubject: Review\n\nCan you make Thursday at 3?"
        let (system, _) = ComposeAssistEngine.prompts(for: .draft("say I can't"), text: "", context: ctx)
        XCTAssertTrue(system.contains("responds to the email below"))
        XCTAssertTrue(system.contains("Can you make Thursday at 3?"))
        XCTAssertTrue(system.contains("do not repeat or quote it"))
    }

    func testRewriteAlsoSeesOriginal() {
        var ctx = context
        ctx.original = "From: Priya\n\nthe original"
        let (system, _) = ComposeAssistEngine.prompts(for: .friendlier, text: "x", context: ctx)
        XCTAssertTrue(system.contains("the original"))
    }

    func testOriginalIsTruncatedAtCap() {
        var ctx = context
        ctx.original = String(repeating: "a", count: ComposeAssistEngine.originalContextCap + 500)
        let (system, _) = ComposeAssistEngine.prompts(for: .draft("x"), text: "", context: ctx)
        XCTAssertTrue(system.contains("[… truncated]"))
        XCTAssertFalse(system.contains(String(repeating: "a", count: ComposeAssistEngine.originalContextCap + 1)))
    }

    func testDraftSoFarOnlyRidesTheDraftVerb() {
        var ctx = context
        ctx.draftSoFar = "Already wrote this opener."
        let (draftSystem, _) = ComposeAssistEngine.prompts(for: .draft("finish it"), text: "", context: ctx)
        XCTAssertTrue(draftSystem.contains("Already wrote this opener."))
        let (rewriteSystem, _) = ComposeAssistEngine.prompts(for: .shorter, text: "x", context: ctx)
        XCTAssertFalse(rewriteSystem.contains("Already wrote this opener."))
    }

    func testTranslatePromptNamesLanguage() {
        let (system, user) = ComposeAssistEngine.prompts(
            for: .translate("Japanese"), text: "See you Thursday.", context: context)
        XCTAssertTrue(system.contains("Translate the user's text into Japanese"))
        XCTAssertEqual(user, "See you Thursday.")
        XCTAssertTrue(ComposeAssistEngine.Verb.translate("Japanese").replacesInput)
    }

    func testStyleSketchColorsWritingVerbsButNeverProofreadOrTranslate() {
        var ctx = context
        ctx.styleSketch = "They keep emails brief; sentences are short and direct"
        for verb: ComposeAssistEngine.Verb in [.draft("x"), .friendlier, .firmer, .shorter, .custom("x")] {
            let (system, _) = ComposeAssistEngine.prompts(for: verb, text: "x", context: ctx)
            XCTAssertTrue(system.contains("personal writing style"), "\(verb.label) should style")
        }
        for verb: ComposeAssistEngine.Verb in [.proofread, .translate("French")] {
            let (system, _) = ComposeAssistEngine.prompts(for: verb, text: "x", context: ctx)
            XCTAssertFalse(system.contains("personal writing style"), "\(verb.label) must not style")
        }
    }

    func testTruncatePrefersLineBoundary() {
        let text = String(repeating: "line one\n", count: 400)   // 3,600 chars
        let cut = ComposeAssistEngine.truncate(text, to: 1000)
        XCTAssertTrue(cut.hasSuffix("[… truncated]"))
        XCTAssertTrue(cut.count <= 1000 + 20)
        // Short input passes through untouched.
        XCTAssertEqual(ComposeAssistEngine.truncate("short", to: 1000), "short")
    }

    func testPromptNamesSenderWhenKnown() {
        let (system, _) = ComposeAssistEngine.prompts(for: .friendlier, text: "x", context: context)
        XCTAssertTrue(system.contains("they are Matt"))
        // And stays silent when the composer can't resolve one.
        let (bare, _) = ComposeAssistEngine.prompts(for: .friendlier, text: "x", context: .init())
        XCTAssertFalse(bare.contains("they are"))
    }

    func testProofreadPromptCallsOutHomophones() {
        let (system, _) = ComposeAssistEngine.prompts(for: .proofread, text: "x", context: context)
        XCTAssertTrue(system.contains("their/they're/there"))
        XCTAssertTrue(system.contains("change nothing else"))
    }

    func testCustomPromptEmbedsInstruction() {
        let (system, user) = ComposeAssistEngine.prompts(
            for: .custom("make it rhyme"), text: "the text", context: context)
        XCTAssertTrue(system.contains("Instruction: make it rhyme"))
        XCTAssertEqual(user, "the text")
    }

    func testContextRidesInSystemPrompt() {
        let (system, _) = ComposeAssistEngine.prompts(for: .friendlier, text: "x", context: context)
        XCTAssertTrue(system.contains("they are Matt"))
        XCTAssertTrue(system.contains("addressed to Priya"))
        XCTAssertTrue(system.contains("subject is: Q3 metrics"))
    }

    func testEmptyContextAddsNoIdentityClauses() {
        let (system, _) = ComposeAssistEngine.prompts(
            for: .friendlier, text: "x", context: .init())
        XCTAssertFalse(system.contains("they are "))
        XCTAssertFalse(system.contains("addressed to"))
        XCTAssertFalse(system.contains("subject is:"))
        // The no-sign-off rule holds regardless of context.
        XCTAssertTrue(system.contains("signature block"))
    }

    func testVerbLabelsAndReplaceSemantics() {
        XCTAssertEqual(ComposeAssistEngine.Verb.draft("x").label, "Draft")
        XCTAssertEqual(ComposeAssistEngine.Verb.custom("x").label, "Rewrite")
        XCTAssertFalse(ComposeAssistEngine.Verb.draft("x").replacesInput)
        for verb: ComposeAssistEngine.Verb in [.friendlier, .firmer, .shorter, .proofread, .custom("x")] {
            XCTAssertTrue(verb.replacesInput, "\(verb.label) should replace its input")
        }
    }

    // MARK: - Sanitizer

    func testSanitizeStripsWrappingCodeFence() {
        XCTAssertEqual(ComposeAssistEngine.sanitize("```\nHello there.\n```"), "Hello there.")
        XCTAssertEqual(ComposeAssistEngine.sanitize("```text\nHello there.\n```"), "Hello there.")
    }

    func testSanitizeDropsLeadingSubjectLine() {
        XCTAssertEqual(ComposeAssistEngine.sanitize("Subject: Meeting moved\n\nSee you Friday."),
                       "See you Friday.")
        XCTAssertEqual(ComposeAssistEngine.sanitize("subject: hi\nBody line."), "Body line.")
    }

    func testSanitizeRemovesPlaceholderOnlyLines() {
        XCTAssertEqual(ComposeAssistEngine.sanitize("Thanks for your patience.\n\n[Your Name]"),
                       "Thanks for your patience.")
        // Brackets INSIDE a content line survive.
        XCTAssertEqual(ComposeAssistEngine.sanitize("The ticket [VIR-12] is fixed."),
                       "The ticket [VIR-12] is fixed.")
    }

    func testSanitizeCollapsesRunawayBlankLines() {
        XCTAssertEqual(ComposeAssistEngine.sanitize("One.\n\n\n\nTwo."), "One.\n\nTwo.")
    }

    func testSanitizeLeavesCleanTextAlone() {
        let clean = "Hi Dana,\n\nFollowing up on the March invoice.\n\nThanks."
        XCTAssertEqual(ComposeAssistEngine.sanitize(clean), clean)
    }

    func testSanitizeSubjectMidTextSurvives() {
        let text = "First line.\nSubject: this is body content, not a header."
        XCTAssertEqual(ComposeAssistEngine.sanitize(text), text)
    }

    // MARK: - Engine phases (fake client)

    private struct FakeChat: LLMChatting {
        var reply: Result<String, Error>
        var model: String { "fake-model" }
        var service: String { "fake-service" }
        func chat(system: String, user: String, jsonFormat: Bool,
                  schema: [String: Any]?, timeout: TimeInterval) async throws -> String {
            try reply.get()
        }
        func test() async throws -> Int { 1 }
    }

    private func configuredLLM() -> LLMConfig {
        var c = LLMConfig()
        c.enabled = true
        c.baseURL = "http://ollama.test:11434"
        return c
    }

    /// Engines in tests get a sandboxed AssistStore — the default store would
    /// open (and cache into) the real support directory.
    private var tempStoreDirs: [URL] = []
    @MainActor
    private func makeEngine() -> ComposeAssistEngine {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("assist-test-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        tempStoreDirs.append(dir)
        return ComposeAssistEngine(store: AssistStore(directory: dir))
    }
    override func tearDown() {
        for dir in tempStoreDirs { try? FileManager.default.removeItem(at: dir) }
        tempStoreDirs = []
        super.tearDown()
    }

    @MainActor
    private func settle(_ engine: ComposeAssistEngine,
                        until done: @escaping (ComposeAssistEngine.Phase) -> Bool) async throws {
        let deadline = Date().addingTimeInterval(5)
        while !done(engine.phase) {
            guard Date() < deadline else {
                XCTFail("engine never settled; phase = \(engine.phase)"); return
            }
            try await Task.sleep(nanoseconds: 5_000_000)
        }
    }

    @MainActor
    func testRunPublishesSanitizedProposal() async throws {
        let engine = makeEngine()
        engine.makeClient = { _ in FakeChat(reply: .success("```\nBetter text.\n```")) }
        engine.run(.firmer, on: "meh text", context: .init(), config: configuredLLM())
        try await settle(engine) { if case .proposal = $0 { return true }; return false }
        guard case .proposal(let p) = engine.phase else { return XCTFail() }
        XCTAssertEqual(p.text, "Better text.")
        XCTAssertEqual(p.verbLabel, "Firmer")
        XCTAssertTrue(p.replacesInput)
        XCTAssertEqual(p.engine, "fake-service")
    }

    /// A chat client that counts its calls — the cache test's witness.
    private final class CallCounter: @unchecked Sendable { var calls = 0 }
    private struct CountingChat: LLMChatting {
        let counter: CallCounter
        var model: String { "fake-model" }
        var service: String { "fake-service" }
        func chat(system: String, user: String, jsonFormat: Bool,
                  schema: [String: Any]?, timeout: TimeInterval) async throws -> String {
            counter.calls += 1
            return "Polished text."
        }
        func test() async throws -> Int { 1 }
    }

    @MainActor
    func testIdenticalRunIsServedFromCacheWithoutASecondCall() async throws {
        let engine = makeEngine()
        let counter = CallCounter()
        engine.makeClient = { _ in CountingChat(counter: counter) }
        engine.run(.friendlier, on: "same input", context: .init(), config: configuredLLM())
        try await settle(engine) { if case .proposal = $0 { return true }; return false }
        engine.clear()
        // The identical request again: the cache answers synchronously —
        // no settling, no second model call, latency 0 (the band's "cached").
        engine.run(.friendlier, on: "same input", context: .init(), config: configuredLLM())
        guard case .proposal(let p) = engine.phase else {
            return XCTFail("cache hit should propose instantly; phase = \(engine.phase)")
        }
        XCTAssertEqual(p.text, "Polished text.")
        XCTAssertEqual(p.latencyMs, 0)
        XCTAssertEqual(counter.calls, 1)
        // A different input misses (and would call again).
        engine.clear()
        engine.run(.friendlier, on: "different input", context: .init(), config: configuredLLM())
        try await settle(engine) { if case .proposal = $0 { return true }; return false }
        XCTAssertEqual(counter.calls, 2)
    }

    @MainActor
    func testTranslateVerbRidesItsOwnClientSeam() async throws {
        let engine = makeEngine()
        engine.makeClient = { _ in FakeChat(reply: .failure(LLMAbstainError(why: "wrong seam", detail: ""))) }
        engine.makeTranslateClient = { _ in FakeChat(reply: .success("Texte traduit.")) }
        engine.run(.translate("French"), on: "The text.", context: .init(), config: configuredLLM())
        try await settle(engine) { if case .proposal = $0 { return true }; return false }
        guard case .proposal(let p) = engine.phase else { return XCTFail() }
        XCTAssertEqual(p.text, "Texte traduit.")
    }

    @MainActor
    func testAbstainBecomesFailedWithWhy() async throws {
        let engine = makeEngine()
        engine.makeClient = { _ in
            FakeChat(reply: .failure(LLMAbstainError(why: "content guardrail", detail: "nope")))
        }
        engine.run(.proofread, on: "text", context: .init(), config: configuredLLM())
        try await settle(engine) { if case .failed = $0 { return true }; return false }
        guard case .failed(let why) = engine.phase else { return XCTFail() }
        XCTAssertTrue(why.contains("content guardrail"))
    }

    @MainActor
    func testEmptyModelOutputFails() async throws {
        let engine = makeEngine()
        engine.makeClient = { _ in FakeChat(reply: .success("   \n```\n```\n")) }
        engine.run(.shorter, on: "text", context: .init(), config: configuredLLM())
        try await settle(engine) { if case .failed = $0 { return true }; return false }
    }

    @MainActor
    func testUnconfiguredRunFailsWithoutCallingClient() async throws {
        let engine = makeEngine()
        engine.makeClient = { _ in
            XCTFail("client must not be built when unconfigured")
            return FakeChat(reply: .success("x"))
        }
        engine.run(.firmer, on: "text", context: .init(), config: LLMConfig())
        guard case .failed = engine.phase else { return XCTFail("expected .failed") }
    }

    @MainActor
    func testClearReturnsToIdle() async throws {
        let engine = makeEngine()
        engine.makeClient = { _ in FakeChat(reply: .success("fine")) }
        engine.run(.firmer, on: "x", context: .init(), config: configuredLLM())
        try await settle(engine) { if case .proposal = $0 { return true }; return false }
        engine.clear()
        XCTAssertEqual(engine.phase, .idle)
    }

    // MARK: - Compose engine config

    func testComposeDefaultsFollowAssistant() {
        var c = configuredLLM()
        c.model = "qwen2.5:7b-instruct"
        XCTAssertEqual(c.effectiveComposeBackend, .api)
        XCTAssertEqual(c.effectiveComposeModel, "qwen2.5:7b-instruct")
        let client = c.makeComposeClient() as? LLMClient
        XCTAssertEqual(client?.model, "qwen2.5:7b-instruct")
    }

    func testComposeModelOverrideRoutesTheAPIClient() {
        var c = configuredLLM()
        c.model = "small"
        c.composeModel = "big"
        let client = c.makeComposeClient() as? LLMClient
        XCTAssertEqual(client?.model, "big")
        // The assistant's own client is untouched by the compose override.
        XCTAssertEqual((c.makeClient() as? LLMClient)?.model, "small")
    }

    func testComposeAPIOverrideWithoutURLStaysDormant() {
        var c = LLMConfig()
        c.enabled = true
        c.backend = .appleIntelligence     // assistant itself is configured…
        c.composeBackend = .api            // …but compose points at a URL-less API
        XCTAssertTrue(c.isConfigured)
        XCTAssertFalse(c.isComposeConfigured)
    }

    func testComposeGateFollowsAssistantGate() {
        XCTAssertFalse(LLMConfig().isComposeConfigured)      // disabled = dormant
        XCTAssertTrue(configuredLLM().isComposeConfigured)   // api + URL = live
    }

    func testLegacyConfigDecodesWithoutComposeKeys() throws {
        let json = #"{"enabled":true,"baseURL":"http://x","model":"m"}"#
        let c = try JSONDecoder().decode(LLMConfig.self, from: Data(json.utf8))
        XCTAssertNil(c.composeBackend)
        XCTAssertEqual(c.composeModel, "")
        XCTAssertEqual(c.effectiveComposeBackend, .api)
    }

    func testComposeKeysRoundTrip() throws {
        var c = configuredLLM()
        c.composeBackend = .appleIntelligence
        c.composeModel = "big"
        let data = try JSONEncoder().encode(c)
        let back = try JSONDecoder().decode(LLMConfig.self, from: data)
        XCTAssertEqual(back.composeBackend, .appleIntelligence)
        XCTAssertEqual(back.composeModel, "big")
    }

    // MARK: - Range clamp (what Apply trusts)

    func testClampInsideStorageIsUntouched() {
        XCTAssertEqual(RichTextController.clamped(NSRange(location: 3, length: 4), toLength: 10),
                       NSRange(location: 3, length: 4))
    }

    func testClampPinsRunawayRange() {
        XCTAssertEqual(RichTextController.clamped(NSRange(location: 8, length: 10), toLength: 10),
                       NSRange(location: 8, length: 2))
        XCTAssertEqual(RichTextController.clamped(NSRange(location: 25, length: 5), toLength: 10),
                       NSRange(location: 10, length: 0))
        XCTAssertEqual(RichTextController.clamped(NSRange(location: -2, length: 5), toLength: 10),
                       NSRange(location: 0, length: 5))
    }

    func testClampOnEmptyStorage() {
        XCTAssertEqual(RichTextController.clamped(NSRange(location: 5, length: 5), toLength: 0),
                       NSRange(location: 0, length: 0))
    }

    // MARK: - Rewrite target (selection, else the WHOLE draft — owner ruling 2026-08-15)

    /// A live editor via the hosting-view pattern (RichTextViewSizingTests'
    /// precedent) — `rewriteTargetRange` reads the real selection.
    @MainActor
    private func makeEditor(text: String) throws -> (host: NSHostingView<RichTextView>,
                                                     controller: RichTextController,
                                                     tv: NSTextView) {
        let controller = RichTextController()
        let host = NSHostingView(rootView: RichTextView(controller: controller))
        host.frame = NSRect(x: 0, y: 0, width: 480, height: 320)
        host.layoutSubtreeIfNeeded()
        let tv = try XCTUnwrap(controller.textView, "makeNSView should wire controller.textView")
        tv.string = text
        return (host, controller, tv)
    }

    @MainActor
    func testRewriteTargetUsesSelectionWhenPresent() throws {
        let (host, controller, tv) = try makeEditor(text: "one two three")
        _ = host
        tv.setSelectedRange(NSRange(location: 4, length: 3))   // "two"
        XCTAssertEqual(controller.rewriteTargetRange(), NSRange(location: 4, length: 3))
    }

    @MainActor
    func testRewriteTargetIsWholeDraftWithoutSelection() throws {
        let text = "first paragraph\n\nsecond paragraph"
        let (host, controller, tv) = try makeEditor(text: text)
        _ = host
        // Caret parked mid-first-paragraph — the old convention returned just
        // that paragraph; the target is now the entire draft.
        tv.setSelectedRange(NSRange(location: 3, length: 0))
        XCTAssertEqual(controller.rewriteTargetRange(),
                       NSRange(location: 0, length: (text as NSString).length))
    }
}
