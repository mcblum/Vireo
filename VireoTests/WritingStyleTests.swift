import XCTest
@testable import Vireo

/// Pins the deterministic sent-mail style analyzer (WritingStyle.swift) —
/// quote/signature stripping, greeting/sign-off habit detection, trait
/// measurement, and the sketch line prompts consume. Pure fixtures, no
/// notmuch, nothing leaves the process.
final class WritingStyleTests: XCTestCase {

    // MARK: - Own-words stripping

    func testOwnWordsDropsQuotesAttributionAndSignature() {
        let body = """
        Sounds good, see you then!

        On Aug 12, 2026, at 9:04 AM, Priya Shah wrote:
        > Can we move the review?
        > It conflicts with standup.
        """
        XCTAssertEqual(WritingStyleAnalyzer.ownWords(body), "Sounds good, see you then!")
    }

    func testOwnWordsCutsAtSignatureDelimiter() {
        let body = "The real text.\n-- \nMatt Blum\nSent from Vireo"
        XCTAssertEqual(WritingStyleAnalyzer.ownWords(body), "The real text.")
    }

    func testOwnWordsCutsForwardedBlocks() {
        let body = "FYI below.\n\nBegin forwarded message:\nFrom: someone"
        XCTAssertEqual(WritingStyleAnalyzer.ownWords(body), "FYI below.")
    }

    // MARK: - Habit detection

    func testGreetingFormReplacesNameWithPlaceholder() {
        XCTAssertEqual(WritingStyleAnalyzer.greetingForm("Hey Priya,\nbody"), "Hey <name>,")
        XCTAssertEqual(WritingStyleAnalyzer.greetingForm("Hi Sam!\nbody"), "Hi <name>!")
        XCTAssertEqual(WritingStyleAnalyzer.greetingForm("Good morning Jordan,\nbody"),
                       "Good morning <name>,")
        XCTAssertNil(WritingStyleAnalyzer.greetingForm("Attached is the report.\n…"))
    }

    func testSignoffFormFindsConventionalClosers() {
        XCTAssertEqual(WritingStyleAnalyzer.signoffForm("body\n\nThanks,\nMatt"), "Thanks,")
        XCTAssertEqual(WritingStyleAnalyzer.signoffForm("body\n\nCheers!"), "Cheers!")
        XCTAssertNil(WritingStyleAnalyzer.signoffForm("I will send it tomorrow."))
    }

    func testDominantFormNeedsARealHabit() {
        XCTAssertEqual(WritingStyleAnalyzer.dominantForm(["Hey <name>,", "Hey <name>,", "Hi <name>,"]),
                       "Hey <name>,")
        // One-off appearances are noise, not habit.
        XCTAssertNil(WritingStyleAnalyzer.dominantForm(["Hey <name>,"]))
        XCTAssertNil(WritingStyleAnalyzer.dominantForm([]))
    }

    // MARK: - End-to-end sketch

    private func sentFixture(count: Int) -> [String] {
        (0..<count).map { i in
            """
            Hey Sam,

            Sounds good — I'll take a look and send it over. Can't make Thursday, \
            but Friday works. Let me know what fits (message \(i)).

            Thanks,
            Matt
            """
        }
    }

    func testSketchFromConsistentMailFindsTheVoice() throws {
        let sketch = try XCTUnwrap(WritingStyleAnalyzer.sketch(fromBodies: sentFixture(count: 8)))
        XCTAssertEqual(sketch.greeting, "Hey <name>,")
        XCTAssertEqual(sketch.signoff, "Thanks,")
        XCTAssertTrue(sketch.traits.contains { $0.contains("brief") })
        XCTAssertTrue(sketch.traits.contains { $0.contains("contractions freely") })
        XCTAssertEqual(sketch.sampleCount, 8)
        XCTAssertTrue(sketch.line.contains("Hey <name>,"))
    }

    func testSketchRefusesThinEvidence() {
        XCTAssertNil(WritingStyleAnalyzer.sketch(fromBodies: sentFixture(count: 3)))
        XCTAssertNil(WritingStyleAnalyzer.sketch(fromBodies: []))
        // Bodies that strip to nothing (all quotes) don't count as samples.
        let allQuoted = Array(repeating: "> quoted\n> more quoted", count: 10)
        XCTAssertNil(WritingStyleAnalyzer.sketch(fromBodies: allQuoted))
    }

