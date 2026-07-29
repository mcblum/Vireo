import XCTest
import WebKit
import AppKit
@testable import Vireo

/// The reader speaks `cid:` natively: HTML keeps its cid references (small,
/// fast to sanitize) and the web view's CIDSchemeHandler serves the part bytes
/// on demand. Regression for the field reports 2026-07-29: broken-image "?"
/// on inline images, then multi-second loads under the data:-URI rewrite.
final class ReaderInlineImageTests: XCTestCase {

    private func png(width: Int = 8, height: Int = 8) -> Data {
        let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: width, pixelsHigh: height,
                                   bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
                                   isPlanar: false, colorSpaceName: .deviceRGB,
                                   bytesPerRow: 0, bitsPerPixel: 0)!
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        NSColor.systemPink.setFill()
        NSRect(x: 0, y: 0, width: width, height: height).fill()
        NSGraphicsContext.restoreGraphicsState()
        return rep.representation(using: .png, properties: [:])!
    }

    private func message(resolved: Bool, cid: String = "img-1@vireo") -> ParsedMessage {
        var m = ParsedMessage(
            id: "cid-test-\(UUID().uuidString)",   // unique: ReaderHTML memoizes by id
            from: EmailAddress(name: "Ada", address: "ada@example.com"),
            to: [], cc: [], subject: "Image test", date: Date(timeIntervalSince1970: 86_400),
            tags: [],
            body: "<div>look: <img src=\"cid:\(cid)\" width=\"200\"></div>",
            isHTML: true)
        m.inlineParts = [.init(partID: 3, contentID: cid, mimeType: "image/png")]
        if resolved { m.inlineData = [cid: png()] }
        return m
    }

    // MARK: - HTML build (cid stays put — no megastring rewriting)

    func testBuiltHTMLKeepsCIDReferencesInBothModes() {
        let m = message(resolved: true)
        for reader in [true, false] {
            let html = ReaderHTML.built(m, reader: reader, stripQuotes: false, loadRemote: false)
            XCTAssertTrue(html.contains("cid:img-1@vireo"), "reader=\(reader): \(html)")
            XCTAssertFalse(html.contains("base64"), "no data:-URI inflation — the handler serves bytes")
        }
    }

    func testSanitizerPreservesCIDImageSources() {
        // Whitelist.relaxed limits img src to http/https — without the cid
        // protocol exemption Reader mode silently deleted the src attribute.
        let html = HTMLSanitizer.sanitize("<img src=\"cid:abc@x\">").html
        XCTAssertTrue(html.contains("cid:abc@x"), html)
    }

    // MARK: - Resource mapping

    func testInlineImageResourcesCarryMIMEFromThePartInventory() {
        let m = message(resolved: true)
        let resources = m.inlineImageResources
        XCTAssertEqual(resources["img-1@vireo"]?.mimeType, "image/png")
        XCTAssertEqual(resources["img-1@vireo"]?.data, m.inlineData["img-1@vireo"])
        XCTAssertTrue(message(resolved: false).inlineImageResources.isEmpty)
    }

    // MARK: - Scheme handler

    private final class SchemeTask: NSObject, WKURLSchemeTask {
        let request: URLRequest
        var response: URLResponse?
        var data = Data()
        var finished = false
        var failed: Error?
        init(url: String) { request = URLRequest(url: URL(string: url)!) }
        func didReceive(_ r: URLResponse) { response = r }
        func didReceive(_ d: Data) { data.append(d) }
        func didFinish() { finished = true }
        func didFailWithError(_ e: Error) { failed = e }
    }

    @MainActor
    func testHandlerServesKnownCIDAndFailsUnknown() {
        let handler = CIDSchemeHandler()
        let bytes = png()
        handler.images = ["img-1@vireo": .init(mimeType: "image/png", data: bytes)]
        let host = WKWebView()

        let known = SchemeTask(url: "cid:img-1@vireo")
        handler.webView(host, start: known)
        XCTAssertTrue(known.finished)
        XCTAssertEqual(known.data, bytes)
        XCTAssertEqual(known.response?.mimeType, "image/png")

        let unknown = SchemeTask(url: "cid:nope@x")
        handler.webView(host, start: unknown)
        XCTAssertNotNil(unknown.failed)
        XCTAssertFalse(unknown.finished)
    }

    // MARK: - End to end: a real WKWebView renders a cid image THROUGH the
    // block-all content rules (proves the ignore-previous-rules exception).

    @MainActor
    func testWebViewRendersCIDImageUnderBlockAllRules() async throws {
        let handler = CIDSchemeHandler()
        handler.images = ["e2e@vireo": .init(mimeType: "image/png", data: png(width: 12, height: 6))]
        let config = WKWebViewConfiguration()
        config.setURLSchemeHandler(handler, forURLScheme: "cid")
        let view = WKWebView(frame: NSRect(x: 0, y: 0, width: 300, height: 200),
                             configuration: config)

        let rules: WKContentRuleList? = try await withCheckedThrowingContinuation { cont in
            WKContentRuleListStore.default().compileContentRuleList(
                forIdentifier: "test-block-remote-v2",
                encodedContentRuleList: MailWebView.blockAllRules
            ) { list, error in
                if let error { cont.resume(throwing: error) } else { cont.resume(returning: list) }
            }
        }
        view.configuration.userContentController.add(try XCTUnwrap(rules))

        view.loadHTMLString("<html><body><img id=\"i\" src=\"cid:e2e@vireo\"></body></html>",
                            baseURL: nil)
        // Poll for the image's natural size — nonzero only if bytes arrived
        // and decoded (a blocked or failed load reports 0).
        for _ in 0..<100 {
            try await Task.sleep(nanoseconds: 50_000_000)
            let width = try? await view.evaluateJavaScript("document.getElementById('i').naturalWidth")
            if let w = width as? Int, w > 0 {
                XCTAssertEqual(w, 12)
                return
            }
        }
        XCTFail("cid: image never rendered — handler or content-rule exception broken")
    }
}
