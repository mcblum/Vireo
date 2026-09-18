import XCTest
@testable import Vireo

/// Settings ▸ Appearance ▸ Messaging ▸ "New messages open in": the panel
/// (default) or a separate compose window. Only brand-new drafts route —
/// replies/forwards keep the panel. Hermetic via supportDirectoryOverride;
/// the UserDefaults key is saved/restored (the test host shares the real
/// app's defaults domain).
@MainActor
final class ComposeNewInWindowTests: XCTestCase {

    private var tempRoot: URL!
    /// Every AppState this test made, so tearDown can cancel their pending
    /// autosaves BEFORE the support-directory override is lifted — otherwise a
    /// debounced save fires afterwards and writes into the real Drafts folder.
    private var states: [AppState] = []

    @MainActor private func makeState() -> AppState {
        let s = AppState(); states.append(s); return s
    }
    private var savedPref: Any?

    override func setUp() {
        super.setUp()
        tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("vireo-composewin-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try? FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        BundledTools.supportDirectoryOverride = tempRoot
        savedPref = UserDefaults.standard.object(forKey: AppState.composeNewInWindowKey)
    }

    override func tearDown() {
        if let savedPref {
            UserDefaults.standard.set(savedPref, forKey: AppState.composeNewInWindowKey)
        } else {
            UserDefaults.standard.removeObject(forKey: AppState.composeNewInWindowKey)
        }
        BundledTools.supportDirectoryOverride = nil
        super.tearDown()
    }

    func test_defaultOpensThePanel() {
        UserDefaults.standard.removeObject(forKey: AppState.composeNewInWindowKey)
        let state = makeState()
        var opened: [UUID] = []
        state.openComposeWindow = { opened.append($0) }
        state.newDraft()
        XCTAssertNotNil(state.composeDraft)
        XCTAssertTrue(opened.isEmpty)
        XCTAssertTrue(state.windowedDrafts.isEmpty)
    }

    func test_prefRoutesNewDraftToAWindow() {
        UserDefaults.standard.set(true, forKey: AppState.composeNewInWindowKey)
        let state = makeState()
        var opened: [UUID] = []
        state.openComposeWindow = { opened.append($0) }
        state.newDraft()
        XCTAssertNil(state.composeDraft, "window mode must not raise the panel")
        XCTAssertEqual(opened.count, 1)
        XCTAssertNotNil(state.windowedDrafts[opened[0]], "the draft lives with the windowed drafts")
    }

    func test_composeNewToRecipientHonorsThePref() {
        UserDefaults.standard.set(true, forKey: AppState.composeNewInWindowKey)
        let state = makeState()
        var opened: [UUID] = []
        state.openComposeWindow = { opened.append($0) }
        state.composeNew(to: EmailAddress(name: "Kess", address: "kess@birdsaregreat.com"))
        XCTAssertNil(state.composeDraft)
        XCTAssertEqual(opened.count, 1)
        XCTAssertEqual(state.windowedDrafts[opened[0]]?.to.first?.address, "kess@birdsaregreat.com")
    }

    func test_windowPrefFallsBackToPanelWithoutScene() {
        UserDefaults.standard.set(true, forKey: AppState.composeNewInWindowKey)
        let state = makeState()
        state.openComposeWindow = nil   // pre-RootView (no scene wiring)
        state.newDraft()
        XCTAssertNotNil(state.composeDraft, "no scene closure → panel fallback, never a lost draft")
        XCTAssertTrue(state.windowedDrafts.isEmpty)
    }
}
