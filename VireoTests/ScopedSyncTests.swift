import XCTest
@testable import Vireo

/// The scoped-sync layer (IDLE doorbell → `mbsync <channel>:INBOX`): the
/// invocation golden, the full-sync-wins decision matrix, and the
/// chain-joining/dedupe bookkeeping on SyncEngine. The engine tests drive a
/// SyncEngine with an EMPTY configuration, so every queued pass is a no-op —
/// the decisions and the serialized-chain bookkeeping are what's under test
/// here; the real mbsync execution is the integration suite's territory.
@MainActor
final class ScopedSyncTests: XCTestCase {

    private static func account(_ address: String) -> Account {
        Account(displayName: address, address: address, username: address,
                server: "S", maildir: "m-\(address)", keychainService: "k")
    }

    private static func engine() -> SyncEngine {
        SyncEngine(runner: MbsyncRunner(), hooks: .init(
            configuration: { ([], []) },     // empty config → runOnce returns before any I/O
            prepareCredentials: { _, _ in },
            vaultPass: { _ in },
            indexNewMail: { },
            afterSync: { _, _ in }))
    }

    // MARK: - Invocation golden

    func test_invocationTarget_channelBoxSyntax() {
        XCTAssertEqual(MbsyncRunner.invocationTarget(channel: "gmail", box: "INBOX"), "gmail:INBOX")
        XCTAssertEqual(MbsyncRunner.invocationTarget(channel: "fastmail", box: nil), "fastmail")
        XCTAssertEqual(MbsyncRunner.invocationTarget(channel: "gmail", box: ""), "gmail",
                       "an empty box means the whole channel")
    }

    // MARK: - Full-sync-wins decision (pure)

    func test_scopedOutcome_pendingFullPassWins() {
        XCTAssertEqual(SyncEngine.scopedOutcome(fullPassesPending: 1, nextFullSyncIn: nil,
                                                alreadyQueued: false), .coalesceIntoFull)
        XCTAssertEqual(SyncEngine.scopedOutcome(fullPassesPending: 2, nextFullSyncIn: 300,
                                                alreadyQueued: true), .coalesceIntoFull,
                       "a pending full pass outranks every other consideration")
    }

    func test_scopedOutcome_imminentTimerFullSyncWins() {
        XCTAssertEqual(SyncEngine.scopedOutcome(fullPassesPending: 0, nextFullSyncIn: 10,
                                                alreadyQueued: false), .coalesceIntoFull)
        XCTAssertEqual(SyncEngine.scopedOutcome(fullPassesPending: 0,
                                                nextFullSyncIn: SyncEngine.fullSyncImminentWindow,
                                                alreadyQueued: false), .coalesceIntoFull,
                       "the boundary is inclusive")
        XCTAssertEqual(SyncEngine.scopedOutcome(fullPassesPending: 0,
                                                nextFullSyncIn: SyncEngine.fullSyncImminentWindow + 1,
                                                alreadyQueued: false), .run)
        XCTAssertEqual(SyncEngine.scopedOutcome(fullPassesPending: 0, nextFullSyncIn: nil,
                                                alreadyQueued: false), .run,
                       "no timer armed (pre-startAutoSync) = the scoped pass runs")
    }

    func test_scopedOutcome_duplicateRingAbsorbed() {
        XCTAssertEqual(SyncEngine.scopedOutcome(fullPassesPending: 0, nextFullSyncIn: 300,
                                                alreadyQueued: true), .alreadyQueued)
    }

    // MARK: - Chain joining (SyncEngine bookkeeping)

    func test_scopedRequest_coalescesIntoQueuedFullSync() async {
        let engine = Self.engine()
        let full = engine.sync()                 // a full pass is on the chain
        XCTAssertEqual(engine.fullPassesPending, 1)
        let scoped = engine.syncScoped(account: Self.account("a@b.c"))
        XCTAssertTrue(engine.scopedPending.isEmpty,
                      "a coalesced request must not queue a pass of its own")
        _ = await full.value
        _ = await scoped.value
        XCTAssertEqual(engine.fullPassesPending, 0, "bookkeeping returns to zero")
    }

    func test_scopedRequests_joinOneChain_andDeduplicate() async {
        let engine = Self.engine()
        let first = engine.syncScoped(account: Self.account("a@b.c"))
        XCTAssertEqual(engine.scopedPending, ["a@b.c"])
        let dup = engine.syncScoped(account: Self.account("a@b.c"))     // same account rings again
        XCTAssertEqual(engine.scopedPending, ["a@b.c"], "duplicate absorbed, never stacked")
        let second = engine.syncScoped(account: Self.account("d@e.f"))  // another account chains serially
        XCTAssertEqual(engine.scopedPending, Set(["a@b.c", "d@e.f"]))
        _ = await first.value
        _ = await dup.value
        _ = await second.value
        XCTAssertTrue(engine.scopedPending.isEmpty, "bookkeeping returns to zero")
        XCTAssertEqual(engine.fullPassesPending, 0)
    }
}
