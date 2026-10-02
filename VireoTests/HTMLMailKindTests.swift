import XCTest
@testable import Vireo

/// HTMLMailKind decides which view a message opens in by default: text-like
/// HTML (personal mail from Gmail / Apple Mail / Outlook) gets the reading
/// view, designed HTML (newsletters, receipts, notifications) stays in
/// Original. Unsure → designed: leaving a designed email untouched is the
/// safer failure.
///
/// The corpus fixtures are REAL messages (2026-10-02 inbox) with every
/// text run, address, URL path and alt text replaced — structure, classes,
/// inline styles and conditional comments kept (VireoTests/Fixtures/mailkind-*).
final class HTMLMailKindTests: XCTestCase {

    private func fixture(_ name: String) throws -> String {
        let url = try XCTUnwrap(Bundle(for: Self.self).url(forResource: name, withExtension: "html"),
                                "missing fixture \(name).html")
        return try String(contentsOf: url, encoding: .utf8)
    }

    private func assertKind(_ name: String, _ expected: HTMLMailKind,
                            file: StaticString = #filePath, line: UInt = #line) throws {
        let html = try fixture(name)
        let signals = HTMLMailKind.signals(in: html)
        XCTAssertEqual(HTMLMailKind.classify(html: html), expected,
                       "\(name): \(signals)", file: file, line: line)
    }

    // MARK: - Corpus: designed

    func testSchoolNewsletterIsDesigned() throws {
        // The bug report itself: myenotice / Beefree template, teal body
        // background, centred fixed-width tables, MSO conditionals.
        try assertKind("mailkind-school-newsletter-myenotice", .designed)
    }

    func testAppStoreConnectNotificationIsDesigned() throws {
        try assertKind("mailkind-appstoreconnect-notification", .designed)
    }

    func testAppleReceiptIsDesigned() throws {
        try assertKind("mailkind-receipt-apple", .designed)
    }

    func testMandrillReceiptIsDesigned() throws {
        try assertKind("mailkind-receipt-mandrill", .designed)
    }

    func testSubstackNewsletterIsDesigned() throws {
        try assertKind("mailkind-substack-newsletter", .designed)
    }

    func testMailchimpNewsletterIsDesigned() throws {
        try assertKind("mailkind-mailchimp-newsletter", .designed)
    }

    // MARK: - Corpus: text-like

    func testGmailReplyIsTextLike() throws {
        try assertKind("mailkind-gmail-reply", .textLike)
    }

    func testIPhoneMailReplyQuotingASpreadsheetIsTextLike() throws {
        // Quotes a Gmail message with a pasted Google Sheets table (col
        // widths, two tables) — personal mail all the same.
        try assertKind("mailkind-iphone-mail-reply", .textLike)
    }

    func testAppleMailMessageIsTextLike() throws {
        try assertKind("mailkind-apple-mail-message", .textLike)
    }

    func testOutlookDesktopReplyIsTextLike() throws {
        // Word-generated HTML carries `<!--[if gte mso 9]>` in its head —
        // the MSO signal must not fire for Outlook-authored personal mail.
        try assertKind("mailkind-outlook-desktop-reply", .textLike)
    }

    func testOutlookWebReplyIsTextLike() throws {
        // New Outlook paints `background-color: white` on every paragraph
        // div — a white background is not a design signal.
        try assertKind("mailkind-outlook-web-reply", .textLike)
    }

    // MARK: - Individual signals (synthetic)

    func testMSOConditionalCommentIsDesigned() {
        let html = "<!--[if mso]><table><tr><td><![endif]--><p>Hello</p>"
        XCTAssertTrue(HTMLMailKind.signals(in: html).msoConditional)
        XCTAssertEqual(HTMLMailKind.classify(html: html), .designed)
    }

    func testMediaQueryIsDesigned() {
        let html = "<style>@media (max-width:600px){ .c{width:100%} }</style><p>Hello</p>"
        XCTAssertEqual(HTMLMailKind.classify(html: html), .designed)
    }

    func testCenterWrapperIsDesigned() {
        XCTAssertEqual(HTMLMailKind.classify(html: "<center><p>Hello</p></center>"), .designed)
    }

