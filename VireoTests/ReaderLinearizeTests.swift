import XCTest
@testable import Vireo

/// The reader linearization pass (field find 2026-08-01). Two real offenders:
/// a VCA marketing email whose hidden "preheader" preview text — repeated a
/// dozen times with inline hiding styles — UNHID because clean() strips the
/// `style` attribute (the hiding) but keeps the text; and a Stripe Treasury
/// email whose fixed-width table scaffolding survived as a ghost grid of
/// stranded cells and voids. sanitize() now removes hidden content and
/// flattens layout tables BEFORE clean() strips the evidence.
final class ReaderLinearizeTests: XCTestCase {

    // MARK: isHiddenStyle pins (pure)

    func test_isHiddenStyle_hiddenDeclarations() {
        XCTAssertTrue(HTMLSanitizer.isHiddenStyle("display:none"))
        XCTAssertTrue(HTMLSanitizer.isHiddenStyle("display: none !important"))
        XCTAssertTrue(HTMLSanitizer.isHiddenStyle("DISPLAY:NONE"))
        XCTAssertTrue(HTMLSanitizer.isHiddenStyle("visibility:hidden"))
        XCTAssertTrue(HTMLSanitizer.isHiddenStyle("mso-hide:all"))
        XCTAssertTrue(HTMLSanitizer.isHiddenStyle("opacity:0"))
        XCTAssertTrue(HTMLSanitizer.isHiddenStyle("opacity: 0.0"))
        XCTAssertTrue(HTMLSanitizer.isHiddenStyle("max-height:0"))
        XCTAssertTrue(HTMLSanitizer.isHiddenStyle("max-height: 0px; overflow:hidden"))
        XCTAssertTrue(HTMLSanitizer.isHiddenStyle("height:0"))
        XCTAssertTrue(HTMLSanitizer.isHiddenStyle("font-size:0"))
        XCTAssertTrue(HTMLSanitizer.isHiddenStyle("font-size:1px"))
        XCTAssertTrue(HTMLSanitizer.isHiddenStyle("text-indent:-9999px"))
    }

    func test_isHiddenStyle_visibleDeclarationsStayVisible() {
        XCTAssertFalse(HTMLSanitizer.isHiddenStyle("color:red; font-weight:bold"))
        XCTAssertFalse(HTMLSanitizer.isHiddenStyle("display:block"))
        XCTAssertFalse(HTMLSanitizer.isHiddenStyle("opacity:0.9"))
        XCTAssertFalse(HTMLSanitizer.isHiddenStyle("max-height:400px"))
        XCTAssertFalse(HTMLSanitizer.isHiddenStyle("font-size:14px"))
        XCTAssertFalse(HTMLSanitizer.isHiddenStyle("font-size:1em"))   // small ≠ hidden
        XCTAssertFalse(HTMLSanitizer.isHiddenStyle("text-indent:2em"))
        XCTAssertFalse(HTMLSanitizer.isHiddenStyle(""))
    }

    func test_zeroFontOnly_separatesTheMJMLIdiomFromRealHiding() {
        // Hidden SOLELY by the zero-font clause → container-aware handling.
        XCTAssertTrue(HTMLSanitizer.zeroFontOnly("font-size:0px;text-align:left;display:inline-block"))
        XCTAssertTrue(HTMLSanitizer.zeroFontOnly("font-size:0"))
        // Any other hiding declaration alongside → outright hidden.
        XCTAssertFalse(HTMLSanitizer.zeroFontOnly("font-size:0; display:none"))
        XCTAssertFalse(HTMLSanitizer.zeroFontOnly("display:none"))
        // Not hidden at all.
        XCTAssertFalse(HTMLSanitizer.zeroFontOnly("font-size:14px"))
        XCTAssertFalse(HTMLSanitizer.zeroFontOnly(""))
    }

    // MARK: the MJML zero-font column idiom (sanitize)

    func test_mjmlZeroFontColumnKeepsItsContent() {
        // The Anthropic sign-in shape (2026-08-10, rendered 100% blank): MJML
        // wraps every column in font-size:0px to collapse whitespace, and the
        // real text resets its own size inside.
        let html = """
        <html><body>
        <div style="font-size:0px;text-align:left;direction:ltr;display:inline-block;width:100%;">
          <table><tr><td>
            <div style="font-size:16px;line-height:1.5;">Click the button below to finish signing in.</div>
            <a href="https://example.com/magic-link#token" style="font-size:14px;">Sign in</a>
          </td></tr></table>
        </div>
        </body></html>
        """
        let out = HTMLSanitizer.sanitize(html).html
        XCTAssertTrue(out.contains("finish signing in"), "MJML column content must survive")
        XCTAssertTrue(out.contains("magic-link#token"), "the sign-in link must survive")
    }