    // MARK: - Translation input (the CSS-soup regression)

    /// Marketing HTML fed to translation must arrive as READABLE TEXT — the
    /// first build used a crude tag-stripper that kept `<style>` contents, so
    /// the model's window filled with CSS before the first real sentence
    /// (owner report 2026-08-15).
    func testTranslationInputDropsStyleBlockContents() {
        let html = """
        <html><head><style>*{box-sizing:border-box}body{margin:0;padding:0}\
        .desktop_hide{mso-hide:all;display:none}</style></head>\
        <body><div>Dear LCS Family,</div><div>Staffing news follows.</div></body></html>
        """
        let input = MessageTranslationEngine.plainInput(body: html, isHTML: true)
        XCTAssertTrue(input.contains("Dear LCS Family,"))
        XCTAssertTrue(input.contains("Staffing news follows."))
        XCTAssertFalse(input.contains("box-sizing"), "style-block contents must never reach the model")
        XCTAssertFalse(input.contains("desktop_hide"))
        // Plain text passes through untouched.
        XCTAssertEqual(MessageTranslationEngine.plainInput(body: "plain words", isHTML: false),
                       "plain words")
    }

    // MARK: - Inline anchoring (the text swap)

    @MainActor
    private func translationEngineWithStored() throws -> (dir: URL, engine: MessageTranslationEngine) {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("translate-test-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        AssistStore(directory: dir).saveTranslation(messageID: "m3", language: "Spanish",
                                                    text: "Estimada familia:", engine: "ollama")
        return (dir, MessageTranslationEngine(store: AssistStore(directory: dir)))
    }

    /// The thread scenario from the owner's question: message #3 was
    /// translated earlier; showing the whole thread must render #3 swapped —
    /// no re-translation, no manual step — and untouched messages untouched.
    @MainActor
    func testStoredTranslationAutoShowsInline() throws {
        let (dir, engine) = try translationEngineWithStored()
        defer { try? FileManager.default.removeItem(at: dir) }
        let t = try XCTUnwrap(engine.displayTranslation(for: "m3"))
        XCTAssertEqual(t.text, "Estimada familia:")
        XCTAssertTrue(t.cached)
        XCTAssertNil(engine.displayTranslation(for: "m1"), "untouched messages keep their body")
        guard case .shown(let language, _, _)? = engine.stripModel(for: "m3") else {
            return XCTFail("swapped block should carry the Show-original strip")
        }
        XCTAssertEqual(language, "Spanish")
        XCTAssertNil(engine.stripModel(for: "m1"))
    }

    @MainActor
    func testRevertRestoresOriginalButKeepsTheWayBack() throws {
        let (dir, engine) = try translationEngineWithStored()
        defer { try? FileManager.default.removeItem(at: dir) }
        engine.revert("m3")
        XCTAssertNil(engine.displayTranslation(for: "m3"), "revert shows the original body")
        guard case .available(let language, let show)? = engine.stripModel(for: "m3") else {
            return XCTFail("a reverted translation must keep its Show-translation strip")
        }
        XCTAssertEqual(language, "Spanish")
        show()
        XCTAssertNotNil(engine.displayTranslation(for: "m3"), "Show swaps the translation back in")
    }

    func testSwappedHTMLEscapesAndPreservesBreaks() {
        let html = MessageTranslationEngine.swappedHTML("Hola <familia> & amigos.\n\nSaludos.")
        XCTAssertTrue(html.contains("&lt;familia&gt; &amp; amigos."))
        XCTAssertTrue(html.contains("white-space:pre-wrap"))
        XCTAssertFalse(html.contains("<familia>"))
    }

    // MARK: - Sketch line + rebuild policy

    func testModelLineWinsOverDeterministicFields() {
        var sketch = WritingStyleSketch(greeting: "Hey <name>,", signoff: "Thanks,",
                                        traits: ["ignored"], sampleCount: 8, builtAt: Date())
        sketch.modelLine = "Opens casually, closes with Thanks, writes in short bursts."
        XCTAssertEqual(sketch.line, "Opens casually, closes with Thanks, writes in short bursts.")
    }

