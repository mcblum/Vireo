import XCTest
@testable import Vireo

/// `FolderMembershipIndex.rebuildIndex()` over ~88k threads (#19): the
/// notmuch reads are off main, but the thread → labels / thread → accounts
/// fold runs on the main actor between them, right before
/// `folders: indexed …` is logged — the stall attribution the review found.
@MainActor
final class PerfFolderIndexTests: XCTestCase {

    /// Measured under load on 2026-10-06 (Debug, load avg 8–12: other agents building): longest
    /// main-thread block 3 ms (the fold runs in one short segment per awaited query), wall 113 ms.
    /// Budget ≈ 3×, floors 50 ms main / 100 ms wall. Re-baseline on a quiet machine.
    static let budget = PerfBudget(mainThreadMs: 50, wallMs: 400)

    func test_folderIndex_88kThreads_24Accounts_17Labels() async {
        let index = FakeNotmuchIndex()
        await PerfEngines.stubFolderIndex(index)
        let membership = PerfEngines.membershipIndex(index)

        let report = await MainThreadBudget.measure { await membership.rebuildIndex() }

        XCTAssertEqual(membership.accountsByThread.count, PerfScale.threads)
        XCTAssertFalse(membership.byThread.isEmpty)
        assertWithinBudget(report, "folders index (88k threads)", Self.budget)
    }
}