    func test_zeroFontPreheaderStillRemoved() {
        // Zero-font with nothing restoring inside is preheader ink — the
        // original rule, unchanged.
        let html = """
        <html><body>
        <div style="font-size:0px;max-height:0;">You won't see this preview padding text</div>
        <p>Real body.</p>
        </body></html>
        """
        let out = HTMLSanitizer.sanitize(html).html
        XCTAssertFalse(out.contains("preview padding"), "preheader ink still dies")
        XCTAssertTrue(out.contains("Real body."))
    }

    func test_zeroFontWrapperWithOnlyBareTextStillRemoved() {
        // A zero-font div whose text never resets its size renders invisible
        // in every real client — remove even without other hiding props.
        let html = #"<html><body><div style="font-size:0px;">invisible ink chain</div><p>Kept.</p></body></html>"#
        let out = HTMLSanitizer.sanitize(html).html
        XCTAssertFalse(out.contains("invisible ink"))
        XCTAssertTrue(out.contains("Kept."))
    }

    // MARK: stylesheet scanning pins (pure)

    func test_hiddenSelectors_findsSimpleClassAndId() {
        let css = ".preheader { display: none !important; } #ghost{visibility:hidden} .real { color: red; }"
        let found = HTMLSanitizer.hiddenSelectors(inCSS: css)
        XCTAssertEqual(found, [".preheader", "#ghost"])
    }

    func test_hiddenSelectors_ignoresMediaQueryRules() {
        // Responsive swap: default hides .mobile, @media hides .desktop.
        // Only the DEFAULT hide may fire, or both variants die.
        let css = """
        .mobile { display: none; }
        @media only screen and (max-width: 600px) {
          .desktop { display: none; }
          .mobile { display: block; }
        }
        """
        XCTAssertEqual(HTMLSanitizer.hiddenSelectors(inCSS: css), [".mobile"])
    }

    func test_hiddenSelectors_ignoresCompoundSelectorsAndComments() {
        let css = "/* .commented { display:none } */ table.wrapper td { display: none; } .hide-a, .hide-b { display:none }"
        XCTAssertEqual(HTMLSanitizer.hiddenSelectors(inCSS: css), [".hide-a", ".hide-b"])
    }

    func test_hiddenSelectors_importLineDoesNotPoisonNextRule() {
        let css = "@import url(https://fonts.example.com/x.css); .gone { display:none }"
        XCTAssertEqual(HTMLSanitizer.hiddenSelectors(inCSS: css), [".gone"])
    }

    // MARK: hidden content removal (sanitize)

    func test_inlineHiddenPreheaderCopiesAllRemoved() {
        // The VCA shape: the preview sentence repeated with assorted hiding.
        let html = """
        <html><body>
        <div style="display:none;max-height:0;overflow:hidden">Plus, uncover the truth about itching</div>
        <span style="font-size:1px;color:transparent">Plus, uncover the truth about itching</span>
        <div style="mso-hide:all">Plus, uncover the truth about itching</div>
        <div hidden>Plus, uncover the truth about itching</div>
        <p>What's Tiger trying to say with his meows?</p>
        </body></html>
        """
        let out = HTMLSanitizer.sanitize(html).html
        XCTAssertFalse(out.contains("uncover the truth"))
        XCTAssertTrue(out.contains("Tiger trying to say"))
    }

    func test_stylesheetHiddenClassRemoved_mediaVariantKept() {
        let html = """
        <html><head><style>
        .preheader { display: none !important; }
        @media only screen and (max-width: 600px) { .desktop { display: none; } }
        </style></head><body>
        <div class="preheader">Plus, uncover the truth about itching</div>
        <div class="desktop">Desktop-only footer</div>
        </body></html>
        """
        let out = HTMLSanitizer.sanitize(html).html
        XCTAssertFalse(out.contains("uncover the truth"))
        XCTAssertTrue(out.contains("Desktop-only footer"))
    }

