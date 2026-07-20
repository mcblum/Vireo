import XCTest
@testable import Vireo

/// The .ics invite parser (Backend/Mail/CalendarInvite.swift): the pure
/// input→answer matrix — folded lines, TZID/UTC/floating/all-day date forms,
/// escaping, quoted params, VALARM nesting, DURATION fallback — plus the
/// display phrases the reader's invite bar renders, and the RSVP identity
/// resolution. Hostile/malformed input must degrade, never crash.
final class CalendarInviteTests: XCTestCase {

    private let nyc = TimeZone(identifier: "America/New_York")!
    private let utc = TimeZone(identifier: "UTC")!

    /// A Google-style METHOD:REQUEST invite. CRLF on purpose — the wire form.
    private var googleRequest: String {
        [
            "BEGIN:VCALENDAR",
            "PRODID:-//Google Inc//Google Calendar 70.9054//EN",
            "VERSION:2.0",
            "CALSCALE:GREGORIAN",
            "METHOD:REQUEST",
            "BEGIN:VEVENT",
            "DTSTART;TZID=America/New_York:20260723T180000",
            "DTEND;TZID=America/New_York:20260723T190000",
            "DTSTAMP:20260719T120000Z",
            "ORGANIZER;CN=Jane Doe:mailto:jane@example.com",
            "UID:abc123DEF456@google.com",
            "ATTENDEE;CUTYPE=INDIVIDUAL;ROLE=REQ-PARTICIPANT;PARTSTAT=ACCEPTED;CN=Jane",
            " Doe:mailto:jane@example.com",
            "ATTENDEE;CUTYPE=INDIVIDUAL;ROLE=REQ-PARTICIPANT;PARTSTAT=NEEDS-ACTION;RSVP=",
            " TRUE;CN=Matt Blum:mailto:matt@mattblum.com",
            "SEQUENCE:2",
            "SUMMARY:Team Dinner",
            "LOCATION:Frank's Pizza\\, 100 Main St",
            "DESCRIPTION:Bring appetites.\\nAgenda: Q3 toasts\\, then pie.",
            "END:VEVENT",
            "END:VCALENDAR",
        ].joined(separator: "\r\n")
    }

    private func expectedDate(_ y: Int, _ mo: Int, _ d: Int, _ h: Int, _ mi: Int,
                              tz: TimeZone) -> Date {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = tz
        return cal.date(from: DateComponents(year: y, month: mo, day: d, hour: h, minute: mi))!
    }

    // MARK: - The happy-path REQUEST

    func test_parsesGoogleStyleRequest_withCRLFAndFoldedAttendees() throws {
        let invite = try XCTUnwrap(CalendarInvite.parse(googleRequest, defaultTimeZone: utc))
        XCTAssertEqual(invite.method, .request)
        XCTAssertEqual(invite.uid, "abc123DEF456@google.com")
        XCTAssertEqual(invite.sequence, 2)
        XCTAssertEqual(invite.summary, "Team Dinner")
        XCTAssertEqual(invite.location, "Frank's Pizza, 100 Main St")   // \, unescaped
        XCTAssertEqual(invite.notes, "Bring appetites.\nAgenda: Q3 toasts, then pie.")
        XCTAssertEqual(invite.organizer?.address, "jane@example.com")
        XCTAssertEqual(invite.organizer?.name, "Jane Doe")
        // The folded ATTENDEE lines unfold: two attendees, CN + PARTSTAT intact.
        XCTAssertEqual(invite.attendees.count, 2)
        XCTAssertEqual(invite.attendees[1].address, "matt@mattblum.com")
        XCTAssertEqual(invite.attendees[1].name, "Matt Blum")
        XCTAssertEqual(invite.attendees[1].partstat, "NEEDS-ACTION")
        // TZID dates land on the right instants.
        XCTAssertEqual(invite.start?.date, expectedDate(2026, 7, 23, 18, 0, tz: nyc))
        XCTAssertEqual(invite.end?.date, expectedDate(2026, 7, 23, 19, 0, tz: nyc))
        XCTAssertEqual(invite.start?.isAllDay, false)
    }