    func testColouredBodyBackgroundIsDesigned() {
        XCTAssertEqual(HTMLMailKind.classify(html: ##"<body bgcolor="#283c4b"><p>Hi</p></body>"##), .designed)
        XCTAssertEqual(HTMLMailKind.classify(html: #"<body style="margin:0;background-color:#eee"><p>Hi</p></body>"#), .designed)
        XCTAssertEqual(HTMLMailKind.classify(html: "<style>body { background: #f4f4f4 }</style><p>Hi</p>"), .designed)
    }

    func testWhiteBodyBackgroundIsNotASignal() {
        let html = ##"<body bgcolor="#FFFFFF" style="background-color: white"><div>Hi there</div></body>"##
        XCTAssertEqual(HTMLMailKind.classify(html: html), .textLike)
    }

    func testColouredOutermostContainerIsDesigned() {
        let html = #"<div style="background-color:#0b5394;padding:20px"><p>Hi</p></div>"#
        XCTAssertTrue(HTMLMailKind.signals(in: html).outerContainerBackground)
        XCTAssertEqual(HTMLMailKind.classify(html: html), .designed)
    }

    func testWideLayoutTableIsDesigned() {
        let attr = #"<table width="600" align="center"><tr><td>Hi</td></tr></table>"#
        let style = #"<table style="width:640px"><tr><td>Hi</td></tr></table>"#
        XCTAssertEqual(HTMLMailKind.classify(html: attr), .designed)
        XCTAssertEqual(HTMLMailKind.classify(html: style), .designed)
    }

    func testNarrowOrPercentTableIsNotWide() {
        let html = #"<div>Hi</div><table width="100%"><tr><td width="80">Sig</td></tr></table>"#
        XCTAssertEqual(HTMLMailKind.signals(in: html).wideLayoutTables, 0)
        XCTAssertEqual(HTMLMailKind.classify(html: html), .textLike, "a signature table is trivial")
    }

    func testEspMarkersAreDesigned() {
        for html in [
            #"<td class="mcnTextContent">Hi</td>"#,
            #"<div class="kl-text">Hi</div>"#,
            #"<div id="hs_cos_wrapper_main">Hi</div>"#,
            #"<a style="color:inherit" x-apple-data-detectors="true">Hi</a>"#,
            #"<img src="https://email.school.myenotice.com/o/abc">"#,
        ] {
            XCTAssertTrue(HTMLMailKind.signals(in: html).espMarker, html)
            XCTAssertEqual(HTMLMailKind.classify(html: html), .designed, html)
        }
    }

    func testALinkToAnEspHostIsNotAMarker() {
        // A personal note linking to a Substack post is still a personal note.
        let html = #"<div dir="ltr">Read this: <a href="https://someone.substack.com/p/x">post</a></div>"#
        XCTAssertFalse(HTMLMailKind.signals(in: html).espMarker)
        XCTAssertEqual(HTMLMailKind.classify(html: html), .textLike)
    }

    func testManyLayoutWidthAttributesAreDesigned() {
        let cells = (0..<6).map { _ in #"<td width="120">x</td>"# }.joined()
        let html = "<table><tr>\(cells)</tr></table>"
        XCTAssertEqual(HTMLMailKind.classify(html: html), .designed)
    }

    func testSimpleNotificationWithoutTablesIsTextLike() {
        // Plain machine HTML (alerts, password resets) reads best in Reader.
        let html = "<html><body><h2>Disk almost full</h2><p>Host nas1 is at 91%.</p></body></html>"
        XCTAssertEqual(HTMLMailKind.classify(html: html), .textLike)
    }

    func testUnsureLeansDesigned() {
        // Two tables, no client markers, no other signal — not obviously
        // personal mail, so it stays untouched.
        let html = "<table><tr><td>a</td></tr></table><table><tr><td>b</td></tr></table>"
        XCTAssertEqual(HTMLMailKind.classify(html: html), .designed)
    }

    func testPlainTextMessageIsTextLike() {
        XCTAssertEqual(HTMLMailKind.classify(isHTML: false, body: "Hi,\n\nSee you at 10.\n"), .textLike)
    }
}
