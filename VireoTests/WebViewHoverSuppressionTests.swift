import XCTest
import SwiftUI
import WebKit
@testable import Vireo

/// The cursor-occlusion oracle (`NSView.isPointerTarget(at:)`): AppKit tracking
/// areas fire geometrically, ignoring what's drawn on top — so views that drive
/// the pointer cursor from hover (the reader web view, the hosted message-list
/// rows) kept asserting their content's cursor from UNDER the compose panel.
/// The fix gates hover on hit-testing, which DOES respect SwiftUI overlays.
/// These tests build the real shapes — a hosted web view, and a nested hosting
/// view inside an AppKit container (the NSTableView-row arrangement) — and walk
/// hit-test routing at points inside the overlay bounds, both covered and bare.
@MainActor
final class WebViewHoverSuppressionTests: XCTestCase {

    private struct Wrap<V: NSView>: NSViewRepresentable {
        let v: V
        func makeNSView(context: Context) -> V { v }
        func updateNSView(_ nsView: V, context: Context) {}
    }

    /// Hosts `inner` in a borderless window, optionally under a hit-testable
    /// SwiftUI overlay (the compose scrim/panel shape). Returns the window so
    /// the caller keeps the tree alive.
    private func makeWindow<V: NSView>(inner: V, covered: Bool) -> NSWindow {
        let root: AnyView = covered
            ? AnyView(ZStack {
                Wrap(v: inner)
                Color.black.opacity(0.18).onTapGesture {}   // compose scrim shape
            })
            : AnyView(ZStack { Wrap(v: inner) })
        let host = NSHostingView(rootView: root)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 400, height: 300),
                              styleMask: .borderless, backing: .buffered, defer: false)
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        return window
    }

    private let mid = NSPoint(x: 200, y: 150)

    // MARK: Reader web view (PMWebView gates mouseMoved/mouseEntered on this)

    func testWebViewIsPointerTargetWhenBare() {
        let web = PMWebView(frame: .zero, configuration: WKWebViewConfiguration())
        let window = makeWindow(inner: web, covered: false)
        XCTAssertTrue(web.isPointerTarget(at: mid),
                      "uncovered web view must keep native hover (link cursors)")
        window.orderOut(nil)
    }

    func testWebViewIsNotPointerTargetUnderOverlay() {
        let web = PMWebView(frame: .zero, configuration: WKWebViewConfiguration())
        let window = makeWindow(inner: web, covered: true)
        XCTAssertFalse(web.isPointerTarget(at: mid),
                       "covered web view must not drive the cursor from under the compose panel")
        window.orderOut(nil)
    }

    // MARK: Nested hosting view (the message-list row arrangement:
    // root hosting view → AppKit container → NSHostingView cell)

    private func makeNestedRow() -> (container: NSView, row: NSHostingView<AnyView>) {
        let container = NSView(frame: .zero)
        let row = NSHostingView(rootView: AnyView(
            Text("row").frame(maxWidth: .infinity, maxHeight: .infinity).onHover { _ in }))
        row.autoresizingMask = [.width, .height]
        container.addSubview(row)
        return (container, row)
    }

    func testNestedHostingViewIsPointerTargetWhenBare() {
        let (container, row) = makeNestedRow()
        let window = makeWindow(inner: container, covered: false)
        row.frame = container.bounds
        XCTAssertTrue(row.isPointerTarget(at: mid),
                      "uncovered row must keep its hover (triage reveal, hand cursor)")
        window.orderOut(nil)
    }

    func testNestedHostingViewIsNotPointerTargetUnderOverlay() {
        let (container, row) = makeNestedRow()
        let window = makeWindow(inner: container, covered: true)
        row.frame = container.bounds
        XCTAssertFalse(row.isPointerTarget(at: mid),
                       "a covered list row's nested hosting tree must not hover under the panel")
        window.orderOut(nil)
    }

    // MARK: Degenerate cases

    func testNotPointerTargetWithNoWindow() {
        let web = PMWebView(frame: NSRect(x: 0, y: 0, width: 100, height: 100),
                            configuration: WKWebViewConfiguration())
        XCTAssertFalse(web.isPointerTarget(at: NSPoint(x: 50, y: 50)))
    }

    func testNotPointerTargetOutsideOwnFrame() {
        let web = PMWebView(frame: .zero, configuration: WKWebViewConfiguration())
        let window = makeWindow(inner: web, covered: false)
        XCTAssertFalse(web.isPointerTarget(at: NSPoint(x: -10, y: -10)))
        window.orderOut(nil)
    }
}
