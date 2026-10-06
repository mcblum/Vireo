import SwiftUI
import XCTest
@testable import Vireo

/// The list's full reload + FULL rebuild at 2,000 visible rows (#18): the
/// model half of `ThreadListModel.reload()` — interactive search, reply
/// bump, sort, the optimistic-hide filter and the footer count — then
/// `ThreadTableView.Coordinator.rebuild()` flattening rows plus 20 expanded
/// threads. Not NSTableView drawing: the coordinator runs without a table,
/// which is exactly the part `list: rebuild N row(s) took Nms` times.
///
/// Not included: `AppState.filtered` (the filter chips; needs an AppState)
/// and the SwiftUI body invalidation the commit schedules.
@MainActor
final class PerfListReloadTests: XCTestCase {

    /// Reload model + FULL rebuild, 2,000 rows. Measured under load on 2026-10-06 (Debug, load avg
    /// 8–12: other agents building): longest main-thread block 11 ms, wall 12 ms. Budget ≈ 3×,
    /// floors 50 ms main / 100 ms wall. Re-baseline on a quiet machine.
    static let reloadBudget = PerfBudget(mainThreadMs: 50, wallMs: 100)

    /// `Coordinator.rebuild()` alone, 2,000 rows + 20 expanded threads. Measured under load on
    /// 2026-10-06 (Debug, load avg 8–12: other agents building): median 3 ms. Budget: the 50 ms
    /// floor (the `list: rebuild … took` tripwire's own line).
    static let rebuildBudgetMs = 50

    private static let query = NotmuchQuery.inbox

    private func expandedPreviews(_ rows: [ThreadSummary]) -> [String: [ParsedMessage]] {
        var out: [String: [ParsedMessage]] = [:]
        for (n, row) in rows.prefix(PerfScale.expandedThreads).enumerated() {
            out[row.threadID] = (0..<PerfScale.childrenPerExpanded).map {
                PerfFixtures.parsedMessage(id: "child-\(n)-\($0)@perf.example", thread: n, index: $0, html: false)
            }.reversed()
        }
        return out
    }

    private func table(_ rows: [ThreadSummary], previews: [String: [ParsedMessage]]) -> ThreadTableView {
        ThreadTableView(
            threads: rows, verdicts: [:], read: [], reminders: [], flags: [:], pops: PopLedger(),
            foldersByThread: [:], version: 1, badgeVersion: 0, rowHeight: 44,
            expanded: Set(previews.keys), previews: previews, showAllThreads: [], focusedID: nil,
            selection: .constant([rows[3].id]), scrollTargetID: nil,
            onToggleExpand: { _ in }, onSelectChild: { _, _ in }, onShowAll: { _ in }, onClearFocus: {},
            menu: { _ in AnyView(EmptyView()) }, childMenu: { _ in AnyView(EmptyView()) },
            onMove: { _ in }, onChar: { _ in false }, onDelete: {}, onSelectAll: {}, composeOpen: { false })
    }

    func test_fullReload_andFullRebuild_2000Rows() async throws {
        let rows = PerfFixtures.rows()
        let index = FakeNotmuchIndex()
        await index.stubSearch(Self.query.string, rows)
        // Your own replies in ~1 in 7 threads (the reply bump), and a few
        // rows mid-delete (the L0 veil).
        let sentDates = Dictionary(uniqueKeysWithValues: stride(from: 0, to: rows.count, by: 7).map {
            (rows[$0].threadID, PerfFixtures.epoch.addingTimeInterval(Double($0)))
        })
        let hidden = Set(rows.prefix(40).filter { $0.isUnread }.map(\.id))
        let previews = expandedPreviews(rows)
        var built = 0

        let report = try await MainThreadBudget.measure {
            let fresh = try await index.search(Self.query, limit: nil, offset: nil, sort: .newestFirst,
                                               includeSnoozed: false, lane: .interactive)
            let prepared = ReplyBump.sorted(fresh.map { ReplyBump.bumped($0, sentDates: sentDates, wakeDates: [:]) },
                                            newestFirst: true)
            let display = prepared.filter { !hidden.contains($0.id) }
            _ = display.reduce(0) { $0 + $1.matched }
            let coordinator = table(display, previews: previews).makeCoordinator()
            coordinator.rebuild()
            built = coordinator.items.count
        }

        XCTAssertGreaterThan(built, rows.count - hidden.count, "rows plus expanded children")
        let lanes = await index.lanes(of: "search")
        XCTAssertEqual(lanes, [.interactive], "the full reload's search gates first paint")
        assertWithinBudget(report, "list reload + FULL rebuild (2,000 rows)", Self.reloadBudget)
    }

    func test_fullRebuildOnly_2000Rows() {
        let rows = PerfFixtures.rows()
        let coordinator = table(rows, previews: expandedPreviews(rows)).makeCoordinator()

        let median = medianMs { coordinator.rebuild() }
        measure(metrics: [XCTClockMetric(), XCTCPUMetric()]) { coordinator.rebuild() }

        XCTAssertGreaterThan(coordinator.items.count, rows.count)
        print("[perf] list FULL rebuild (2,000 rows): median \(median) ms — budget \(Self.rebuildBudgetMs) ms")
        XCTAssertLessThanOrEqual(median, Self.rebuildBudgetMs)
    }
}
