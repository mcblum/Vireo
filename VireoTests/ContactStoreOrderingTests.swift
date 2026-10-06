import XCTest
@testable import Vireo

/// #20 moved ContactStore's merge, sort and cache write off the main actor,
/// which means results can now finish out of order. These pin the ordering
/// guarantees that replace "everything ran in sequence on main":
/// scans chain (the second sees the first's commit), only the newest
/// republish publishes, and cache saves land in the order they were made.
/// No sleeps: each test waits on the store's own publisher or awaits.
@MainActor
final class ContactStoreOrderingTests: XCTestCase {

    private static let t0 = Date(timeIntervalSince1970: 1_780_000_000)
    private let me = Account(displayName: "Me", address: "me@mine.example", username: "me@mine.example",
                             server: "S", maildir: "mine", keychainService: "k")
    private let meAddress = EmailAddress(name: "Me", address: "me@mine.example")
    private let pete = EmailAddress(name: "Pete Morrow", address: "pete@x.example")

    private func store(_ index: FakeNotmuchIndex) -> ContactStore {
        let rules = SenderRuleStore(url: BundledTools.supportDirectory.appendingPathComponent("rules.json"))
        let accounts = [me]
        return ContactStore(notmuch: index, senderRules: rules, hooks: .init(
            accounts: { accounts }, backgroundWork: { _ in }, rebuildSpamFilter: {}))
    }

    private func seededIndex() -> FakeNotmuchIndex {
        FakeNotmuchIndex([
            .init(id: "s1", threadID: "T1", from: meAddress, to: [pete],
                  date: Self.t0, folders: ["mine/INBOX"]),
        ])
    }

    /// Wait (no sleep) until the published list satisfies `condition`.
    private func waitForContacts(_ store: ContactStore, _ condition: @escaping ([Contact]) -> Bool) async {
        for await list in store.$contacts.values where condition(list) { return }
    }

    func test_twoScansBackToBack_runInOrder_andTheSecondBuildsOnTheFirst() async {
        let index = seededIndex()
        let contacts = store(index)

        async let first: Void = contacts.scanAfterSync()
        async let second: Void = contacts.scanAfterSync()
        _ = await (first, second)

        // Run side by side, BOTH would be whole-store scans (neither had
        // stamped yet). Chained, the second starts after the first committed
        // and stamped, so it is the date-scoped top-up — and starts after it.
        let methods = await index.calls.map(\.method)
        XCTAssertEqual(methods.filter { $0 == "recipientCounts" }.count, 1, "\(methods)")
        XCTAssertEqual(methods.filter { $0 == "recipients" }.count, 1, "\(methods)")
        let lastFull = methods.lastIndex(of: "recipientCounts") ?? .max
        let firstTopUp = methods.firstIndex(of: "recipients") ?? -1
        XCTAssertLessThan(lastFull, firstTopUp, "the top-up must not start before the full scan finished")
        XCTAssertEqual(contacts.contacts.map(\.address).sorted(), ["me@mine.example", "pete@x.example"])
    }

    func test_backToBackEdits_publishTheLaterState() async {
        let contacts = store(FakeNotmuchIndex())

        contacts.saveContact(name: "Ann Early", address: "ann@x.example")
        contacts.deleteContact(address: "ann@x.example")
        contacts.saveContact(name: "Bo Later", address: "bo@x.example")
        await waitForContacts(contacts) { $0.contains { $0.address == "bo@x.example" } }

        XCTAssertEqual(contacts.contacts.map(\.address), ["bo@x.example"],
                       "an older merge finishing late must never bring back a deleted contact")
    }

    func test_cacheWriter_laterSaveWins() async throws {
        let url = BundledTools.supportDirectory.appendingPathComponent("ordering-cache.json")
        let writer = ContactCacheWriter()
        let early = [Contact(address: "early@x.example", name: nil, seenCount: 1, lastSeen: Self.t0)]
        let late = [Contact(address: "late@x.example", name: nil, seenCount: 1, lastSeen: Self.t0)]

        writer.save(early, to: url)
        writer.save(late, to: url)
        await writer.flush()

        let onDisk = try JSONDecoder().decode([Contact].self, from: Data(contentsOf: url))
        XCTAssertEqual(onDisk.map(\.address), ["late@x.example"])
        let loaded = await writer.load(from: url)
        XCTAssertEqual(loaded?.map(\.address), ["late@x.example"])
    }

    func test_scanCompletes_withItsCacheOnDisk() async throws {
        let contacts = store(seededIndex())

        await contacts.scanAfterSync()

        let url = BundledTools.supportDirectory.appendingPathComponent("contacts-cache.json")
        let onDisk = try JSONDecoder().decode([Contact].self, from: Data(contentsOf: url))
        XCTAssertEqual(Set(onDisk.map(\.address)), ["me@mine.example", "pete@x.example"])
    }
}