    func test_lfOnlyInput_parsesIdenticallyToCRLF() throws {
        // The CRLF gotcha (EnrichHeaderReadTests): "\r\n" is ONE Swift Character,
        // so a naive split on "\n" sees zero lines in CRLF text. Both endings
        // must yield the same invite.
        let lf = googleRequest.replacingOccurrences(of: "\r\n", with: "\n")
        XCTAssertEqual(CalendarInvite.parse(lf, defaultTimeZone: utc),
                       CalendarInvite.parse(googleRequest, defaultTimeZone: utc))
    }

    func test_unfoldsTabContinuations_andMidWordFolds() throws {
        let ics = "BEGIN:VCALENDAR\r\nMETHOD:REQUEST\r\nBEGIN:VEVENT\r\nUID:u1\r\n" +
            "SUMMARY:Quarterly plan\r\n ning review\r\nLOCATION:Room\r\n\t42\r\n" +
            "END:VEVENT\r\nEND:VCALENDAR"
        let invite = try XCTUnwrap(CalendarInvite.parse(ics))
        // RFC 5545 folding is byte-level: unfold re-joins WITHOUT a separator.
        XCTAssertEqual(invite.summary, "Quarterly planning review")
        XCTAssertEqual(invite.location, "Room42")
    }

    // MARK: - Date forms

    func test_utcZForm() throws {
        let ics = "BEGIN:VCALENDAR\nBEGIN:VEVENT\nUID:u\nDTSTART:20260723T220000Z\nEND:VEVENT\nEND:VCALENDAR"
        let invite = try XCTUnwrap(CalendarInvite.parse(ics, defaultTimeZone: nyc))
        XCTAssertEqual(invite.start?.date, expectedDate(2026, 7, 23, 22, 0, tz: utc))
        XCTAssertEqual(invite.start?.isAllDay, false)
    }

    func test_floatingTime_readsInDefaultZone() throws {
        let ics = "BEGIN:VCALENDAR\nBEGIN:VEVENT\nUID:u\nDTSTART:20260723T090000\nEND:VEVENT\nEND:VCALENDAR"
        let invite = try XCTUnwrap(CalendarInvite.parse(ics, defaultTimeZone: nyc))
        XCTAssertEqual(invite.start?.date, expectedDate(2026, 7, 23, 9, 0, tz: nyc))
    }

    func test_allDay_valueDateForms() throws {
        let ics = "BEGIN:VCALENDAR\nBEGIN:VEVENT\nUID:u\n" +
            "DTSTART;VALUE=DATE:20260723\nDTEND;VALUE=DATE:20260724\nSUMMARY:Field day\n" +
            "END:VEVENT\nEND:VCALENDAR"
        let invite = try XCTUnwrap(CalendarInvite.parse(ics, defaultTimeZone: nyc))
        XCTAssertEqual(invite.start?.isAllDay, true)
        XCTAssertEqual(invite.start?.date, expectedDate(2026, 7, 23, 0, 0, tz: nyc))
        XCTAssertEqual(invite.end?.date, expectedDate(2026, 7, 24, 0, 0, tz: nyc))   // exclusive
    }

    func test_bareEightDigitDate_isAllDayEvenWithoutValueParam() throws {
        let ics = "BEGIN:VCALENDAR\nBEGIN:VEVENT\nUID:u\nDTSTART:20260723\nEND:VEVENT\nEND:VCALENDAR"
        let invite = try XCTUnwrap(CalendarInvite.parse(ics, defaultTimeZone: nyc))
        XCTAssertEqual(invite.start?.isAllDay, true)
    }

    func test_windowsTimeZoneName_mapsToIANA() throws {
        // Outlook emits quoted display-name TZIDs.
        let ics = "BEGIN:VCALENDAR\nBEGIN:VEVENT\nUID:u\n" +
            "DTSTART;TZID=\"Eastern Standard Time\":20260723T180000\nEND:VEVENT\nEND:VCALENDAR"
        let invite = try XCTUnwrap(CalendarInvite.parse(ics, defaultTimeZone: utc))
        XCTAssertEqual(invite.start?.date, expectedDate(2026, 7, 23, 18, 0, tz: nyc))
    }

