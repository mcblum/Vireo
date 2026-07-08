import XCTest
@testable import Vireo

/// Tests for `AppState.messageID(fromFile:)` — the single identity function that
/// every id:-keyed lookup (notmuch tags, the assistant verdict store, the inline
/// badge) depends on. The regression that motivated these: an email with no
/// `Message-ID` header silently produced `nil`, so its spam verdict never reached
/// the list badge. The fallback must reproduce notmuch's exact synthetic id.
final class MessageIDTests: XCTestCase {
    private var dir: URL!

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("MessageIDTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: dir)
    }

    /// Write exact bytes (so SHA-1 fixtures are stable) and return the path.
    private func writeFixture(_ contents: String, name: String = "msg.eml") throws -> String {
        let url = dir.appendingPathComponent(name)
        try Data(contents.utf8).write(to: url)
        return url.path
    }

    func test_returnsBracketedMessageID_whenHeaderPresent() throws {
        let path = try writeFixture("""
        From: a@example.com
        Subject: Hi
        Message-ID: <abc123@example.com>

        body
        """)
        XCTAssertEqual(AppState.messageID(fromFile: path), "abc123@example.com")
    }

    func test_isCaseInsensitiveOnHeaderName() throws {
        let path = try writeFixture("""
        From: a@example.com
        message-id: <lower@example.com>

        body
        """)
        XCTAssertEqual(AppState.messageID(fromFile: path), "lower@example.com")
    }

    func test_stripsInternalWhitespace_toMatchNotmuchNormalization() throws {
        // notmuch indexes `<a."LOCAL SERVICE"@b>` as `a."LOCALSERVICE"@b`; we must match.
        let path = try writeFixture("""
        From: a@example.com
        Message-ID: <a."LOCAL SERVICE"@b>

        body
        """)
        XCTAssertEqual(AppState.messageID(fromFile: path), #"a."LOCALSERVICE"@b"#)
    }

    func test_fallsBackToNotmuchSyntheticID_whenNoHeader() throws {
        // Exact bytes — SHA-1 oracle computed independently via `shasum -a 1`.
        let raw = "From: spammer@example.com\nSubject: following request\n\nBuy now, act fast!\n"
        let url = dir.appendingPathComponent("nomid.eml")
        try Data(raw.utf8).write(to: url)
        XCTAssertEqual(AppState.messageID(fromFile: url.path),
                       "notmuch-sha1-8d51786385016cc5ceec7a2d9eb138e6fd5a7b7d")
    }

    func test_fallsBackToSyntheticID_whenMessageIDMalformed() throws {
        // Header present but not wrapped in angle brackets → unusable → synthetic id.
        let raw = "From: spammer@example.com\nMessage-ID: bare-no-brackets@example.com\n\nx\n"
        let url = dir.appendingPathComponent("malformed.eml")
        try Data(raw.utf8).write(to: url)
        let id = AppState.messageID(fromFile: url.path)
        XCTAssertEqual(id?.hasPrefix("notmuch-sha1-"), true)
        XCTAssertEqual(id?.count, "notmuch-sha1-".count + 40)   // 40-char hex digest
    }

    func test_returnsNil_whenFileMissing() {
        XCTAssertNil(AppState.messageID(fromFile: dir.appendingPathComponent("nope.eml").path))
    }
}
