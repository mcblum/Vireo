import XCTest
import Combine
@testable import Vireo

/// The Dock icon's unread badge (0.0.86): the All Accounts unread count on the
/// system's red badge, off via Settings ▸ Notifications. Driven through a
/// subject and a throwaway defaults suite — never the real Dock tile or the
/// user's preferences.
@MainActor
final class DockBadgeTests: XCTestCase {

    private var suiteName: String!
    private var defaults: UserDefaults!
    private var written: [String?] = []

    override func setUp() {
        super.setUp()
        suiteName = "vireo-dockbadge-\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)
        written = []
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suiteName)
        super.tearDown()
    }

    private func makeBadge(_ unread: CurrentValueSubject<Int, Never>) -> DockBadge {
        DockBadge(unread: unread.eraseToAnyPublisher(), defaults: defaults,
                  hooks: .init(setLabel: { [unowned self] in self.written.append($0) }))
    }

    func test_label() {
        XCTAssertEqual(DockBadge.label(unread: 7, enabled: true), "7")
        XCTAssertNil(DockBadge.label(unread: 0, enabled: true), "nothing unread → no badge, not an empty dot")
        XCTAssertNil(DockBadge.label(unread: 7, enabled: false))
    }

    func test_onByDefault() {
        XCTAssertTrue(defaults.showDockBadge)
    }

    func test_followsTheCount() {
        let unread = CurrentValueSubject<Int, Never>(3)
        let badge = makeBadge(unread)
        badge.start()
        unread.send(3)      // no change → no write
        unread.send(0)
        unread.send(12)

        XCTAssertEqual(written, ["3", nil, "12"])
    }

    func test_turningTheSettingOffClearsTheBadgeAndOnRestoresIt() {
        let unread = CurrentValueSubject<Int, Never>(5)
        let badge = makeBadge(unread)
        badge.start()

        defaults.set(false, forKey: DockBadge.enabledKey)
        unread.send(6)      // still off: nothing shown
        defaults.set(true, forKey: DockBadge.enabledKey)

        XCTAssertEqual(written, ["5", nil, "6"])
    }

    func test_startIsIdempotent() {
        let unread = CurrentValueSubject<Int, Never>(2)
        let badge = makeBadge(unread)
        badge.start()
        badge.start()

        XCTAssertEqual(written, ["2"])
    }
}
