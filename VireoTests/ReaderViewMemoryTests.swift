import XCTest
@testable import Vireo

/// Reader view-state memory: leaving a thread and returning restores the view
/// you left (session scope); an explicit per-sender rule survives relaunch.
@MainActor
final class ReaderViewMemoryTests: XCTestCase {

    private var url: URL!

    override func setUp() {
        super.setUp()
        url = FileManager.default.temporaryDirectory
            .appendingPathComponent("reader-prefs-\(UUID().uuidString).json")
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: url)
        super.tearDown()
    }

    private func store() -> ReaderViewMemoryStore { ReaderViewMemoryStore(url: url) }

    // MARK: - Session memory

    func testSessionMemoryRestoresTheViewYouLeft() {
        // Arrange
        let s = store()

        // Act: user flipped to Original + loaded images on thread A.
        s.rememberSession(threadID: "thread-a",
                          choice: .init(original: true, loadImages: true))

        // Assert
        XCTAssertEqual(s.seedChoice(threadID: "thread-a", senderAddress: nil),
                       .init(original: true, loadImages: true))
        XCTAssertNil(s.seedChoice(threadID: "thread-b", senderAddress: nil),
                     "an unvisited thread has no memory — global default applies")
    }

    func testSessionMemoryIsNotPersisted() {
        store().rememberSession(threadID: "thread-a",
                                choice: .init(original: true, loadImages: true))
        XCTAssertNil(store().sessionChoice(forThread: "thread-a"),
                     "loading images is a per-session privacy decision — a relaunch re-asks")
    }

    func testSessionMemoryEvictsOldestPastTheCap() {
        let s = store()
        for i in 0..<301 {
            s.rememberSession(threadID: "t\(i)", choice: .init(original: false, loadImages: false))
        }
        XCTAssertNil(s.sessionChoice(forThread: "t0"), "oldest entry evicted")
        XCTAssertNotNil(s.sessionChoice(forThread: "t300"))
    }

    // MARK: - Sender preferences

    func testSenderPrefPersistsAcrossRelaunch() {
        // Arrange + Act
        store().setSenderPref(.init(original: true, loadImages: true),
                              for: "Noreply@Medium.com ")

        // Assert: a fresh store (same file) has the rule, case/space-normalized.
        XCTAssertEqual(store().senderPref(for: "noreply@medium.com"),
                       .init(original: true, loadImages: true))
    }

    func testClearingASenderPrefRemovesIt() {
        let s = store()
        s.setSenderPref(.init(original: true, loadImages: false), for: "a@b.c")
        s.setSenderPref(nil, for: "a@b.c")
        XCTAssertNil(store().senderPref(for: "a@b.c"))
    }

    // MARK: - Seeding precedence

    func testSessionMemoryBeatsTheSenderRule() {
        // A standing rule says Original+images, but the user JUST flipped this
        // thread to Reader — coming back must show what they left.
        let s = store()
        s.setSenderPref(.init(original: true, loadImages: true), for: "news@medium.com")
        s.rememberSession(threadID: "t1", choice: .init(original: false, loadImages: false))

        XCTAssertEqual(s.seedChoice(threadID: "t1", senderAddress: "news@medium.com"),
                       .init(original: false, loadImages: false))
        XCTAssertEqual(s.seedChoice(threadID: "t2", senderAddress: "news@medium.com"),
                       .init(original: true, loadImages: true),
                       "a different thread from the sender gets the standing rule")
    }
}
