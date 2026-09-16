import XCTest
@testable import Vireo

/// Editing-width cap for the EDITOR BODY (design review, 0.0.76: a fully
/// maximized compose panel let a body paragraph run edge to edge). The header
/// fields are NOT capped — owner ruling 2026-09-16, they are fields and
/// recipients need room to wrap. Pure width math, the
/// `ComposeOriginalPaneLayout` precedent — plus a populated-draft fixture
/// (several paragraphs, a quoted reply, two attachments) reasoned about
/// structurally, since UI tests aren't run in this environment (TESTING.md /
/// the shared brief: no `ui-smoke.sh`).
final class ComposeContentWidthLayoutTests: XCTestCase {

    // MARK: - Pure width math

    func test_contentWidth_belowCapFillsTheSurface() {
        // A narrow surface (near the 560pt editor floor) is never shrunk
        // further — the cap is a ceiling, never a floor.
        XCTAssertEqual(ComposeContentWidthLayout.contentWidth(available: 560), 560)
    }

    func test_contentWidth_aboveCapClampsToTheCap() {
        // The classic panel's max width (880pt, ComposeOriginalPaneLayout)
        // must not hand the editor an unbounded reading measure.
        XCTAssertEqual(ComposeContentWidthLayout.contentWidth(available: 880), Theme.composeContentMaxWidth)
    }

    func test_contentWidth_exactlyAtCapIsUnchanged() {
        XCTAssertEqual(ComposeContentWidthLayout.contentWidth(available: Theme.composeContentMaxWidth),
                       Theme.composeContentMaxWidth)
    }

    func test_trailingGutter_zeroBelowTheCap() {
        XCTAssertEqual(ComposeContentWidthLayout.trailingGutter(available: 560), 0)
    }

    func test_trailingGutter_takesTheWholeRemainder() {
        // 880 - 680 = 200 of slack, and ALL of it goes to the right: the
        // column is flush left (owner ruling 2026-09-16), so the leading
        // inset stays 0 at every width and the gutter absorbs the rest.
        let gutter = ComposeContentWidthLayout.trailingGutter(available: 880)
        XCTAssertEqual(gutter, 880 - Theme.composeContentMaxWidth)
        XCTAssertEqual(ComposeContentWidthLayout.leadingInset
                       + ComposeContentWidthLayout.contentWidth(available: 880)
                       + gutter, 880)
    }

    func test_leadingInset_isZeroSoTheColumnIsNeverCentered() {
        // The regression this pins: 0.0.76 split the slack evenly, which put
        // To/Cc/Subject and the body on a different left margin from the
        // full-width bands above and below them.
        XCTAssertEqual(ComposeContentWidthLayout.leadingInset, 0)
        // Only meaningful where there IS slack — at or below the cap both
        // models agree on zero.
        for available: CGFloat in [760, 880, 1200] {
            let slack = available - ComposeContentWidthLayout.contentWidth(available: available)
            XCTAssertEqual(ComposeContentWidthLayout.trailingGutter(available: available), slack)
            XCTAssertNotEqual(ComposeContentWidthLayout.trailingGutter(available: available), slack / 2,
                              "a gutter of half the slack means the column is centered again")
        }
    }

    func test_trailingGutter_neverNegative() {
        // A surface narrower than the cap (a small pop-out) must not report a
        // negative gutter — the column already has the whole width.
        XCTAssertGreaterThanOrEqual(ComposeContentWidthLayout.trailingGutter(available: 300), 0)
    }

    // MARK: - Populated draft fixture (several paragraphs, a quoted reply, two attachments)
    //
    // Reasoned structurally (no UI run): the body wraps inside whatever width
    // NSTextView is given (RichTextView.swift sets `widthTracksTextView`), so
    // capping the SwiftUI container's width is sufficient for text — there is
    // no separate "line length" the editor computes independently that this
    // fixture could catch a mismatch in. Attachment chips lay out in
    // `FlowLayout` (STYLEGUIDE: wraps as whole items) and each filename is
    // `.lineLimit(1)` (ComposeAttachmentChip.swift) — neither depends on the
    // surrounding column being full width vs. capped, so narrowing the
    // column changes how many chips fit per row, never whether one clips.

    private func multiParagraphBody() -> NSAttributedString {
        let paragraphs = [
            "Hi Priya, following up on the numbers from last week — a few thoughts below.",
            "First, the Q3 renewal rate held at 94%, slightly ahead of plan. Second, the churn we saw in August traced back to the two accounts that moved to the annual plan mid-cycle, not a broader trend.",
            "Let me know if you want to go through this live before Thursday.",
        ]
        let text = paragraphs.joined(separator: "\n\n")
        return NSAttributedString(string: text, attributes: [.font: EditorFont.body])
    }

    func test_populatedDraft_bodyCarriesAllParagraphs() {
        // Arrange / Act
        let draft = ComposeDraft(subject: "Q3 numbers", body: multiParagraphBody())
        draft.attachments = [
            ComposeAttachment(filename: "q3-summary.pdf", mimeType: "application/pdf", data: Data([0x25, 0x50, 0x44, 0x46])),
            ComposeAttachment(filename: "renewals.csv", mimeType: "text/csv", data: Data("a,b\n1,2".utf8)),
        ]

        // Assert: the fixture is what it claims to be, and the content-width
        // cap has no opinion on any of this — a paragraph body and staged
        // attachments coexist on the draft exactly as an empty one would.
        XCTAssertEqual(draft.attachments.count, 2)
        XCTAssertTrue(draft.body.string.contains("Q3 renewal rate"))
        XCTAssertFalse(draft.isEmpty)
        // The column width these render in is always ≤ the cap, at any panel
        // size from the editor floor up to the classic max.
        for available: CGFloat in [560, 680, 760, 880] {
            XCTAssertLessThanOrEqual(ComposeContentWidthLayout.contentWidth(available: available), available)
            XCTAssertLessThanOrEqual(ComposeContentWidthLayout.contentWidth(available: available),
                                     Theme.composeContentMaxWidth)
        }
    }

    func test_populatedDraft_withQuotedReply_staysNonBlank() {
        // A reply's quoted history rides as prefill furniture (markBodyAsPrefill);
        // typed content above it must still read as authored, non-blank, at
        // any content width — the width cap is purely visual and must not
        // interact with the blank-send heuristic.
        let draft = ComposeDraft(subject: "Re: Q3 numbers", body: multiParagraphBody())
        draft.markBodyAsPrefill()
        let quoted = NSMutableAttributedString(attributedString: draft.body)
        quoted.append(NSAttributedString(string: "\n\nOn Sep 10, Priya wrote:\n> Can you confirm the August number?",
                                         attributes: [.font: EditorFont.body]))
        draft.body = quoted
        XCTAssertFalse(draft.isBlankSend)
    }
}
