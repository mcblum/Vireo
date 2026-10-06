import XCTest
import SwiftUI
@testable import Vireo

/// Paste without Formatting and Remove Formatting (0.0.86). The transforms are
/// pure (PlainFormatting); the live-editor tests drive the real controller and
/// text view, with a PRIVATE pasteboard — never the user's clipboard.
@MainActor
final class PlainFormattingTests: XCTestCase {

    private let fm = NSFontManager.shared

    private func isBold(_ s: NSAttributedString, at i: Int) -> Bool {
        (s.attribute(.font, at: i, effectiveRange: nil) as? NSFont)
            .map { fm.traits(of: $0).contains(.boldFontMask) } ?? false
    }

    private func body(_ text: String, _ extra: [NSAttributedString.Key: Any] = [:]) -> NSAttributedString {
        var attrs: [NSAttributedString.Key: Any] = [.font: EditorFont.body, .pmBlock: BlockStyle.body.rawValue,
                                                    .paragraphStyle: BlockStyle.body.paragraphStyle()]
        attrs.merge(extra) { _, new in new }
        return NSAttributedString(string: text, attributes: attrs)
    }

    // MARK: - Remove Formatting

    func test_removeFormatting_clearsInlineStylesInTheSelectionOnly() {
        let doc = NSMutableAttributedString()
        doc.append(body("keep ", [.font: fm.convert(EditorFont.body, toHaveTrait: .boldFontMask)]))
        doc.append(body("plain", [.font: fm.convert(EditorFont.body, toHaveTrait: .boldFontMask),
                                  .underlineStyle: NSUnderlineStyle.single.rawValue,
                                  .link: URL(string: "https://example.com")!,
                                  .pmCode: true, .backgroundColor: NSColor.red]))

        let edit = PlainFormatting.removingFormatting(from: doc, in: NSRange(location: 5, length: 5))
        let out = edit.replacement

        XCTAssertEqual(out.string, "keep plain")
        XCTAssertTrue(isBold(out, at: 0), "text outside the selection keeps its bold")
        XCTAssertFalse(isBold(out, at: 5))
        for key in PlainFormatting.inlineKeys {
            XCTAssertNil(out.attribute(key, at: 7, effectiveRange: nil), "\(key.rawValue) survived")
        }
        XCTAssertEqual(out.attribute(.font, at: 7, effectiveRange: nil) as? NSFont, EditorFont.body)
        XCTAssertEqual(edit.selection, NSRange(location: 5, length: 5))
    }

    func test_removeFormatting_turnsTouchedHeadingIntoBody() {
        let doc = NSAttributedString(string: "Big title", attributes: [
            .font: EditorFont.h1, .pmBlock: BlockStyle.heading1.rawValue,
            .paragraphStyle: BlockStyle.heading1.paragraphStyle()])

        let out = PlainFormatting.removingFormatting(from: doc, in: NSRange(location: 4, length: 5)).replacement

        XCTAssertEqual(out.attribute(.pmBlock, at: 0, effectiveRange: nil) as? String, BlockStyle.body.rawValue)
        XCTAssertEqual((out.attribute(.font, at: 0, effectiveRange: nil) as? NSFont)?.pointSize,
                       EditorFont.body.pointSize, "the unselected head of the paragraph is body-sized too")
    }

    func test_removeFormatting_dropsListMarkersAndKeepsTheSelectionOnTheText() {
        let doc = NSMutableAttributedString()
        doc.append(body("intro\n"))
        doc.append(body("•\tone\n", [.pmBlock: BlockStyle.bulletList.rawValue, .pmListLevel: 0]))
        doc.append(body("2.\ttwo", [.pmBlock: BlockStyle.numberedList.rawValue, .pmListLevel: 0]))
        // Select from "one" through "two".
        let selection = NSRange(location: 8, length: 10)
        XCTAssertEqual((doc.string as NSString).substring(with: selection), "one\n2.\ttwo")

        let edit = PlainFormatting.removingFormatting(from: doc, in: selection)
        let result = NSMutableAttributedString(attributedString: doc)
        result.replaceCharacters(in: edit.span, with: edit.replacement)

        XCTAssertEqual(result.string, "intro\none\ntwo")
        XCTAssertEqual((result.string as NSString).substring(with: edit.selection), "one\ntwo")
        XCTAssertNil(result.attribute(.pmListLevel, at: 6, effectiveRange: nil))
        XCTAssertEqual(result.attribute(.pmBlock, at: 10, effectiveRange: nil) as? String, BlockStyle.body.rawValue)
    }

    func test_removeFormatting_keepsInlineImages() {
        let image = NSAttributedString(attachment: NSTextAttachment())
        let doc = NSMutableAttributedString(attributedString: body("a "))
        doc.append(image)
        doc.append(body(" b"))

        let out = PlainFormatting.removingFormatting(from: doc, in: NSRange(location: 0, length: doc.length)).replacement

        XCTAssertNotNil(out.attribute(.attachment, at: 2, effectiveRange: nil))
    }

