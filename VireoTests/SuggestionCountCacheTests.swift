import XCTest
@testable import Vireo

/// Tests for `SuggestionCountCache` — the memo behind the search dropdown's
/// live counts (typing must not re-spawn identical `notmuch count`
/// subprocesses on the interactive lane).
final class SuggestionCountCacheTests: XCTestCase {

    // MARK: keying

    func test_key_distinguishesEveryCountInput() {
        // Arrange — three keys that would each yield a different notmuch answer.
        let base = SuggestionCountCache.key(terms: "from:kess", scope: "tag:inbox", includeSnoozed: false)

        // Assert — changing any input changes the key.
        XCTAssertNotEqual(base, SuggestionCountCache.key(terms: "from:matt", scope: "tag:inbox", includeSnoozed: false))
        XCTAssertNotEqual(base, SuggestionCountCache.key(terms: "from:kess", scope: "tag:sent", includeSnoozed: false))
        XCTAssertNotEqual(base, SuggestionCountCache.key(terms: "from:kess", scope: "tag:inbox", includeSnoozed: true))
    }

    func test_key_isStableForIdenticalInputs() {
        XCTAssertEqual(SuggestionCountCache.key(terms: "is:unread", scope: "tag:inbox", includeSnoozed: true),
                       SuggestionCountCache.key(terms: "is:unread", scope: "tag:inbox", includeSnoozed: true))
    }

    // MARK: hit / miss / overwrite

    func test_miss_returnsNil() {
        let cache = SuggestionCountCache()

        XCTAssertNil(cache.value(for: "absent"))
    }

    func test_set_thenValue_returnsTheCount() {
        var cache = SuggestionCountCache()

        cache.set(42, for: "k")

        XCTAssertEqual(cache.value(for: "k"), 42)
    }

    func test_set_overwritesAndRefreshesTheEntry() {
        var cache = SuggestionCountCache(ttl: 30)
        let t0 = Date()

        cache.set(1, for: "k", now: t0)
        // Re-set near expiry; the entry's clock restarts.
        cache.set(2, for: "k", now: t0.addingTimeInterval(29))

        XCTAssertEqual(cache.value(for: "k", now: t0.addingTimeInterval(58)), 2)
    }

    // MARK: TTL

    func test_entryOlderThanTTL_isAMiss() {
        var cache = SuggestionCountCache(ttl: 30)
        let t0 = Date()

        cache.set(7, for: "k", now: t0)

        XCTAssertEqual(cache.value(for: "k", now: t0.addingTimeInterval(29)), 7)
        XCTAssertNil(cache.value(for: "k", now: t0.addingTimeInterval(31)))
    }

    // MARK: capacity

    func test_atCapacity_evictsTheOldestEntry() {
        var cache = SuggestionCountCache(ttl: 1000, cap: 2)
        let t0 = Date()

        cache.set(1, for: "oldest", now: t0)
        cache.set(2, for: "middle", now: t0.addingTimeInterval(1))
        cache.set(3, for: "newest", now: t0.addingTimeInterval(2))

        XCTAssertNil(cache.value(for: "oldest", now: t0.addingTimeInterval(3)))
        XCTAssertEqual(cache.value(for: "middle", now: t0.addingTimeInterval(3)), 2)
        XCTAssertEqual(cache.value(for: "newest", now: t0.addingTimeInterval(3)), 3)
        XCTAssertEqual(cache.count, 2)
    }

    func test_atCapacity_reSettingAnExistingKey_evictsNothing() {
        var cache = SuggestionCountCache(ttl: 1000, cap: 2)
        let t0 = Date()

        cache.set(1, for: "a", now: t0)
        cache.set(2, for: "b", now: t0.addingTimeInterval(1))
        cache.set(9, for: "a", now: t0.addingTimeInterval(2))   // update, not insert

        XCTAssertEqual(cache.value(for: "a", now: t0.addingTimeInterval(3)), 9)
        XCTAssertEqual(cache.value(for: "b", now: t0.addingTimeInterval(3)), 2)
    }
}
