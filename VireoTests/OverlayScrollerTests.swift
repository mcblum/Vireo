import XCTest
@testable import Vireo

/// The legacy-scroller crash guard (GlitchTip issue 40): Vireo pins itself to
/// overlay scroll bars at launch, because always-visible scrollers (system
/// "Always", or "Automatically" + a scroll-wheel mouse) drove SwiftUI's
/// hosting scroll view into infinite layout recursion — a launch crash.
///
/// NOTE: the test host shares the real app's defaults domain, so the prior
/// value is saved and restored (the ComposeNewInWindowTests convention).
final class OverlayScrollerTests: XCTestCase {
    private let key = "AppleShowScrollBars"
    private var saved: Any?

    override func setUp() {
        saved = AppDefaults.store.object(forKey: key)
    }

    override func tearDown() {
        if let saved { AppDefaults.store.set(saved, forKey: key) }
        else { AppDefaults.store.removeObject(forKey: key) }
    }

    func test_launchPinsOverlayScrollers() {
        AppDefaults.store.removeObject(forKey: key)
        VireoApp.enforceOverlayScrollers()
        XCTAssertEqual(AppDefaults.store.string(forKey: key), "WhenScrolling")
    }

    func test_overridesAnEarlierStaleValue() {
        AppDefaults.store.set("Always", forKey: key)
        VireoApp.enforceOverlayScrollers()
        XCTAssertEqual(AppDefaults.store.string(forKey: key), "WhenScrolling")
    }
}
