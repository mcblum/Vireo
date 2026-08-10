import XCTest
@testable import Vireo

/// The 0.0.64 snippet-store move: SQLite rows (WAL, message-id keyed)
/// replaced snippets.json. The JSON store grew to ~10MB and its whole-file
/// decode + heal ran ON THE MAIN THREAD at launch (~9s of the 2026-08-08
/// launch stall), with every debounced persist re-encoding the entire store
/// on the main actor. What these pin:
///  - write-once survives the storage change, at the DB level too
///    (INSERT OR IGNORE — the first snippet is the right one forever),
///  - rows persist across store instances ("relaunches"),
///  - the one-time legacy import heals poisoned entries (the 0.0.62 rule,
///    `SnippetStore.healed`) and retires snippets.json so it can't re-import,
///  - the prewarm announces loaded rows via `revision` so early blank
///    previews refill.
@MainActor
final class SnippetStoreSQLiteTests: XCTestCase {

    private var tempSupport: URL!

    override func setUpWithError() throws {
        let id = UUID().uuidString
        tempSupport = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("vireo-snipdb-\(id)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempSupport, withIntermediateDirectories: true)
        BundledTools.supportDirectoryOverride = tempSupport
    }

    override func tearDownWithError() throws {
        BundledTools.supportDirectoryOverride = nil
        if let tempSupport { try? FileManager.default.removeItem(at: tempSupport) }
    }

    private func makeStore() -> SnippetStore { SnippetStore(notmuch: NotmuchClient()) }

    /// Poll until `condition` holds (async work like the HTML flatten lands
    /// on its own schedule) — bounded so a regression fails, never hangs.
    private func waitUntil(_ what: String, timeout: TimeInterval = 5,
                           _ condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() {
            if Date() > deadline { XCTFail("timed out waiting for \(what)"); return }
            try await Task.sleep(for: .milliseconds(50))
        }
    }

    func test_note_isWriteOnce_andPersistsAcrossReload() async throws {
        let store = makeStore()
        await store.prewarmTask?.value

        store.note(messageID: "m1", body: "first body", isHTML: false)
        store.note(messageID: "m1", body: "second body", isHTML: false)
        XCTAssertEqual(store.snippet(for: "m1"), "first body", "write-once in the cache")

        await store.flushPendingWrites()
        let reloaded = makeStore()
        await reloaded.prewarmTask?.value
        XCTAssertEqual(reloaded.snippet(for: "m1"), "first body",
                       "rows persist across store instances")
    }

    func test_htmlNote_isFlattenedBeforeStoring() async throws {
        let store = makeStore()
        await store.prewarmTask?.value

        store.note(messageID: "m2",
                   body: "<html><body><p>Hello <b>there</b></p></body></html>",
                   isHTML: true)
        try await waitUntil("the off-main flatten to land") { store.snippet(for: "m2") != nil }
        let flat = try XCTUnwrap(store.snippet(for: "m2"))
        XCTAssertFalse(flat.contains("<"), "HTML bodies are flattened, never stored raw")
        XCTAssertTrue(flat.contains("Hello"), "the text itself survives the flatten")
    }

    func test_legacyJSONImport_heals_andRetiresTheFile() async throws {
        // A pre-0.0.64 store on disk, poison included, BEFORE the store exists.
        let legacy = tempSupport.appendingPathComponent("snippets.json")
        let entries = ["good": "a plain snippet",
                       "bad": "<!DOCTYPE html><html><body>poison"]
        try JSONEncoder().encode(entries).write(to: legacy)

        let store = makeStore()
        await store.prewarmTask?.value

        XCTAssertEqual(store.snippet(for: "good"), "a plain snippet",
                       "legacy entries migrate into the DB")
        XCTAssertNil(store.snippet(for: "bad"),
                     "poisoned entries are dropped at import (the 0.0.62 heal)")
        XCTAssertFalse(FileManager.default.fileExists(atPath: legacy.path),
                       "the JSON store is retired after import")
        XCTAssertTrue(FileManager.default.fileExists(atPath: legacy.path + ".imported"),
                      "…renamed, not destroyed — one version of rollback insurance")

        // A second "launch" must not re-import or lose anything.
        let again = makeStore()
        await again.prewarmTask?.value
        XCTAssertEqual(again.snippet(for: "good"), "a plain snippet")
        XCTAssertNil(again.snippet(for: "bad"))
    }

    func test_prewarm_announcesLoadedRows_viaRevision() async throws {
        let seeded = makeStore()
        await seeded.prewarmTask?.value
        seeded.note(messageID: "m3", body: "carry me over", isHTML: false)
        await seeded.flushPendingWrites()

        let second = makeStore()
        XCTAssertNil(second.snippet(for: "m3"),
                     "before the prewarm lands the cache is honestly empty")
        let revBefore = second.revision
        await second.prewarmTask?.value
        XCTAssertGreaterThan(second.revision, revBefore,
                             "the prewarm bumps `revision` so blank previews refill")
        XCTAssertEqual(second.snippet(for: "m3"), "carry me over")
    }
}