    func test_unknownTZID_fallsBackToDefaultZone() throws {
        let ics = "BEGIN:VCALENDAR\nBEGIN:VEVENT\nUID:u\n" +
            "DTSTART;TZID=Customized Time Zone:20260723T180000\nEND:VEVENT\nEND:VCALENDAR"
        let invite = try XCTUnwrap(CalendarInvite.parse(ics, defaultTimeZone: nyc))
        XCTAssertEqual(invite.start?.date, expectedDate(2026, 7, 23, 18, 0, tz: nyc))
    }

    func test_durationFallback_whenNoDtend() throws {
        let ics = "BEGIN:VCALENDAR\nBEGIN:VEVENT\nUID:u\n" +
            "DTSTART:20260723T180000Z\nDURATION:PT1H30M\nEND:VEVENT\nEND:VCALENDAR"
        let invite = try XCTUnwrap(CalendarInvite.parse(ics))
        XCTAssertEqual(invite.end?.date, invite.start!.date.addingTimeInterval(5400))
    }

    func test_durationParser_forms() {
        XCTAssertEqual(CalendarInvite.seconds(fromDuration: "PT1H"), 3600)
        XCTAssertEqual(CalendarInvite.seconds(fromDuration: "P1DT2H30M"), 95_400)
        XCTAssertEqual(CalendarInvite.seconds(fromDuration: "P1W"), 604_800)
        XCTAssertNil(CalendarInvite.seconds(fromDuration: "1H"))       // no P
        XCTAssertNil(CalendarInvite.seconds(fromDuration: "P"))        // no component
        XCTAssertNil(CalendarInvite.seconds(fromDuration: "PT5X"))     // bad designator
    }

    // MARK: - Hostile / structural

    func test_quotedParams_containingColonsAndSemicolons() throws {
        let ics = "BEGIN:VCALENDAR\nBEGIN:VEVENT\nUID:u\n" +
            "ORGANIZER;CN=\"Dr. Strange: PhD; MD\";SENT-BY=\"mailto:pa@example.com\":mailto:strange@example.com\n" +
            "SUMMARY:Consult\nEND:VEVENT\nEND:VCALENDAR"
        let invite = try XCTUnwrap(CalendarInvite.parse(ics))
        XCTAssertEqual(invite.organizer?.name, "Dr. Strange: PhD; MD")
        XCTAssertEqual(invite.organizer?.address, "strange@example.com")
    }

    func test_valarmInsideEvent_doesNotOverrideEventFields() throws {
        let ics = "BEGIN:VCALENDAR\nMETHOD:REQUEST\nBEGIN:VEVENT\nUID:real-uid\nSUMMARY:Real title\n" +
            "BEGIN:VALARM\nACTION:DISPLAY\nSUMMARY:Alarm title\nDESCRIPTION:Alarm body\n" +
            "UID:alarm-uid\nTRIGGER:-PT10M\nEND:VALARM\n" +
            "LOCATION:After the alarm\nEND:VEVENT\nEND:VCALENDAR"
        let invite = try XCTUnwrap(CalendarInvite.parse(ics))
        XCTAssertEqual(invite.summary, "Real title")
        XCTAssertEqual(invite.uid, "real-uid")
        XCTAssertEqual(invite.location, "After the alarm")   // resumes after END:VALARM
        XCTAssertNil(invite.notes)                           // the alarm's DESCRIPTION never leaks
    }

    // MARK: - DESCRIPTION (notes)

    func test_notes_unfoldUnescapeAndCap() throws {
        // Folded mid-word + escapes, per the same TEXT rules as SUMMARY.
        let folded = "BEGIN:VCALENDAR\r\nBEGIN:VEVENT\r\nUID:u\r\n" +
            "DESCRIPTION:Line one\\nLine tw\r\n o\\, with a comma\r\nEND:VEVENT\r\nEND:VCALENDAR"
        XCTAssertEqual(CalendarInvite.parse(folded)?.notes, "Line one\nLine two, with a comma")

        // Storage caps at maxNotesLength — a pasted-agenda monster never rides renders.
        let long = "BEGIN:VCALENDAR\nBEGIN:VEVENT\nUID:u\n" +
            "DESCRIPTION:\(String(repeating: "a", count: 2_000))\nEND:VEVENT\nEND:VCALENDAR"
        XCTAssertEqual(CalendarInvite.parse(long)?.notes?.count, CalendarInvite.maxNotesLength)

        // Whitespace-only notes → nil (no empty preview line on the card).
        let blank = "BEGIN:VCALENDAR\nBEGIN:VEVENT\nUID:u\nDESCRIPTION: \\n \nEND:VEVENT\nEND:VCALENDAR"
        XCTAssertNil(CalendarInvite.parse(blank)?.notes)
    }