    func test_transparentTextRemoved_imageWrapperKept() {
        let html = """
        <html><body>
        <div style="color:transparent">ghost text</div>
        <div style="color:transparent"><img src="cid:logo" alt="logo"></div>
        </body></html>
        """
        let out = HTMLSanitizer.sanitize(html).html
        XCTAssertFalse(out.contains("ghost text"))
        XCTAssertTrue(out.contains("cid:logo"))
    }

    func test_normallyStyledContentSurvives() {
        let html = #"<html><body><div style="color:red;font-size:18px">Keep me</div></body></html>"#
        XCTAssertTrue(HTMLSanitizer.sanitize(html).html.contains("Keep me"))
    }

    func test_invisiblePaddingRunRemoved() {
        let pad = String(repeating: "\u{200C}\u{00A0}", count: 40)
        let html = "<html><body><div>Real sentence.</div><div>\(pad)</div></body></html>"
        let out = HTMLSanitizer.sanitize(html).html
        XCTAssertTrue(out.contains("Real sentence."))
        XCTAssertFalse(out.contains("\u{200C}"))
    }

    // MARK: table flattening (sanitize)

    func test_marketingScaffoldingFlattensToOneColumn() {
        // The Stripe shape: role=presentation wrapper, nested content table,
        // pixel-width spacer cells, a spacer GIF row.
        let html = """
        <html><body>
        <table role="presentation" width="600"><tr>
          <td width="30">&nbsp;</td>
          <td><table width="540">
            <tr><td><img src="https://cdn.example.com/logo.png" width="120" height="40" alt="Stripe"></td></tr>
            <tr><td><h1>Get started with Stripe Treasury</h1><p>Store, send, and spend in your financial account.</p></td></tr>
            <tr><td height="24"><img src="https://cdn.example.com/spacer.gif" width="1" height="1" alt=""></td></tr>
            <tr><td><a href="https://example.com/fa">View your financial account</a></td></tr>
          </table></td>
          <td width="30">&nbsp;</td>
        </tr></table>
        </body></html>
        """
        // allowRemoteImages: this test pins FLATTENING; with images blocked
        // (the default), 0.0.64's placeholder pass would rightly swap the
        // logo for a vireo-blocked-img div and the "real image kept"
        // assertion would test the wrong feature.
        let out = HTMLSanitizer.sanitize(html, allowRemoteImages: true).html
        XCTAssertFalse(out.contains("<table"), "scaffolding should flatten to divs")
        XCTAssertFalse(out.contains("spacer.gif"), "1×1 shim removed")
        XCTAssertTrue(out.contains("logo.png"), "real image kept")
        // Document order preserved: logo → heading → link.
        let logo = out.range(of: "logo.png")!.lowerBound
        let heading = out.range(of: "Stripe Treasury")!.lowerBound
        let link = out.range(of: "financial account.")!.lowerBound
        XCTAssertLessThan(logo, heading)
        XCTAssertLessThan(heading, link)
    }

    func test_dataTableWithHeadersKept() {
        let html = """
        <html><body><table>
        <tr><th>Item</th><th>Price</th></tr>
        <tr><td>Nest</td><td>$5</td></tr>
        </table></body></html>
        """
        let out = HTMLSanitizer.sanitize(html).html
        XCTAssertTrue(out.contains("<table"))
        XCTAssertTrue(out.contains("<th>Item</th>"))
    }

    func test_plainTextGridKept_widthsStripped() {
        let html = """
        <html><body><table width="400">
        <tr><td width="200">Mon</td><td>Closed</td></tr>
        <tr><td>Tue</td><td>9-5</td></tr>
        </table></body></html>
        """
        let out = HTMLSanitizer.sanitize(html).html
        XCTAssertTrue(out.contains("<table"), "a real grid of short text is data")
        XCTAssertFalse(out.contains("width="), "fixed pixel widths stripped")
    }

    func test_singleColumnTableFlattened() {
        let html = "<html><body><table><tr><td><p>One</p><p>Two</p></td></tr></table></body></html>"
        let out = HTMLSanitizer.sanitize(html).html
        XCTAssertFalse(out.contains("<table"))
        XCTAssertTrue(out.contains("One"))
        XCTAssertTrue(out.contains("Two"))
    }

    func test_blockedImageCountExcludesRemovedImages() {
        let html = """
        <html><body>
        <img src="https://cdn.example.com/hero.png" width="600" height="300" alt="">
        <img src="https://cdn.example.com/track.gif" width="1" height="1" alt="">
        <div style="display:none"><img src="https://cdn.example.com/hidden.png" alt=""></div>
        </body></html>
        """
        XCTAssertEqual(HTMLSanitizer.sanitize(html).blockedRemoteImageCount, 1)
    }