    // MARK: - Paste without Formatting

    func test_pasteAttributes_dropInlineStylesButKeepTheBlock() {
        let typing: [NSAttributedString.Key: Any] = [
            .font: fm.convert(EditorFont.body, toHaveTrait: .boldFontMask),
            .underlineStyle: NSUnderlineStyle.single.rawValue,
            .link: URL(string: "https://example.com")!,
            .pmBlock: BlockStyle.bulletList.rawValue, .pmListLevel: 1,
        ]

        let attrs = PlainFormatting.pasteAttributes(from: typing)

        XCTAssertEqual(attrs[.font] as? NSFont, EditorFont.body)
        XCTAssertNil(attrs[.underlineStyle])
        XCTAssertNil(attrs[.link])
        XCTAssertEqual(attrs[.pmBlock] as? String, BlockStyle.bulletList.rawValue)
        XCTAssertEqual(attrs[.pmListLevel] as? Int, 1)
    }

    func test_normalizedLineEndings() {
        XCTAssertEqual(PlainFormatting.normalizedLineEndings("a\r\nb\rc\nd"), "a\nb\nc\nd")
    }

    // MARK: - Live editor

    private func makeEditor() throws -> (window: NSWindow, controller: RichTextController, tv: NSTextView) {
        let controller = RichTextController()
        let host = NSHostingView(rootView: RichTextView(controller: controller))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 480, height: 320),
                              styleMask: [.titled], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        let tv = try XCTUnwrap(controller.textView, "makeNSView should wire controller.textView")
        return (window, controller, tv)
    }

    func test_pasteWithoutFormatting_insertsPlainTextFromThePasteboard() throws {
        let (window, controller, tv) = try makeEditor()
        defer { window.close() }
        tv.textStorage?.setAttributedString(body("Hi  there", [.font: fm.convert(EditorFont.body, toHaveTrait: .boldFontMask)]))
        tv.setSelectedRange(NSRange(location: 3, length: 0))
        let pasteboard = NSPasteboard(name: NSPasteboard.Name("vireo-test-\(UUID().uuidString)"))
        defer { pasteboard.releaseGlobally() }
        pasteboard.clearContents()
        pasteboard.setString("big\r\nnews", forType: .string)

        controller.pasteWithoutFormatting(from: pasteboard)

        let text = try XCTUnwrap(tv.textStorage)
        XCTAssertEqual(text.string, "Hi big\nnews there")
        XCTAssertFalse(isBold(text, at: 4), "pasted text must not inherit the bold before the caret")
    }

    func test_contextMenu_offersBothItemsAfterPaste() throws {
        let (window, _, tv) = try makeEditor()
        defer { window.close() }
        let dropView = try XCTUnwrap(tv as? PMDropTextView)
        tv.textStorage?.setAttributedString(body("some text"))
        let click = try XCTUnwrap(NSEvent.mouseEvent(with: .rightMouseDown, location: NSPoint(x: 20, y: 20),
                                                     modifierFlags: [], timestamp: 0,
                                                     windowNumber: window.windowNumber, context: nil,
                                                     eventNumber: 0, clickCount: 1, pressure: 1))

        let menu = try XCTUnwrap(dropView.menu(for: click))
        let titles = menu.items.map(\.title)
        let paste = try XCTUnwrap(menu.items.firstIndex { $0.action == #selector(NSText.paste(_:)) })

        XCTAssertEqual(Array(titles[(paste + 1)...(paste + 2)]), ["Paste without Formatting", "Remove Formatting"])
        let remove = try XCTUnwrap(menu.items.first { $0.title == "Remove Formatting" })
        tv.setSelectedRange(NSRange(location: 0, length: 0))
        XCTAssertFalse(dropView.validateMenuItem(remove), "nothing selected → nothing to remove")
        tv.setSelectedRange(NSRange(location: 0, length: 4))
        XCTAssertTrue(dropView.validateMenuItem(remove))
    }

    func test_removeFormatting_isOneUndoStep() throws {
        let (window, controller, tv) = try makeEditor()
        defer { window.close() }
        let original = NSMutableAttributedString(attributedString: body("Big title", [
            .font: EditorFont.h1, .pmBlock: BlockStyle.heading1.rawValue,
            .paragraphStyle: BlockStyle.heading1.paragraphStyle()]))
        tv.textStorage?.setAttributedString(original)
        tv.setSelectedRange(NSRange(location: 0, length: 9))

        controller.removeFormatting()
        XCTAssertEqual(tv.textStorage?.attribute(.pmBlock, at: 0, effectiveRange: nil) as? String,
                       BlockStyle.body.rawValue)

        let undo = try XCTUnwrap(tv.undoManager)
        XCTAssertTrue(undo.canUndo)
        undo.undo()
        XCTAssertEqual(tv.textStorage?.attribute(.pmBlock, at: 0, effectiveRange: nil) as? String,
                       BlockStyle.heading1.rawValue)
    }
}
