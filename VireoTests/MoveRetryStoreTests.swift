import XCTest
import Network
@testable import Vireo

/// MoveRetryStore: the folder-move reconcile's parked state — quiet parking
/// on transient failure, give-up at the attempt/age caps (the banner moment),
/// channel-gated retry eligibility, and durability across "relaunch"
/// (a second store instance over the same support directory). Hermetic via
/// `supportDirectoryOverride` (the store persists `move-retries.json`).
@MainActor
final class MoveRetryStoreTests: XCTestCase {

    private var tempSupport: URL!

    override func setUp() {
        super.setUp()
        tempSupport = FileManager.default.temporaryDirectory
            .appendingPathComponent("vireo-move-retry-\(UUID().uuidString)")
        BundledTools.supportDirectoryOverride = tempSupport
    }

    override func tearDown() {
        BundledTools.supportDirectoryOverride = nil
        if let tempSupport { try? FileManager.default.removeItem(at: tempSupport) }
        super.tearDown()
    }

    private func move(_ mid: String, acct: String = "work",
                      to folder: String = "Receipts") -> MailIntent {
        MailIntent(accountMaildir: acct, messageID: mid, sourceFolder: "INBOX",
                   kind: .moveTo(folder: folder))
    }

    // MARK: - Parking

    func test_firstFailureParksQuietly() {
        let store = MoveRetryStore()
        XCTAssertEqual(store.park([move("m1")]), [], "a first failure must not banner")
        XCTAssertEqual(store.entries.count, 1)
        XCTAssertEqual(store.entries.first?.attempts, 1)
    }

    func test_reparkBumpsAttempts_capExhaustsAndDrops() {
        let store = MoveRetryStore()
        for _ in 1..<MoveRetryStore.maxAttempts {
            XCTAssertEqual(store.park([move("m1")]), [])
        }
        // The cap-reaching failure returns the intent (banner it) and drops it.
        XCTAssertEqual(store.park([move("m1")]), [move("m1")])
        XCTAssertEqual(store.entries, [])
    }

    func test_nonMoveKindsNeverPark() {
        // Trash/spam/restore self-heal via the tag-based reconciles — parking
        // them here would double-retry.
        let store = MoveRetryStore()
        let trash = MailIntent(accountMaildir: "work", messageID: "m1",
                               sourceFolder: "INBOX", kind: .trash)
        XCTAssertEqual(store.park([trash]), [])
        XCTAssertEqual(store.entries, [])
    }

    func test_moveBackParksLikeMoveTo() {
        let store = MoveRetryStore()
        let back = MailIntent(accountMaildir: "work", messageID: "m1",
                              sourceFolder: "Receipts",
                              kind: .moveBack(from: "Receipts", to: "INBOX"))
        XCTAssertEqual(store.park([back]), [])
        XCTAssertEqual(store.entries.first?.intent, back)
    }

    func test_clearForgetsParkedIntents() {
        let store = MoveRetryStore()
        _ = store.park([move("m1"), move("m2")])
        store.clear([move("m1")])
        XCTAssertEqual(store.entries.map(\.intent), [move("m2")])
    }

    // MARK: - Retry eligibility

    func test_dueRequiresAccountSyncedOKAndGapElapsed() {
        let store = MoveRetryStore()
        let t0 = Date()
        _ = store.park([move("m1")], now: t0)
        // Gap not elapsed → not offered (the retry's own drain sync would
        // otherwise re-offer the just-failed intent immediately).
        XCTAssertEqual(store.dueForRetry(syncedOK: ["work"],
                                         now: t0.addingTimeInterval(30)).retry, [])
        // Account's channel didn't sync OK → server still unreachable, skip.
        let later = t0.addingTimeInterval(MoveRetryStore.minRetryGap + 1)
        XCTAssertEqual(store.dueForRetry(syncedOK: ["other"], now: later).retry, [])
        // Both satisfied → offered, and the offer stamps lastAttempt…
        XCTAssertEqual(store.dueForRetry(syncedOK: ["work"], now: later).retry, [move("m1")])
        // …so an immediate follow-up pass can't re-offer it.
        XCTAssertEqual(store.dueForRetry(syncedOK: ["work"],
                                         now: later.addingTimeInterval(1)).retry, [])
    }

    func test_agedOutEntriesAreAbandoned() {
        let store = MoveRetryStore()
        let t0 = Date()
        _ = store.park([move("m1")], now: t0)
        let old = t0.addingTimeInterval(MoveRetryStore.maxAge + 1)
        let result = store.dueForRetry(syncedOK: [], now: old)
        XCTAssertEqual(result.gaveUp, [move("m1")], "aged out → banner, not retry")
        XCTAssertEqual(result.retry, [])
        XCTAssertEqual(store.entries, [])
    }

    // MARK: - Durability (the whole point: an outage can outlive the process)

    func test_parkedMovesSurviveRelaunch() {
        let store = MoveRetryStore()
        _ = store.park([move("m1"), move("m2", to: "Chewy")])
        let reloaded = MoveRetryStore()
        XCTAssertEqual(reloaded.entries, store.entries)
    }

    // MARK: - Error classification (pure)

    func test_taggedRefusalIsPermanent() {
        XCTAssertFalse(MoveRetryStore.isRetryable(
            IMAPClient.IMAPError.auth("t1 NO [NONEXISTENT] No such mailbox")))
        XCTAssertFalse(MoveRetryStore.isRetryable(
            IMAPClient.IMAPError.starttlsUnavailable("mail.example.com")))
    }

    func test_networkClassErrorsAreRetryable() {
        XCTAssertTrue(MoveRetryStore.isRetryable(IMAPClient.IMAPError.connectTimeout("host")))
        XCTAssertTrue(MoveRetryStore.isRetryable(IMAPClient.IMAPError.connectionClosed))
        XCTAssertTrue(MoveRetryStore.isRetryable(NWError.posix(.ETIMEDOUT)))
        XCTAssertTrue(MoveRetryStore.isRetryable(URLError(.notConnectedToInternet)))
    }

    // MARK: - Intent round-trip (persistence relies on Codable fidelity)

    func test_mailIntentCodableRoundTrip() throws {
        let intents: [MailIntent] = [
            move("m1"),
            MailIntent(accountMaildir: "a", messageID: "m2", sourceFolder: "X",
                       kind: .moveBack(from: "X", to: "Y")),
        ]
        let decoded = try JSONDecoder().decode([MailIntent].self,
                                               from: JSONEncoder().encode(intents))
        XCTAssertEqual(decoded, intents)
    }
}
