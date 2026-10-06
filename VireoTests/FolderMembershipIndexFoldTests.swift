import XCTest
@testable import Vireo

/// GitLab #19 — the thread→label and thread→account fold moved off the main
/// actor into `nonisolated static` functions. These pin its correctness on
/// synthetic input (no notmuch, no timing): the main actor now only assigns
/// what these return.
final class FolderMembershipIndexFoldTests: XCTestCase {

    private typealias Index = FolderMembershipIndex

    func test_fold_filesEveryIDUnderEveryGroupThatListedIt() {
        let folded = Index.fold([
            .init(key: "acct/Work", ids: ["t1", "t2"]),
            .init(key: "acct/Receipts", ids: ["t2", "t3"]),
        ])
        XCTAssertEqual(folded, [
            "t1": ["acct/Work"],
            "t2": ["acct/Work", "acct/Receipts"],
            "t3": ["acct/Receipts"],
        ])
    }

    func test_fold_emptyInputIsEmpty() {
        XCTAssertTrue(Index.fold([]).isEmpty)
        XCTAssertTrue(Index.fold([.init(key: "acct/Work", ids: [])]).isEmpty)
    }

    func test_fold_duplicateIDsInOneGroupCollapse() {
        let folded = Index.fold([.init(key: "a", ids: ["t1", "t1", "t1"])])
        XCTAssertEqual(folded, ["t1": ["a"]])
    }

    /// A few thousand ids across three accounts with a deliberate overlap —
    /// threads that span two of the user's own accounts keep both.
    func test_fold_thousandsOfThreadsAcrossAccounts() {
        let a = (0..<3000).map { "t\($0)" }
        let b = (2500..<5000).map { "t\($0)" }
        let c = (6000..<6500).map { "t\($0)" }
        let folded = Index.fold([
            .init(key: "/m/a", ids: a), .init(key: "/m/b", ids: b), .init(key: "/m/c", ids: c),
        ])
        XCTAssertEqual(folded.count, 5000 + 500)
        XCTAssertEqual(folded["t0"], ["/m/a"])
        XCTAssertEqual(folded["t2700"], ["/m/a", "/m/b"], "a thread spanning two accounts keeps both")
        XCTAssertEqual(folded["t4999"], ["/m/b"])
        XCTAssertEqual(folded["t6100"], ["/m/c"])
        XCTAssertNil(folded["t5500"])
        XCTAssertEqual(folded.values.filter { $0.count == 2 }.count, 500)
    }

    // MARK: - Equality guard (an unchanged pass publishes nothing)

    func test_foldResult_unchangedMapsComeBackNil() {
        let labels: [Index.Group] = [.init(key: "acct/Work", ids: ["t1"])]
        let accounts: [Index.Group] = [.init(key: "/m/a", ids: ["t1", "t2"])]
        let published = Index.Snapshot(byThread: Index.fold(labels), accountsByThread: Index.fold(accounts))
        let result = Index.foldResult(labels: labels, accounts: accounts, published: published)
        XCTAssertNil(result.byThread)
        XCTAssertNil(result.accountsByThread)
        XCTAssertEqual(result.threadCount, 1)
        XCTAssertEqual(result.accountThreadCount, 2)
    }

    func test_foldResult_onlyTheChangedMapIsPublished() {
        let labels: [Index.Group] = [.init(key: "acct/Work", ids: ["t1", "t9"])]
        let accounts: [Index.Group] = [.init(key: "/m/a", ids: ["t1"])]
        let published = Index.Snapshot(byThread: ["t1": ["acct/Work"]], accountsByThread: ["t1": ["/m/a"]])
        let result = Index.foldResult(labels: labels, accounts: accounts, published: published)
        XCTAssertEqual(result.byThread, ["t1": ["acct/Work"], "t9": ["acct/Work"]])
        XCTAssertNil(result.accountsByThread, "the account map did not change, so it is not republished")
    }

    /// The fold is nonisolated: callable from a detached task with no hop to
    /// main (the compiler would reject this if it were main-actor isolated).
    func test_fold_runsFromADetachedTask() async {
        let folded = await Task.detached(priority: .utility) {
            Index.fold([.init(key: "k", ids: ["t1"])])
        }.value
        XCTAssertEqual(folded, ["t1": ["k"]])
    }
}
