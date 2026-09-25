import XCTest
import Combine
@testable import Vireo

/// Reopening a minimized draft pill measured 500–620ms of main-thread block
/// because `composeDraft`/`minimizedDrafts`/`windowedDrafts` were `@Published`
/// directly on `AppState` — setting them fired `AppState.objectWillChange`,
/// which re-evaluated every AppState observer in the window even though none
/// of them show anything that changed. The fix moves that state onto its own
/// `ComposeModel` (the SelectionModel / UndoModel pattern) with non-published
/// forwarders on AppState. This asserts the isolation actually holds: setting
/// compose state through AppState's forwarders must fire `ComposeModel`'s
/// `objectWillChange` but NOT `AppState`'s. Isolated via
/// `supportDirectoryOverride` (TESTING.md's cardinal trap: a bare `AppState()`
/// loads the maintainer's real config) — same pattern as
/// `ComposeDismissalSaveTests`.
@MainActor
final class ComposeModelIsolationTests: XCTestCase {
    private var tempRoot: URL!
    private var states: [AppState] = []
    private var cancellables: Set<AnyCancellable> = []

    @MainActor private func makeState() -> AppState {
        let s = AppState(); states.append(s); return s
    }

    override func setUpWithError() throws {
        tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("compose-model-isolation-tests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        BundledTools.supportDirectoryOverride = tempRoot
    }

    @MainActor override func tearDownWithError() throws {
        for s in states { s.cancelDraftAutosavesForTesting() }
        states.removeAll()
        cancellables.removeAll()
        BundledTools.supportDirectoryOverride = nil
        try? FileManager.default.removeItem(at: tempRoot)
    }

    // MARK: - composeDraft

    func test_settingComposeDraftThroughAppState_firesOnlyComposeModel() {
        let state = makeState()
        var appStateFired = false
        var composeModelFired = false
        state.objectWillChange.sink { appStateFired = true }.store(in: &cancellables)
        state.compose.objectWillChange.sink { composeModelFired = true }.store(in: &cancellables)

        state.composeDraft = ComposeDraft(subject: "Hello")

        XCTAssertFalse(appStateFired, "AppState must not publish when composeDraft is set through the forwarder")
        XCTAssertTrue(composeModelFired, "ComposeModel must publish — views observing it need to react")
    }

    // MARK: - minimizedDrafts

    func test_settingMinimizedDraftsThroughAppState_firesOnlyComposeModel() {
        let state = makeState()
        var appStateFired = false
        var composeModelFired = false
        state.objectWillChange.sink { appStateFired = true }.store(in: &cancellables)
        state.compose.objectWillChange.sink { composeModelFired = true }.store(in: &cancellables)

        state.minimizedDrafts = [ComposeDraft(subject: "Pill")]

        XCTAssertFalse(appStateFired, "AppState must not publish when minimizedDrafts is set through the forwarder")
        XCTAssertTrue(composeModelFired, "ComposeModel must publish — the draft tray needs to react")
    }

    // MARK: - windowedDrafts

    func test_settingWindowedDraftsThroughAppState_firesOnlyComposeModel() {
        let state = makeState()
        var appStateFired = false
        var composeModelFired = false
        state.objectWillChange.sink { appStateFired = true }.store(in: &cancellables)
        state.compose.objectWillChange.sink { composeModelFired = true }.store(in: &cancellables)

        let draft = ComposeDraft(subject: "Popped out")
        state.windowedDrafts = [draft.id: draft]

        XCTAssertFalse(appStateFired, "AppState must not publish when windowedDrafts is set through the forwarder")
        XCTAssertTrue(composeModelFired, "ComposeModel must publish — ComposeWindowView needs to react")
    }

    // MARK: - Forwarders read/write the same underlying model

    func test_forwarders_readWriteThroughToComposeModel() {
        let state = makeState()
        let draft = ComposeDraft(subject: "Round trip")

        state.composeDraft = draft
        XCTAssertEqual(state.compose.composeDraft?.id, draft.id)

        state.compose.composeDraft = nil
        XCTAssertNil(state.composeDraft)

        state.minimizedDrafts = [draft]
        XCTAssertEqual(state.compose.minimizedDrafts.map(\.id), [draft.id])

        state.compose.windowedDrafts = [draft.id: draft]
        XCTAssertEqual(state.windowedDrafts[draft.id]?.id, draft.id)
    }
}
