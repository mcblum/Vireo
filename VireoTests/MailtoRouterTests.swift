import XCTest
@testable import Vireo

/// `mailto:` routing (reported 2026-09-16: one mail link opened a second main
/// window AND expanded the composer in the first). The window half is AppKit's
/// — `NotificationDelegate.application(_:open:)` takes the URL before
/// SwiftUI's WindowGroup can answer it with a new scene. What IS pure, and
/// what these pin, is the routing underneath: scheme filtering and the
/// arrived-before-the-app-was-ready buffer.
///
/// Each test makes its OWN router; `MailtoRouter.shared` belongs to the app
/// and must never be borrowed by a test (TESTING.md — no shared live state).
@MainActor
final class MailtoRouterTests: XCTestCase {

    private func mailto(_ s: String) -> URL { URL(string: s)! }

    func test_routesToAnInstalledHandlerImmediately() {
        // Arrange
        let router = MailtoRouter()
        var routed: [URL] = []
        router.handler = { routed.append($0) }

        // Act
        router.open(mailto("mailto:answers@mpls.k12.mn.us?subject=Hi"))

        // Assert
        XCTAssertEqual(routed.count, 1)
        XCTAssertEqual(routed.first?.scheme, "mailto")
        XCTAssertEqual(router.pendingCount, 0)
    }

    func test_buffersLinksThatArriveBeforeTheAppHasState() {
        // A cold launch FROM a mail link delivers the URL before the SwiftUI
        // scene exists — dropping it would silently lose the message.
        let router = MailtoRouter()
        router.open(mailto("mailto:first@example.com"))
        router.open(mailto("mailto:second@example.com"))

        XCTAssertEqual(router.pendingCount, 2)
    }

    func test_installingAHandlerDrainsTheBufferOldestFirst() {
        // Arrange
        let router = MailtoRouter()
        router.open(mailto("mailto:first@example.com"))
        router.open(mailto("mailto:second@example.com"))

        // Act
        var routed: [URL] = []
        router.handler = { routed.append($0) }

        // Assert
        XCTAssertEqual(routed.map(\.absoluteString),
                       ["mailto:first@example.com", "mailto:second@example.com"])
        XCTAssertEqual(router.pendingCount, 0)
    }

    func test_drainedLinksAreNotReplayedToALaterHandler() {
        // The window is rebuilt whenever the main scene comes back; a second
        // handler install must not re-open drafts the user already dealt with.
        let router = MailtoRouter()
        router.open(mailto("mailto:first@example.com"))
        router.handler = { _ in }

        var second: [URL] = []
        router.handler = { second.append($0) }

        XCTAssertTrue(second.isEmpty)
    }

    func test_ignoresEverySchemeButMailto() {
        // A URL from LaunchServices is untrusted input and the composer is the
        // only place Vireo opens one — anything else is dropped, not buffered
        // (a buffered https: would fire into the composer on the next install).
        let router = MailtoRouter()
        var routed: [URL] = []
        router.handler = { routed.append($0) }

        for other in ["https://example.com", "file:///etc/passwd", "vireo://open/inbox",
                      "javascript:alert(1)"] {
            router.open(mailto(other))
        }

        XCTAssertTrue(routed.isEmpty)
        XCTAssertEqual(router.pendingCount, 0)
    }

    // MARK: - De-duplication (both receivers fire for one click)

    func test_theSameLinkTwiceInOneClickRoutesOnce() {
        // `.onOpenURL` and the app delegate are BOTH wired, because which one
        // macOS calls has moved between OS releases. One click must still be
        // one compose pane.
        let router = MailtoRouter()
        var clock = Date(timeIntervalSince1970: 1_000)
        router.now = { clock }
        var routed: [URL] = []
        router.handler = { routed.append($0) }

        router.open(mailto("mailto:answers@mpls.k12.mn.us?subject=Hi"))
        clock = clock.addingTimeInterval(0.05)      // the other receiver, moments later
        router.open(mailto("mailto:answers@mpls.k12.mn.us?subject=Hi"))

        XCTAssertEqual(routed.count, 1)
    }

    func test_theSameLinkAfterTheWindowRoutesAgain() {
        // Deliberately clicking the same link later is a second message, not
        // a duplicate — the de-dupe must not swallow it.
        let router = MailtoRouter()
        var clock = Date(timeIntervalSince1970: 1_000)
        router.now = { clock }
        var routed: [URL] = []
        router.handler = { routed.append($0) }

        router.open(mailto("mailto:someone@example.com"))
        clock = clock.addingTimeInterval(MailtoRouter.duplicateWindow + 0.1)
        router.open(mailto("mailto:someone@example.com"))

        XCTAssertEqual(routed.count, 2)
    }

    func test_differentLinksInQuickSuccessionBothRoute() {
        // Two different mail links clicked back to back are two drafts.
        let router = MailtoRouter()
        var clock = Date(timeIntervalSince1970: 1_000)
        router.now = { clock }
        var routed: [URL] = []
        router.handler = { routed.append($0) }

        router.open(mailto("mailto:first@example.com"))
        clock = clock.addingTimeInterval(0.05)
        router.open(mailto("mailto:second@example.com"))

        XCTAssertEqual(routed.count, 2)
    }

    func test_deDupeAppliesWhileBuffering() {
        // Both receivers can fire before the scene exists (a cold launch FROM
        // a mail link) — the buffer must not hold the same link twice.
        let router = MailtoRouter()
        var clock = Date(timeIntervalSince1970: 1_000)
        router.now = { clock }

        router.open(mailto("mailto:cold@example.com"))
        clock = clock.addingTimeInterval(0.05)
        router.open(mailto("mailto:cold@example.com"))

        XCTAssertEqual(router.pendingCount, 1)
    }

    func test_schemeMatchIsCaseInsensitive() {
        // LaunchServices normalizes, but an `<a href="MAILTO:…">` round-trip
        // has been seen to arrive upper-cased.
        let router = MailtoRouter()
        var routed: [URL] = []
        router.handler = { routed.append($0) }

        router.open(mailto("MAILTO:someone@example.com"))

        XCTAssertEqual(routed.count, 1)
    }
}
