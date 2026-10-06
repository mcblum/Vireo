import XCTest
@testable import Vireo

/// Pins the message list's row diff (#18): which list changes are spliced into
/// the table (row removes/inserts + in-place reloads) and which are applied
/// whole — and that a splice, replayed the way `NSTableView` applies it,
/// always lands exactly on the new rows.
final class ThreadListRowsTests: XCTestCase {

    private func thread(_ n: Int, unread: Bool = false) -> ThreadSummary {
        ThreadSummary(threadID: "t\(n)", topMessageID: "m\(n)@x", authors: "A\(n)", subject: "S\(n)",
                      date: Date(timeIntervalSince1970: Double(10_000 - n)), dateRelative: "",
                      tags: unread ? ["inbox", "unread"] : ["inbox"], matched: 1, total: 1)
    }

    private func rows(_ ns: [Int], unread: Set<Int> = []) -> ThreadListRows {
        ThreadListRows(threads: ns.map { thread($0, unread: unread.contains($0)) },
                       expanded: [], previews: [:], showingAll: [])
    }

    private func update(_ old: [Int], _ new: [Int], unreadAfter: Set<Int> = [],
                        visible: Range<Int> = 0..<0) -> ThreadRowUpdate {
        ThreadRowUpdate.update(from: rows(old), to: rows(new, unread: unreadAfter), visible: visible)
    }

    /// Replays an update as NSTableView applies it: removals by OLD index, then
    /// insertions at their NEW index.
    private func replay(_ u: ThreadRowUpdate, from old: ThreadListRows, to new: ThreadListRows) -> [String] {
        var ids = old.items.map(\.id)
        for i in u.removed.reversed() { ids.remove(at: i) }
        for j in u.inserted { ids.insert(new.items[j].id, at: j) }
        return ids
    }

    // MARK: Spliced

    func testDeletingOneRowRemovesExactlyThatRow() {
        let u = update(Array(0..<100), Array(0..<100).filter { $0 != 7 })
        XCTAssertFalse(u.isFull)
        XCTAssertEqual(u.removed, IndexSet(integer: 7))
        XCTAssertTrue(u.inserted.isEmpty)
        XCTAssertTrue(u.changed.isEmpty)
    }

    func testNewArrivalAtTheTopInsertsOneRow() {
        let u = update(Array(1..<100), Array(0..<100))
        XCTAssertEqual(u.inserted, IndexSet(integer: 0))
        XCTAssertTrue(u.removed.isEmpty)
    }

    func testReplyBumpMovesOneRowInsteadOfReloadingEverything() {
        // Thread 80 gets a reply and jumps to the top: one remove + one insert,
        // not 80 shifted rows and not a full reload.
        let old = Array(0..<100)
        let new = [80] + old.filter { $0 != 80 }
        let u = update(old, new)
        XCTAssertFalse(u.isFull)
        XCTAssertEqual(u.removed, IndexSet(integer: 80))
        XCTAssertEqual(u.inserted, IndexSet(integer: 0))
    }

    func testReadFlagChangeReloadsOnlyThatRowInPlace() {
        let u = update(Array(0..<50), Array(0..<50), unreadAfter: [3])
        XCTAssertFalse(u.isFull)
        XCTAssertTrue(u.removed.isEmpty && u.inserted.isEmpty)
        XCTAssertEqual(u.changed, IndexSet(integer: 3))
    }

    func testIdenticalModelIsANoOp() {
        XCTAssertTrue(update(Array(0..<50), Array(0..<50)).isEmpty)
    }

    func testEmptyingTheListSplicesEveryRowOut() {
        let u = update(Array(0..<10), [])
        XCTAssertFalse(u.isFull)
        XCTAssertEqual(u.removed, IndexSet(integersIn: 0..<10))
    }

    func testEverySplicedUpdateReplaysOntoTheNewRows() {
        let cases: [([Int], [Int])] = [
            (Array(0..<30), [5, 0, 1, 2, 3, 4] + Array(6..<30)),                 // move up
            (Array(0..<30), Array(0..<10) + Array(11..<30) + [10]),             // move down
            (Array(0..<30), [100, 101] + Array(0..<30).filter { $0 % 7 != 0 }), // arrivals + deletes
            (Array(0..<30), Array(0..<15) + [200] + Array(15..<30)),            // insert mid
            ([3, 1, 2], [1, 2, 3]),
        ]
        for (old, new) in cases {
            let o = rows(old), n = rows(new)
            let u = ThreadRowUpdate.update(from: o, to: n)
            XCTAssertFalse(u.isFull, "\(old) → \(new)")
            XCTAssertEqual(replay(u, from: o, to: n), n.items.map(\.id), "\(old) → \(new)")
        }
    }

