import XCTest
@testable import Vireo

/// The RSVP send path around the parser: the iMIP METHOD:REPLY golden render,
/// the assembled outgoing message, Mailer's text/calendar alternative part,
/// the invite-part detection walk over notmuch's show JSON, the persisted
/// response store, and the draftless PendingSend the RSVP rides.
@MainActor
final class CalendarRSVPTests: XCTestCase {

    private var tempSupport: URL!

    override func setUpWithError() throws {
        tempSupport = FileManager.default.temporaryDirectory
            .appendingPathComponent("calendar-rsvp-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempSupport, withIntermediateDirectories: true)
        BundledTools.supportDirectoryOverride = tempSupport
    }

    override func tearDownWithError() throws {
        BundledTools.supportDirectoryOverride = nil
        try? FileManager.default.removeItem(at: tempSupport)
    }

    private var invite: CalendarInvite {
        var i = CalendarInvite()
        i.method = .request
        i.uid = "abc123@google.com"
        i.sequence = 2
        i.summary = "Team Dinner, at Frank's"
        i.organizer = CalendarInvite.Attendee(name: "Jane Doe", address: "jane@example.com", partstat: nil)
        i.attendees = [CalendarInvite.Attendee(name: "Matt Blum", address: "matt@mattblum.com",
                                               partstat: "NEEDS-ACTION")]
        return i
    }

    private var stamp: Date {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(identifier: "UTC")!
        return cal.date(from: DateComponents(year: 2026, month: 7, day: 19, hour: 16))!
    }

    // MARK: - METHOD:REPLY golden render

    func test_replyICS_goldenRender() {
        let ics = CalendarInvite.replyICS(
            for: invite, response: .accepted,
            attendee: EmailAddress(name: "Matt Blum", address: "matt@mattblum.com"),
            dtstamp: stamp)
        XCTAssertEqual(ics, [
            "BEGIN:VCALENDAR",
            "VERSION:2.0",
            "PRODID:-//Vireo//Vireo Mail//EN",
            "METHOD:REPLY",
            "BEGIN:VEVENT",
            "UID:abc123@google.com",
            "SEQUENCE:2",
            "DTSTAMP:20260719T160000Z",
            "ORGANIZER:mailto:jane@example.com",
            "ATTENDEE;PARTSTAT=ACCEPTED;CN=\"Matt Blum\":mailto:matt@mattblum.com",
            "SUMMARY:Team Dinner\\, at Frank's",     // TEXT-escaped on the way out
            "END:VEVENT",
            "END:VCALENDAR",
            "",                                       // trailing CRLF
        ].joined(separator: "\r\n"))
    }

    func test_replyICS_partstatPerResponse() {
        for (response, partstat) in [(CalendarInvite.Response.tentative, "PARTSTAT=TENTATIVE"),
                                     (.declined, "PARTSTAT=DECLINED")] {
            let ics = CalendarInvite.replyICS(for: invite, response: response,
                                              attendee: EmailAddress(name: nil, address: "matt@mattblum.com"),
                                              dtstamp: stamp)
            XCTAssertTrue(ics.contains(partstat))
            XCTAssertFalse(ics.contains("CN="))       // nameless attendee → no CN param
        }
    }

    // MARK: - The assembled outgoing message

    func test_rsvpOutgoing_subjectRecipientsThreadingAndPart() {
        let outgoing = CalendarInvite.rsvpOutgoing(
            invite: invite, response: .accepted,
            from: EmailAddress(name: "Matt Blum", address: "matt@mattblum.com"),
            organizer: EmailAddress(name: "Jane Doe", address: "jane@example.com"),
            inReplyTo: "invite-msg-id@google.com", dtstamp: stamp)
        XCTAssertEqual(outgoing.subject, "Accepted: Team Dinner, at Frank's")
        XCTAssertEqual(outgoing.to.map(\.address), ["jane@example.com"])
        XCTAssertEqual(outgoing.inReplyTo, "invite-msg-id@google.com")
        XCTAssertEqual(outgoing.references, ["invite-msg-id@google.com"])
        XCTAssertEqual(outgoing.plain, "Matt Blum has accepted the invitation “Team Dinner, at Frank's”.")
        XCTAssertEqual(outgoing.calendar?.method, "REPLY")
        XCTAssertTrue(outgoing.calendar?.ics.contains("PARTSTAT=ACCEPTED") ?? false)
        XCTAssertTrue(outgoing.attachments.isEmpty)
    }

    // MARK: - Mailer emits the calendar alternative

    func test_mailer_emitsTextCalendarPart_afterHTML() async throws {
        let outgoing = CalendarInvite.rsvpOutgoing(
            invite: invite, response: .declined,
            from: EmailAddress(name: "Matt Blum", address: "matt@mattblum.com"),
            organizer: EmailAddress(name: "Jane Doe", address: "jane@example.com"),
            inReplyTo: nil, dtstamp: stamp)
        let raw = await Mailer().rfc822(outgoing)

        XCTAssertTrue(raw.contains("Content-Type: text/calendar; charset=utf-8; method=REPLY"))
        // The ICS rides base64 so its CRLF line endings survive the wire intact.
        let expectedB64 = Data(outgoing.calendar!.ics.utf8)
            .base64EncodedString(options: .lineLength76Characters)
        XCTAssertTrue(raw.contains(expectedB64))
        // It's an ALTERNATIVE after text/html (the Google/Outlook/Apple shape).
        let html = try XCTUnwrap(raw.range(of: "Content-Type: text/html"))
        let cal = try XCTUnwrap(raw.range(of: "Content-Type: text/calendar"))
        XCTAssertLessThan(html.lowerBound, cal.lowerBound)
    }

    func test_mailer_noCalendarPart_whenAbsent() async {
        let outgoing = Mailer.Outgoing(
            from: EmailAddress(name: "Me", address: "me@example.com"),
            to: [EmailAddress(name: nil, address: "you@example.com")],
            cc: [], subject: "Plain", html: "<p>hi</p>", plain: "hi",
            inReplyTo: nil, references: [])
        let raw = await Mailer().rfc822(outgoing)
        XCTAssertFalse(raw.contains("text/calendar"))
    }

    // MARK: - Invite-part detection (notmuch show JSON walk)

    func test_calendarPartDetection() {
        // text/calendar leaf with inline content, nested in multipart/alternative.
        let nested: [Any] = [[
            "id": 1, "content-type": "multipart/alternative",
            "content": [
                ["id": 2, "content-type": "text/plain", "content": "hi"],
                ["id": 3, "content-type": "text/calendar", "content": "BEGIN:VCALENDAR"],
            ],
        ] as [String: Any]]
        let inline = NotmuchClient.calendarPart(from: nested)
        XCTAssertEqual(inline?.partID, 3)
        XCTAssertEqual(inline?.inline, "BEGIN:VCALENDAR")

        // application/ics attachment: no inline content — fetched by part id.
        let attached: [Any] = [
            ["id": 4, "content-type": "application/ics", "filename": "invite.ics",
             "content-disposition": "attachment"] as [String: Any],
        ]
        let ics = NotmuchClient.calendarPart(from: attached)
        XCTAssertEqual(ics?.partID, 4)
        XCTAssertNil(ics?.inline)
        XCTAssertEqual(ics?.filename, "invite.ics")

        // Generic content-type but an .ics filename still counts.
        let byName: [Any] = [
            ["id": 5, "content-type": "application/octet-stream",
             "filename": "Party.ICS"] as [String: Any],
        ]
        XCTAssertEqual(NotmuchClient.calendarPart(from: byName)?.partID, 5)

        // No calendar anywhere → nil.
        let none: [Any] = [["id": 6, "content-type": "text/plain", "content": "hi"] as [String: Any]]
        XCTAssertNil(NotmuchClient.calendarPart(from: none))
    }

    // MARK: - The response store

    func test_store_recordsPersistsAndClears() {
        let store = CalendarRSVPStore()
        XCTAssertNil(store.response(forUID: "abc123@google.com"))
        store.record(.accepted, uid: "abc123@google.com", account: "matt@mattblum.com")
        // UID lookups are case-insensitive (some producers re-case them).
        XCTAssertEqual(store.response(forUID: "ABC123@google.com"), .accepted)

        // A fresh instance reads the same answer back from disk.
        XCTAssertEqual(CalendarRSVPStore().response(forUID: "abc123@google.com"), .accepted)

        // Changing the answer overwrites; clearing (undo) removes and persists.
        store.record(.declined, uid: "abc123@google.com", account: "matt@mattblum.com")
        XCTAssertEqual(store.response(forUID: "abc123@google.com"), .declined)
        store.clear(uid: "abc123@google.com")
        XCTAssertNil(store.response(forUID: "abc123@google.com"))
        XCTAssertNil(CalendarRSVPStore().response(forUID: "abc123@google.com"))

        // An empty UID is never recorded (an unanswerable invite).
        store.record(.accepted, uid: "", account: "matt@mattblum.com")
        XCTAssertNil(store.response(forUID: ""))
    }

    // MARK: - The draftless PendingSend the RSVP rides

    func test_draftlessPendingSend_phasesAndIdentity() {
        let outgoing = CalendarInvite.rsvpOutgoing(
            invite: invite, response: .accepted,
            from: EmailAddress(name: "Matt Blum", address: "matt@mattblum.com"),
            organizer: EmailAddress(name: "Jane Doe", address: "jane@example.com"),
            inReplyTo: nil, dtstamp: stamp)
        let account = Account(displayName: "Me", address: "matt@mattblum.com",
                              username: "matt@mattblum.com", server: "Gmail",
                              maildir: "me", keychainService: "test", authMethod: .password)
        let pending = PendingSend(outgoing: outgoing, account: account,
                                  fireDate: Date().addingTimeInterval(5),
                                  calendarUID: invite.uid)
        XCTAssertNil(pending.draft)                               // nothing to reopen on Undo
        XCTAssertEqual(pending.calendarUID, "abc123@google.com")  // re-RSVP replaces this send
        XCTAssertTrue(pending.canUndo)                            // same hold gating as drafts
        pending.phase = .sending
        XCTAssertFalse(pending.canUndo)
    }

    func test_responseLabels() {
        XCTAssertEqual(CalendarInvite.Response.accepted.stateLabel, "Accepted ✓")
        XCTAssertEqual(CalendarInvite.Response.tentative.menuLabel, "Tentative")
        XCTAssertEqual(CalendarInvite.Response.declined.subjectPrefix, "Declined")
    }
}