    func test_notesPreview_collapsesWhitespaceForTheCard() {
        XCTAssertEqual(CalendarInviteCard.notesPreview("Line one\nLine  two\n\n\ttabbed"),
                       "Line one Line two tabbed")
        XCTAssertNil(CalendarInviteCard.notesPreview(nil))
        XCTAssertNil(CalendarInviteCard.notesPreview("  \n\t "))
    }

    func test_secondVevent_isIgnored() throws {
        let ics = "BEGIN:VCALENDAR\nBEGIN:VEVENT\nUID:first\nSUMMARY:First\nEND:VEVENT\n" +
            "BEGIN:VEVENT\nUID:second\nSUMMARY:Second\nEND:VEVENT\nEND:VCALENDAR"
        let invite = try XCTUnwrap(CalendarInvite.parse(ics))
        XCTAssertEqual(invite.uid, "first")
        XCTAssertEqual(invite.summary, "First")
    }

    func test_textEscapes_unescapeFaithfully() throws {
        let ics = "BEGIN:VCALENDAR\nBEGIN:VEVENT\nUID:u\n" +
            "SUMMARY:Dinner\\, then\\; drinks \\\\ fun\\nSecond line\nEND:VEVENT\nEND:VCALENDAR"
        let invite = try XCTUnwrap(CalendarInvite.parse(ics))
        XCTAssertEqual(invite.summary, "Dinner, then; drinks \\ fun\nSecond line")
    }

    func test_malformedInput_neverCrashes() {
        XCTAssertNil(CalendarInvite.parse(""))
        XCTAssertNil(CalendarInvite.parse("complete garbage, no calendar at all"))
        XCTAssertNil(CalendarInvite.parse("BEGIN:VCALENDAR\nEND:VCALENDAR"))          // no VEVENT
        XCTAssertNil(CalendarInvite.parse("BEGIN:VCALENDAR\nBEGIN:VEVENT\nEND:VEVENT\nEND:VCALENDAR"))  // empty VEVENT
        // Oversized input is rejected outright.
        let huge = "BEGIN:VCALENDAR\n" + String(repeating: "X-PAD:aaaaaaaa\n", count: 60_000)
        XCTAssertNil(CalendarInvite.parse(huge))
        // Junk lines (no colon, bare params, bad dates) are skipped, not fatal.
        let messy = "BEGIN:VCALENDAR\nMETHOD:REQUEST\nBEGIN:VEVENT\nUID:u\nNOCOLONHERE\n" +
            "DTSTART:not-a-date\nATTENDEE;PARTSTAT:novalue\nSUMMARY:Survivor\nEND:VEVENT\nEND:VCALENDAR"
        XCTAssertEqual(CalendarInvite.parse(messy)?.summary, "Survivor")
        XCTAssertNil(CalendarInvite.parse(messy)?.start)
    }

    func test_truncatedEvent_stillParsesCollectedFields() throws {
        // No END:VEVENT/END:VCALENDAR (a clipped MIME part) — degrade gracefully.
        let ics = "BEGIN:VCALENDAR\nMETHOD:REQUEST\nBEGIN:VEVENT\nUID:u\nSUMMARY:Cut off"
        let invite = try XCTUnwrap(CalendarInvite.parse(ics))
        XCTAssertEqual(invite.summary, "Cut off")
        XCTAssertEqual(invite.method, .request)
    }

    func test_sequenceAndMethodDefaults() throws {
        let ics = "BEGIN:VCALENDAR\nBEGIN:VEVENT\nUID:u\nSEQUENCE:junk\nSUMMARY:S\nEND:VEVENT\nEND:VCALENDAR"
        let invite = try XCTUnwrap(CalendarInvite.parse(ics))
        XCTAssertEqual(invite.sequence, 0)          // non-numeric → 0
        XCTAssertEqual(invite.method, .publish)     // no METHOD → informational
    }