    // MARK: Applied whole

    func testFirstLoadIsFull() {
        XCTAssertTrue(update([], Array(0..<10)).isFull)
        XCTAssertTrue(update([], []).isEmpty)
    }

    func testReversedSortIsFull() {
        let u = update(Array(0..<500), Array((0..<500).reversed()))
        XCTAssertTrue(u.isFull)
    }

    func testMoreThanTheSpliceLimitIsFull() {
        let old = Array(0..<1_000)
        let new = Array(0..<1_000).filter { $0 % 4 != 0 }   // 250 rows gone
        XCTAssertTrue(update(old, new).isFull)
        XCTAssertFalse(ThreadRowUpdate.update(from: rows(old), to: rows(new), maxSplicedRows: 300).isFull)
    }

    func testMostlyNewScreenIsFullEvenWhenSmall() {
        // A folder switch that shares rows below the fold: 15 of 20 on-screen rows new.
        let old = Array(0..<100)
        let new = Array(500..<515) + Array(15..<100)
        XCTAssertTrue(update(old, new, visible: 0..<20).isFull)
        XCTAssertFalse(update(old, new, visible: 50..<70).isFull, "the new rows are off screen")
    }

    func testDuplicateRowIDsAreNeverSpliced() {
        let dup = ThreadListRows(items: [.thread(thread(1)), .thread(thread(1))])
        XCTAssertFalse(dup.hasUniqueIDs)
        XCTAssertTrue(ThreadRowUpdate.update(from: rows([1, 2]), to: dup).isFull)
    }

    // MARK: Pieces

    func testLongestIncreasingRun() {
        XCTAssertEqual(ThreadRowUpdate.longestIncreasingRun([0, 1, 2, 3]), [0, 1, 2, 3])
        XCTAssertEqual(ThreadRowUpdate.longestIncreasingRun([3, 0, 1, 2]), [1, 2, 3])
        XCTAssertEqual(ThreadRowUpdate.longestIncreasingRun([1, 2, 3, 0]), [0, 1, 2])
        XCTAssertEqual(ThreadRowUpdate.longestIncreasingRun([]), [])
        XCTAssertEqual(ThreadRowUpdate.longestIncreasingRun([2, 1]).count, 1)
    }

    func testFlattenPutsAnExpandedThreadsWindowUnderItsRow() {
        let t = thread(1)
        let kids = (0..<3).map { i in
            ParsedMessage(id: "c\(i)@x", from: EmailAddress(name: "K", address: "k@x"), to: [], cc: [],
                          subject: "S1", date: Date(timeIntervalSince1970: Double(i)), tags: [],
                          body: "", isHTML: false)
        }
        let model = ThreadListRows(threads: [t, thread(2)], expanded: ["t1"],
                                   previews: ["t1": kids], showingAll: [])
        XCTAssertEqual(model.items.first?.id, "t:m1@x")
        XCTAssertEqual(model.items.last?.id, "t:m2@x")
        XCTAssertTrue(model.items.dropFirst().dropLast().allSatisfy { !$0.isThread })
        XCTAssertEqual(model.row(ofThreadID: "t2"), model.items.count - 1)
        XCTAssertEqual(model.index["t:m2@x"], model.items.count - 1)
    }

    func testOverlayTracksBadgeAndLabelsPerRow() {
        let item = ThreadRowItem.thread(thread(1))
        let a = item.overlay(verdicts: [:], labels: [:])
        XCTAssertEqual(a, item.overlay(verdicts: ["m2@x": AssistantBadge(snippet: "x")], labels: ["t2": ["L"]]),
                       "another row's badge or label does not touch this row")
        XCTAssertNotEqual(a, item.overlay(verdicts: ["m1@x": AssistantBadge(snippet: "x")], labels: [:]))
        XCTAssertNotEqual(a, item.overlay(verdicts: [:], labels: ["t1": ["Receipts"]]))
    }
}
