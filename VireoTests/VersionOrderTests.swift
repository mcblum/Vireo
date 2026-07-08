import XCTest
@testable import Vireo

/// The What's New gate must trigger on a *newer* version, never on mere difference
/// (an older dev build alternating with the installed release used to ping-pong the
/// window). These pin the numeric ordering that fixed it.
final class VersionOrderTests: XCTestCase {

    func testNewerBeatsOlderNumerically() {
        // The exact regression: 0.0.25 must be newer than 0.0.9 (string compare
        // would put "0.0.25" < "0.0.9" because '2' < '9').
        XCTAssertTrue(VersionOrder.isNewer("0.0.25", than: "0.0.9"))
        XCTAssertTrue(VersionOrder.isNewer("0.0.25", than: "0.0.24"))
        XCTAssertTrue(VersionOrder.isNewer("0.1.0", than: "0.0.99"))
        XCTAssertTrue(VersionOrder.isNewer("1.0.0", than: "0.9.9"))
    }

    func testOlderIsNotNewer() {
        // The ping-pong case: an older dev build must NOT re-arm the window.
        XCTAssertFalse(VersionOrder.isNewer("0.0.23", than: "0.0.24"))
        XCTAssertFalse(VersionOrder.isNewer("0.0.9", than: "0.0.25"))
    }

    func testEqualIsNotNewer() {
        XCTAssertFalse(VersionOrder.isNewer("0.0.25", than: "0.0.25"))
    }

    func testZeroPaddingShorterVersions() {
        XCTAssertEqual(VersionOrder.compare("1.0", "1.0.0"), .orderedSame)
        XCTAssertTrue(VersionOrder.isNewer("1.0.1", than: "1.0"))
        XCTAssertFalse(VersionOrder.isNewer("1.0", than: "1.0.1"))
    }

    func testNonNumericFieldsSortAsZero() {
        // Crash-safety: a non-numeric field (a stray build suffix) can't crash the
        // compare — the WHOLE field parses to 0. Real marketing versions are always
        // clean dotted numerics, so this only ever matters as a guard.
        XCTAssertEqual(VersionOrder.components("0.0.25-beta"), [0, 0, 0])
        // ⇒ "0.0.25-beta" ([0,0,0]) sorts below a clean "0.0.25" ([0,0,25]).
        XCTAssertEqual(VersionOrder.compare("0.0.25-beta", "0.0.25"), .orderedAscending)
        XCTAssertTrue(VersionOrder.isNewer("0.0.26", than: "0.0.24"))
    }

    func testCompareResults() {
        XCTAssertEqual(VersionOrder.compare("0.0.24", "0.0.25"), .orderedAscending)
        XCTAssertEqual(VersionOrder.compare("0.0.25", "0.0.24"), .orderedDescending)
        XCTAssertEqual(VersionOrder.compare("0.0.25", "0.0.25"), .orderedSame)
    }
}
