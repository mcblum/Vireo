import XCTest
@testable import Vireo

/// Draft-safety caption (design review, 0.0.76 — "I don't see a Saved to
/// Drafts state"): state transitions driven off the draft's own
/// `objectWillChange` and the `.composeDraftDidSave` notification
/// `AppState.observeDraftForAutosave` posts, plus the relative-time text.
/// No AppState/DraftStore involved — pure Combine + NotificationCenter, so
/// no isolation seam is needed (TESTING.md).
final class ComposeSaveStatusTests: XCTestCase {

    @MainActor
    func test_startsNotSaved_forAnUntouchedDraft() {
        // Arrange / Act
        let draft = ComposeDraft()
        let model = ComposeSaveStatusModel(draft: draft)

        // Assert
        XCTAssertEqual(model.label(), "Not saved yet")
        XCTAssertFalse(model.isFailed)
    }

    @MainActor
    func test_markAlreadyOnDisk_upgradesAFreshNotSavedState() {
        // Arrange
        let draft = ComposeDraft()
        let model = ComposeSaveStatusModel(draft: draft)
        let seenAt = Date(timeIntervalSince1970: 1_000_000)

        // Act
        model.markAlreadyOnDisk(at: seenAt)

        // Assert
        XCTAssertEqual(model.label(now: seenAt), "Saved to Drafts · just now")
    }

    @MainActor
    func test_markAlreadyOnDisk_neverStompsALaterState() {
        // Arrange: an edit already landed, moving state to .saving.
        let draft = ComposeDraft()
        let model = ComposeSaveStatusModel(draft: draft)
        draft.subject = "Hello"   // fires objectWillChange → .saving

        // Act: a late markAlreadyOnDisk call (onAppear racing the first edit)
        // must not overwrite the more current .saving state.
        model.markAlreadyOnDisk()

        // Assert
        XCTAssertEqual(model.label(), "Saving…")
    }

    @MainActor
    func test_anyEdit_movesToSaving() {
        // Arrange
        let draft = ComposeDraft()
        let model = ComposeSaveStatusModel(draft: draft)
        XCTAssertEqual(model.label(), "Not saved yet")

        // Act
        draft.subject = "Q3 numbers"

        // Assert
        XCTAssertEqual(model.label(), "Saving…")
    }

    @MainActor
    func test_successfulSaveNotification_movesToSaved() {
        // Arrange
        let draft = ComposeDraft()
        let model = ComposeSaveStatusModel(draft: draft)
        let savedAt = Date(timeIntervalSince1970: 2_000_000)

        // Act
        NotificationCenter.default.post(name: .composeDraftDidSave, object: nil,
                                        userInfo: ["draftID": draft.id, "success": true, "date": savedAt])

        // Assert
        XCTAssertEqual(model.label(now: savedAt), "Saved to Drafts · just now")
        XCTAssertFalse(model.isFailed)
    }

    @MainActor
    func test_failedSaveNotification_movesToFailed() {
        // Arrange
        let draft = ComposeDraft()
        let model = ComposeSaveStatusModel(draft: draft)

        // Act
        NotificationCenter.default.post(name: .composeDraftDidSave, object: nil,
                                        userInfo: ["draftID": draft.id, "success": false])

        // Assert
        XCTAssertEqual(model.label(), "Couldn't save this draft — retrying")
        XCTAssertTrue(model.isFailed)
    }

    @MainActor
    func test_emptySaveNotification_returnsToNotSaved() {
        // Arrange: got as far as .saved, then the user deleted everything.
        let draft = ComposeDraft()
        let model = ComposeSaveStatusModel(draft: draft)
        NotificationCenter.default.post(name: .composeDraftDidSave, object: nil,
                                        userInfo: ["draftID": draft.id, "success": true, "date": Date()])
        XCTAssertTrue(model.label().hasPrefix("Saved"))

        // Act
        NotificationCenter.default.post(name: .composeDraftDidSave, object: nil,
                                        userInfo: ["draftID": draft.id, "empty": true])

        // Assert
        XCTAssertEqual(model.label(), "Not saved yet")
    }

    @MainActor
    func test_notificationForADifferentDraft_isIgnored() {
        // Arrange
        let draft = ComposeDraft()
        let model = ComposeSaveStatusModel(draft: draft)

        // Act: a save notification for an unrelated composer session.
        NotificationCenter.default.post(name: .composeDraftDidSave, object: nil,
                                        userInfo: ["draftID": UUID(), "success": true, "date": Date()])

        // Assert: untouched — still the fresh, unsaved state.
        XCTAssertEqual(model.label(), "Not saved yet")
    }

    // MARK: - Relative time

    func test_relativeTime_justNowUnderFiveSeconds() {
        let now = Date(timeIntervalSince1970: 1000)
        XCTAssertEqual(ComposeSaveStatusModel.relativeTime(from: now.addingTimeInterval(-4), to: now), "just now")
    }

    func test_relativeTime_secondsBucket() {
        let now = Date(timeIntervalSince1970: 1000)
        XCTAssertEqual(ComposeSaveStatusModel.relativeTime(from: now.addingTimeInterval(-30), to: now), "30s ago")
    }

    func test_relativeTime_minutesBucket() {
        let now = Date(timeIntervalSince1970: 1000)
        XCTAssertEqual(ComposeSaveStatusModel.relativeTime(from: now.addingTimeInterval(-125), to: now), "2m ago")
    }

    func test_relativeTime_hoursBucket() {
        let now = Date(timeIntervalSince1970: 10_000)
        XCTAssertEqual(ComposeSaveStatusModel.relativeTime(from: now.addingTimeInterval(-7500), to: now), "2h ago")
    }

    func test_relativeTime_neverGoesNegative() {
        // A save notification's timestamp landing a hair after `now` (clock
        // skew between post and read) must not read "-1s ago".
        let now = Date(timeIntervalSince1970: 1000)
        XCTAssertEqual(ComposeSaveStatusModel.relativeTime(from: now.addingTimeInterval(2), to: now), "just now")
    }
}
