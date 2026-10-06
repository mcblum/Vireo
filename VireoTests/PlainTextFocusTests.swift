import XCTest
import AppKit
@testable import Vireo

/// #10: Edit ▸ Paste without Formatting / Remove Formatting are enabled
/// exactly while a `PMDropTextView` is the key window's first responder — so
/// they work in the Settings signature and template editors, not only while a
/// draft is open. The menu wiring itself is pinned by the UI smoke suite
/// (MenuBarSmokeTests); these pin the decision and the tracker, against an
/// injected responder rather than real window focus.
@MainActor
final class PlainTextFocusTests: XCTestCase {

    func test_onlyTheRichTextEditorCounts() {
        XCTAssertTrue(PlainTextFocus.isPlainTextEditor(PMDropTextView()),
                      "the composer / signature / template editor")
        XCTAssertFalse(PlainTextFocus.isPlainTextEditor(NSTextView()),
                       "a plain NSTextView (search field editor, JSON editor) is not ours")
        XCTAssertFalse(PlainTextFocus.isPlainTextEditor(NSView()))
        XCTAssertFalse(PlainTextFocus.isPlainTextEditor(nil), "no key window / no first responder")
    }

    func test_refresh_followsTheResponder_andPublishesOnlyOnChange() {
        var responder: NSResponder?
        let focus = PlainTextFocus(currentResponder: { responder }, observeWindows: false)
        var published = 0
        let sub = focus.objectWillChange.sink { published += 1 }
        defer { sub.cancel() }

        focus.refresh()
        XCTAssertFalse(focus.isEditorFocused)
        XCTAssertEqual(published, 0, "no change, no publish")

        responder = PMDropTextView()   // e.g. Settings ▸ Signatures editor focused
        focus.refresh()
        XCTAssertTrue(focus.isEditorFocused)
        focus.refresh()
        XCTAssertEqual(published, 1, "a repeat refresh with the same answer must not republish")

        responder = NSTextField()      // focus moved to an ordinary field
        focus.refresh()
        XCTAssertFalse(focus.isEditorFocused)
        XCTAssertEqual(published, 2)
    }
}
