import XCTest
@testable import Vireo

/// The op queue's contract (ARCHITECTURE.md layer L2): inverse intents cancel
/// before the network hears about either, duplicates collapse, order holds,
/// batches group by account × kind × destination, and one drain = one sync.
final class MailOpQueueTests: XCTestCase {

    private func trash(_ mid: String, acct: String = "work") -> MailIntent {
        MailIntent(accountMaildir: acct, messageID: mid, sourceFolder: "INBOX", kind: .trash)
    }
    private func restore(_ mid: String, acct: String = "work") -> MailIntent {
        MailIntent(accountMaildir: acct, messageID: mid, sourceFolder: "Trash", kind: .restoreFromTrash(to: "INBOX"))
    }

    // MARK: coalescing (pure)

    func test_deleteThenUndelete_cancelsToNothing() {
        let (queue, cancelled) = MailOpQueue.merging([trash("m1")], with: [restore("m1")])
        XCTAssertEqual(queue, [])
        XCTAssertEqual(cancelled, 1)
    }

    func test_spamThenNotSpam_cancelsToNothing() {
        let spam = MailIntent(accountMaildir: "work", messageID: "m1", sourceFolder: "INBOX", kind: .routeSpam)
        let rescue = MailIntent(accountMaildir: "work", messageID: "m1", sourceFolder: "Spam", kind: .rescueSpam)
        let (queue, cancelled) = MailOpQueue.merging([spam], with: [rescue])
        XCTAssertEqual(queue, [])
        XCTAssertEqual(cancelled, 1)
    }

    func test_inverseRequiresSameMessageAndAccount() {
        XCTAssertEqual(MailOpQueue.merging([trash("m1")], with: [restore("m2")]).queue.count, 2)
        XCTAssertEqual(MailOpQueue.merging([trash("m1", acct: "a")], with: [restore("m1", acct: "b")]).queue.count, 2)
    }

    func test_duplicateIntentsCollapse() {
        // Reconciles re-offer work that's already owed — it must not double up.
        let (queue, cancelled) = MailOpQueue.merging([trash("m1")], with: [trash("m1")])
        XCTAssertEqual(queue, [trash("m1")])
        XCTAssertEqual(cancelled, 0)
    }

    func test_unrelatedIntentsKeepOrder() {
        let (queue, _) = MailOpQueue.merging([trash("m1")], with: [trash("m2"), restore("m3")])
        XCTAssertEqual(queue.map(\.messageID), ["m1", "m2", "m3"])
    }

    func test_moveIsNotAutoInverse() {
        // moveTo/moveBack pairs execute both (rare; correctness over cleverness).
        let move = MailIntent(accountMaildir: "work", messageID: "m1", sourceFolder: "INBOX", kind: .moveTo(folder: "Receipts"))
        let back = MailIntent(accountMaildir: "work", messageID: "m1", sourceFolder: "Receipts", kind: .moveBack(from: "Receipts", to: "INBOX"))
        XCTAssertEqual(MailOpQueue.merging([move], with: [back]).queue.count, 2)
    }

    // MARK: batching keys

    func test_batchKeyGroupsByAccountKindDestination() {
        XCTAssertEqual(trash("m1").batchKey, trash("m2").batchKey)                       // same batch
        XCTAssertNotEqual(trash("m1").batchKey, trash("m1", acct: "other").batchKey)    // per account
        XCTAssertNotEqual(trash("m1").batchKey, restore("m1").batchKey)                 // per kind
        let a = MailIntent(accountMaildir: "w", messageID: "m", sourceFolder: "INBOX", kind: .moveTo(folder: "A"))
        let b = MailIntent(accountMaildir: "w", messageID: "m", sourceFolder: "INBOX", kind: .moveTo(folder: "B"))
        XCTAssertNotEqual(a.batchKey, b.batchKey)                                       // per destination
    }

    // MARK: the worker (serial execution, one sync per drain)

    func test_drainExecutesBatchesSeriallyThenSyncsOnce() async {
        let record = Recorder()
        let queue = MailOpQueue(
            executor: { batch in await record.append("exec:\(batch.map(\.messageID).joined(separator: "+"))") },
            onDrain: { await record.append("sync") })

        await queue.enqueue([trash("m1"), trash("m2"), restore("m3")])
        try? await Task.sleep(nanoseconds: 300_000_000)   // let the worker drain

        let events = await record.events
        // Two batches (trash m1+m2, restore m3), then exactly ONE sync.
        XCTAssertEqual(events, ["exec:m1+m2", "exec:m3", "sync"])
        let remaining = await queue.pendingCount
        XCTAssertEqual(remaining, 0)
    }

    func test_cancelledPairProducesNoWorkAndNoSync() async {
        let record = Recorder()
        let queue = MailOpQueue(
            executor: { _ in await record.append("exec") },
            onDrain: { await record.append("sync") })

        // Enqueue both sides before the worker can start the first: use the pure
        // merge to simulate the same-turn cancel, then confirm an empty enqueue
        // never syncs.
        let (merged, cancelled) = MailOpQueue.merging([], with: [trash("m1"), restore("m1")])
        XCTAssertEqual(merged, [])
        XCTAssertEqual(cancelled, 1)
        await queue.enqueue(merged)
        try? await Task.sleep(nanoseconds: 150_000_000)
        let events = await record.events
        XCTAssertEqual(events, [])
    }

    private actor Recorder {
        private(set) var events: [String] = []
        func append(_ s: String) { events.append(s) }
    }
}
