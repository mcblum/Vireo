import XCTest
@testable import Vireo

/// ContactStore at a 30k book (#20): `republish()` (merge three sources +
/// rank sort), the scans that call it (with the 2.3 MB cache encode + write),
/// and `ContactMatcher.match` — which runs per keystroke in the To: field, on
/// main. Since #20 the merge, sort, harvest and cache I/O run off main; the
/// main-thread budgets pin that only the final `contacts` assignment is left.
@MainActor
final class PerfContactsTests: XCTestCase {

    /// The merge + rank sort alone (off main since #20), 30k contacts. Measured under load on
    /// 2026-10-06 (Debug, load avg 8–12: other agents building): median 225–235 ms. Budget ≈ 3×.
    /// Re-baseline on a quiet machine.
    static let republishBudgetMs = 750

    /// A republish as an edit drives it (save → publish), main thread only. Measured under load
    /// on 2026-10-06 after #20: longest block 6 ms, wall 234 ms (was the whole ~230 ms merge on
    /// main). Main at the 50 ms floor, wall ≈ 3×.
    static let republishMainBudget = PerfBudget(mainThreadMs: 50, wallMs: 750)

    /// The whole-store scan (daily, or on a harvest-version bump): harvest + republish + cache
    /// encode/write. Measured under load on 2026-10-06 (Debug, load avg 8–12): before #20 longest
    /// block 327 ms, wall 329 ms; after, longest block 6 ms, wall 271 ms. Main at the 50 ms floor,
    /// wall ≈ 3×.
    static let fullScanBudget = PerfBudget(mainThreadMs: 50, wallMs: 900)

    /// The per-sync top-up with 40 arrivals over a 30k book: merge + republish + cache
    /// encode/write. Measured under load on 2026-10-06 (Debug, load avg 8–12): before #20 longest
    /// block 319 ms, wall 430 ms; after, longest block 0 ms, wall 274 ms. Main at the 50 ms
    /// floor, wall ≈ 3×.
    static let incrementalBudget = PerfBudget(mainThreadMs: 50, wallMs: 900)

    /// One keystroke's match over 30k contacts (median over a typing run). Measured under load on
    /// 2026-10-06 (Debug, load avg 8–12: other agents building): median 50 ms. Budget ≈ 3×.
    /// Re-baseline on a quiet machine.
    static let matchBudgetMs = 150

    private func primedStore() async -> (ContactStore, FakeNotmuchIndex) {
        let index = FakeNotmuchIndex()
        let store = await PerfEngines.contactStore(index)
        await store.scanAfterSync()
        XCTAssertGreaterThanOrEqual(store.contacts.count, PerfScale.contacts)
        return (store, index)
    }

    /// The merge + rank sort itself — off main since #20, still pinned so it
    /// can't get several times slower unnoticed.
    func test_republish_merge_30kContacts() async {
        let (store, _) = await primedStore()
        let harvested = store.contacts

        let merge = { _ = ContactIndexBuilder.merged(harvested: harvested, addressBook: [], userCreated: []) }
        let median = medianMs { merge() }
        measure(metrics: [XCTClockMetric(), XCTCPUMetric()]) { merge() }

        print("[perf] contacts republish merge (30k, off main): median \(median) ms — budget \(Self.republishBudgetMs) ms")
        XCTAssertLessThanOrEqual(median, Self.republishBudgetMs)
    }

    /// What a republish still asks of the main thread (the final assignment),
    /// driven the way an edit does: save a contact, wait for it to publish.
    func test_republish_mainThread_30kContacts() async {
        let (store, _) = await primedStore()
        let before = store.contacts.count

        let report = await MainThreadBudget.measure {
            store.saveContact(name: "Zed Newcomer", address: "zed@new.example")
            for await list in store.$contacts.values where list.contains(where: { $0.address == "zed@new.example" }) {
                break
            }
        }

        XCTAssertEqual(store.contacts.count, before + 1)
        assertWithinBudget(report, "contacts republish (30k, main thread)", Self.republishMainBudget)
    }

    func test_fullScan_30kContacts() async {
        let index = FakeNotmuchIndex()
        let store = await PerfEngines.contactStore(index)

        let report = await MainThreadBudget.measure { await store.scanAfterSync() }

        XCTAssertGreaterThanOrEqual(store.contacts.count, PerfScale.contacts)
        assertWithinBudget(report, "contacts full scan (30k)", Self.fullScanBudget)
    }

    func test_incrementalScan_40Arrivals_over30k() async {
        let (store, index) = await primedStore()
        await index.add(PerfEngines.newArrivals(40))
        let before = store.contacts.count

        let report = await MainThreadBudget.measure { await store.scanAfterSync() }

        XCTAssertGreaterThan(store.contacts.count, before, "the new correspondents were folded in")
        assertWithinBudget(report, "contacts incremental scan (30k + 40)", Self.incrementalBudget)
    }

    func test_matcher_perKeystroke_30kContacts() async {
        let (store, _) = await primedStore()
        let matcher = ContactMatcher(contacts: store.contacts)
        let typing = ["p", "pe", "pet", "pete", "pete m", "pete mo", "gmail", "lind"]

        let median = medianMs(iterations: 3) {
            for text in typing { _ = matcher.match(text, limit: 6) }
        } / typing.count
        measure(metrics: [XCTClockMetric(), XCTCPUMetric()]) { _ = matcher.match("pete", limit: 6) }

        XCTAssertEqual(matcher.match("pete morrow", limit: 6).first?.name, "Pete Morrow")
        print("[perf] contact match per keystroke (30k): median \(median) ms — budget \(Self.matchBudgetMs) ms")
        XCTAssertLessThanOrEqual(median, Self.matchBudgetMs)
    }
}
