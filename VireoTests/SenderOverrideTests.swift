import XCTest
@testable import Vireo

/// The per-sender screening override store (the is:human correction loop).
@MainActor
final class SenderOverrideTests: XCTestCase {

    private var url: URL!

    override func setUp() {
        super.setUp()
        url = FileManager.default.temporaryDirectory
            .appendingPathComponent("overrides-\(UUID().uuidString).json")
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: url)
        super.tearDown()
    }

    func test_setAndGet_caseInsensitive() {
        let store = SenderOverrideStore(url: url)
        XCTAssertTrue(store.set(.automated, for: "Rallly@Polls.Example.COM"))
        XCTAssertEqual(store.verdict(for: "rallly@polls.example.com"), .automated)
        XCTAssertEqual(store.verdict(for: "RALLLY@polls.example.com"), .automated)
    }

    func test_redundantSet_reportsNoChange() {
        let store = SenderOverrideStore(url: url)
        XCTAssertTrue(store.set(.person, for: "a@b.com"))
        XCTAssertFalse(store.set(.person, for: "a@b.com"))   // no change → caller skips re-screen
        XCTAssertFalse(store.set(nil, for: "never-added@b.com"))
    }

    func test_clearRemovesOverride() {
        let store = SenderOverrideStore(url: url)
        store.set(.automated, for: "nas@synology.local")
        XCTAssertTrue(store.set(nil, for: "nas@synology.local"))
        XCTAssertNil(store.verdict(for: "nas@synology.local"))
        XCTAssertTrue(store.overrides.isEmpty)
    }

    func test_switchingVerdictReplaces() {
        let store = SenderOverrideStore(url: url)
        store.set(.automated, for: "a@b.com")
        XCTAssertTrue(store.set(.person, for: "a@b.com"))
        XCTAssertEqual(store.verdict(for: "a@b.com"), .person)
    }

    func test_persistsAcrossReload() {
        let first = SenderOverrideStore(url: url)
        first.set(.automated, for: "rallly@polls.example.com")
        first.set(.person, for: "friend@newsletter-tool.com")

        let reloaded = SenderOverrideStore(url: url)
        XCTAssertEqual(reloaded.verdict(for: "rallly@polls.example.com"), .automated)
        XCTAssertEqual(reloaded.verdict(for: "friend@newsletter-tool.com"), .person)
        XCTAssertEqual(reloaded.overrides.count, 2)
    }
}
