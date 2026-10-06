import AppKit
import XCTest
@testable import Vireo

/// The message list's table across a commit (#18), with a real
/// `ThreadTableView` in an offscreen window: a small change is spliced — the
/// on-screen hosted cells survive (no teardown + re-host, the 300–850 ms
/// stall) — and selection, scroll position and row content come out exactly
/// as a whole-table reload would leave them. Structural only; no timing.
@MainActor
final class ThreadTableSpliceTests: XCTestCase {

    private func fixture(_ count: Int = 300) -> [ThreadSummary] {
        (0..<count).map(row)
    }

    private func row(_ i: Int) -> ThreadSummary {
        let date = Date(timeIntervalSince1970: Double(1_000_000 - i * 60))
        let tags: [String] = i % 3 == 0 ? ["inbox", "unread"] : ["inbox"]
        return ThreadSummary(threadID: "t\(i)", topMessageID: "m\(i)@x", authors: "Author \(i)",
                             subject: "Subject \(i)", date: date, dateRelative: "", tags: tags,
                             matched: 1, total: 1)
    }

    private func ids(_ h: ListTableHarness) -> [String] { h.coordinator.items.map(\.id) }

    private func cells(_ h: ListTableHarness, _ rows: Range<Int>) -> [ObjectIdentifier?] {
        rows.map { h.cellView(atRow: $0).map(ObjectIdentifier.init) }
    }

    func testRemovingARowKeepsTheOtherOnScreenCells() {
        var rows = fixture()
        let h = ListTableHarness(rows: rows, selected: rows[8].id)
        defer { h.close() }
        let before = cells(h, 0..<6)
        XCTAssertTrue(before.allSatisfy { $0 != nil }, "the top rows are on screen and hosted")

        rows.remove(at: 2)
        h.commit(rows: rows)

        XCTAssertEqual(ids(h), rows.map { "t:" + $0.id })
        XCTAssertEqual(h.table.numberOfRows, rows.count)
        XCTAssertEqual(cells(h, 0..<2), Array(before[0..<2]), "rows above the removal keep their cells")
        XCTAssertEqual(cells(h, 2..<5), Array(before[3..<6]), "rows below it keep theirs, one row up")
        XCTAssertEqual(h.table.selectedRowIndexes, IndexSet(integer: 7), "the selected thread stays selected")
    }

    func testContentChangeReloadsTheRowInPlace() {
        var rows = fixture()
        let h = ListTableHarness(rows: rows, selected: nil)
        defer { h.close() }
        let before = cells(h, 0..<6)

        rows[1] = rows[1].markedRead()
        h.commit(rows: rows)

        guard case .thread(let t) = h.coordinator.items[1] else { return XCTFail("row 1 is a thread") }
        XCTAssertFalse(t.isUnread, "the model carries the change")
        XCTAssertEqual(cells(h, 0..<6), before, "no cell was torn down to show it")
    }

    func testVersionBumpWithNothingChangedTouchesNothing() {
        let rows = fixture()
        let h = ListTableHarness(rows: rows, selected: rows[0].id)
        defer { h.close() }
        let before = cells(h, 0..<6)
        h.commit(rows: rows)
        XCTAssertEqual(cells(h, 0..<6), before)
        XCTAssertEqual(h.table.selectedRowIndexes, IndexSet(integer: 0))
    }

    func testScrollPositionHoldsWhenARowAboveIsRemoved() {
        var rows = fixture()
        let h = ListTableHarness(rows: rows, selected: nil)
        defer { h.close() }
        h.scroll(toRow: 200)
        let origin = h.scrollView.documentVisibleRect.origin

        rows.remove(at: 5)
        h.commit(rows: rows)

        XCTAssertEqual(h.scrollView.documentVisibleRect.origin, origin,
                       "same pinned origin a whole-table reload kept")
    }

    func testRemovingTheSelectedRowFollowsTheBinding() {
        // The list advances the selection before a row disappears (dismiss()); the
        // splice must land on what the binding says, not on whatever row slid up.
        var rows = fixture()
        let h = ListTableHarness(rows: rows, selected: rows[4].id)
        defer { h.close() }
        h.selection = [rows[5].id]
        rows.remove(at: 4)
        h.commit(rows: rows)
        XCTAssertEqual(h.table.selectedRowIndexes, IndexSet(integer: 4))
        XCTAssertEqual(h.selection, [rows[4].id], "the splice wrote nothing back into the binding")
    }

    func testAChangeTooBigToSpliceStillLandsOnTheNewRowsInPlace() {
        let rows = fixture()
        let h = ListTableHarness(rows: rows, selected: rows[50].id)
        defer { h.close() }
        let before = cells(h, 0..<6)

        let shifted = Array(rows[40...] + rows[..<40])   // every visible row new
        h.commit(rows: shifted)

        XCTAssertEqual(ids(h), shifted.map { "t:" + $0.id })
        XCTAssertEqual(h.table.numberOfRows, shifted.count)
        XCTAssertEqual(cells(h, 0..<6), before, "the full path reconfigures cells, it doesn't re-host them")
        XCTAssertEqual(h.table.selectedRowIndexes, IndexSet(integer: 10), "selection follows the thread")
    }

    func testExpandingAThreadSplicesItsChildrenUnderIt() {
        let rows = fixture()
        let h = ListTableHarness(rows: rows, selected: nil)
        defer { h.close() }
        let kids = (0..<2).map { i in
            ParsedMessage(id: "k\(i)@x", from: EmailAddress(name: "K", address: "k@x"), to: [], cc: [],
                          subject: "Subject 1", date: Date(timeIntervalSince1970: Double(i)), tags: [],
                          body: "", isHTML: false)
        }
        let top = cells(h, 0..<2)
        h.commit(rows: rows, expanded: ["t1"], previews: ["t1": kids], bumpVersion: false)

        XCTAssertEqual(h.coordinator.items[0].id, "t:m0@x")
        XCTAssertEqual(h.coordinator.items[1].id, "t:m1@x")
        XCTAssertFalse(h.coordinator.items[2].isThread, "children follow their thread")
        XCTAssertEqual(h.table.numberOfRows, h.coordinator.items.count)
        XCTAssertEqual(cells(h, 0..<2), top, "the parent rows keep their cells")
    }
}
