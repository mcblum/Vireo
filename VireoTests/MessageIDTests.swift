import XCTest
@testable import Vireo

/// Tests for `MaildirMessage.messageID(fromFile:)` — the single identity function that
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
        XCTAssertEqual(MaildirMessage.messageID(fromFile: path), "abc123@example.com")
    }

    func test_isCaseInsensitiveOnHeaderName() throws {
        let path = try writeFixture("""
        From: a@example.com
        message-id: <lower@example.com>

        body
        """)
        XCTAssertEqual(MaildirMessage.messageID(fromFile: path), "lower@example.com")
    }

    func test_stripsInternalWhitespace_toMatchNotmuchNormalization() throws {
        // notmuch indexes `<a."LOCAL SERVICE"@b>` as `a."LOCALSERVICE"@b`; we must match.
        let path = try writeFixture("""
        From: a@example.com
        Message-ID: <a."LOCAL SERVICE"@b>

        body
        """)
        XCTAssertEqual(MaildirMessage.messageID(fromFile: path), #"a."LOCALSERVICE"@b"#)
    }

    func test_fallsBackToNotmuchSyntheticID_whenNoHeader() throws {
        // Exact bytes — SHA-1 oracle computed independently via `shasum -a 1`.
        let raw = "From: spammer@example.com\nSubject: following request\n\nBuy now, act fast!\n"
        let url = dir.appendingPathComponent("nomid.eml")
        try Data(raw.utf8).write(to: url)
        XCTAssertEqual(MaildirMessage.messageID(fromFile: url.path),
                       "notmuch-sha1-8d51786385016cc5ceec7a2d9eb138e6fd5a7b7d")
    }

    // The behaviors below were verified EMPIRICALLY against the bundled notmuch
    // (scratch maildir + `notmuch new`, 2026-07-16). The old assumption — that a
    // bracket-less Message-ID falls back to the file hash — was WRONG: notmuch
    // keeps the raw value verbatim. Hashing instead gave an id the DB doesn't
    // know, every id:-keyed tag write silently no-opped, and bogofilter
    // re-classified the same bracket-less-id spam every sync forever (Kess's
    // machine: 448 messages × 12 passes/day; spam senders love malformed ids).

    func test_bareMessageID_keptVerbatim_notHashed() throws {
        let path = try writeFixture(
            "From: spammer@example.com\nMessage-ID: bare-no-brackets@example.com\n\nx\n",
            name: "bare.eml")
        XCTAssertEqual(MaildirMessage.messageID(fromFile: path), "bare-no-brackets@example.com")
    }

    func test_bareMessageID_keepsInternalSpacesAndCase() throws {
        // Contrast with the bracketed path, where notmuch strips whitespace.
        let path = try writeFixture(
            "From: a@b.c\nMessage-ID: Bare With Spaces@X.Y\n\nx\n", name: "spaces.eml")
        XCTAssertEqual(MaildirMessage.messageID(fromFile: path), "Bare With Spaces@X.Y")
    }

    func test_overlongID_compressedToSha1OfIDPlusNul() throws {
        // notmuch caps ids at 189 bytes; longer ones become
        // "notmuch-sha1-<sha1 of the id INCLUDING its trailing NUL>" (the C
        // `_notmuch_sha1_of_string` hashes strlen+1 bytes). Oracles from the
        // bundled binary + `hashlib.sha1(id + b'\x00')`.
        let long = String(repeating: "u", count: 250) + "@e.x"   // 254 bytes
        let path = try writeFixture(
            "From: a@b.c\nMessage-ID: <\(long)>\n\nb\n", name: "long.eml")
        XCTAssertEqual(MaildirMessage.messageID(fromFile: path),
                       "notmuch-sha1-074279da7d0fbb73b51431f3ac2083529962ad16")
        // Boundary: 189 bytes kept verbatim, 190 compressed.
        let keep = String(repeating: "v", count: 185) + "@e.x"   // 189 bytes
        XCTAssertEqual(MaildirMessage.normalizedNotmuchID(keep), keep)
        let compress = String(repeating: "v", count: 186) + "@e.x"   // 190 bytes
        XCTAssertEqual(MaildirMessage.normalizedNotmuchID(compress),
                       "notmuch-sha1-064ee9ec98dcf39d645669a41b34fa61d1c4afc7")
    }

    func test_emptyMessageIDHeader_fallsBackToFileHash() throws {
        // A present-but-empty header is the one malformed shape that DOES hash
        // the file (matches notmuch).
        let raw = "From: a@b.c\nMessage-ID: \n\nx\n"
        let url = dir.appendingPathComponent("empty.eml")
        try Data(raw.utf8).write(to: url)
        let id = MaildirMessage.messageID(fromFile: url.path)
        XCTAssertEqual(id?.hasPrefix("notmuch-sha1-"), true)
        XCTAssertEqual(id?.count, "notmuch-sha1-".count + 40)   // 40-char hex digest
    }

    func test_returnsNil_whenFileMissing() {
        XCTAssertNil(MaildirMessage.messageID(fromFile: dir.appendingPathComponent("nope.eml").path))
    }
}
