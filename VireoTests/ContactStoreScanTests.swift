import XCTest
@testable import Vireo

/// ContactStore's post-sync scan, against the in-memory index (#28). Until
/// the protocol existed the store could only be driven over a real notmuch
/// store, so the scan itself — the poisoning guard, the background lane, the
/// emailed-rank harvest, the warm-start cache — had no test of its own.
/// Real-notmuch behaviour (an empty recipients query never widening to "*")
/// stays pinned in ContactScanPoisoningTests.
@MainActor
final class ContactStoreScanTests: XCTestCase {

    private static let t0 = Date(timeIntervalSince1970: 1_780_000_000)
    private let me = Account(displayName: "Me", address: "me@mine.example", username: "me@mine.example",
                             server: "S", maildir: "mine", keychainService: "k")

    private static func msg(_ id: String, from: EmailAddress, to: [EmailAddress],
                            minutes: Double) -> FakeNotmuchIndex.Message {
        .init(id: id, threadID: "T-\(id)", from: from, to: to,
              date: t0.addingTimeInterval(minutes * 60), folders: ["mine/INBOX"])
    }

    private let meAddress = EmailAddress(name: "Me", address: "me@mine.example")
    private let pete = EmailAddress(name: "Pete Morrow", address: "pete@x.example")
    private let stranger = EmailAddress(name: "Gutter Bros", address: "sales@gutter.example")

    private func seededIndex() -> FakeNotmuchIndex {
        FakeNotmuchIndex([
            Self.msg("s1", from: meAddress, to: [pete], minutes: 1),
            Self.msg("s2", from: meAddress, to: [pete], minutes: 2),
            Self.msg("r1", from: pete, to: [meAddress], minutes: 3),
            Self.msg("x1", from: stranger, to: [meAddress], minutes: 4),
        ])
    }

    private func store(_ index: FakeNotmuchIndex, accounts: [Account]) -> ContactStore {
        let rules = SenderRuleStore(url: BundledTools.supportDirectory.appendingPathComponent("rules.json"))
        return ContactStore(notmuch: index, senderRules: rules, hooks: .init(
            accounts: { accounts }, backgroundWork: { _ in }, rebuildSpamFilter: {}))
    }

    func test_scan_withNoAccounts_touchesNothing() async {
        let index = seededIndex()
        let contacts = store(index, accounts: [])

        await contacts.scanAfterSync()

        let calls = await index.calls
        XCTAssertTrue(calls.isEmpty,
                      "an unprimed account list must not harvest at all — the 2026-08-03 poisoning")
        XCTAssertTrue(contacts.contacts.isEmpty)
    }

    func test_fullScan_ranksPeopleYouWriteTo_andRunsOnTheBackgroundLane() async throws {
        let index = seededIndex()
        let contacts = store(index, accounts: [me])

        await contacts.scanAfterSync()   // no full-scan stamp yet → the whole-store pass

        let byAddress = Dictionary(uniqueKeysWithValues: contacts.contacts.map { ($0.address, $0) })
        XCTAssertEqual(byAddress["pete@x.example"]?.seenCount, 102, "100 = emailed, + how often (twice)")
        XCTAssertEqual(byAddress["pete@x.example"]?.name, "Pete Morrow")
        XCTAssertEqual(byAddress["sales@gutter.example"]?.seenCount, 1, "a sender you never wrote to")
        XCTAssertEqual(contacts.contacts.first?.address, "pete@x.example", "your correspondent outranks")
        let lanes = await index.lanes()
        XCTAssertEqual(lanes, [.background], "a whole-store address pass must never hold the interactive gate")
        let cache = BundledTools.supportDirectory.appendingPathComponent("contacts-cache.json")
        XCTAssertTrue(FileManager.default.fileExists(atPath: cache.path), "the warm-start cache is written")
    }

    func test_incrementalScan_afterAFullOne_isDateScoped() async throws {
        let index = seededIndex()
        let contacts = store(index, accounts: [me])
        await contacts.scanAfterSync()
        await index.resetCalls()

        await contacts.scanAfterSync()   // full scan stamped moments ago → the top-up

        let calls = await index.calls
        XCTAssertEqual(Set(calls.map(\.method)), ["recipients", "addresses"])
        XCTAssertTrue(calls.allSatisfy { $0.query.contains("date:@") }, "\(calls)")
        XCTAssertTrue(calls.allSatisfy { $0.lane == .background })
    }
}