    func test_methodReplyAndCancel_parse() throws {
        let reply = "BEGIN:VCALENDAR\nMETHOD:REPLY\nBEGIN:VEVENT\nUID:u\n" +
            "ATTENDEE;PARTSTAT=DECLINED;CN=Bob:mailto:bob@example.com\nSUMMARY:S\nEND:VEVENT\nEND:VCALENDAR"
        let parsed = try XCTUnwrap(CalendarInvite.parse(reply))
        XCTAssertEqual(parsed.method, .reply)
        XCTAssertEqual(parsed.attendees.first?.partstat, "DECLINED")

        let cancel = reply.replacingOccurrences(of: "METHOD:REPLY", with: "METHOD:CANCEL")
        XCTAssertEqual(CalendarInvite.parse(cancel)?.method, .cancel)
    }

    // MARK: - RSVP identity

    func test_attendeeAddressMatching_isCaseInsensitive_andAccountOrdered() {
        let attendees = [
            CalendarInvite.Attendee(name: "Jane", address: "jane@example.com", partstat: "ACCEPTED"),
            CalendarInvite.Attendee(name: "Matt", address: "MATT@MattBlum.com", partstat: "NEEDS-ACTION"),
            CalendarInvite.Attendee(name: "Work Matt", address: "matt@work.com", partstat: nil),
        ]
        // Account order wins when several of the user's addresses are invited.
        XCTAssertEqual(CalendarInvite.attendeeAddress(
            matching: ["matt@work.com", "matt@mattblum.com"], in: attendees), "matt@work.com")
        XCTAssertEqual(CalendarInvite.attendeeAddress(
            matching: ["matt@mattblum.com", "matt@work.com"], in: attendees), "matt@mattblum.com")
        XCTAssertNil(CalendarInvite.attendeeAddress(matching: ["other@example.com"], in: attendees))
    }

    func test_rsvpAccountResolution_threeTierFallback() {
        let attendees = [CalendarInvite.Attendee(name: nil, address: "matt@mattblum.com", partstat: nil)]
        // Tier 1: listed as an attendee.
        XCTAssertEqual(CalendarInvite.rsvpAccountAddress(
            accountAddresses: ["work@example.com", "matt@mattblum.com"], attendees: attendees,
            messageRecipients: ["work@example.com"], defaultAddress: "work@example.com"),
            "matt@mattblum.com")
        // Tier 2: not listed → the account that received the mail.
        XCTAssertEqual(CalendarInvite.rsvpAccountAddress(
            accountAddresses: ["work@example.com"], attendees: attendees,
            messageRecipients: ["WORK@example.com"], defaultAddress: nil),
            "work@example.com")
        // Tier 3: neither → the default sender (forwarded invite).
        XCTAssertEqual(CalendarInvite.rsvpAccountAddress(
            accountAddresses: ["other@example.com"], attendees: attendees,
            messageRecipients: ["list@example.com"], defaultAddress: "other@example.com"),
            "other@example.com")
    }

    func test_rsvpAccountResolution_sendAsIdentitiesInCandidates() {
        // The rsvp call site now folds each account's send-as identities into
        // `accountAddresses` (account-major, primary before identities) — an
        // invite sent to an alias RSVPs AS the alias, at both tiers.
        let candidates = ["matt@mattblum.com", "ops@mattblum.com",   // account 1 + its identity
                          "matt@work.com"]                            // account 2
        // Tier 1: the ATTENDEE line names the alias.
        let aliasAttendee = [CalendarInvite.Attendee(name: nil, address: "OPS@MattBlum.com",
                                                     partstat: "NEEDS-ACTION")]
        XCTAssertEqual(CalendarInvite.rsvpAccountAddress(
            accountAddresses: candidates, attendees: aliasAttendee,
            messageRecipients: ["matt@work.com"], defaultAddress: "matt@mattblum.com"),
            "ops@mattblum.com")
        // Primary beats the identity when BOTH are listed (candidate order).
        let both = [CalendarInvite.Attendee(name: nil, address: "ops@mattblum.com", partstat: nil),
                    CalendarInvite.Attendee(name: nil, address: "matt@mattblum.com", partstat: nil)]
        XCTAssertEqual(CalendarInvite.rsvpAccountAddress(
            accountAddresses: candidates, attendees: both,
            messageRecipients: [], defaultAddress: nil),
            "matt@mattblum.com")
        // Tier 2: no attendee match — the alias RECEIVED the mail.
        XCTAssertEqual(CalendarInvite.rsvpAccountAddress(
            accountAddresses: candidates, attendees: [],
            messageRecipients: ["ops@mattblum.com"], defaultAddress: "matt@work.com"),
            "ops@mattblum.com")
    }

