import XCTest
@testable import Vireo

/// The durable seen-watermark and the activity log, hermetic via the
/// `supportDirectoryOverride` seam (never the real store).
@MainActor
final class WorkflowStoreTests: XCTestCase {
    private var tempRoot: URL!

    override func setUpWithError() throws {
        tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("workflow-store-tests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        BundledTools.supportDirectoryOverride = tempRoot
    }

    override func tearDownWithError() throws {
        BundledTools.supportDirectoryOverride = nil
        try? FileManager.default.removeItem(at: tempRoot)
    }

    // MARK: - WorkflowStateStore

    func test_prime_thenMarkSeen_atMostOnce() {
        let store = WorkflowStateStore()
        let id = UUID()
        XCTAssertNil(store.watermark(for: id))
        store.prime(id, revision: 100, dbUUID: "db-1")
        XCTAssertEqual(store.watermark(for: id)?.lastmod, 100)
        XCTAssertFalse(store.hasSeen("m1", workflow: id))
        store.markSeen(["m1"], workflow: id)
        XCTAssertTrue(store.hasSeen("m1", workflow: id))
    }

    func test_markSeen_ignoredBeforePrime() {
        let store = WorkflowStateStore()
        let id = UUID()
        store.markSeen(["m1"], workflow: id)
        XCTAssertFalse(store.hasSeen("m1", workflow: id),
                       "no watermark → no ring; the caller primes first")
    }

    func test_seenRing_capsAndEvictsOldest() {
        let store = WorkflowStateStore()
        let id = UUID()
        store.prime(id, revision: 1, dbUUID: "db")
        let ids = (0..<(WorkflowStateStore.seenRingLimit + 10)).map { "m\($0)" }
        store.markSeen(ids, workflow: id)
        XCTAssertFalse(store.hasSeen("m0", workflow: id), "oldest evicted")
        XCTAssertTrue(store.hasSeen("m\(WorkflowStateStore.seenRingLimit + 9)", workflow: id))
    }

    func test_advance_isMonotonic() {
        let store = WorkflowStateStore()
        let id = UUID()
        store.prime(id, revision: 100, dbUUID: "db")
        store.advance(id, to: 90)
        XCTAssertEqual(store.watermark(for: id)?.lastmod, 100, "never rewinds")
        store.advance(id, to: 150)
        XCTAssertEqual(store.watermark(for: id)?.lastmod, 150)
    }

    func test_persistence_survivesRelaunch() {
        let id = UUID()
        do {
            let store = WorkflowStateStore()
            store.prime(id, revision: 42, dbUUID: "db-x")
            store.markSeen(["m1", "m2"], workflow: id)
        }
        let reloaded = WorkflowStateStore()
        XCTAssertEqual(reloaded.watermark(for: id)?.lastmod, 42)
        XCTAssertEqual(reloaded.watermark(for: id)?.dbUUID, "db-x")
        XCTAssertTrue(reloaded.hasSeen("m1", workflow: id),
                      "at-most-once holds ACROSS RELAUNCHES — the whole point of the file")
    }

    func test_seenState_isPerWorkflow() {
        // At-most-once is per (message × workflow): a sent-triggered and a
        // received-triggered workflow each keep their own watermark + ring
        // (disjoint trigger scopes are what stop one message reaching both).
        let store = WorkflowStateStore()
        let received = UUID(), sent = UUID()
        store.prime(received, revision: 100, dbUUID: "db")
        store.prime(sent, revision: 100, dbUUID: "db")
        store.markSeen(["m1"], workflow: received)
        XCTAssertTrue(store.hasSeen("m1", workflow: received))
        XCTAssertFalse(store.hasSeen("m1", workflow: sent),
                       "one workflow's history never blocks another's")
        store.advance(received, to: 120)
        XCTAssertEqual(store.watermark(for: sent)?.lastmod, 100,
                       "watermarks advance independently")
    }

    func test_drop_andRetain_forgetState() {
        let store = WorkflowStateStore()
        let keep = UUID(), lose = UUID()
        store.prime(keep, revision: 1, dbUUID: "db")
        store.prime(lose, revision: 1, dbUUID: "db")
        store.drop(lose)
        XCTAssertNil(store.watermark(for: lose))
        store.retain(ids: [])
        XCTAssertNil(store.watermark(for: keep))
    }

    // MARK: - LLM spend (the daily budget's counter)

    func test_llmSpend_countsAndRollsOverByDay() {
        let store = WorkflowStateStore()
        let id = UUID()
        XCTAssertEqual(store.llmCallsToday(id, day: "2026-07-12"), 0)
        store.recordLLMSpend(id, day: "2026-07-12")
        store.recordLLMSpend(id, calls: 3, day: "2026-07-12")
        XCTAssertEqual(store.llmCallsToday(id, day: "2026-07-12"), 4)
        XCTAssertEqual(store.llmCallsToday(id, day: "2026-07-13"), 0,
                       "a new local day resets the counter at check time")
        store.recordLLMSpend(id, day: "2026-07-13")
        XCTAssertEqual(store.llmCallsToday(id, day: "2026-07-13"), 1)
    }

    func test_llmSpend_survivesDisableEnable_dropsOnPurge() {
        let store = WorkflowStateStore()
        let id = UUID()
        store.prime(id, revision: 1, dbUUID: "db")
        store.recordLLMSpend(id, calls: 7, day: "2026-07-12")
        // Disable drops the Mark — the spend MUST survive, or an
        // enable/disable toggle is a one-click budget bypass.
        store.drop(id)
        XCTAssertNil(store.watermark(for: id))
        XCTAssertEqual(store.llmCallsToday(id, day: "2026-07-12"), 7)
        // Deleting the workflow purges everything.
        store.purge(id)
        XCTAssertEqual(store.llmCallsToday(id, day: "2026-07-12"), 0)
    }

    func test_llmSpend_persists_andRetainPrunes() {
        let id = UUID()
        do {
            let store = WorkflowStateStore()
            store.recordLLMSpend(id, calls: 5, day: "2026-07-12")
        }
        let reloaded = WorkflowStateStore()
        XCTAssertEqual(reloaded.llmCallsToday(id, day: "2026-07-12"), 5,
                       "spend survives relaunch")
        reloaded.retain(ids: [])
        XCTAssertEqual(reloaded.llmCallsToday(id, day: "2026-07-12"), 0,
                       "retain prunes spend for deleted workflows too")
    }

    func test_legacyStateFile_marksOnly_stillDecodes() throws {
        // Pre-llm files were the bare [UUID: Mark] dictionary. Write one the
        // way the old persist() did, then load through the new shape.
        let id = UUID()
        let legacy = [id: WorkflowStateStore.Mark(dbUUID: "db-old", lastmod: 42, seen: ["m1"])]
        let url = tempRoot.appendingPathComponent("workflow-state.json")
        try JSONEncoder().encode(legacy).write(to: url)
        let store = WorkflowStateStore()
        XCTAssertEqual(store.watermark(for: id)?.lastmod, 42)
        XCTAssertTrue(store.hasSeen("m1", workflow: id))
        XCTAssertEqual(store.llmCallsToday(id, day: "2026-07-12"), 0)
        // And it persists forward in the new shape without losing the mark.
        store.recordLLMSpend(id, day: "2026-07-12")
        let reloaded = WorkflowStateStore()
        XCTAssertEqual(reloaded.watermark(for: id)?.lastmod, 42)
        XCTAssertEqual(reloaded.llmCallsToday(id, day: "2026-07-12"), 1)
    }

    func test_dayString_isLocalCalendarDay() {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(identifier: "America/Chicago")!
        // 2026-07-13 02:30 UTC is still July 12 in Chicago.
        let lateNight = ISO8601DateFormatter().date(from: "2026-07-13T02:30:00Z")!
        XCTAssertEqual(WorkflowStateStore.day(of: lateNight, calendar: cal), "2026-07-12")
    }

    // MARK: - WorkflowActivityLog

    func test_activity_appends_newestFirst_andCaps() {
        let log = WorkflowActivityLog()
        let wid = UUID()
        for i in 0..<(WorkflowActivityLog.entryLimit + 5) {
            log.append(.init(date: Date(), workflowID: wid, workflowName: "w",
                             messageID: "m\(i)", subject: "s\(i)", from: "f",
                             actions: ["archive"], failures: []))
        }
        XCTAssertEqual(log.entries.count, WorkflowActivityLog.entryLimit)
        XCTAssertEqual(log.entries.first?.messageID, "m\(WorkflowActivityLog.entryLimit + 4)")
        XCTAssertEqual(log.count(for: wid), WorkflowActivityLog.entryLimit)
        XCTAssertEqual(log.count(for: UUID()), 0)
    }

    func test_activity_persists() {
        let wid = UUID()
        do {
            let log = WorkflowActivityLog()
            log.append(.init(date: Date(), workflowID: wid, workflowName: "w",
                             messageID: "m1", subject: "s", from: "f",
                             actions: ["move to School"], failures: ["webhook x: HTTP 500"],
                             origin: "apply"))
        }
        let reloaded = WorkflowActivityLog()
        XCTAssertEqual(reloaded.entries.count, 1)
        let entry = try! XCTUnwrap(reloaded.entries.first)
        XCTAssertEqual(entry.workflowID, wid)
        XCTAssertEqual(entry.actions, ["move to School"])
        XCTAssertEqual(entry.failures, ["webhook x: HTTP 500"])
        XCTAssertEqual(entry.origin, "apply")
        XCTAssertTrue(entry.isBatchRun)
    }

    func test_activity_legacyRetroactiveEntries_decodeIntoOrigin() throws {
        // Receipts written before 0.0.38 carried `retroactive: Bool`, no origin.
        let legacy = #"[{"date":"2026-07-01T12:00:00Z","workflowID":"\#(UUID().uuidString)","workflowName":"w","messageID":"m1","subject":"s","from":"f","actions":["archive"],"failures":[],"retroactive":true},{"date":"2026-07-01T12:00:00Z","workflowID":"\#(UUID().uuidString)","workflowName":"w","messageID":"m2","subject":"s","from":"f","actions":["archive"],"failures":[],"retroactive":false}]"#
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let entries = try decoder.decode([WorkflowActivityLog.Entry].self, from: Data(legacy.utf8))
        XCTAssertEqual(entries.map(\.origin), ["apply", "arrival"])
        XCTAssertEqual(entries.map(\.isBatchRun), [true, false])
    }

    // MARK: - Scheduled trigger state (window stamp + per-window ring)

    func test_primeSchedule_stampsWithoutRunning_andPersists() {
        let id = UUID()
        let stamp = Date(timeIntervalSince1970: 1_800_000_000)
        do {
            let store = WorkflowStateStore()
            XCTAssertNil(store.lastScheduledFire(for: id))
            store.primeSchedule(id, at: stamp)
        }
        let reloaded = WorkflowStateStore()
        XCTAssertEqual(reloaded.lastScheduledFire(for: id)?.timeIntervalSince1970 ?? -1,
                       stamp.timeIntervalSince1970, accuracy: 0.001)
    }

    func test_primeSchedule_keepsExistingArrivalState() {
        // A workflow switched to `scheduled` while enabled keeps its mark; the
        // stamp rides alongside without clobbering watermark or ring.
        let store = WorkflowStateStore()
        let id = UUID()
        store.prime(id, revision: 42, dbUUID: "db")
        store.markSeen(["m1"], workflow: id)
        store.primeSchedule(id, at: Date())
        XCTAssertEqual(store.watermark(for: id)?.lastmod, 42)
        XCTAssertTrue(store.hasSeen("m1", workflow: id))
    }

    func test_beginScheduledRun_recordsWindow_andResetsRing() {
        // Dedupe is BY WINDOW: within one run a message acts at most once, but
        // the next window starts clean — a sweep can re-act on a message it
        // acted on yesterday if it still matches (still unread, still old).
        let store = WorkflowStateStore()
        let id = UUID()
        let slot1 = Date(timeIntervalSince1970: 1_800_000_000)
        store.beginScheduledRun(id, at: slot1)
        store.markSeen(["m1"], workflow: id)
        XCTAssertTrue(store.hasSeen("m1", workflow: id), "acted this window — never twice")
        XCTAssertEqual(store.lastScheduledFire(for: id), slot1)

        let slot2 = slot1.addingTimeInterval(86_400)
        store.beginScheduledRun(id, at: slot2)
        XCTAssertEqual(store.lastScheduledFire(for: id), slot2)
        XCTAssertFalse(store.hasSeen("m1", workflow: id),
                       "new window, clean ring — yesterday's match can fire again")
    }

    func test_mark_withoutScheduledFields_decodesTolerantly() throws {
        // Pre-0.0.38 workflow-state.json has no lastScheduledFire key.
        let mark = try JSONDecoder().decode(WorkflowStateStore.Mark.self, from: Data(
            #"{"dbUUID": "db", "lastmod": 7, "seen": ["m1"]}"#.utf8))
        XCTAssertEqual(mark.lastmod, 7)
        XCTAssertNil(mark.lastScheduledFire)
    }
}
