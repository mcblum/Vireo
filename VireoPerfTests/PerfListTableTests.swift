import AppKit
import SwiftUI
import XCTest
@testable import Vireo

/// The list's rebuild path with a REAL table (#18): `ThreadTableView` hosted
/// in an offscreen window (`ListTableHarness`), so the SwiftUI → `updateNSView`
/// hop, the table update, hosted-cell configuration and the layout pass that
/// builds the visible rows are all on the clock — the parts
/// `PerfListReloadTests`' table-less coordinator cannot see. 2,000 rows, ~20
/// visible 80 pt card rows with preview lines, label pills and the eager
/// context menu.
///
/// Before #18 every one of these commits ran `NSTableView.reloadData()`,
/// which tears down and re-hosts every visible cell: 69–103 ms in this
/// harness under load (2026-10-06), whatever the size of the change. The
/// table now splices (`ThreadRowUpdate`); `test_segments_printed` keeps the
/// re-host cost on record beside the paths that replaced it.
@MainActor
final class PerfListTableTests: XCTestCase {

    /// One row gone or changed near the top (a delete/archive veil, its reconcile, a read
    /// flag): spliced. Measured under load on 2026-10-06 (Debug, load avg 14–22, other agents
    /// building): longest main-thread block 11–15 ms, median 7–11 ms. The same test on the
    /// pre-#18 tree, back to back: 92–93 ms block (`reloadData()` re-hosting every visible
    /// cell). Budget: 3× is under the floor, so the 50 ms main / 100 ms wall floors.
    /// Re-baseline on a quiet machine.
    static let spliceBudget = PerfBudget(mainThreadMs: 50, wallMs: 100)

    /// Every visible row replaced (the list shifted by 40 rows — too big to splice): every
    /// on-screen cell reconfigured in place. Measured under load on 2026-10-06 (as above):
    /// longest block 54 ms, median 41 ms; pre-#18, back to back: 85 ms block, median 88 ms.
    /// Budget ≈ 3× the measured block. Re-baseline on a quiet machine.
    static let fullBudget = PerfBudget(mainThreadMs: 160, wallMs: 160)

    private func harness() -> (ListTableHarness, [ThreadSummary]) {
        let rows = PerfFixtures.rows()
        return (ListTableHarness(rows: rows, selected: rows[3].id), rows)
    }

    func test_commit_oneRowRemoved_isSpliced_2000Rows() async {
        let (h, fixture) = harness()
        var rows = fixture
        defer { h.close() }
        rows.remove(at: 10)
        let report = await MainThreadBudget.measure { h.commit(rows: rows) }
        XCTAssertEqual(h.coordinator.items.count, rows.count)
        assertWithinBudget(report, "list commit, one row removed, spliced (2,000 rows)", Self.spliceBudget)
    }

    func test_commit_oneRowChanged_isSpliced_2000Rows() async {
        let (h, fixture) = harness()
        var rows = fixture
        defer { h.close() }
        rows[2] = rows[2].isUnread ? rows[2].markedRead() : rows[2].markedUnreadForPerf()
        let report = await MainThreadBudget.measure { h.commit(rows: rows) }
        assertWithinBudget(report, "list commit, one row changed, spliced (2,000 rows)", Self.spliceBudget)
    }

    func test_commit_everyVisibleRowNew_isFull_2000Rows() async {
        let (h, rows) = harness()
        defer { h.close() }
        let shifted = Array(rows[40...] + rows[..<40])
        let report = await MainThreadBudget.measure { h.commit(rows: shifted) }
        XCTAssertEqual(h.coordinator.items.count, rows.count)
        assertWithinBudget(report, "list commit, every visible row new, FULL in place (2,000 rows)", Self.fullBudget)
    }

    /// Attribution, printed for the record (`[perf] #18 segment …`): what each
    /// way of updating the table costs with this harness, side by side.
    func test_segments_printed() {
        let (h, fixture) = harness()
        var rows = fixture
        defer { h.close() }
        let visible = h.table.rows(in: h.table.visibleRect)
        let onScreen = IndexSet(integersIn: visible.location..<visible.location + visible.length)
        print("[perf] #18 visible rows hosted: \(visible.length)")
        func segment(_ label: String, _ block: () -> Void) {
            print("[perf] #18 segment \(label): median \(medianMs(iterations: 7, block)) ms")
        }
        segment("idle frame (layout+display, nothing changed)") { h.settle() }
        segment("Coordinator.rebuild(), model unchanged") { h.coordinator.rebuild(); h.settle() }
        segment("reloadData() + layout (re-hosts every visible cell — the pre-#18 path)") {
            h.table.reloadData(); h.settle()
        }
        segment("reloadData(forRowIndexes: visible) + layout (in place)") {
            h.table.reloadData(forRowIndexes: onScreen, columnIndexes: IndexSet(integer: 0)); h.settle()
        }
        var flip = false
        segment("selection restore (applySelection, changed)") {
            flip.toggle(); h.coordinator.applySelection([rows[flip ? 4 : 3].id])
        }
        var removed = rows.remove(at: 10)
        segment("END TO END commit, one row removed (top)") {
            if rows.count == PerfScale.visibleRows { removed = rows.remove(at: 10) } else { rows.insert(removed, at: 10) }
            h.commit(rows: rows)
        }
        segment("END TO END commit, one row's content changed (top)") {
            rows[2] = rows[2].isUnread ? rows[2].markedRead() : rows[2].markedUnreadForPerf()
            h.commit(rows: rows)
        }
        segment("END TO END commit, nothing changed but version") { h.commit(rows: rows) }
        var shifted = false
        segment("END TO END commit, every visible row new (FULL)") {
            shifted.toggle(); h.commit(rows: shifted ? Array(rows[40...] + rows[..<40]) : rows)
        }
        h.scroll(toRow: 1_000)
        segment("END TO END commit, one row removed (scrolled to 1,000)") {
            if rows.count == PerfScale.visibleRows { removed = rows.remove(at: 10) } else { rows.insert(removed, at: 10) }
            h.commit(rows: rows)
        }
    }
}

extension ThreadSummary {
    func markedUnreadForPerf() -> ThreadSummary {
        ThreadSummary(threadID: threadID, topMessageID: topMessageID, authors: authors, subject: subject,
                      date: date, dateRelative: dateRelative, tags: tags + ["unread"],
                      matched: matched, total: total)
    }
}
