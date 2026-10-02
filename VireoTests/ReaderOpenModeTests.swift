import XCTest
@testable import Vireo

/// Which view a thread opens in: session memory → sender preference →
/// carried mode → the setting (Automatic = the HTMLMailKind verdict). A
/// sender preference always beats the classifier, and a Reader/Original
/// flip is remembered per sender without ever opting into remote images.
@MainActor
final class ReaderOpenModeTests: XCTestCase {

    private typealias Choice = ReaderViewMemoryStore.ViewChoice

    private var url: URL!

    override func setUp() {
        super.setUp()
        url = FileManager.default.temporaryDirectory
            .appendingPathComponent("reader-open-mode-\(UUID().uuidString).json")
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: url)
        super.tearDown()
    }

    private func resolve(session: Choice? = nil, sender: Choice? = nil,
                         carried: ReaderView.Mode? = nil,
                         setting: ReaderOpenMode = .automatic,
                         kind: HTMLMailKind) -> ReaderView.Mode {
        ReaderModeResolver.initialMode(sessionChoice: session, senderPref: sender,
                                       carriedMode: carried, setting: setting, kind: { kind })
    }

    // MARK: - Automatic follows the classifier

    func testAutomaticOpensTextLikeInReaderAndDesignedInOriginal() {
        XCTAssertEqual(resolve(kind: .textLike), .reader)
        XCTAssertEqual(resolve(kind: .designed), .original)
    }

    func testFixedSettingsIgnoreTheClassifier() {
        XCTAssertEqual(resolve(setting: .reader, kind: .designed), .reader)
        XCTAssertEqual(resolve(setting: .original, kind: .textLike), .original)
    }

    // MARK: - Sender preference > classifier

    func testSenderPreferenceBeatsTheClassifier() {
        // Arrange: a newsletter sender the user reads in Reader, and a
        // personal sender the user reads in Original.
        let readerPref = Choice(original: false, loadImages: false)
        let originalPref = Choice(original: true, loadImages: false)

        // Act + Assert
        XCTAssertEqual(resolve(sender: readerPref, kind: .designed), .reader)
        XCTAssertEqual(resolve(sender: originalPref, kind: .textLike), .original)
    }

    func testSessionMemoryBeatsTheSenderPreference() {
        let session = Choice(original: false, loadImages: false)
        let sender = Choice(original: true, loadImages: false)
        XCTAssertEqual(resolve(session: session, sender: sender, kind: .designed), .reader)
    }

    func testCarriedModeBeatsTheClassifierButNotASenderPreference() {
        XCTAssertEqual(resolve(carried: .original, kind: .textLike), .original)
        XCTAssertEqual(resolve(sender: Choice(original: false, loadImages: false),
                               carried: .original, kind: .designed), .reader)
    }

    func testClassifierRunsOnlyWhenItDecides() {
        var calls = 0
        _ = ReaderModeResolver.initialMode(sessionChoice: nil,
                                           senderPref: Choice(original: true, loadImages: false),
                                           carriedMode: nil, setting: .automatic,
                                           kind: { calls += 1; return .textLike })
        XCTAssertEqual(calls, 0, "a sender preference answers without scanning the HTML")
        XCTAssertFalse(ReaderModeResolver.needsClassification(
            sessionChoice: nil, senderPref: nil, carriedMode: nil, setting: .reader))
        XCTAssertTrue(ReaderModeResolver.needsClassification(
            sessionChoice: nil, senderPref: nil, carriedMode: nil, setting: .automatic))
    }

    // MARK: - End to end through the real store

    func testAFlipIsRememberedForTheSenderAndWinsNextTime() {
        // Arrange: a designed message opens in Original by default.
        let store = ReaderViewMemoryStore(url: url)
        let sender = "noreply@school.example"
        XCTAssertEqual(resolve(sender: store.senderPref(for: sender), kind: .designed), .original)

        // Act: the user flips to Reader; a relaunch reloads the store.
        store.rememberViewMode(original: false, for: sender)
        let relaunched = ReaderViewMemoryStore(url: url)

        // Assert
        XCTAssertEqual(resolve(sender: relaunched.senderPref(for: sender), kind: .designed), .reader)
    }

    func testAFlipNeverOptsIntoRemoteImages() {
        let store = ReaderViewMemoryStore(url: url)
        store.rememberViewMode(original: true, for: "friend@example.com")
        XCTAssertEqual(store.senderPref(for: "friend@example.com"),
                       Choice(original: true, loadImages: false))
    }

    func testAFlipKeepsAnExistingImageRule() {
        let store = ReaderViewMemoryStore(url: url)
        store.setSenderPref(Choice(original: true, loadImages: true), for: "shop@example.com")
        store.rememberViewMode(original: false, for: "shop@example.com")
        XCTAssertEqual(store.senderPref(for: "shop@example.com"),
                       Choice(original: false, loadImages: true))
    }

    // MARK: - The stored setting

    func testUnsetOrUnknownStoredValueReadsAsAutomatic() {
        XCTAssertEqual(ReaderOpenMode(storedValue: ""), .automatic)
        XCTAssertEqual(ReaderOpenMode(storedValue: "Sideways"), .automatic)
    }

    func testExplicitEarlierChoicesSurvive() {
        // The key predates Automatic: "Reader"/"Original" written by older
        // builds keep meaning exactly that.
        XCTAssertEqual(ReaderOpenMode(storedValue: ReaderView.Mode.reader.rawValue), .reader)
        XCTAssertEqual(ReaderOpenMode(storedValue: ReaderView.Mode.original.rawValue), .original)
    }
}
