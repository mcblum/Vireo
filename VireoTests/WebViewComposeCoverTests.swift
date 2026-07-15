import XCTest
import WebKit
@testable import Vireo

/// The compose-cover snapshot swap (PMWebView.setCoveredByOverlay): while the
/// compose panel is up, the reader's web view must go HIDDEN (hidden views get
/// no tracking events, which silences Tahoe WebKit's web-process cursor IPC —
/// the compose cursor-flicker bug) with a snapshot image view in its place,
/// and come back live when the panel closes. Pool release must never keep a
/// view in the covered state.
@MainActor
final class WebViewComposeCoverTests: XCTestCase {

    private func makeHosted() -> (container: NSView, web: PMWebView) {
        let container = NSView(frame: NSRect(x: 0, y: 0, width: 300, height: 200))
        let web = PMWebView(frame: container.bounds, configuration: WKWebViewConfiguration())
        container.addSubview(web)
        return (container, web)
    }

    private func poll(_ what: String, timeout: TimeInterval = 5,
                      until condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() {
            guard Date() < deadline else { XCTFail("timed out waiting for \(what)"); return }
            try await Task.sleep(for: .milliseconds(50))
        }
    }

    func test_coverHidesViewAndInstallsSnapshot() async throws {
        let (container, web) = makeHosted()
        web.setCoveredByOverlay(true)
        try await poll("web view hidden under cover") { web.isHidden }
        XCTAssertTrue(web.isCoveredByOverlay)
        // Snapshot sibling present (image may be nil for an unloaded page —
        // hiding still must happen; the image view is best-effort).
        XCTAssertTrue(container.subviews.contains { $0 is NSImageView })
    }

    func test_uncoverRestoresLiveView() async throws {
        let (container, web) = makeHosted()
        web.setCoveredByOverlay(true)
        try await poll("hidden") { web.isHidden }
        web.setCoveredByOverlay(false)
        XCTAssertFalse(web.isHidden)
        XCTAssertFalse(web.isCoveredByOverlay)
        XCTAssertFalse(container.subviews.contains { $0 is NSImageView })
    }

    func test_setCoveredIsIdempotent() async throws {
        let (container, web) = makeHosted()
        web.setCoveredByOverlay(true)
        web.setCoveredByOverlay(true)   // second call must not stack snapshots
        try await poll("hidden") { web.isHidden }
        try await Task.sleep(for: .milliseconds(200))   // let any stray snapshot land
        XCTAssertLessThanOrEqual(container.subviews.filter { $0 is NSImageView }.count, 1)
    }

    func test_uncoverBeforeSnapshotLandsStaysLive() async throws {
        let (container, web) = makeHosted()
        web.setCoveredByOverlay(true)
        web.setCoveredByOverlay(false)   // flip back before the async snapshot returns
        try await Task.sleep(for: .milliseconds(500))
        XCTAssertFalse(web.isHidden, "a raced snapshot must not hide an uncovered view")
        XCTAssertFalse(container.subviews.contains { $0 is NSImageView })
    }

    func test_poolReleaseResetsCover() async throws {
        let (_, web) = makeHosted()
        web.setCoveredByOverlay(true)
        try await poll("hidden") { web.isHidden }
        WebViewPool.shared.release(web)
        XCTAssertFalse(web.isHidden, "a pooled view must never come back pre-hidden")
        XCTAssertFalse(web.isCoveredByOverlay)
    }
}