    func testNeedsRebuildPolicy() {
        let now = Date()
        let fresh = WritingStyleSketch(greeting: nil, signoff: nil, traits: [],
                                       sampleCount: 8, builtAt: now, source: "local")
        XCTAssertTrue(WritingStyleEngine.needsRebuild(nil, desiredSource: "local", now: now))
        XCTAssertFalse(WritingStyleEngine.needsRebuild(fresh, desiredSource: "local", now: now))
        // The Settings choice changed — a local sketch can't stand in for a
        // model-built one (or vice versa).
        XCTAssertTrue(WritingStyleEngine.needsRebuild(fresh, desiredSource: UUID().uuidString, now: now))
        // A month old = stale.
        var old = fresh
        old.builtAt = now.addingTimeInterval(-WritingStyleEngine.refreshAfter - 1)
        XCTAssertTrue(WritingStyleEngine.needsRebuild(old, desiredSource: "local", now: now))
    }

    // MARK: - Store round-trip (engine over a sandboxed AssistStore)

    /// The legacy-JSON import path reads BundledTools.supportDirectory —
    /// point it at a sandbox so tests can never touch (or delete) real files.
    @MainActor
    private func withSandboxedEngine(_ body: (URL, WritingStyleEngine) throws -> Void) throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("style-test-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let previousOverride = BundledTools.supportDirectoryOverride
        BundledTools.supportDirectoryOverride = dir
        defer {
            BundledTools.supportDirectoryOverride = previousOverride
            try? FileManager.default.removeItem(at: dir)
        }
        let engine = WritingStyleEngine(notmuch: FakeNotmuchIndex(),
                                        store: AssistStore(directory: dir))
        try body(dir, engine)
    }

    @MainActor
    func testSketchLineReadsStoreBackedSketches() throws {
        try withSandboxedEngine { dir, engine in
            let sketch = WritingStyleSketch(greeting: "Hey <name>,", signoff: "Thanks,",
                                            traits: ["They keep emails brief"],
                                            sampleCount: 12, builtAt: Date())
            AssistStore(directory: dir).saveSketch(sketch, for: "matt@example.com")
            let line = try XCTUnwrap(engine.sketchLine(for: "Matt@Example.com"))
            XCTAssertTrue(line.contains("Hey <name>,"))
            XCTAssertTrue(line.contains("brief"))
            XCTAssertNil(engine.sketchLine(for: "other@example.com"))
        }
    }

    @MainActor
    func testLegacyJSONCacheImportsIntoStoreOnce() throws {
        try withSandboxedEngine { dir, engine in
            let sketch = WritingStyleSketch(greeting: "Hi <name>,", signoff: nil,
                                            traits: [], sampleCount: 6, builtAt: Date())
            let json = dir.appendingPathComponent("writing-style.json")
            try JSONEncoder().encode(["old@example.com": sketch]).write(to: json)
            XCTAssertNotNil(engine.sketchLine(for: "old@example.com"))
            XCTAssertFalse(FileManager.default.fileExists(atPath: json.path),
                           "legacy cache should be consumed")
        }
    }

    @MainActor
    func testStyleLearningOffSilencesSketchLine() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("style-test-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let previousOverride = BundledTools.supportDirectoryOverride
        BundledTools.supportDirectoryOverride = dir
        defer {
            BundledTools.supportDirectoryOverride = previousOverride
            try? FileManager.default.removeItem(at: dir)
        }
        let store = AssistStore(directory: dir)
        store.saveSketch(WritingStyleSketch(greeting: "Hey <name>,", signoff: nil, traits: [],
                                            sampleCount: 8, builtAt: Date()),
                         for: "matt@example.com")
        var off = LLMConfig()
        off.styleLearning = false
        let engine = WritingStyleEngine(notmuch: FakeNotmuchIndex(), store: store,
                                        config: { off })
        XCTAssertNil(engine.sketchLine(for: "matt@example.com"),
                     "the master switch must silence the sketch even when one is stored")
    }

    // MARK: - Translation prompts (reader side)

    func testTranslationPromptNamesLanguageAndCapsInput() {
        let (system, user) = MessageTranslationEngine.prompts(
            language: "German", text: String(repeating: "text ", count: 5_000))
        XCTAssertTrue(system.contains("into German"))
        XCTAssertTrue(system.contains("ONLY the translation"))
        XCTAssertTrue(user.hasSuffix("[… truncated]"))
        XCTAssertLessThanOrEqual(user.count, MessageTranslationEngine.inputCap + 20)
    }
}
