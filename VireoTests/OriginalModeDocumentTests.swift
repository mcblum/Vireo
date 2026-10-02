import XCTest
import WebKit
@testable import Vireo

/// Original mode means the sender's HTML, untouched (owner ruling 2026-10-02:
/// a school newsletter's teal full-bleed background stopped at an 860px cap
/// with white beside it, and its centred fixed-width table got squeezed by
/// the injected padding). The wrapped Original document may carry only what
/// the APP needs — light color-scheme, scrollbar, ⌘F highlight, a
/// zero-specificity image fit — never a width cap, padding, font or
/// background override.
@MainActor
final class OriginalModeDocumentTests: XCTestCase {

    private func originalDocument(_ body: String = "<p>Hi</p>", compact: Bool = false) -> String {
        MailWebView(html: body, compact: compact).wrap(body)
    }

    /// The `<style>` block the wrapper injects (the sender's own styles live
    /// in the body, after it).
    private func injectedStyle(_ document: String) throws -> String {
        let open = try XCTUnwrap(document.range(of: "<style>"))
        let close = try XCTUnwrap(document.range(of: "</style>", range: open.upperBound..<document.endIndex))
        return String(document[open.upperBound..<close.lowerBound])
    }

    private func matches(_ pattern: String, in text: String) -> Bool {
        text.range(of: pattern, options: [.regularExpression, .caseInsensitive]) != nil
    }

    // MARK: - What Original must NOT inject

    func testOriginalInjectsNoBodyWidthCap() throws {
        // Arrange + Act
        let css = try injectedStyle(originalDocument())

        // Assert
        XCTAssertFalse(matches(#"body[^{]*\{[^}]*max-width"#, in: css),
                       "Original must not cap the sender's body width")
        XCTAssertFalse(css.contains("860"), "the old reading measure must be gone")
    }

    func testOriginalInjectsNoBackgroundOverride() throws {
        let css = try injectedStyle(originalDocument())
        XCTAssertFalse(matches(#"(html|body)[^{]*\{[^}]*background"#, in: css),
                       "a page background would block the sender's body background from reaching the canvas")
        XCTAssertFalse(css.lowercased().contains("#ffffff"))
    }

    func testOriginalInjectsNoTypographyOrPadding() throws {
        let css = try injectedStyle(originalDocument())
        XCTAssertFalse(css.contains("font-family"), "no font override")
        XCTAssertFalse(css.contains("font-size"), "no size override")
        XCTAssertFalse(css.contains("line-height"), "no leading override")
        XCTAssertFalse(matches(#"body[^{]*\{[^}]*padding"#, in: css), "no page padding")
    }

    // MARK: - What Original still needs

    func testOriginalKeepsTheAppMechanics() throws {
        let document = originalDocument()
        let css = try injectedStyle(document)
        XCTAssertTrue(document.contains(#"<meta name="color-scheme" content="light">"#))
        XCTAssertTrue(css.contains("color-scheme: light"))
        XCTAssertTrue(css.contains("::-webkit-scrollbar"), "scrollbar styling")
        XCTAssertTrue(css.contains(MailWebView.findHighlightCSS), "⌘F highlight rules")
        XCTAssertTrue(css.contains("--find-wash"), "⌘F colors ride in with the light values")
    }

    func testImageFitIsZeroSpecificityAndSkipsSizedImages() throws {
        // Arrange + Act
        let css = try injectedStyle(originalDocument())

        // Assert: the fit rule exists, loses to ANY sender rule (:where = 0
        // specificity, and it precedes the sender's styles), and never touches
        // an image whose author fixed a height — shrinking only the width of
        // those would squash them, and forcing height:auto collapses spacer
        // GIFs and unloaded (blocked) images in table layouts.
        XCTAssertTrue(css.contains(MailWebView.originalImageFitCSS))
        XCTAssertTrue(MailWebView.originalImageFitCSS.hasPrefix(":where("))
        XCTAssertTrue(MailWebView.originalImageFitCSS.contains(":not([height])"))
        XCTAssertFalse(MailWebView.originalImageFitCSS.contains("height: auto"))
    }

    func testCompactBlocksStillDropMarginsForMeasurement() throws {
        // The conversation's self-sizing blocks measure the BODY box, so the
        // compact variant still zeroes its margin (unchanged behavior).
        let css = try injectedStyle(originalDocument(compact: true))
        XCTAssertTrue(css.contains("margin:0 !important"))
    }

    func testOriginalPaintsAnOpaqueCanvasReaderStaysTransparent() {
        // The pooled web views are transparent (drawsBackground = false) so
        // Reader mode can theme them. Original no longer paints html/body
        // white, so the VIEW supplies the white canvas — behind the
        // document, where a sender's body background still paints over it.
        XCTAssertTrue(MailWebView(html: "").drawsOpaqueCanvas)
        XCTAssertFalse(MailWebView(html: "", readerCSS: "p{}").drawsOpaqueCanvas)
    }

    // MARK: - Real WebKit: the full-bleed case

    /// The newsletter shape: a coloured body background and a centred
    /// fixed-width table. In a wide pane the body must span the whole
    /// viewport (no cap, no centring margin of ours) and the root must stay
    /// background-free so the body colour propagates to the canvas.
    func testDesignedBackgroundRunsFullBleedInWebKit() async throws {
        // Arrange
        let body = """
        <html><body style="margin:0;padding:0;background-color:#283c4b">
        <table width="600" align="center" bgcolor="#ffffff"><tr><td>Hello</td></tr></table>
        </body></html>
        """
        let view = WKWebView(frame: NSRect(x: 0, y: 0, width: 1400, height: 600))
        view.configuration.defaultWebpagePreferences.allowsContentJavaScript = false
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1420, height: 620),
                              styleMask: [.titled], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        window.contentView?.addSubview(view)

        // Act
        view.loadHTMLString(originalDocument(body), baseURL: nil)
        let loaded = await waitUntil {
            await self.evaluate("document.readyState === 'complete' && !!document.querySelector('table')", in: view) as? Bool == true
        }
        XCTAssertTrue(loaded, "fixture never loaded")

        // Assert
        let bodyWidth = await evaluate("Math.round(document.body.getBoundingClientRect().width)", in: view) as? NSNumber
        let rootBackground = await evaluate("getComputedStyle(document.documentElement).backgroundColor", in: view) as? String
        let bodyBackground = await evaluate("getComputedStyle(document.body).backgroundColor", in: view) as? String
        let tableWidth = await evaluate("Math.round(document.querySelector('table').getBoundingClientRect().width)", in: view) as? NSNumber
        XCTAssertEqual(bodyWidth?.intValue, 1400, "the body spans the viewport — no cap")
        XCTAssertEqual(rootBackground, "rgba(0, 0, 0, 0)", "root stays transparent so the body colour reaches the canvas")
        XCTAssertEqual(bodyBackground, "rgb(40, 60, 75)")
        XCTAssertEqual(tableWidth?.intValue, 600, "the sender's fixed-width table keeps its width")
        withExtendedLifetime(window) {}
    }

    private func evaluate(_ script: String, in view: WKWebView) async -> Any? {
        await withCheckedContinuation { continuation in
            view.evaluateJavaScript(script) { result, _ in continuation.resume(returning: result) }
        }
    }

    private func waitUntil(timeout: TimeInterval = 5, _ condition: () async -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if await condition() { return true }
            try? await Task.sleep(nanoseconds: 25_000_000)
        }
        return false
    }
}
