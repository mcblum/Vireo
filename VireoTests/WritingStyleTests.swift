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

    // MARK: - HTML flattening (sent mail is usually multipart/HTML)

    func testFlattenHTMLKeepsWordsDropsTags() {
        let html = "<div>Hey Sam,</div><div>Can&#39;t make it &amp; sorry.</div>"
        let flat = WritingStyleEngine.flattenHTML(html)
        XCTAssertTrue(flat.contains("Hey Sam,"))
        XCTAssertTrue(flat.contains("Can't make it & sorry."))
        XCTAssertFalse(flat.contains("<div>"))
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
        let engine = WritingStyleEngine(notmuch: NotmuchClient(),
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
        let engine = WritingStyleEngine(notmuch: NotmuchClient(), store: store,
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
