import XCTest
@testable import Vireo

/// `BlockedImagePlaceholder.decide` — the pure width/height/alt → placeholder
/// policy behind the 0.0.76 reader decluttering pass. Before this, every
/// blocked remote image got the same full-bleed dashed box regardless of its
/// real size; these pin the replacement: no box for tracking pixels and
/// decorative link icons, an exact-size box when both dimensions are known,
/// and a capped modest-height box otherwise.
final class BlockedImagePlaceholderTests: XCTestCase {

    private typealias Info = BlockedImagePlaceholder.ImageInfo

    // MARK: - Tracking pixels — no placeholder

    func test_oneByOnePixel_getsNoPlaceholder() {
        let info = Info(width: 1, height: 1)
        XCTAssertEqual(BlockedImagePlaceholder.decide(info), .none)
    }

    func test_widthAtTrackingMax_getsNoPlaceholder() {
        let info = Info(width: 2, height: 40)
        XCTAssertEqual(BlockedImagePlaceholder.decide(info), .none)
    }

    func test_heightAtTrackingMax_getsNoPlaceholder() {
        let info = Info(width: 200, height: 2)
        XCTAssertEqual(BlockedImagePlaceholder.decide(info), .none)
    }

    func test_justAboveTrackingMax_getsAPlaceholder() {
        // 3px is deliberately still tiny, but the brief's line is "≤ 2px or
        // 1×1" — anything above that is a real (if small) image.
        let info = Info(width: 3, height: 3)
        XCTAssertEqual(BlockedImagePlaceholder.decide(info), .sized(width: 3, height: 3))
    }

    // MARK: - Decorative link icons — no placeholder

    func test_noAltNoSizeInsideLinkAlone_getsNoPlaceholder() {
        let info = Info(width: nil, height: nil, alt: nil, isSoleLinkContent: true)
        XCTAssertEqual(BlockedImagePlaceholder.decide(info), .none)
    }

    func test_emptyAltInsideLinkAlone_getsNoPlaceholder() {
        let info = Info(width: nil, height: nil, alt: "   ", isSoleLinkContent: true)
        XCTAssertEqual(BlockedImagePlaceholder.decide(info), .none)
    }

    func test_noAltButNotAloneInLink_stillGetsAPlaceholder() {
        // The link carries other text ("Unsubscribe") alongside the icon — the
        // image isn't the link's whole story, so it still gets a marker.
        let info = Info(width: nil, height: nil, alt: nil, isSoleLinkContent: false)
        XCTAssertEqual(BlockedImagePlaceholder.decide(info), .capped(height: 28))
    }

    func test_hasAltInsideLinkAlone_stillGetsAPlaceholder() {
        // Meaningful alt text means the image is content, not decoration, even
        // if it's the link's only child.
        let info = Info(width: nil, height: nil, alt: "Company logo", isSoleLinkContent: true)
        XCTAssertEqual(BlockedImagePlaceholder.decide(info), .capped(height: 28))
    }

    // MARK: - Known size — exact box

    func test_bothDimensionsKnown_sizesExactly() {
        let info = Info(width: 600, height: 300)
        XCTAssertEqual(BlockedImagePlaceholder.decide(info), .sized(width: 600, height: 300))
    }

    func test_smallKnownIcon_sizesExactly_notCapped() {
        // A real 16×16 footer icon (not a tracker) reads its own size, not the
        // capped-unknown band.
        let info = Info(width: 16, height: 16)
        XCTAssertEqual(BlockedImagePlaceholder.decide(info), .sized(width: 16, height: 16))
    }

    // MARK: - Unknown/partial size — capped band

    func test_noSizeAtAll_capsAtDefaultHeight() {
        let info = Info(width: nil, height: nil, alt: "A banner")
        XCTAssertEqual(BlockedImagePlaceholder.decide(info), .capped(height: 28))
    }

    func test_onlyWidthKnown_treatedAsUnknown_capsAtDefault() {
        let info = Info(width: 400, height: nil)
        XCTAssertEqual(BlockedImagePlaceholder.decide(info), .capped(height: 28))
    }

    func test_onlyHeightKnown_cappedToThatHeight_whenInRange() {
        let info = Info(width: nil, height: 30)
        XCTAssertEqual(BlockedImagePlaceholder.decide(info), .capped(height: 30))
    }

    func test_onlyHeightKnown_clampedToRangeFloor() {
        let info = Info(width: nil, height: 10)
        XCTAssertEqual(BlockedImagePlaceholder.decide(info), .capped(height: 24))
    }

    func test_onlyHeightKnown_clampedToRangeCeiling() {
        let info = Info(width: nil, height: 500)
        XCTAssertEqual(BlockedImagePlaceholder.decide(info), .capped(height: 40))
    }

    // MARK: - declaredPixels parsing

    func test_declaredPixels_readsAttributeFirst() {
        XCTAssertEqual(BlockedImagePlaceholder.declaredPixels(attr: "400", style: "width: 200px",
                                                              property: "width"), 400)
    }

    func test_declaredPixels_fallsBackToInlineStyle() {
        XCTAssertEqual(BlockedImagePlaceholder.declaredPixels(attr: nil, style: "color:red; height: 55px;",
                                                              property: "height"), 55)
    }

    func test_declaredPixels_ignoresPercentagesAndAuto() {
        XCTAssertNil(BlockedImagePlaceholder.declaredPixels(attr: "100%", style: nil, property: "width"))
        XCTAssertNil(BlockedImagePlaceholder.declaredPixels(attr: nil, style: "width: auto",
                                                            property: "width"))
    }

    func test_declaredPixels_nilWhenNeitherSourceHasIt() {
        XCTAssertNil(BlockedImagePlaceholder.declaredPixels(attr: nil, style: "color: red", property: "width"))
        XCTAssertNil(BlockedImagePlaceholder.declaredPixels(attr: nil, style: nil, property: "width"))
    }
}
