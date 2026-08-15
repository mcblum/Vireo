import XCTest
@testable import Vireo

/// The SQLite home for paid-for AI output (assist.sqlite): translations per
/// (message, language), the compose result cache, and style sketches. Temp
/// directories throughout — never the real support dir.
final class AssistStoreTests: XCTestCase {

    private var dir: URL!

    override func setUp() {
        super.setUp()
        dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("assist-store-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }
    override func tearDown() {
        try? FileManager.default.removeItem(at: dir)
        super.tearDown()
    }

    func testTranslationRoundTripAndReplace() {
        let store = AssistStore(directory: dir)
        XCTAssertNil(store.translation(messageID: "m1", language: "French"))
        store.saveTranslation(messageID: "m1", language: "French", text: "Bonjour.", engine: "ollama")
        let hit = store.translation(messageID: "m1", language: "French")
        XCTAssertEqual(hit?.text, "Bonjour.")
        XCTAssertEqual(hit?.engine, "ollama")
        // Same message, other language = its own row.
        XCTAssertNil(store.translation(messageID: "m1", language: "German"))
        // Re-translating replaces, never duplicates.
        store.saveTranslation(messageID: "m1", language: "French", text: "Salut.", engine: "claude")
        XCTAssertEqual(store.translation(messageID: "m1", language: "French")?.text, "Salut.")
    }

    func testLatestTranslationPrefersTheNewestLanguage() {
        let store = AssistStore(directory: dir)
        store.saveTranslation(messageID: "m1", language: "French", text: "Bonjour.", engine: "e")
        usleep(20_000)   // distinct `created` stamps
        store.saveTranslation(messageID: "m1", language: "Spanish", text: "Hola.", engine: "e")
        let latest = store.latestTranslation(messageID: "m1")
        XCTAssertEqual(latest?.language, "Spanish")
        XCTAssertEqual(latest?.text, "Hola.")
        XCTAssertNil(store.latestTranslation(messageID: "unknown"))
    }

    func testTranslationSurvivesReopen() {
        AssistStore(directory: dir)
            .saveTranslation(messageID: "m2", language: "Spanish", text: "Hola.", engine: "e")
        // A fresh connection (new instance, same file) still sees it.
        XCTAssertEqual(AssistStore(directory: dir)
            .translation(messageID: "m2", language: "Spanish")?.text, "Hola.")
    }

    func testResultCacheRoundTripAndCap() {
        let store = AssistStore(directory: dir)
        let key = AssistStore.cacheKey(system: "sys", user: "text", engine: "fake")
        XCTAssertNil(store.cachedResult(key: key))
        store.saveResult(key: key, verb: "Friendlier", output: "Warmer text.", engine: "fake")
        XCTAssertEqual(store.cachedResult(key: key)?.output, "Warmer text.")
        // Different input → different key → no false hit.
        let other = AssistStore.cacheKey(system: "sys", user: "other text", engine: "fake")
        XCTAssertNotEqual(key, other)
        XCTAssertNil(store.cachedResult(key: other))
    }

    func testResultCacheEvictsOldestPastCap() {
        let store = AssistStore(directory: dir)
        for i in 0...(AssistStore.resultCap + 10) {
            store.saveResult(key: "key-\(i)", verb: "v", output: "out-\(i)", engine: "e")
        }
        XCTAssertNil(store.cachedResult(key: "key-0"), "oldest rows should be evicted")
        XCTAssertNotNil(store.cachedResult(key: "key-\(AssistStore.resultCap + 10)"))
    }

    func testSketchRoundTripIsAddressCaseInsensitive() {
        let store = AssistStore(directory: dir)
        let sketch = WritingStyleSketch(greeting: "Hey <name>,", signoff: "Thanks,",
                                        traits: ["They keep emails brief"],
                                        sampleCount: 9, builtAt: Date())
        store.saveSketch(sketch, for: "Matt@Example.com")
        XCTAssertEqual(store.sketch(for: "matt@example.com")?.greeting, "Hey <name>,")
        XCTAssertEqual(store.allSketches().count, 1)
        store.deleteSketch(for: "MATT@example.com")
        XCTAssertNil(store.sketch(for: "matt@example.com"))
    }
}