    // MARK: blocked-image placeholder sizing (BlockedImagePlaceholderTests
    // pins the pure decision rule; these pin the SwiftSoup wiring — the
    // placeholder actually carries the size, and the disallowed cases really
    // emit no placeholder at all).

    func test_blockedImage_withKnownSize_carriesItsExactSizeStyle() {
        let out = HTMLSanitizer.sanitize(
            #"<img src="https://cdn.example.com/hero.png" width="600" height="300">"#).html
        XCTAssertTrue(out.contains("vireo-blocked-img--sized"))
        XCTAssertTrue(out.contains("width:600px"), "the placeholder's box should match the source image's width")
        XCTAssertTrue(out.contains("height:300px"), "and its height")
    }

    func test_blockedImage_withUnknownSize_getsTheCappedVariant_notTheOldSlab() {
        let out = HTMLSanitizer.sanitize(#"<img src="https://cdn.example.com/hero.png">"#).html
        XCTAssertTrue(out.contains("vireo-blocked-img--capped"))
    }

    func test_blockedTrackingPixel_getsNoPlaceholderAtAll() {
        // removeSpacerImages only reads the width/height HTML ATTRIBUTE
        // (≤3px) during linearize; a tracker sized via inline CSS instead
        // survives that pass, so this exercises BlockedImagePlaceholder's own
        // ≤2px rule on the style-declared size.
        let out = HTMLSanitizer.sanitize(
            #"<p>Real content.</p><img src="https://cdn.example.com/pixel.gif" style="width:1px;height:1px">"#).html
        XCTAssertFalse(out.contains("vireo-blocked-img"), "a 1×1 tracker should draw nothing")
        XCTAssertTrue(out.contains("Real content."))
    }

    func test_decorativeLinkIcon_noAltNoSize_getsNoPlaceholder() {
        let out = HTMLSanitizer.sanitize(
            #"<p>Unsubscribe</p><a href="https://x.example/fb"><img src="https://cdn.example.com/fb.png"></a>"#).html
        XCTAssertFalse(out.contains("vireo-blocked-img"),
                       "an alt-less, sizeless icon that's the whole link shouldn't draw a box")
    }

    // MARK: no-content detection (the blank-page fallback)

    func test_hasVisibleContent_realText() {
        XCTAssertTrue(HTMLSanitizer.hasVisibleContent(
            "<div>One line.</div>", allowRemoteImages: false))
    }

    func test_hasVisibleContent_emptyAndInvisibleInk() {
        XCTAssertFalse(HTMLSanitizer.hasVisibleContent("", allowRemoteImages: false))
        XCTAssertFalse(HTMLSanitizer.hasVisibleContent(
            "<div>&nbsp;\u{200C}\u{00A0}</div>", allowRemoteImages: false))
    }

    func test_hasVisibleContent_altTextDoesNotCount() {
        // Alt attributes only render if an image loads and fails — a page of
        // blocked remote images with alt text is still a blank page.
        let html = #"<div><img src="https://cdn.example.com/hero.png" alt="Summer styles are here"></div>"#
        XCTAssertFalse(HTMLSanitizer.hasVisibleContent(html, allowRemoteImages: false))
        XCTAssertTrue(HTMLSanitizer.hasVisibleContent(html, allowRemoteImages: true))
    }

    func test_hasVisibleContent_inlineImagesAlwaysCount() {
        XCTAssertTrue(HTMLSanitizer.hasVisibleContent(
            #"<img src="cid:logo">"#, allowRemoteImages: false))
        XCTAssertTrue(HTMLSanitizer.hasVisibleContent(
            #"<img src="data:image/png;base64,AAAA">"#, allowRemoteImages: false))
    }

    func test_imageOnlyMarketingMailDetectedAsBlank() {
        // The American Tall shape: sliced hero images, alt text, no real copy.
        let html = """
        <html><body><table role="presentation">
        <tr><td><img src="https://cdn.example.com/s1.jpg" width="600" height="400" alt="New arrivals"></td></tr>
        <tr><td><img src="https://cdn.example.com/s2.jpg" width="600" height="400" alt="Shop tops"></td></tr>
        </table></body></html>
        """
        // Sanitize PER MODE, like the pipeline: blocked mode substitutes
        // placeholder divs for the images; Load Images re-sanitizes with
        // remote images allowed, so the imgs survive.
        let blocked = HTMLSanitizer.sanitize(html).html
        XCTAssertFalse(HTMLSanitizer.hasVisibleContent(blocked, allowRemoteImages: false),
                       "a page of nothing but blocked-image placeholders is blank")
        let loaded = HTMLSanitizer.sanitize(html, allowRemoteImages: true).html
        XCTAssertTrue(HTMLSanitizer.hasVisibleContent(loaded, allowRemoteImages: true),
                      "with images loading, the same mail has content")
    }

    // MARK: table scroll wrapper + cell fidelity (0.0.76 — design review:
    // report tables read as cramped, labels running together, a wide
    // "Project" column colliding with narrow numeric ones).

    func test_survivingDataTableGetsScrollWrapper() {
        let html = """
        <html><body><table>
        <tr><th>Project</th><th>Owner</th><th>Duration</th></tr>
        <tr><td>API performance report</td><td>Infra</td><td>3h 12m</td></tr>
        </table></body></html>
        """
        let out = HTMLSanitizer.sanitize(html).html
        XCTAssertTrue(out.contains(#"class="vireo-table-scroll""#),
                      "a real data table gets its own horizontal-scroll lane")
        // The wrapper must actually CONTAIN the table, not just sit near it.
        let wrapperRange = out.range(of: #"<div class="vireo-table-scroll">"#)!
        let tableRange = out.range(of: "<table")!
        XCTAssertLessThan(wrapperRange.lowerBound, tableRange.lowerBound)
    }

    func test_layoutTableFlattensAwayWithNoScrollWrapper() {
        // Scaffolding tables are unwrapped to divs before the scroll-wrap
        // pass runs — nothing named "table" survives to wrap.
        let html = """
        <html><body><table role="presentation"><tr><td>Logo</td></tr></table></body></html>
        """
        let out = HTMLSanitizer.sanitize(html).html
        XCTAssertFalse(out.contains("<table"))
        XCTAssertFalse(out.contains("vireo-table-scroll"))
    }

    func test_colspanAndRowspanSurvive() {
        let html = """
        <html><body><table>
        <tr><th colspan="2">Summary</th></tr>
        <tr><td rowspan="2">Region</td><td>North</td></tr>
        </table></body></html>
        """
        let out = HTMLSanitizer.sanitize(html).html
        XCTAssertTrue(out.contains(#"colspan="2""#))
        XCTAssertTrue(out.contains(#"rowspan="2""#))
    }

    func test_tdWhiteSpaceNowrapSurvives_otherStylePropertiesStripped() {
        // A real 2×2 grid (single-cell/single-row tables are treated as
        // layout scaffolding and flattened away — see isLayoutTable).
        let html = """
        <html><body><table>
        <tr><td>Region</td><td style="white-space:nowrap;color:red;font-weight:bold">3h 12m</td></tr>
        <tr><td>North</td><td>1h 05m</td></tr>
        </table></body></html>
        """
        let out = HTMLSanitizer.sanitize(html).html
        XCTAssertTrue(out.contains("white-space:nowrap") || out.contains("white-space: nowrap"),
                      "a sender's nowrap hint on a numeric cell should survive sanitization")
        XCTAssertFalse(out.contains("color:red"), "only white-space is allowed through — not arbitrary styling")
        XCTAssertFalse(out.contains("font-weight"))
    }

    func test_thWhiteSpaceNowrapSurvives() {
        let html = """
        <html><body><table>
        <tr><th>Region</th><th style="white-space:nowrap">Duration</th></tr>
        <tr><td>North</td><td>1h 05m</td></tr>
        </table></body></html>
        """
        let out = HTMLSanitizer.sanitize(html).html
        XCTAssertTrue(out.contains("white-space:nowrap") || out.contains("white-space: nowrap"))
    }

    // MARK: view-only — outgoing mail is untouched

    func test_forwardableHTMLKeepsHiddenContentAndTables() {
        let html = """
        <html><body>
        <div style="display:none">preheader</div>
        <table role="presentation"><tr><td>cell</td></tr></table>
        </body></html>
        """
        let out = HTMLSanitizer.forwardableHTML(html)
        XCTAssertTrue(out.contains("preheader"), "a forward goes out as received")
        XCTAssertTrue(out.contains("<table"))
    }
}
