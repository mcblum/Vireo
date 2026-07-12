import XCTest
import SwiftUI
@testable import Vireo

/// The compose editor's NSTextView-in-NSScrollView sizing contract. A zero-frame
/// NSTextView init leaves min/maxSize at .zero; unless maxSize is unbounded the
/// document view can never grow taller than the clip view and the editor won't
/// scroll (the "reply with a long quoted body" bug). These tests host the real
/// RichTextView so makeNSView runs, then assert the sizing configuration.
@MainActor
final class RichTextViewSizingTests: XCTestCase {

    /// Hosts RichTextView and returns the live editor text view it created.
    /// The hosting view must stay alive (controller.textView is weak), so the
    /// caller keeps it via the returned tuple.
    private func makeEditor() throws -> (host: NSHostingView<RichTextView>, tv: NSTextView) {
        let controller = RichTextController()
        let host = NSHostingView(rootView: RichTextView(controller: controller))
        host.frame = NSRect(x: 0, y: 0, width: 480, height: 320)
        host.layoutSubtreeIfNeeded()
        let tv = try XCTUnwrap(controller.textView, "makeNSView should wire controller.textView")
        return (host, tv)
    }

    func testTextViewHeightIsUnbounded() throws {
        let (host, tv) = try makeEditor()
        XCTAssertTrue(tv.isVerticallyResizable)
        XCTAssertFalse(tv.isHorizontallyResizable)
        // maxSize must be unbounded or content taller than the clip view is
        // clamped and the scroller never engages. (minSize is not asserted:
        // NSText tracks it up to the current frame, which is fine — maxSize
        // only ever grows, so unbounded stays unbounded.)
        XCTAssertEqual(tv.maxSize.height, .greatestFiniteMagnitude)
        XCTAssertEqual(tv.maxSize.width, .greatestFiniteMagnitude)
        _ = host   // keep the view tree (and the weakly-held text view) alive
    }

    func testTextContainerTracksWidthNotHeight() throws {
        let (host, tv) = try makeEditor()
        let container = try XCTUnwrap(tv.textContainer)
        XCTAssertTrue(container.widthTracksTextView)
        XCTAssertFalse(container.heightTracksTextView)
        XCTAssertEqual(container.size.height, .greatestFiniteMagnitude)
        _ = host
    }

    func testEditorLivesInScrollViewWithVerticalScroller() throws {
        let (host, tv) = try makeEditor()
        let scroll = try XCTUnwrap(tv.enclosingScrollView)
        XCTAssertTrue(scroll.hasVerticalScroller)
        XCTAssertTrue(tv.autoresizingMask.contains(.width))
        _ = host
    }

    /// End-to-end: fill the editor with more text than fits and verify the
    /// document view actually grows past the clip view — the condition that
    /// makes the scroll view scrollable.
    func testDocumentGrowsTallerThanClipWithLongContent() throws {
        let (host, tv) = try makeEditor()
        let longBody = Array(repeating: "line of quoted reply text", count: 200)
            .joined(separator: "\n")
        tv.textStorage?.setAttributedString(
            NSAttributedString(string: longBody, attributes: [.font: EditorFont.body]))
        tv.layoutManager?.ensureLayout(for: try XCTUnwrap(tv.textContainer))
        tv.sizeToFit()
        let clipHeight = try XCTUnwrap(tv.enclosingScrollView).contentView.bounds.height
        XCTAssertGreaterThan(tv.frame.height, clipHeight,
                             "document view must outgrow the clip view so the editor scrolls")
        _ = host
    }
}
