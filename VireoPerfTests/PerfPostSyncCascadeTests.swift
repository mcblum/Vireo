import XCTest
@testable import Vireo

/// The post-sync cascade's main-actor segment (#13's 87% of stall events):
/// what one full sync pass asks of the main thread between the signpost
/// `post-sync cascade` opening (final `indexNewMail`) and `afterSync`
/// finishing — run here as the ENGINE work that pass triggers, in cascade
/// order, at the maintainer's scale:
///
/// 1. `FolderMembershipIndex` rebuild over 88k threads / 24 accounts / 17
///    labels (`indexNewMail` → `membershipIndex.refresh()`),
/// 2. the sidebar badge recount for 24 accounts, 2 groups, 6 nests
///    (the `inboxVersion` bump → `UnreadCounter.refresh()`),
/// 3. the contacts top-up over a 30k book with 40 arrivals
///    (`afterSync` → `refreshContactsAfterSync()`).
///
/// NOT included: AppState's own orchestration in between (hygiene retag,
/// inbox adoption, the workflow sweep, the version bumps' SwiftUI
/// invalidation) — AppState still holds the concrete NotmuchClient, so it
/// cannot run against the fake. The list reload the bump schedules has its
/// own test (PerfListReloadTests).
@MainActor
final class PerfPostSyncCascadeTests: XCTestCase {

    /// #13's pin. Measured under load on 2026-10-06 (Debug, load avg 8–12: other agents
    /// building): before #13/#20, longest main-thread block 319 ms (the contacts top-up's merge +
    /// republish + cache write), wall 443 ms; after, longest block 5 ms, wall 384 ms. Main at
    /// the 50 ms floor, wall ≈ 3×. Re-baseline on a quiet machine.
    static let budget = PerfBudget(mainThreadMs: 50, wallMs: 1_200)

    func test_postSyncCascade_engineSegments_atScale() async throws {
        try PerfEngines.useRealpathMaildirRoot()
        try PerfEngines.makeMaildirs()
        let index = FakeNotmuchIndex()
        await PerfEngines.stubFolderIndex(index)
        let membership = PerfEngines.membershipIndex(index)
        let folders = await PerfEngines.folderStore(index)
        let scope = PerfEngines.unreadScope()
        let counter = UnreadCounter(notmuch: index, folders: folders,
                                    hooks: .init(scope: { scope }, allMailScope: { _ in nil }))
        let contacts = await PerfEngines.contactStore(index)
        await contacts.scanAfterSync()            // prime: the day's full scan has already run
        XCTAssertGreaterThanOrEqual(contacts.contacts.count, PerfScale.contacts)
        await index.add(PerfEngines.newArrivals(40))

        let report = await MainThreadBudget.measure {
            await membership.rebuildIndex()
            await counter.recount(scope)
            await contacts.scanAfterSync()        // the per-sync incremental top-up
        }

        XCTAssertEqual(membership.accountsByThread.count, PerfScale.threads)
        XCTAssertEqual(counter.accountUnread.count, PerfScale.accounts)
        assertWithinBudget(report, "post-sync cascade (engine segments)", Self.budget)
    }
}
