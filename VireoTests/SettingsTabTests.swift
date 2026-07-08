import XCTest
@testable import Vireo

/// The Settings sidebar is built from `SettingsView.Tab.sections`. If a pane is
/// added to the `Tab` enum but forgotten in `sections` (or listed twice), it would
/// silently vanish from / duplicate in the sidebar — these pin that it can't.
final class SettingsTabTests: XCTestCase {

    func test_everyTabAppearsInExactlyOneSection() {
        let listed = SettingsView.Tab.sections.flatMap(\.tabs)
        // Every case present…
        XCTAssertEqual(Set(listed), Set(SettingsView.Tab.allCases),
                       "a Tab case is missing from (or foreign to) Tab.sections")
        // …exactly once (no duplicates across sections).
        XCTAssertEqual(listed.count, SettingsView.Tab.allCases.count,
                       "a Tab case appears in more than one section")
    }

    func test_everyTabHasANonEmptyIcon() {
        for tab in SettingsView.Tab.allCases {
            XCTAssertFalse(tab.icon.isEmpty, "\(tab) has no sidebar icon")
        }
    }
}
