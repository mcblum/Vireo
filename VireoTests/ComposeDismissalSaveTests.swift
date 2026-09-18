import XCTest
@testable import Vireo

/// Design review, 0.0.76: "Close should reliably preserve the draft." Close
/// (minimize-to-pill), pop-out, and a popped-out window's ⌘W/red-✕ close
/// (`windowClosed`) must each run a synchronous `DraftStore.save` BEFORE the
/// draft leaves `composeDraft`/`windowedDrafts` — never rely on the 1.5s
/// autosave debounce, which a fast close can race. Isolated via
/// `supportDirectoryOverride` (TESTING.md's cardinal trap: a bare `AppState()`
/// loads the maintainer's real config) — same pattern as `MCPSyncDraftsTests`.
@MainActor
final class ComposeDismissalSaveTests: XCTestCase {
    private var tempRoot: URL!
    /// Every AppState this test made, so tearDown can cancel their pending
    /// autosaves BEFORE the support-directory override is lifted — otherwise a
    /// debounced save fires afterwards and writes into the real Drafts folder.
    private var states: [AppState] = []

    @MainActor private func makeState() -> AppState {
        let s = AppState(); states.append(s); return s
    }

    override func setUpWithError() throws {
        tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("compose-dismissal-save-tests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        BundledTools.supportDirectoryOverride = tempRoot
    }

    @MainActor override func tearDownWithError() throws {
        for s in states { s.cancelDraftAutosavesForTesting() }
        states.removeAll()
        BundledTools.supportDirectoryOverride = nil
        try? FileManager.default.removeItem(at: tempRoot)
    }

    private func editedDraft(subject: String) -> ComposeDraft {
        let draft = ComposeDraft(to: [EmailAddress.parse("a@example.com")], subject: subject)
        return draft
    }

    // MARK: - Close (minimize-to-pill)

    func test_minimizeCompose_savesTheDraftBeforeClearingTheOpenPanel() {
        let state = makeState()
        let draft = editedDraft(subject: "Close saves me")
        state.composeDraft = draft

        state.minimizeCompose()

        XCTAssertNil(state.composeDraft, "the panel must clear")
        XCTAssertTrue(state.minimizedDrafts.contains { $0.id == draft.id }, "kept as a pill")
        XCTAssertTrue(state.draftStore.exists(draft.id), "on-disk copy must exist before dismissal completes")
        let restored = state.draftStore.loadAll().first { $0.id == draft.id }
        XCTAssertEqual(restored?.subject, "Close saves me")
    }

    // MARK: - Pop-out

    func test_popOutCompose_savesTheDraftBeforeHandingOffToTheWindow() {
        let state = makeState()
        let draft = editedDraft(subject: "Pop-out saves me")
        state.composeDraft = draft

        let poppedID = state.popOutCompose()

        XCTAssertEqual(poppedID, draft.id)
        XCTAssertNil(state.composeDraft)
        XCTAssertNotNil(state.windowedDrafts[draft.id], "moved into its own window")
        XCTAssertTrue(state.draftStore.exists(draft.id), "on-disk copy must exist before the window takes over")
    }

    // MARK: - Popped-out window closed (⌘W / red ✕)

    func test_windowClosed_savesAndDemotesToAPill() {
        let state = makeState()
        let draft = editedDraft(subject: "Window close saves me")
        state.windowedDrafts[draft.id] = draft
        draft.subject = "Edited after pop-out"   // an edit made IN the window, before close

        state.windowClosed(draftID: draft.id)

        XCTAssertNil(state.windowedDrafts[draft.id], "no longer a live window")
        XCTAssertTrue(state.minimizedDrafts.contains { $0.id == draft.id }, "kept as a pill, nothing lost")
        XCTAssertTrue(state.draftStore.exists(draft.id))
        let restored = state.draftStore.loadAll().first { $0.id == draft.id }
        XCTAssertEqual(restored?.subject, "Edited after pop-out", "the pre-close edit must have been captured")
    }

    // MARK: - The status model reflects .saved once the close path has run

    func test_reopeningAClosedDraft_seedsTheCaptionAsSavedNotLying() {
        // A draft closed via minimizeCompose has a copy on disk by the time
        // it is reopened — ComposeSaveStatusModel must not open a REOPENED
        // draft on "Not saved yet" (see ComposeView.onAppear).
        let state = makeState()
        let draft = editedDraft(subject: "Reopen me")
        state.composeDraft = draft
        state.minimizeCompose()

        XCTAssertTrue(state.draftStore.exists(draft.id))
        let model = ComposeSaveStatusModel(draft: draft)
        // Mirrors ComposeView.onAppear's own check.
        if state.draftStore.exists(draft.id) { model.markAlreadyOnDisk() }
        XCTAssertTrue(model.label().hasPrefix("Saved"), "must not lie 'Not saved yet' about a draft already on disk")
    }

    // MARK: - An empty draft closes without leaving a stray file

    func test_minimizeCompose_emptyDraft_doesNotWriteToDisk() {
        let state = makeState()
        let draft = ComposeDraft()   // empty: no recipients, no subject, no body
        state.composeDraft = draft

        state.minimizeCompose()

        XCTAssertNil(state.composeDraft)
        XCTAssertFalse(state.minimizedDrafts.contains { $0.id == draft.id }, "an empty draft doesn't clutter the tray")
        XCTAssertFalse(state.draftStore.exists(draft.id))
    }
}
