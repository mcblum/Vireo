import XCTest
@testable import Vireo

@MainActor
final class SenderKindStoreTests: XCTestCase {
    private func tempURL() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("sender-kinds-\(UUID().uuidString).json")
    }

    func test_setAndGet_isCaseAndWhitespaceInsensitive() {
        let store = SenderKindStore(url: tempURL())
        store.set("Notify@BenchApp.com", .notification)
        XCTAssertEqual(store.kind(for: "notify@benchapp.com"), .notification)
        XCTAssertEqual(store.kind(for: "  NOTIFY@benchapp.com "), .notification)
        XCTAssertNil(store.kind(for: "someone@else.com"))
    }

    func test_set_replacesPriorRuling() {
        let store = SenderKindStore(url: tempURL())
        store.set("a@b.com", .receipt)
        store.set("a@b.com", .notification)
        XCTAssertEqual(store.kind(for: "a@b.com"), .notification)
        XCTAssertEqual(store.rules.count, 1)
    }

    func test_set_rejectsOtherAndEmpty() {
        let store = SenderKindStore(url: tempURL())
        store.set("a@b.com", .other)   // .other is not a Flock
        store.set("", .receipt)
        XCTAssertTrue(store.rules.isEmpty)
    }

    func test_remove() {
        let store = SenderKindStore(url: tempURL())
        store.set("a@b.com", .receipt)
        store.remove("A@B.com")
        XCTAssertNil(store.kind(for: "a@b.com"))
    }

    func test_persistsAcrossInstances() {
        let url = tempURL()
        let s1 = SenderKindStore(url: url)
        s1.set("a@b.com", .travel)
        let s2 = SenderKindStore(url: url)
        XCTAssertEqual(s2.kind(for: "a@b.com"), .travel)
    }

    func test_load_dropsUnknownSlug() throws {
        let url = tempURL()
        try #"{"a@b.com":"spaceship","c@d.com":"receipt"}"#.data(using: .utf8)!.write(to: url)
        let store = SenderKindStore(url: url)
        XCTAssertNil(store.kind(for: "a@b.com"))          // unknown slug dropped
        XCTAssertEqual(store.kind(for: "c@d.com"), .receipt)
    }

    func test_snapshot_isAddressToSlug() {
        let store = SenderKindStore(url: tempURL())
        store.set("a@b.com", .newsletter)
        XCTAssertEqual(store.snapshot(), ["a@b.com": "newsletter"])
    }
}