    // MARK: - The bar's when-phrase

    private func time(_ y: Int, _ mo: Int, _ d: Int, _ h: Int, _ mi: Int,
                      allDay: Bool = false) -> CalendarInvite.EventTime {
        CalendarInvite.EventTime(date: expectedDate(y, mo, d, h, mi, tz: nyc), isAllDay: allDay)
    }
    private var now2026: Date { expectedDate(2026, 7, 19, 12, 0, tz: nyc) }

    // Full day/month names with commas (owner ruling; no ordinal suffixes) —
    // the CARD's phrasing only. All pins pass an injected `now`/zone (the
    // ReminderPhrase clock-seam rule: no live Date() inside the pure logic).

    func test_whenText_sameDay_sameMeridiem() {
        XCTAssertEqual(CalendarInvite.whenText(start: time(2026, 7, 23, 18, 0),
                                               end: time(2026, 7, 23, 19, 0),
                                               timeZone: nyc, now: now2026),
                       "Thursday, July 23, 6:00–7:00 PM")
    }

    func test_whenText_sameDay_crossingNoon() {
        XCTAssertEqual(CalendarInvite.whenText(start: time(2026, 7, 23, 11, 30),
                                               end: time(2026, 7, 23, 13, 0),
                                               timeZone: nyc, now: now2026),
                       "Thursday, July 23, 11:30 AM – 1:00 PM")
    }

    func test_whenText_noEnd() {
        XCTAssertEqual(CalendarInvite.whenText(start: time(2026, 7, 23, 18, 0), end: nil,
                                               timeZone: nyc, now: now2026),
                       "Thursday, July 23, 6:00 PM")
    }

    func test_whenText_crossDayTimed() {
        XCTAssertEqual(CalendarInvite.whenText(start: time(2026, 7, 23, 18, 0),
                                               end: time(2026, 7, 24, 1, 0),
                                               timeZone: nyc, now: now2026),
                       "Thursday, July 23, 6:00 PM – Friday, July 24, 1:00 AM")
    }

    func test_whenText_allDaySingle_dtendExclusive() {
        XCTAssertEqual(CalendarInvite.whenText(start: time(2026, 7, 23, 0, 0, allDay: true),
                                               end: time(2026, 7, 24, 0, 0, allDay: true),
                                               timeZone: nyc, now: now2026),
                       "Thursday, July 23 (all day)")
    }

    func test_whenText_allDayMultiDay() {
        XCTAssertEqual(CalendarInvite.whenText(start: time(2026, 7, 23, 0, 0, allDay: true),
                                               end: time(2026, 7, 26, 0, 0, allDay: true),
                                               timeZone: nyc, now: now2026),
                       "Thursday, July 23 – Saturday, July 25 (all day)")
    }

    func test_whenText_currentYear_neverShowsYear() {
        // Same-year events: no year in any form (the injected clock pins "current").
        for rendered in [
            CalendarInvite.whenText(start: time(2026, 7, 23, 18, 0),
                                    end: time(2026, 7, 23, 19, 0), timeZone: nyc, now: now2026),
            CalendarInvite.whenText(start: time(2026, 12, 30, 0, 0, allDay: true),
                                    end: nil, timeZone: nyc, now: now2026),
        ] {
            XCTAssertFalse(rendered.contains("2026"), "unexpected year in: \(rendered)")
        }
    }

    func test_whenText_otherYear_showsYear() {
        XCTAssertEqual(CalendarInvite.whenText(start: time(2027, 7, 23, 18, 0), end: nil,
                                               timeZone: nyc, now: now2026),
                       "Friday, July 23, 2027, 6:00 PM")
        // All-day off-year carries the year too.
        XCTAssertEqual(CalendarInvite.whenText(start: time(2027, 7, 23, 0, 0, allDay: true),
                                               end: nil, timeZone: nyc, now: now2026),
                       "Friday, July 23, 2027 (all day)")
    }

