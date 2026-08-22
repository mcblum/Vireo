import XCTest
@testable import Vireo

/// Pins the smoke's expectations to the real UI enums, so drift fails HERE —
/// in the suite CI always runs — instead of silently failing a smoke job
/// that's often skipped. Born 2026-08-22: the smoke asserted a Settings tab
/// named "Assistant" for three releases after the 0.0.65 rename to
/// "AI Assistant", and nothing flagged it.
final class SmokeExpectationsTests: XCTestCase {

    @MainActor
    func test_everyExpectedSettingsPaneExistsInTheTabEnum() {
        let tabs = Set(SettingsView.Tab.allCases.map(\.id))
        for expected in SmokeTest.expectedSettingsPanes {
            XCTAssertTrue(tabs.contains(expected),
                          "smoke expects Settings pane \"\(expected)\" but SettingsView.Tab has no such raw value — update SmokeTest.expectedSettingsPanes alongside the rename")
        }
    }

    @MainActor
    func test_expectedPanesHaveNoDuplicates() {
        let expected = SmokeTest.expectedSettingsPanes
        XCTAssertEqual(expected.count, Set(expected).count)
    }
}
