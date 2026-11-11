import XCTest
@testable import Vireo

/// Mail with no `Date:` header (field case 2026-11-11: a quote request counted
/// in the inbox's unread badge and absent from the list). notmuch indexes it at
/// timestamp 0, so it sorted below every other thread and outside the list's
/// newest-N window.
final class UndatedMailTests: XCTestCase {

    private func thread(_ id: String, at seconds: TimeInterval) -> ThreadSummary {
        ThreadSummary(threadID: "t-\(id)", topMessageID: id, authors: "A", subject: id,
                      date: Date(timeIntervalSince1970: seconds), dateRelative: "",
                      tags: [], matched: 1, total: 1)
    }

    func test_arrivalDate_readsTheTopReceivedHopAndIgnoresTheComment() {
        let headers = ["received": "from a.example by b.example with LMTP id x; Wed, 11 Nov 2026 06:00:18 +0000 (UTC)"]
        XCTAssertEqual(UndatedMail.arrivalDate(headers: headers)?.timeIntervalSince1970, 1_794_376_818)
    }

    func test_arrivalDate_isNilWithoutAReceivedDate() {
        XCTAssertNil(UndatedMail.arrivalDate(headers: [:]))
        XCTAssertNil(UndatedMail.arrivalDate(headers: ["received": "from a by b"]))
        XCTAssertNil(UndatedMail.arrivalDate(headers: ["received": "from a by b; not a date"]))
    }

    func test_parseRFC2822_acceptsNoWeekdayAndNoSeconds() {
        XCTAssertEqual(UndatedMail.parseRFC2822(" 11 Nov 2026 06:00 +0000")?.timeIntervalSince1970, 1_794_376_800)
    }

    func test_merging_datesAnUndatedRowInTheWindowAndResorts() {
        let window = [thread("new", at: 300), thread("old", at: 100), thread("undated", at: 0)]
        let out = UndatedMail.merging(window: window, extras: [],
                                      arrivals: ["undated": Date(timeIntervalSince1970: 200)], capped: false)
        XCTAssertEqual(out.map(\.topMessageID), ["new", "undated", "old"])
        XCTAssertEqual(out[1].date.timeIntervalSince1970, 200)
    }

    func test_merging_pullsACutOffThreadIntoACappedWindowOnlyWhenItBelongsThere() {
        let window = [thread("new", at: 300), thread("old", at: 100)]
        let extras = [thread("recent", at: 0), thread("ancient", at: 0)]
        let out = UndatedMail.merging(window: window, extras: extras,
                                      arrivals: ["recent": Date(timeIntervalSince1970: 400),
                                                 "ancient": Date(timeIntervalSince1970: 50)],
                                      capped: true)
        XCTAssertEqual(out.map(\.topMessageID), ["recent", "new", "old"],
                       "mail that arrived before the window's cut-off stays out, like any old mail")
    }

    func test_merging_returnsTheWindowUntouchedWhenNothingIsUndated() {
        let window = [thread("b", at: 300), thread("a", at: 300)]
        XCTAssertEqual(UndatedMail.merging(window: window, extras: [], arrivals: [:], capped: true), window)
    }

    func test_applyingHeaders_datesTheReaderMessageByArrival() {
        let undated = ParsedMessage(id: "m", from: EmailAddress(name: nil, address: "a@x"), to: [], cc: [],
                                    subject: "s", date: Date(timeIntervalSince1970: 0), tags: [],
                                    body: "", isHTML: false, attachments: [], inlineParts: [], filenames: [])
        let out = NotmuchClient.applying(
            headers: ["received": "by b.example; Wed, 11 Nov 2026 06:00:18 +0000"], to: undated)
        XCTAssertEqual(out.date.timeIntervalSince1970, 1_794_376_818)
    }
}

/// Tier 2: scratch maildir + the real bundled `notmuch`, because "no Date header
/// indexes at 0 and sorts last" is notmuch's behaviour. Nothing here depends on
/// timing: every date is written into the fixture.
final class UndatedMailSearchTests: XCTestCase {

    private var tempSupport: URL!
    private var tempMail: URL!

    override func setUp() {
        super.setUp()
        let resolvedTmp: String = {
            guard let real = realpath(NSTemporaryDirectory(), nil) else { return NSTemporaryDirectory() }
            defer { free(real) }
            return String(cString: real)
        }()
        tempSupport = URL(fileURLWithPath: resolvedTmp, isDirectory: true)
            .appendingPathComponent("vireo-undated-\(UUID().uuidString)", isDirectory: true)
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

    private func write(id: String, dateHeader: String?, received: String? = nil) throws {
        let dir = tempMail.appendingPathComponent("acct/INBOX/cur", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        var lines: [String] = []
        if let received { lines.append("Received: from a.example by b.example with LMTP; \(received)") }
        lines += ["From: Someone <someone@example.com>", "Subject: Test \(id)", "Message-ID: <\(id)>"]
        if let dateHeader { lines.append("Date: \(dateHeader)") }
        lines += ["", "Body.", ""]
        try lines.joined(separator: "\n")
            .write(to: dir.appendingPathComponent(MaildirMessage.uniqueFilename()), atomically: true, encoding: .utf8)
    }

    func test_anUndatedArrivalIsInTheCappedWindowAtItsArrivalDate() async throws {
        BundledTools.ensureNotmuchConfig()
        try write(id: "jan@x", dateHeader: "Thu, 1 Jan 2026 00:00:00 +0000")
        try write(id: "feb@x", dateHeader: "Sun, 1 Feb 2026 00:00:00 +0000")
        try write(id: "mar@x", dateHeader: "Sun, 1 Mar 2026 00:00:00 +0000")
        try write(id: "undated@x", dateHeader: nil, received: "Wed, 11 Nov 2026 06:00:18 +0000 (UTC)")
        _ = try await Subprocess.run(BundledTools.path(for: "notmuch"), ["new"], env: BundledTools.childEnvironment)
        let notmuch = NotmuchClient()

        let window = try await notmuch.search(.folder("acct/INBOX"), limit: 2)

        XCTAssertEqual(window.map(\.topMessageID), ["undated@x", "mar@x", "feb@x"],
                       "the undated arrival is the newest mail; a 2-row window must not cut it off")
        XCTAssertEqual(window.first?.date.timeIntervalSince1970, 1_794_376_818)
    }

    func test_anUndatedRowInAnUncappedResultSortsByArrivalNotLast() async throws {
        BundledTools.ensureNotmuchConfig()
        try write(id: "jan@x", dateHeader: "Thu, 1 Jan 2026 00:00:00 +0000")
        try write(id: "undated@x", dateHeader: nil, received: "Wed, 11 Nov 2026 06:00:18 +0000")
        _ = try await Subprocess.run(BundledTools.path(for: "notmuch"), ["new"], env: BundledTools.childEnvironment)

        let all = try await NotmuchClient().search(.folder("acct/INBOX"))

        XCTAssertEqual(all.map(\.topMessageID), ["undated@x", "jan@x"])
    }
}
