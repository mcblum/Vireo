import XCTest

/// Window-level invariants: the deliberate size floors hold, and the app
/// survives a full quit → relaunch round-trip.
final class WindowSmokeTests: VireoUITestCase {

    /// Mirrors WindowFloors (kept coherent by WindowFloorsTests on the unit side).
    private static let minWidth: CGFloat = 880
    private static let minHeight: CGFloat = 560

    /// Dragging the resize corner far past the floor must stop at 880×560
    /// (WindowFloors, enforced on the NSWindow in WindowStatePersistence).
    /// Restores the original size afterwards — the frame autosave writes to the
    /// developer's real defaults, and a test run must not shrink their window.
    func testWindowFloorsHold() throws {
        launchApp()
        waitForEmptyStateReady()

        let window = app.windows.firstMatch
        let original = window.frame

        // Grab the bottom-right resize corner and drag way past the minimum.
        let corner = window.coordinate(withNormalizedOffset: CGVector(dx: 0.999, dy: 0.999))
        let crushed = window.coordinate(withNormalizedOffset: CGVector(dx: 0.02, dy: 0.02))
        corner.press(forDuration: 0.3, thenDragTo: crushed)

        let frame = window.frame
        XCTAssertGreaterThanOrEqual(frame.width, Self.minWidth - 1,
                                    "window shrank below the \(Self.minWidth) width floor")
        XCTAssertGreaterThanOrEqual(frame.height, Self.minHeight - 1,
                                    "window shrank below the \(Self.minHeight) height floor")

        // Restore the original size (drag the corner back out by the deficit).
        let current = window.frame
        let restore = window.coordinate(withNormalizedOffset: CGVector(dx: 0.999, dy: 0.999))
            .withOffset(CGVector(dx: original.width - current.width,
                                 dy: original.height - current.height))
        window.coordinate(withNormalizedOffset: CGVector(dx: 0.999, dy: 0.999))
            .press(forDuration: 0.3, thenDragTo: restore)
    }

    /// Quit via ⌘Q (the real quit path, not a kill) and relaunch against the
    /// SAME data dir: the window and empty state must come back — a crash on
    /// quit or a corrupted store would fail here.
    func testQuitAndRelaunchCleanly() throws {
        launchApp()
        waitForEmptyStateReady()

        app.typeKey("q", modifierFlags: .command)
        XCTAssertTrue(app.wait(for: .notRunning, timeout: 15), "app did not quit on ⌘Q")

        launchApp()   // same dataDir — a second cold start over the same store
        XCTAssertTrue(app.windows.firstMatch.waitForExistence(timeout: 20),
                      "no window after relaunch")
        XCTAssertTrue(app.staticTexts["Add an account to get started."].waitForExistence(timeout: 20),
                      "empty state missing after relaunch")
    }
}
