import XCTest
@testable import Vireo

/// The list's preview line (SnippetStore): the launch prewarm of a 90k-row
/// store (SQLite read off main, then the merge into the in-memory cache ON
/// main), and one rebuild's ask for 2,000 missing previews (firstFiles off
/// the background lane, 2,000 head-reads off main, the merge on main).
@MainActor
final class PerfSnippetTests: XCTestCase {

    /// Prewarm of 90k stored snippets. Measured under load on 2026-10-06 (Debug, load avg 8–12:
    /// other agents building): longest main-thread block 44 ms (the cache merge), wall 92 ms.
    /// Budget ≈ 3×. Re-baseline on a quiet machine.
    static let prewarmBudget = PerfBudget(mainThreadMs: 150, wallMs: 300)

    /// 2,000 missing previews fetched + prepared (includes the store's own 150 ms coalescing
    /// debounce in wall). Measured under load on 2026-10-06 (Debug, load avg 8–12: other agents
    /// building): longest block 0 ms, wall 1,124 ms. Budget ≈ 3×, 50 ms main floor.
    static let requestBudget = PerfBudget(mainThreadMs: 50, wallMs: 3_500)

    func test_prewarm_90kStoredSnippets() async {
        let db = SnippetDB(url: BundledTools.supportDirectory.appendingPathComponent("snippets.sqlite"))
        var rows: [String: String] = [:]
        rows.reserveCapacity(PerfScale.messages)
        for i in 0..<PerfScale.messages {
            rows["m\(i)@perf.example"] = "Preview text for message \(i): the sender's own words, up to a few hundred characters long."
        }
        await db.insertIgnoring(rows)
        await db.setQuoteHealVersion(SnippetStore.quoteHealVersion)   // steady state: the heal already ran
        var store: SnippetStore?

        let report = await MainThreadBudget.measure {
            let s = SnippetStore(notmuch: FakeNotmuchIndex())
            await s.prewarmTask?.value
            store = s
        }

        XCTAssertNotNil(store?.snippet(for: "m\(PerfScale.messages - 1)@perf.example"))
        assertWithinBudget(report, "snippet prewarm (90k rows)", Self.prewarmBudget)
    }

    func test_request_2000MissingPreviews() async throws {
        let dir = BundledTools.supportDirectory.appendingPathComponent("perf-mail/cur", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        var files: [String: String] = [:]
        for i in 0..<PerfScale.visibleRows {
            let id = "row-\(i)@perf.example"
            let path = dir.appendingPathComponent("\(i).eml").path
            let eml = """
            From: \(PerfFixtures.person(i).address)
            To: me00@gmail.example
            Subject: Subject line number \(i)
            Message-ID: <\(id)>
            Date: Mon, 1 Jun 2026 00:00:00 +0000
            Content-Type: text/plain; charset=utf-8

            \(PerfFixtures.plainBody(seed: i))
            """
            try eml.write(toFile: path, atomically: false, encoding: .utf8)
            files[id] = path
        }
        let index = FakeNotmuchIndex()
        await index.stubFirstFiles(files)
        let store = SnippetStore(notmuch: index)
        await store.prewarmTask?.value
        let ids = Array(files.keys)

        let report = await MainThreadBudget.measure {
            store.request(ids)
            await store.flushPendingWrites()
        }

        XCTAssertEqual(ids.filter { store.snippet(for: $0) != nil }.count, ids.count)
        let lanes = await index.lanes(of: "firstFiles")
        XCTAssertEqual(lanes, [.background], "preview fetches never touch the interactive lane")
        assertWithinBudget(report, "snippet request (2,000 missing)", Self.requestBudget)
    }
}