    // MARK: - Card text pins (CalendarInviteCard)

    func test_headerText_perVariant() {
        var invite = CalendarInvite()
        invite.method = .request
        invite.organizer = CalendarInvite.Attendee(name: "Jane Doe", address: "jane@example.com",
                                                   partstat: nil)
        XCTAssertEqual(CalendarInviteCard.headerText(for: invite, isOwnInvite: false),
                       "Invitation from Jane Doe")
        XCTAssertEqual(CalendarInviteCard.headerText(for: invite, isOwnInvite: true), "Your event")

        invite.organizer = nil
        XCTAssertEqual(CalendarInviteCard.headerText(for: invite, isOwnInvite: false), "Invitation")

        invite.method = .cancel
        XCTAssertEqual(CalendarInviteCard.headerText(for: invite, isOwnInvite: false), "Cancelled")

        invite.method = .reply
        invite.attendees = [CalendarInvite.Attendee(name: "Bob", address: "bob@example.com",
                                                    partstat: "ACCEPTED")]
        XCTAssertEqual(CalendarInviteCard.headerText(for: invite, isOwnInvite: false), "Bob accepted")
        invite.attendees = []
        XCTAssertEqual(CalendarInviteCard.headerText(for: invite, isOwnInvite: false),
                       "Invitation reply")

        invite.method = .publish
        XCTAssertNil(CalendarInviteCard.headerText(for: invite, isOwnInvite: false))
        XCTAssertEqual(CalendarInviteCard.headerText(for: invite, isOwnInvite: true), "Your event")
    }

    func test_dateTileParts() {
        let tile = CalendarInviteCard.dateTileParts(for: time(2026, 7, 23, 18, 0), timeZone: nyc)
        XCTAssertEqual(tile?.month, "JUL")
        XCTAssertEqual(tile?.day, "23")
        XCTAssertNil(CalendarInviteCard.dateTileParts(for: nil, timeZone: nyc))
    }

    // MARK: - The list's event indicator (tag data-bus)

    func test_eventTagClause_andRowMapping() {
        // The exact retag clause: both calendar part shapes, idempotent (its own
        // backfill), matching what NotmuchClient.calendarPart detects.
        XCTAssertEqual(SpamPipeline.eventTagClause,
                       "(mimetype:text/calendar or mimetype:application/ics) and not tag:event")
        // tag → row indicator mapping.
        func summary(tags: [String]) -> ThreadSummary {
            ThreadSummary(threadID: "t1", topMessageID: "m1", authors: "Jane",
                          subject: "Team Dinner", date: Date(), dateRelative: "Today 12:00",
                          tags: tags, matched: 1, total: 1)
        }
        XCTAssertTrue(summary(tags: ["inbox", "event"]).hasEvent)
        XCTAssertFalse(summary(tags: ["inbox", "attachment"]).hasEvent)
    }

    // MARK: - Attachment-chip suppression (the card IS the .ics's presentation)

    func test_attachmentChipSuppression_keyedToExactPart() {
        let items: [(att: Attachment, messageID: String)] = [
            (Attachment(partID: 3, filename: "invite.ics", mimeType: "text/calendar", byteSize: 900), "m1"),
            (Attachment(partID: 4, filename: "deck.pdf", mimeType: "application/pdf", byteSize: 1000), "m1"),
            (Attachment(partID: 3, filename: "other.ics", mimeType: "text/calendar", byteSize: 700), "m2"),
        ]
        // The card's exact (message, part) is suppressed; the sibling PDF and the
        // same part number on ANOTHER message keep their chips.
        let filtered = ReaderView.suppressingCardAttachment(items, cardMessageID: "m1", cardPartID: 3)
        XCTAssertEqual(filtered.map { "\($0.messageID)/\($0.att.partID)" }, ["m1/4", "m2/3"])
        // No card showing (nil keys — absent part or unparseable .ics) → nothing hidden.
        XCTAssertEqual(ReaderView.suppressingCardAttachment(items, cardMessageID: nil, cardPartID: nil).count, 3)
        XCTAssertEqual(ReaderView.suppressingCardAttachment(items, cardMessageID: "m1", cardPartID: nil).count, 3)
    }
}
