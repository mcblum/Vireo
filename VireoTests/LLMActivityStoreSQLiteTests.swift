import XCTest
@testable import Vireo

/// The 0.0.64 verdict-store move: SQLite rows (`llm-verdicts.sqlite`)
/// replaced the whole-file llm-verdicts.json — which re-encoded the ENTIRE
/// uncapped store on the main actor for every single verdict recorded (a
/// catch-up burst = one O(store) JSON encode per message reviewed) and
/// decoded + migration-scanned the whole 1.2MB on the main thread at every
/// launch. What these pin:
///  - rows persist across store instances, per-row (a record survives reload),
///  - the user-decision-is-inviolable rule survives the storage change,
///  - the one-time legacy import applies BOTH standing migrations
///    (whitespace re-key, 0.0.63 spam-summary heal) and retires the JSON,
///  - `reset()` wipes the DB too — a relaunch stays empty,
///  - `decodeAndHeal` is pure and pinned directly.
@MainActor
final class LLMActivityStoreSQLiteTests: XCTestCase {

    private var tempDir: URL!
    private var jsonURL: URL!

    override func setUpWithError() throws {
        tempDir = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("vireo-verdictdb-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        jsonURL = tempDir.appendingPathComponent("llm-verdicts.json")
    }

    override func tearDownWithError() throws {
        if let tempDir { try? FileManager.default.removeItem(at: tempDir) }
    }

    private func entry(mid: String, verdict: String = "ham",
                       summary: String? = nil, date: Date = Date()) -> LLMActivity {
        var e = LLMActivity(date: date, from: "s@x.example", subject: "subject",
                            messageID: mid, model: "test-model", verdict: verdict,
                            confidence: 0.9, category: nil, reason: "because",
                            latencyMs: 5)
        e.summary = summary
        return e
    }

    func test_record_persistsPerRow_acrossReload() async throws {
        let log = LLMActivityLog(url: jsonURL)
        await log.ready()
        log.record(entry(mid: "m1", verdict: "ham"))
        await log.flushPendingWrites()

        let reloaded = LLMActivityLog(url: jsonURL)
        await reloaded.ready()
        XCTAssertEqual(reloaded.byMessage["m1"]?.verdict, "ham",
                       "a recorded verdict survives the relaunch via its DB row")
        XCTAssertEqual(reloaded.recent.count, 1, "the timeline rebuilds from rows")
    }

    func test_userDecision_staysInviolable_acrossReload() async throws {
        let log = LLMActivityLog(url: jsonURL)
        await log.ready()
        log.setUserDecision(messageID: "m2", spam: false)
        await log.flushPendingWrites()

        let reloaded = LLMActivityLog(url: jsonURL)
        await reloaded.ready()
        XCTAssertEqual(reloaded.byMessage["m2"]?.userDecided, true)
        // An automatic re-verdict after the relaunch must not flip it.
        reloaded.record(entry(mid: "m2", verdict: "spam"))
        XCTAssertEqual(reloaded.byMessage["m2"]?.verdict, "ham",
                       "the user's not-spam outranks any later automatic verdict")
    }

    func test_legacyImport_appliesMigrations_andRetiresJSON() async throws {
        // A pre-0.0.64 file: one whitespace-keyed entry (the old re-key
        // migration) and one contaminated spam summary (the 0.0.63 heal).
        let encoder = JSONEncoder(); encoder.dateEncodingStrategy = .iso8601
        var spaced = entry(mid: "has space@x", verdict: "ham")
        spaced.messageID = "has space@x"
        let contaminated = entry(mid: "c1@x", verdict: "spam",
                                 summary: "judging rationale in disguise")
        let legacy = ["has space@x": spaced, "c1@x": contaminated]
        try encoder.encode(legacy).write(to: jsonURL)

        let log = LLMActivityLog(url: jsonURL)
        await log.ready()
        XCTAssertNotNil(log.byMessage["hasspace@x"], "whitespace re-key applied at import")
        XCTAssertNil(log.byMessage["has space@x"])
        XCTAssertNil(log.byMessage["c1@x"]?.summary, "spam-summary heal applied at import")
        XCTAssertFalse(FileManager.default.fileExists(atPath: jsonURL.path),
                       "the JSON store is retired after import")
        XCTAssertTrue(FileManager.default.fileExists(atPath: jsonURL.path + ".imported"))

        // Second launch: rows, not the JSON, are the source.
        let again = LLMActivityLog(url: jsonURL)
        await again.ready()
        XCTAssertNotNil(again.byMessage["hasspace@x"])
    }

    func test_reset_wipesRowsToo() async throws {
        let log = LLMActivityLog(url: jsonURL)
        await log.ready()
        log.record(entry(mid: "m3"))
        await log.flushPendingWrites()
        log.reset()
        await log.flushPendingWrites()

        let reloaded = LLMActivityLog(url: jsonURL)
        await reloaded.ready()
        XCTAssertTrue(reloaded.byMessage.isEmpty, "reset forgets rows, not just memory")
    }

    func test_prewarm_healsLeakedHamSummaries_once() async throws {
        // Seed the DB directly — rows that predate the deterministic summary
        // firewall, where a HAM verdict's preview could be the judging call's
        // rationale ("Domain mismatch; …").
        let db = VerdictDB(url: tempDir.appendingPathComponent("llm-verdicts.sqlite"))
        await db.upsert([
            "leak@x": entry(mid: "leak@x", verdict: "ham",
                            summary: "Domain mismatch; energy bill $142.60 due July 28"),
            "ok@x": entry(mid: "ok@x", verdict: "ham",
                          summary: "Energy bill $142.60 due July 28"),
        ])

        let log = LLMActivityLog(url: jsonURL)
        await log.ready()
        XCTAssertNil(log.byMessage["leak@x"]?.summary,
                     "a pre-firewall analysis summary is purged at prewarm")
        XCTAssertEqual(log.byMessage["ok@x"]?.summary, "Energy bill $142.60 due July 28",
                       "honest summaries survive the heal")

        // ONE-shot: a post-heal clean-path summary that merely mentions the
        // vocabulary (a real phishing warning) is never re-purged.
        log.setSummary(messageID: "ok@x", summary: "Phishing warning from IT; reset password Friday")
        await log.flushPendingWrites()
        let reloaded = LLMActivityLog(url: jsonURL)
        await reloaded.ready()
        XCTAssertEqual(reloaded.byMessage["ok@x"]?.summary,
                       "Phishing warning from IT; reset password Friday",
                       "the heal is user_version-gated, not a standing purge")
    }

    func test_decodeAndHeal_isPinned() throws {
        let encoder = JSONEncoder(); encoder.dateEncodingStrategy = .iso8601
        let older = entry(mid: "dup@x", date: Date(timeIntervalSinceNow: -100))
        var newer = entry(mid: "dup @x", date: Date())
        newer.messageID = "dup @x"
        let data = try encoder.encode(["dup@x": older, "dup @x": newer])
        let (entries, migrated) = LLMActivityLog.decodeAndHeal(data)
        XCTAssertTrue(migrated)
        XCTAssertEqual(entries.count, 1, "whitespace collision collapses to one key")
        XCTAssertEqual(entries["dup@x"]?.messageID, "dup@x",
                       "newest entry wins the collision, id normalized")
        XCTAssertEqual(LLMActivityLog.decodeAndHeal(nil).entries.count, 0)
    }
}
