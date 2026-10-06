import XCTest
@testable import Vireo

/// The contact card's "N messages · last …" line. It used to print the
/// harvested `Contact.seenCount` — a rank (1, or 100 + times you wrote to
/// them), not a count — so a 35-message sender read "1 message" and someone
/// you'd written to 18 times read "118 messages". These pin the real count.
///
/// The store tests are tier-2: scratch maildir + the REAL bundled `notmuch`,
/// no Docker/IMAP (same fixture as `FallenCondemnedTests`).
@MainActor
final class ContactCorrespondenceTests: XCTestCase {

    private var tempSupport: URL!
    private var tempMail: URL!

    override func setUp() {
        super.setUp()
        let id = UUID().uuidString
        // realpath(3), not .resolvingSymlinksInPath() — see VaultKeeperTests.setUp.
        let resolvedTmp: String = {
            guard let real = realpath(NSTemporaryDirectory(), nil) else { return NSTemporaryDirectory() }
            defer { free(real) }
            return String(cString: real)
        }()
        tempSupport = URL(fileURLWithPath: resolvedTmp, isDirectory: true)
            .appendingPathComponent("vireo-correspondence-\(id)", isDirectory: true)
        tempMail = tempSupport.appendingPathComponent("Mail", isDirectory: true)
        try? FileManager.default.createDirectory(at: tempMail, withIntermediateDirectories: true)
        BundledTools.supportDirectoryOverride = tempSupport
        MbsyncConfig.maildirRootOverride = tempMail.path
    }

    override func tearDown() {
        BundledTools.supportDirectoryOverride = nil
        MbsyncConfig.maildirRootOverride = nil
        if let tempSupport { try? FileManager.default.removeItem(at: tempSupport) }
        super.tearDown()
    }

    private func writeMessage(id: String, from: String, to: String, cc: String? = nil,
                              date: String, inReplyTo: String? = nil) throws {
        let dir = tempMail.appendingPathComponent("acct/INBOX/cur", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        var headers = ["From: \(from)", "To: \(to)"]
        if let cc { headers.append("Cc: \(cc)") }
        headers += ["Subject: Test", "Message-ID: <\(id)>", "Date: \(date)"]
        if let inReplyTo { headers += ["In-Reply-To: <\(inReplyTo)>", "References: <\(inReplyTo)>"] }
        try (headers.joined(separator: "\n") + "\n\nBody.\n")
            .write(to: dir.appendingPathComponent(MaildirMessage.uniqueFilename()),
                   atomically: true, encoding: .utf8)
    }

    private func notmuchNew() async throws {
        BundledTools.ensureNotmuchConfig()
        _ = try await Subprocess.run(BundledTools.path(for: "notmuch"), ["new"], env: BundledTools.childEnvironment)
    }

    // MARK: - The query

    func testQueryMatchesFromOrToQuoted() {
        XCTAssertEqual(ContactStore.correspondenceQuery(for: " pete@x.example ")?.string,
                       #"(from:"pete@x.example") OR (to:"pete@x.example")"#)
    }

    func testQueryDoublesEmbeddedQuotes() {
        XCTAssertEqual(ContactStore.correspondenceQuery(for: #"a"b@x.example"#)?.string,
                       #"(from:"a""b@x.example") OR (to:"a""b@x.example")"#)
    }

    func testQueryRefusesNonAddress() {
        XCTAssertNil(ContactStore.correspondenceQuery(for: ""))
        XCTAssertNil(ContactStore.correspondenceQuery(for: "not an address"))
    }

    // MARK: - The line

    func testSummaryPluralisesAndDatesTheNewestMessage() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let threeDaysAgo = now.addingTimeInterval(-3 * 24 * 3600)
        let line = ContactCorrespondence(count: 35, lastMessage: threeDaysAgo).summary(relativeTo: now)
        XCTAssertEqual(line?.hasPrefix("35 messages · last "), true)
        XCTAssertEqual(line?.contains("3"), true)
        XCTAssertEqual(ContactCorrespondence(count: 1, lastMessage: nil).summary(relativeTo: now), "1 message")
    }

    func testSummaryIsSilentWithNoMail() {
        XCTAssertNil(ContactCorrespondence(count: 0, lastMessage: nil).summary())
    }

    // MARK: - Against a real notmuch store

    func testCountsMailFromAndToTheAddressAndDatesTheNewestMatch() async throws {
        try writeMessage(id: "c1@x", from: "Pete <pete@x.example>", to: "me@y.example",
                         date: "Thu, 1 Jan 2026 00:00:00 +0000")
        try writeMessage(id: "c2@x", from: "me@y.example", to: "Pete <pete@x.example>",
                         date: "Sun, 1 Feb 2026 00:00:00 +0000")
        try writeMessage(id: "c3@x", from: "other@z.example", to: "me@y.example", cc: "pete@x.example",
                         date: "Sun, 1 Mar 2026 00:00:00 +0000")
        // A LATER reply in Pete's thread that he's not on: the thread is newer
        // than anything Pete exchanged, and must not be read as his last message.
        try writeMessage(id: "c4@x", from: "other@z.example", to: "me@y.example",
                         date: "Mon, 1 Jun 2026 00:00:00 +0000", inReplyTo: "c1@x")
        try writeMessage(id: "c5@x", from: "stranger@w.example", to: "me@y.example",
                         date: "Wed, 1 Jul 2026 00:00:00 +0000")
        try await notmuchNew()

        let result = await ContactStore.correspondence(with: "PETE@x.example", notmuch: NotmuchClient(),
                                                       lane: .background)

        XCTAssertEqual(result?.count, 3)
        XCTAssertEqual(result?.lastMessage, Date(timeIntervalSince1970: 1_772_323_200))   // 2026-03-01
    }

    func testTrashedMailIsNotCounted() async throws {
        try writeMessage(id: "t1@x", from: "pete@x.example", to: "me@y.example",
                         date: "Thu, 1 Jan 2026 00:00:00 +0000")
        try writeMessage(id: "t2@x", from: "pete@x.example", to: "me@y.example",
                         date: "Sun, 1 Feb 2026 00:00:00 +0000")
        try await notmuchNew()
        let notmuch = NotmuchClient()
        try await notmuch.tag(add: ["deleted"], matching: NotmuchClient.idTerm("t2@x"))

        let result = await ContactStore.correspondence(with: "pete@x.example", notmuch: notmuch,
                                                       lane: .background)

        XCTAssertEqual(result, ContactCorrespondence(count: 1,
                                                     lastMessage: Date(timeIntervalSince1970: 1_767_225_600)))
    }

    func testAnAddressWithNoMailCountsZero() async throws {
        try writeMessage(id: "z1@x", from: "pete@x.example", to: "me@y.example",
                         date: "Thu, 1 Jan 2026 00:00:00 +0000")
        try await notmuchNew()

        let result = await ContactStore.correspondence(with: "nobody@x.example", notmuch: NotmuchClient(),
                                                       lane: .background)

        XCTAssertEqual(result, ContactCorrespondence(count: 0, lastMessage: nil))
    }
}
