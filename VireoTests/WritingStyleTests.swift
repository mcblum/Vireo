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

    // MARK: - Cache round-trip (engine, temp dir, no notmuch call)

    @MainActor
    func testSketchLineReadsCachedSketchesFromDisk() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("style-test-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let sketch = WritingStyleSketch(greeting: "Hey <name>,", signoff: "Thanks,",
                                        traits: ["They keep emails brief"],
                                        sampleCount: 12, builtAt: Date())
        let data = try JSONEncoder().encode(["matt@example.com": sketch])
        try data.write(to: dir.appendingPathComponent("writing-style.json"))

        let engine = WritingStyleEngine(notmuch: NotmuchClient(), directory: dir)
        let line = try XCTUnwrap(engine.sketchLine(for: "Matt@Example.com"))
        XCTAssertTrue(line.contains("Hey <name>,"))
        XCTAssertTrue(line.contains("brief"))
        XCTAssertNil(engine.sketchLine(for: "other@example.com"))
    }
}
