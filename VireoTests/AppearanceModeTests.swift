import XCTest
@testable import Vireo

final class AppearanceModeTests: XCTestCase {

    func testSystemFollowsSystem() {
        XCTAssertNil(AppearanceMode.system.nsAppearance)
    }

    func testLightAndDarkPinNamedAppearances() {
        XCTAssertEqual(AppearanceMode.light.nsAppearance?.name, .aqua)
        XCTAssertEqual(AppearanceMode.dark.nsAppearance?.name, .darkAqua)
    }

    func testUnknownRawValueFallsBackToSystem() {
        XCTAssertEqual(AppearanceMode.from("solarized"), .system)
        XCTAssertEqual(AppearanceMode.from(""), .system)
    }

    func testRoundTripRawValues() {
        for mode in AppearanceMode.allCases {
            XCTAssertEqual(AppearanceMode.from(mode.rawValue), mode)
        }
    }
}
