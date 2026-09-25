import XCTest
@testable import Vireo

/// `AppState.newsletterSenders` is read repeatedly from inside view bodies
/// (search-query getters), and `SubscriptionStore.all` sorts the whole
/// dictionary by `lastSeen` on every call — measurable cost on a large store
/// (subscriptions.json runs ~264KB for a heavy inbox). `SubscriptionStore`
/// caches a lowercased sender-email list, recomputed only when `items`
/// changes (no sort needed for that list), and `newsletterSenders` reads the
/// cache instead. No isolation seam needed — `SubscriptionStore` touches
/// `BundledTools.supportDirectory` only for its own load/persist, which these
/// tests don't exercise (a fresh in-memory store, never `load()`ed against
/// disk state that matters here).
@MainActor
final class SubscriptionStoreSenderCacheTests: XCTestCase {
    private func sub(_ email: String, seen: Date = Date()) -> Subscription {
        Subscription(id: email.lowercased(), senderName: "Sender",
                     senderEmail: email, info: UnsubscribeInfo(),
                     lastSubject: "Hi", lastSeen: seen)
    }

    func test_cachedSenders_emptyForAFreshStore() {
        let store = SubscriptionStore()
        XCTAssertEqual(store.cachedSenderEmailsLowercased, [])
    }

    func test_cachedSenders_updateAfterRecord_andAreLowercased() {
        let store = SubscriptionStore()

        store.record(sub("Newsletter@Example.COM"))

        XCTAssertEqual(store.cachedSenderEmailsLowercased, ["newsletter@example.com"])
    }

    func test_cachedSenders_reflectMultipleRecords() {
        let store = SubscriptionStore()

        store.record(sub("A@Example.com"))
        store.record(sub("B@Example.com"))

        XCTAssertEqual(Set(store.cachedSenderEmailsLowercased), Set(["a@example.com", "b@example.com"]))
    }

    func test_cachedSenders_updateAfterRemove() {
        let store = SubscriptionStore()
        store.record(sub("Gone@Example.com"))
        XCTAssertEqual(store.cachedSenderEmailsLowercased, ["gone@example.com"])

        store.remove("gone@example.com")

        XCTAssertEqual(store.cachedSenderEmailsLowercased, [])
    }

    func test_cachedSenders_unaffectedByAttemptOrUnsubscribeMutations() {
        // These mutate an existing entry in place (same sender), not the
        // sender set — the cache should still reflect exactly one sender.
        let store = SubscriptionStore()
        store.record(sub("Still@Example.com"))

        store.setUnsubscribed("still@example.com", true)
        store.recordAttempt(UnsubscribeAttempt(date: Date(), method: .mailto, target: "still@example.com"),
                             for: "still@example.com", markUnsubscribed: false)

        XCTAssertEqual(store.cachedSenderEmailsLowercased, ["still@example.com"])
    }
}
