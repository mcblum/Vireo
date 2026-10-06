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

    private func makeStore() -> SnippetStore { SnippetStore(notmuch: FakeNotmuchIndex()) }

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

    // MARK: - Own contribution only (2026-10-02)

    func test_plainNote_storesOwnContribution_notTheQuote() async throws {
        let store = makeStore()
        await store.prewarmTask?.value
        store.note(messageID: "q1", body: """
            Thanks Matt, no need to bring coffees. See you soon

            On Fri, Oct 2, 2026 at 8:52 AM Matt Blum <matt@mattblum.com>
            wrote:

            > Should I bring coffee?
            """, isHTML: false)
        XCTAssertEqual(store.snippet(for: "q1"), "Thanks Matt, no need to bring coffees. See you soon")
    }

    func test_htmlNote_dropsGmailQuoteContainer() async throws {
        let store = makeStore()
        await store.prewarmTask?.value
        store.note(messageID: "q2", body: """
            <div dir="ltr">Works for me.</div><div class="gmail_quote"><div class="gmail_attr">On Mon, Aug 24, 2026 at 9:26 AM Jane &lt;jane@example.com&gt; wrote:</div><blockquote class="gmail_quote"><div>Thursday instead?</div></blockquote></div>
            """, isHTML: true)
        try await waitUntil("the off-main flatten to land") { store.snippet(for: "q2") != nil }
        XCTAssertEqual(store.snippet(for: "q2"), "Works for me.")
    }

    /// Snippets stored before the fix carry the quote (write-once kept them).
    /// The prewarm heals them ONCE — cache and DB — and never re-scans.
    func test_prewarm_healsStoredQuotedHistory_once() async throws {
        let url = tempSupport.appendingPathComponent("snippets.sqlite")
        let quoted = "Thanks Matt, see you soon On Fri, Oct 2, 2026 at 8:52 AM Matt Blum <matt@mattblum.com> wrote: > old"
        await SnippetDB(url: url).insertIgnoring(["old": quoted, "plain": "nothing quoted here"])

        let store = makeStore()
        await store.prewarmTask?.value
        XCTAssertEqual(store.snippet(for: "old"), "Thanks Matt, see you soon")
        XCTAssertEqual(store.snippet(for: "plain"), "nothing quoted here")
        let onDisk = await SnippetDB(url: url).all()
        XCTAssertEqual(onDisk["old"], "Thanks Matt, see you soon", "the heal is persisted")
        let version = await SnippetDB(url: url).quoteHealVersion()
        XCTAssertEqual(version, SnippetStore.quoteHealVersion, "…and marked done")
    }

    func test_quoteHealed_returnsOnlyChangedRows() {
        let rows = ["a": "Hi On Fri, Oct 2, 2026 at 8:52 AM Bo wrote: x", "b": "plain"]
        XCTAssertEqual(SnippetStore.quoteHealed(rows), ["a": "Hi"])
    }
}
