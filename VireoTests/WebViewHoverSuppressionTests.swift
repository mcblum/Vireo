import XCTest
import SwiftUI
import WebKit
@testable import Vireo

/// PMWebView's hover gate: WebKit drives the pointer cursor from a tracking area
/// that fires geometrically, ignoring occlusion — so a reader web view under the
/// compose panel kept setting arrow/hand for its own (covered) content. The fix
/// forwards hover to WebKit only when AppKit hit-testing resolves to the web view,
/// the same test that already governs clicks. These tests build the real
/// panel-over-reader shape (SwiftUI overlay above a hosted web view) and assert
/// the gate's verdict both ways.
@MainActor
final class WebViewHoverSuppressionTests: XCTestCase {

    private struct WebWrap: NSViewRepresentable {
        let v: PMWebView
        func makeNSView(context: Context) -> PMWebView { v }
        func updateNSView(_ nsView: PMWebView, context: Context) {}
    }

    /// Hosts the web view in a borderless window, optionally under a hit-testable
    /// SwiftUI overlay (the compose scrim/panel shape). Returns the window so the
    /// caller keeps the tree alive.
    private func makeWindow(web: PMWebView, covered: Bool) -> NSWindow {
        let root: AnyView = covered
            ? AnyView(ZStack {
                WebWrap(v: web)
                Color.black.opacity(0.18).onTapGesture {}   // compose scrim shape
            })
            : AnyView(ZStack { WebWrap(v: web) })
        let host = NSHostingView(rootView: root)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 400, height: 300),
                              styleMask: .borderless, backing: .buffered, defer: false)
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        return window
    }

    func testForwardsHoverWhenPointerIsOverTheWebView() {
        let web = PMWebView(frame: .zero, configuration: WKWebViewConfiguration())
        let window = makeWindow(web: web, covered: false)
        XCTAssertTrue(web.shouldForwardHover(at: NSPoint(x: 200, y: 150)),
                      "uncovered web view must keep native hover (link cursors, hover effects)")
        window.orderOut(nil)
    }

    func testSuppressesHoverUnderASwiftUIOverlay() {
        let web = PMWebView(frame: .zero, configuration: WKWebViewConfiguration())
        let window = makeWindow(web: web, covered: true)
        XCTAssertFalse(web.shouldForwardHover(at: NSPoint(x: 200, y: 150)),
                       "covered web view must not drive the cursor from under the compose panel")
        window.orderOut(nil)
    }

    func testSuppressesHoverWithNoWindow() {
        let web = PMWebView(frame: NSRect(x: 0, y: 0, width: 100, height: 100),
                            configuration: WKWebViewConfiguration())
        XCTAssertFalse(web.shouldForwardHover(at: NSPoint(x: 50, y: 50)))
    }
}
