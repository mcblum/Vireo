import XCTest
@testable import Vireo

/// The MCP sync_now tool and list_drafts' scheduled-send visibility (0.0.56):
/// scheduled drafts surface with their fire time, parked failures with their
/// error, and open_draft on a scheduled draft goes through the engine's own
/// path so the schedule stays booked and the running mirror stays live.
///
/// Isolated via `supportDirectoryOverride` (a bare AppState would load the
/// maintainer's REAL config — TESTING.md's cardinal trap).
@MainActor
final class MCPSyncDraftsTests: XCTestCase {
    private var tempRoot: URL!

    override func setUpWithError() throws {
        tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("mcp-sync-drafts-tests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        BundledTools.supportDirectoryOverride = tempRoot
        // Existing-install shape (config.json present, empty accounts) — a
        // sync pass sees zero accounts and returns without touching anything.
        try Data(#"{"servers": [], "accounts": []}"#.utf8)
            .write(to: tempRoot.appendingPathComponent("config.json"))
    }

    override func tearDownWithError() throws {
        BundledTools.supportDirectoryOverride = nil
        try? FileManager.default.removeItem(at: tempRoot)
    }

    private func call(_ name: String, _ args: [String: Any] = [:], state: AppState) async throws -> String {
        try await MCPTools.call(name, arguments: args, state: state)
    }

    private func parse(_ jsonString: String) throws -> [String: Any] {
        try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(jsonString.utf8)) as? [String: Any])
    }

    private func draftRows(_ result: [String: Any]) throws -> [[String: Any]] {
        try XCTUnwrap(result["drafts"] as? [[String: Any]])
    }

    private func draftRow(for draft: ComposeDraft, in rows: [[String: Any]]) throws -> [String: Any] {
        try XCTUnwrap(rows.first { ($0["draft_id"] as? String) == draft.id.uuidString },
                      "the draft must appear in list_drafts")
    }

    // MARK: - list_drafts: scheduled visibility

    func test_listDrafts_scheduledDraft_showsScheduledForAndKind() async throws {
        let state = AppState()
        let draft = ComposeDraft(to: [EmailAddress.parse("a@example.com")], subject: "Later")
        // Seed through the engine's own schedule() — the same call the
        // composer's Send Later makes; it persists to the DraftStore too.
        state.scheduledSends.schedule(draft, at: Date().addingTimeInterval(3600))

        let result = try parse(try await call("list_drafts", state: state))
        let rows = try draftRows(result)
        let row = try draftRow(for: draft, in: rows)
        XCTAssertEqual(row["kind"] as? String, "scheduled")
        XCTAssertNotNil(row["scheduled_for"] as? String, "the booked fire time must surface")
        XCTAssertNil(row["send_failure"], "no failure on a healthy schedule")
        XCTAssertNil(row["parked"])
        XCTAssertEqual(result["scheduled_count"] as? Int, 1)
        // The stale-mirror fix's dedup half: schedule() saved a store record
        // too — the engine's live instance must win, never a duplicate row.
        XCTAssertEqual(rows.filter { ($0["draft_id"] as? String) == draft.id.uuidString }.count, 1,
                       "engine mirror + store record must dedup to ONE row")
    }

    func test_listDrafts_parkedFailure_showsSendFailureAndKind() async throws {
        let state = AppState()
        let draft = ComposeDraft(to: [EmailAddress.parse("b@example.com")], subject: "Parked")
        // A parked failure as DraftStore persists it (scheduledAt re-stamped +
        // sendFailure set) — seeded via the store to keep the engine's
        // notifyFailure banner out of the test run.
        draft.scheduledAt = Date().addingTimeInterval(-60)
        draft.sendError = "SMTP said no"
        state.draftStore.save(draft)

        let result = try parse(try await call("list_drafts", state: state))
        let row = try draftRow(for: draft, in: try draftRows(result))
        XCTAssertEqual(row["kind"] as? String, "parked", "sendError outranks the schedule")
        XCTAssertEqual(row["send_failure"] as? String, "SMTP said no")
        XCTAssertEqual(row["parked"] as? Bool, true)
        XCTAssertNotNil(row["scheduled_for"] as? String, "a parked draft keeps its stamp")
    }

    func test_listDrafts_plainDraft_kindDraft_andScheduledCountPresent() async throws {
        let state = AppState()
        let draft = ComposeDraft(to: [EmailAddress.parse("c@example.com")], subject: "Plain")
        state.minimizedDrafts.append(draft)

        let result = try parse(try await call("list_drafts", state: state))
        let row = try draftRow(for: draft, in: try draftRows(result))
        XCTAssertEqual(row["kind"] as? String, "draft")
        XCTAssertNil(row["scheduled_for"])
        XCTAssertNil(row["send_failure"])
        XCTAssertEqual(result["scheduled_count"] as? Int, 0,
                       "scheduled_count is always present, zero included")
    }

    // MARK: - open_draft: the stale-mirror fix

    func test_openDraft_scheduled_keepsScheduleAndOpensEngineInstance() async throws {
        let state = AppState()
        let draft = ComposeDraft(to: [EmailAddress.parse("d@example.com")], subject: "Booked")
        let fireDate = Date().addingTimeInterval(3600)
        state.scheduledSends.schedule(draft, at: fireDate)

        let result = try parse(try await call("open_draft",
                                              ["draft_id": draft.id.uuidString], state: state))
        XCTAssertEqual(result["ok"] as? Bool, true)
        XCTAssertEqual(result["scheduled"] as? Bool, true)
        // The 2026-07-30 ruling: opening keeps the schedule booked.
        XCTAssertTrue(state.scheduledSends.drafts.contains { $0.id == draft.id },
                      "the entry must stay in the engine — opening never unschedules")
        XCTAssertEqual(draft.scheduledAt, fireDate)
        // The mirror-staleness fix itself: the composer must hold the
        // engine's OWN instance, not a store copy.
        XCTAssertTrue(state.composeDraft === draft,
                      "open_draft must route the engine's live instance into the composer")
    }

    // MARK: - sync_now

    func test_syncNow_emptyConfig_returnsStructuredResponse() async throws {
        // No accounts → the engine's pass returns without running mbsync;
        // sync_now must still come back with the full response shape.
        let state = AppState()
        let result = try parse(try await call("sync_now", state: state))
        XCTAssertNotNil(result["ok"] as? Bool)
        XCTAssertNotNil(result["status"] as? String)
        XCTAssertNotNil(result["new_mail"] as? Bool)
        XCTAssertNotNil(result["elapsed_seconds"] as? Int)
        XCTAssertEqual(result["new_mail"] as? Bool, false, "nothing synced, nothing new")
    }
}
