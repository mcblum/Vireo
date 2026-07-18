import XCTest
@testable import Vireo

/// The unsubscribe audit trail (0.0.47): attempts are recorded raw on the
/// subscription, one-click only marks unsubscribed on success, and pre-0.0.47
/// stores (no `attempts` key) still decode.
@MainActor
final class UnsubscribeAttemptTests: XCTestCase {
    private var tempRoot: URL!

    override func setUp() async throws {
        tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("unsub-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        BundledTools.supportDirectoryOverride = tempRoot
    }

    override func tearDown() async throws {
        BundledTools.supportDirectoryOverride = nil
        try? FileManager.default.removeItem(at: tempRoot)
    }

    private func makeSubscription(id: String = "list@example.com") -> Subscription {
        Subscription(id: id, senderName: "Example List", senderEmail: id,
                     info: UnsubscribeInfo(listUnsubscribe: "<https://example.com/unsub>", post: "List-Unsubscribe=One-Click")!,
                     lastSubject: "Hello", lastSeen: Date())
    }

    // MARK: - Store behavior

    func testFailedAttemptDoesNotMarkUnsubscribed() {
        let store = SubscriptionStore()
        store.record(makeSubscription())
        let failed = UnsubscribeAttempt(date: Date(), method: .oneClick,
                                        target: "https://example.com/unsub",
                                        httpStatus: 500, succeeded: false)
        store.recordAttempt(failed, for: "list@example.com", markUnsubscribed: false)

        let sub = store.items["list@example.com"]
        XCTAssertEqual(sub?.unsubscribed, false, "a failed POST must not report success")
        XCTAssertEqual(sub?.attemptLog.count, 1)
        XCTAssertEqual(sub?.attemptLog.last?.httpStatus, 500)
    }

    func testManualVerdict_togglesBothDirections() {
        // Hand-offs (browser/mailto) no longer flip the flag — the row's
        // "Mark as Unsubscribed" is the user's word, recordable both ways.
        let store = SubscriptionStore()
        store.record(makeSubscription())
        let handOff = UnsubscribeAttempt(date: Date(), method: .browser,
                                         target: "https://example.com/unsub")
        store.recordAttempt(handOff, for: "list@example.com", markUnsubscribed: false)
        XCTAssertEqual(store.items["list@example.com"]?.unsubscribed, false,
                       "a hand-off is not a completion")
        store.setUnsubscribed("LIST@example.com", true)
        XCTAssertEqual(store.items["list@example.com"]?.unsubscribed, true)
        store.setUnsubscribed("list@example.com", false)
        XCTAssertEqual(store.items["list@example.com"]?.unsubscribed, false)
    }

    func testSuccessfulAttemptMarksUnsubscribedAndKeepsRecord() {
        let store = SubscriptionStore()
        store.record(makeSubscription())
        let ok = UnsubscribeAttempt(date: Date(), method: .oneClick,
                                    target: "https://example.com/unsub",
                                    httpStatus: 202, responseSnippet: "OK", succeeded: true)
        store.recordAttempt(ok, for: "LIST@EXAMPLE.COM", markUnsubscribed: true)

        let sub = store.items["list@example.com"]
        XCTAssertEqual(sub?.unsubscribed, true)
        XCTAssertEqual(sub?.attemptLog.last?.responseSnippet, "OK")
    }

    func testAttemptHistoryIsBounded() {
        let store = SubscriptionStore()
        store.record(makeSubscription())
        for i in 0..<(SubscriptionStore.attemptCap + 5) {
            let a = UnsubscribeAttempt(date: Date(), method: .oneClick,
                                       target: "https://example.com/unsub",
                                       httpStatus: 500 + i, succeeded: false)
            store.recordAttempt(a, for: "list@example.com", markUnsubscribed: false)
        }
        let log = store.items["list@example.com"]?.attemptLog ?? []
        XCTAssertEqual(log.count, SubscriptionStore.attemptCap, "history must stay bounded")
        XCTAssertEqual(log.last?.httpStatus, 500 + SubscriptionStore.attemptCap + 4,
                       "the newest attempts survive the cap")
    }

    func testAttemptForUnknownKeyIsIgnored() {
        let store = SubscriptionStore()
        let a = UnsubscribeAttempt(date: Date(), method: .browser, target: "https://x.example")
        store.recordAttempt(a, for: "nobody@example.com", markUnsubscribed: true)
        XCTAssertNil(store.items["nobody@example.com"])
    }

    // MARK: - Persistence & migration

    func testAttemptsSurviveReload() {
        let store = SubscriptionStore()
        store.record(makeSubscription())
        let a = UnsubscribeAttempt(date: Date(), method: .oneClick,
                                   target: "https://example.com/unsub",
                                   httpStatus: 429, error: nil,
                                   responseSnippet: "slow down", succeeded: false)
        store.recordAttempt(a, for: "list@example.com", markUnsubscribed: false)

        let reloaded = SubscriptionStore()
        let sub = reloaded.items["list@example.com"]
        XCTAssertEqual(sub?.attemptLog.last?.httpStatus, 429)
        XCTAssertEqual(sub?.attemptLog.last?.responseSnippet, "slow down")
        XCTAssertEqual(sub?.unsubscribed, false)
    }

    func testLegacyStoreWithoutAttemptsKeyDecodes() throws {
        // A pre-0.0.47 subscriptions.json — no `attempts` key anywhere.
        let legacy = """
        {"list@example.com": {"id": "list@example.com", "senderName": "Example",
         "senderEmail": "list@example.com",
         "info": {"httpURL": "https://example.com/unsub", "oneClick": true},
         "lastSubject": "Hi", "lastSeen": "2026-07-01T12:00:00Z", "unsubscribed": true}}
        """
        try Data(legacy.utf8).write(to: tempRoot.appendingPathComponent("subscriptions.json"))

        let store = SubscriptionStore()
        let sub = store.items["list@example.com"]
        XCTAssertNotNil(sub, "legacy stores must keep loading")
        XCTAssertEqual(sub?.unsubscribed, true)
        XCTAssertEqual(sub?.attemptLog, [], "missing attempts key reads as empty history")
    }
}
