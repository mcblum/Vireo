import XCTest
import AppKit
@testable import Vireo

/// Typing after a link must not stay inside the link. AppKit carries
/// `typingAttributes` forward from the character before the caret, so before
/// LinkBoundary existed "see example.com now" shipped with " now" inside the
/// `<a>` (owner report, 2026-09-18). These tests drive the pure decision on
/// attributed strings directly, the way ListEditingTests does.
final class LinkBoundaryTests: XCTestCase {

    // MARK: Builders

    private static let url = URL(string: "https://example.com")!
    private static let other = URL(string: "https://elsewhere.test")!

    private func linkAttrs(_ url: URL = LinkBoundaryTests.url) -> [NSAttributedString.Key: Any] {
        [.font: EditorFont.body,
         .link: url,
         .foregroundColor: Theme.accentNSColor,
         .underlineStyle: NSUnderlineStyle.single.rawValue,
         .pmBlock: BlockStyle.body.rawValue]
    }

    private var bodyAttrs: [NSAttributedString.Key: Any] {
        [.font: EditorFont.body,
         .foregroundColor: NSColor.labelColor,
         .pmBlock: BlockStyle.body.rawValue]
    }

    /// "see " + linked(`linked`) + trailing typed into the link's attributes.
    private func doc(linked: String, thenLinked trailing: String,
                     url: URL = LinkBoundaryTests.url) -> NSMutableAttributedString {
        let out = NSMutableAttributedString(string: "see ", attributes: bodyAttrs)
        out.append(NSAttributedString(string: linked + trailing, attributes: linkAttrs(url)))
        return out
    }

    /// Append text the way the editor would, carrying the attributes the caret
    /// currently holds. `inheritsLink` false is what the caret holds AFTER a
    /// close — the point of the whole exercise.
    private func type(_ text: String, into doc: NSMutableAttributedString,
                      inheritsLink: Bool) {
        doc.append(NSAttributedString(string: text,
                                      attributes: inheritsLink ? linkAttrs() : bodyAttrs))
    }

    /// Apply what the controller applies, so serializer assertions exercise the
    /// same end state the editor reaches.
    private func close(_ doc: NSMutableAttributedString, caret: Int) -> Bool {
        guard let range = LinkBoundary.runToClose(in: doc, caret: caret) else { return false }
        for key in LinkBoundary.linkAttributes { doc.removeAttribute(key, range: range) }
        doc.addAttribute(.foregroundColor, value: BlockStyle.body.textColor, range: range)
        return true
    }

    // MARK: The rule

    func testSpaceAtTheEndOfALinkClosesIt() {
        let d = doc(linked: "example.com", thenLinked: " ")
        let range = LinkBoundary.runToClose(in: d, caret: d.length)
        XCTAssertEqual(range, NSRange(location: d.length - 1, length: 1))
    }

    func testSpaceInsideALinkLeavesItAlone() {
        // "click here", all linked, caret between the words: splitting one <a>
        // into two would be a surprise, so nothing closes.
        let d = doc(linked: "click here", thenLinked: "")
        let spaceAt = (d.string as NSString).range(of: "click here").location + 5
        XCTAssertNil(LinkBoundary.runToClose(in: d, caret: spaceAt + 1))
    }

    func testOrdinaryCharacterAfterALinkClosesNothing() {
        let d = doc(linked: "example.com", thenLinked: "x")
        XCTAssertNil(LinkBoundary.runToClose(in: d, caret: d.length))
    }

    func testUnlinkedWhitespaceClosesNothing() {
        let d = NSMutableAttributedString(string: "plain text ", attributes: bodyAttrs)
        XCTAssertNil(LinkBoundary.runToClose(in: d, caret: d.length))
    }

    func testCaretAtTheStartClosesNothing() {
        let d = doc(linked: "example.com", thenLinked: " ")
        XCTAssertNil(LinkBoundary.runToClose(in: d, caret: 0))
    }

    func testEveryClosingWhitespaceCloses() {
        for ws in [" ", "\t", "\n", "\u{2028}", "\u{2029}"] {
            let d = doc(linked: "example.com", thenLinked: ws)
            XCTAssertNotNil(LinkBoundary.runToClose(in: d, caret: d.length),
                            "expected \(ws.debugDescription) to close the link")
        }
    }

    func testWhitespaceBeforeADifferentLinkStillCloses() {
        // Adjacent links: the space belongs to neither.
        let d = doc(linked: "example.com", thenLinked: " ")
        d.append(NSAttributedString(string: "elsewhere.test", attributes: linkAttrs(Self.other)))
        let caret = (d.string as NSString).range(of: "elsewhere.test").location
        XCTAssertEqual(LinkBoundary.runToClose(in: d, caret: caret),
                       NSRange(location: caret - 1, length: 1))
    }

    // MARK: What actually goes out on the wire

    func testTrailingWordsSerializeOutsideTheAnchor() {
        // The bug, stated: with no close, every keystroke after the link inherits
        // the link and rides inside the <a>.
        let unfixed = doc(linked: "example.com", thenLinked: "")
        type(" now", into: unfixed, inheritsLink: true)
        // Linked runs carry `.underlineStyle`, so the serializer nests <u> inside
        // the <a> — that is existing, correct behaviour; what matters is which
        // side of </a> the prose lands on.
        XCTAssertTrue(RichTextSerializer.html(from: unfixed).contains("example.com now</u></a>"),
                      "precondition: without the close, ' now' stays in the anchor")

        // Now in typing order: the space arrives first, with nothing after it.
        let d = doc(linked: "example.com", thenLinked: "")
        type(" ", into: d, inheritsLink: true)
        XCTAssertTrue(close(d, caret: d.length), "the typed space closes the link")
        // Typing attributes are clean by the time the next character lands.
        type("now", into: d, inheritsLink: false)

        let html = RichTextSerializer.html(from: d)
        XCTAssertTrue(html.contains("example.com</u></a>"), "the anchor ends at the link text: \(html)")
        XCTAssertFalse(html.contains("now</a>"), "no trailing prose inside the anchor: \(html)")
        XCTAssertTrue(html.contains("</a> now"), "the prose follows the anchor: \(html)")
    }

    func testClosingLeavesNoAccentColouredUnderlinedGhost() {
        // Dropping `.link` alone would leave violet underlined text that isn't a
        // link — visibly a bug, and it would serialize as <u>.
        let d = doc(linked: "example.com", thenLinked: "")
        type(" ", into: d, inheritsLink: true)
        let spaceAt = d.length - 1
        XCTAssertTrue(close(d, caret: d.length))

        XCTAssertNil(d.attribute(.underlineStyle, at: spaceAt, effectiveRange: nil))
        XCTAssertEqual(d.attribute(.foregroundColor, at: spaceAt, effectiveRange: nil) as? NSColor,
                       BlockStyle.body.textColor)
        // The link's own text stays underlined; the space must fall outside both
        // the <u> and the <a>.
        let html = RichTextSerializer.html(from: d)
        XCTAssertTrue(html.hasSuffix("</u></a> </div>"), "the space sits outside the anchor: \(html)")
    }
}
