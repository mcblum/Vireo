import XCTest
import SwiftUI
@testable import Vireo

/// FlowLayout's geometry contract, hosted for real (the Layout protocol can't
/// be driven without live subviews). Two behaviors are load-bearing:
///
/// - Default: children are measured at their ideal size and the layout claims
///   the full proposed width — the compose header depends on this (its text
///   field must NOT stretch to a whole row, and the row must stay a full-width
///   click-to-focus target).
/// - `fitsWidth` (the chip strips): children are measured against the
///   container's width, so a nested FlowLayout "field group" box wraps
///   internally instead of bleeding off the card's right edge, and the layout
///   reports the width it actually used.
@MainActor
final class FlowLayoutTests: XCTestCase {

    private static let itemWidth: CGFloat = 90
    private static let itemHeight: CGFloat = 20
    private static let spacing: CGFloat = 6

    /// A fixed-size stand-in for a chip.
    private func item() -> some View {
        Color.red.frame(width: Self.itemWidth, height: Self.itemHeight)
    }

    private func measure<V: View>(_ view: V, proposedWidth: CGFloat) -> CGSize {
        NSHostingController(rootView: view)
            .sizeThatFits(in: CGSize(width: proposedWidth, height: 1000))
    }

    // MARK: - Default behavior (the compose-header contract)

    func testDefaultClaimsFullProposedWidth() {
        let size = measure(FlowLayout(spacing: Self.spacing) { item(); item() },
                           proposedWidth: 300)
        XCTAssertEqual(size.width, 300, accuracy: 0.5,
                       "default FlowLayout claims the proposal (full-width strips rely on it)")
        XCTAssertEqual(size.height, Self.itemHeight, accuracy: 0.5)
    }

    func testDefaultWrapsWholeItemsWhenTight() {
        // Two 90pt items at width 100: one per row.
        let size = measure(FlowLayout(spacing: Self.spacing) { item(); item() },
                           proposedWidth: 100)
        XCTAssertEqual(size.height, Self.itemHeight * 2 + Self.spacing, accuracy: 0.5)
    }

    // MARK: - fitsWidth (the chip-strip contract)

    func testFitsWidthHugsUsedWidth() {
        // 90 + 6 + 90 = 186 used of 300 proposed — the strip hugs, so a short
        // field-group box doesn't stretch across the whole card.
        let size = measure(FlowLayout(spacing: Self.spacing, fitsWidth: true) { item(); item() },
                           proposedWidth: 300)
        XCTAssertEqual(size.width, Self.itemWidth * 2 + Self.spacing, accuracy: 0.5)
        XCTAssertEqual(size.height, Self.itemHeight, accuracy: 0.5)
    }

    func testFitsWidthWrapsWhenTight() {
        let size = measure(FlowLayout(spacing: Self.spacing, fitsWidth: true) { item(); item() },
                           proposedWidth: 100)
        XCTAssertEqual(size.width, Self.itemWidth, accuracy: 0.5)
        XCTAssertEqual(size.height, Self.itemHeight * 2 + Self.spacing, accuracy: 0.5)
    }

    /// The bug the flag exists for: a nested group (five chips ≈ 474pt on one
    /// line) inside a 300pt strip must WRAP INSIDE its box — growing the strip
    /// down — never render one clipped line off the right edge.
    func testNestedGroupWrapsInsideConstrainedStrip() {
        let strip = FlowLayout(spacing: Self.spacing, fitsWidth: true) {
            Color.blue.frame(width: 40, height: Self.itemHeight)   // a lone chip
            FlowLayout(spacing: Self.spacing, fitsWidth: true) {   // the field group
                item(); item(); item(); item(); item()
            }
        }
        let size = measure(strip, proposedWidth: 300)
        // Group: 3 per row (90*3 + 6*2 = 282 ≤ 300), so 2 rows = 46pt tall.
        // Strip: chip row (40pt wide) + wrapped group row = 20 + 6 + 46 = 72.
        let groupHeight = Self.itemHeight * 2 + Self.spacing
        XCTAssertEqual(size.height, Self.itemHeight + Self.spacing + groupHeight, accuracy: 0.5)
        XCTAssertLessThanOrEqual(size.width, 300.5,
                                 "nothing may overflow the strip's proposed width")
    }

    func testEmptyFitsWidthLayoutIsZero() {
        let size = measure(FlowLayout(spacing: Self.spacing, fitsWidth: true) {},
                           proposedWidth: 300)
        XCTAssertEqual(size.width, 0, accuracy: 0.5)
        XCTAssertEqual(size.height, 0, accuracy: 0.5)
    }
}
