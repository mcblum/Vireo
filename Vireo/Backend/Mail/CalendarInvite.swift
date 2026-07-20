import Foundation

/// A calendar invitation parsed from a mail part (RFC 5545 iCalendar, carried
/// by iMIP — RFC 6047): the data behind the reader's invite bar, plus the pure
/// builders for the METHOD:REPLY message an RSVP sends back to the organizer.
///
/// Parsing is deliberately defensive — mail-borne .ics is hostile input. The
/// whole type is pure value logic (no I/O, no actor hops): capped sizes,
/// tolerant of malformed lines (skip, never crash), and newline-agnostic.
/// NOTE the CRLF gotcha (see EnrichHeaderReadTests): Swift treats "\r\n" as ONE
/// Character, so splitting CRLF text on "\n" never fires — we normalize first.
struct CalendarInvite: Hashable {
    enum Method: String, Hashable {
        case request = "REQUEST"   // an invitation asking for an RSVP
        case reply   = "REPLY"     // someone's RSVP to an invitation
        case cancel  = "CANCEL"    // the event was cancelled
        case publish = "PUBLISH"   // informational (also our fallback for no/unknown METHOD)
    }

    /// ORGANIZER / ATTENDEE: a CN display name, the bare mailto address, and
    /// (attendees only) the participation status.
    struct Attendee: Hashable {
        var name: String?
        var address: String
        var partstat: String?      // NEEDS-ACTION / ACCEPTED / DECLINED / TENTATIVE
    }

    /// DTSTART/DTEND. All-day events use VALUE=DATE (and an EXCLUSIVE DTEND).
    struct EventTime: Hashable {
        var date: Date
        var isAllDay: Bool
    }

    var method: Method = .publish
    var uid: String = ""
    var sequence: Int = 0
    var summary: String = ""
    var location: String?
    /// DESCRIPTION — the event's notes body, unescaped per the TEXT rules and
    /// capped at `maxNotesLength` (the card only ever shows a short preview;
    /// a megabyte of pasted agenda must not ride every render).
    var notes: String?
    var organizer: Attendee?
    var attendees: [Attendee] = []
    var start: EventTime?
    var end: EventTime?

    // MARK: - RSVP responses

    enum Response: String, Codable, CaseIterable {
        case accepted = "ACCEPTED"
        case tentative = "TENTATIVE"
        case declined = "DECLINED"

        /// Menu item wording (the bar's RSVP menu).
        var menuLabel: String {
            switch self {
            case .accepted: "Accept"
            case .tentative: "Tentative"
            case .declined: "Decline"
            }
        }
        /// Subject-line convention: "Accepted: <summary>".
        var subjectPrefix: String {
            switch self {
            case .accepted: "Accepted"
            case .tentative: "Tentative"
            case .declined: "Declined"
            }
        }
        /// The bar's quiet after-reply state text.
        var stateLabel: String {
            switch self {
            case .accepted: "Accepted ✓"
            case .tentative: "Tentative ✓"
            case .declined: "Declined ✓"
            }
        }
        /// "<name> has <sentence> the invitation …" (the reply's human body).
        var sentence: String {
            switch self {
            case .accepted: "accepted"
            case .tentative: "tentatively accepted"
            case .declined: "declined"
            }
        }
    }

    // MARK: - Parsing

    /// Hostile-input caps: a real invite is a few KB; anything bigger is not
    /// something the bar needs to understand.
    static let maxBytes = 512 * 1024
    static let maxLines = 4_000
    /// DESCRIPTION storage cap (the card previews ~2 lines of it).
    static let maxNotesLength = 500

    /// Parse ICS text into an invite. Returns nil when there's no usable VEVENT
    /// (or the input exceeds the caps). `defaultTimeZone` interprets floating
    /// (zone-less) and all-day times — injectable so tests are deterministic.
    static func parse(_ ics: String, defaultTimeZone: TimeZone = .current) -> CalendarInvite? {
        guard !ics.isEmpty, ics.utf8.count <= maxBytes else { return nil }
        let lines = unfoldedLines(ics)
        guard !lines.isEmpty else { return nil }

        var invite = CalendarInvite()
        var inEvent = false          // inside the first VEVENT
        var eventDone = false        // only the first VEVENT populates the invite
        var sawEvent = false
        var ignoreDepth = 0          // nested blocks inside VEVENT (VALARM…) are skipped wholesale
        var durationSeconds: TimeInterval?   // DURATION fallback when DTEND is absent

        for line in lines {
            guard let prop = splitProperty(line) else { continue }   // tolerate junk lines
            switch prop.name {
            case "BEGIN":
                let block = prop.value.uppercased()
                if inEvent {
                    ignoreDepth += 1                       // VALARM etc. — its SUMMARY must not win
                } else if block == "VEVENT", !eventDone {
                    inEvent = true; sawEvent = true
                }
            case "END":
                if ignoreDepth > 0 { ignoreDepth -= 1 }
                else if inEvent, prop.value.uppercased() == "VEVENT" { inEvent = false; eventDone = true }
            case "METHOD" where !inEvent:
                invite.method = Method(rawValue: prop.value.uppercased()) ?? .publish
            case "DURATION" where inEvent && ignoreDepth == 0:
                if durationSeconds == nil { durationSeconds = seconds(fromDuration: prop.value) }
            default:
                guard inEvent, ignoreDepth == 0 else { continue }
                apply(prop, to: &invite, defaultTimeZone: defaultTimeZone)
            }
        }
        guard sawEvent else { return nil }
        // A VEVENT so empty it can't be displayed or answered is no invite.
        guard !invite.uid.isEmpty || !invite.summary.isEmpty || invite.start != nil else { return nil }
        // DTEND absent → derive from DURATION when the event carried one.
        if invite.end == nil, let start = invite.start, let secs = durationSeconds, secs > 0 {
            invite.end = EventTime(date: start.date.addingTimeInterval(secs), isAllDay: start.isAllDay)
        }
        return invite
    }

    private static func apply(_ prop: (name: String, params: [String: String], value: String),
                              to invite: inout CalendarInvite, defaultTimeZone: TimeZone) {
        switch prop.name {
        case "SUMMARY":  if invite.summary.isEmpty { invite.summary = unescape(prop.value) }
        case "LOCATION": if invite.location == nil {
            let loc = unescape(prop.value)
            invite.location = loc.isEmpty ? nil : loc
        }
        case "DESCRIPTION": if invite.notes == nil {
            let text = String(unescape(prop.value).prefix(maxNotesLength))
            invite.notes = text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : text
        }
        case "UID":      if invite.uid.isEmpty { invite.uid = prop.value }
        case "SEQUENCE": invite.sequence = Int(prop.value) ?? 0
        case "ORGANIZER": if invite.organizer == nil {
            invite.organizer = attendee(params: prop.params, value: prop.value)
        }
        case "ATTENDEE":
            guard invite.attendees.count < 500 else { return }    // cap: giant lists aren't invites
            if let a = attendee(params: prop.params, value: prop.value) { invite.attendees.append(a) }
        case "DTSTART": if invite.start == nil {
            invite.start = parseICSDate(prop.value, params: prop.params, defaultTimeZone: defaultTimeZone)
        }
        case "DTEND": if invite.end == nil {
            invite.end = parseICSDate(prop.value, params: prop.params, defaultTimeZone: defaultTimeZone)
        }
        default: break
        }
    }

    /// Normalize newlines (CRLF → LF; see the header note) and unfold folded
    /// lines: a continuation starts with ONE space or tab, which is dropped
    /// (RFC 5545 §3.1 folding is byte-level — no separator is re-inserted).
    static func unfoldedLines(_ text: String) -> [String] {
        let normalized = text
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        var lines: [String] = []
        for raw in normalized.split(separator: "\n", omittingEmptySubsequences: true) {
            if let first = raw.first, first == " " || first == "\t", !lines.isEmpty {
                lines[lines.count - 1] += String(raw.dropFirst())
            } else {
                if lines.count >= maxLines { break }    // cap: degrade, don't scan forever
                lines.append(String(raw))
            }
        }
        return lines
    }

    /// One content line → (NAME, params, value). Parameter values may be quoted
    /// and contain `:`/`;`/`,` (CN="Team: Ops"), so this is a tiny scanner, not
    /// a split. Returns nil when there's no `:` outside quotes (junk line).
    static func splitProperty(_ line: String) -> (name: String, params: [String: String], value: String)? {
        let chars = Array(line)
        var i = 0
        var name = ""
        while i < chars.count, chars[i] != ";", chars[i] != ":" { name.append(chars[i]); i += 1 }
        guard i < chars.count, !name.isEmpty else { return nil }

        var params: [String: String] = [:]
        while i < chars.count, chars[i] == ";" {
            i += 1
            var key = ""
            while i < chars.count, chars[i] != "=", chars[i] != ";", chars[i] != ":" { key.append(chars[i]); i += 1 }
            guard i < chars.count else { return nil }
            var value = ""
            if chars[i] == "=" {
                i += 1
                if i < chars.count, chars[i] == "\"" {              // quoted value — may contain : ; ,
                    i += 1
                    while i < chars.count, chars[i] != "\"" { value.append(chars[i]); i += 1 }
                    if i < chars.count { i += 1 }                    // closing quote
                } else {
                    while i < chars.count, chars[i] != ";", chars[i] != ":" { value.append(chars[i]); i += 1 }
                }
            }
            if !key.isEmpty { params[key.uppercased()] = value }
        }
        guard i < chars.count, chars[i] == ":" else { return nil }
        return (name.uppercased(), params, String(chars[(i + 1)...]))
    }

    /// ORGANIZER/ATTENDEE value ("mailto:jane@x.com" + CN/PARTSTAT params) → Attendee.
    static func attendee(params: [String: String], value: String) -> Attendee? {
        guard let address = mailtoAddress(value) else { return nil }
        let cn = params["CN"]?.trimmingCharacters(in: CharacterSet(charactersIn: "\""))
        return Attendee(name: (cn?.isEmpty ?? true) ? nil : cn,
                        address: address,
                        partstat: params["PARTSTAT"]?.uppercased())
    }

    /// "mailto:addr" (any case) → addr; a bare address is tolerated; else nil.
    static func mailtoAddress(_ value: String) -> String? {
        let t = value.trimmingCharacters(in: .whitespaces)
        if t.lowercased().hasPrefix("mailto:") {
            let addr = String(t.dropFirst("mailto:".count))
            return addr.isEmpty ? nil : addr
        }
        return t.contains("@") ? t : nil
    }

    /// ICS date/date-time → EventTime. Forms: `20260723` (VALUE=DATE, all-day),
    /// `20260723T180000Z` (UTC), `TZID=…:20260723T180000` (zoned), and floating
    /// times (no zone), which are read in `defaultTimeZone`.
    static func parseICSDate(_ raw: String, params: [String: String],
                             defaultTimeZone: TimeZone) -> EventTime? {
        let chars = Array(raw.trimmingCharacters(in: .whitespaces))
        func int(_ from: Int, _ to: Int) -> Int? {
            guard chars.count >= to else { return nil }
            let s = String(chars[from..<to])
            guard s.allSatisfy(\.isNumber) else { return nil }
            return Int(s)
        }
        guard let y = int(0, 4), let mo = int(4, 6), let d = int(6, 8),
              (1...12).contains(mo), (1...31).contains(d), (1900...4000).contains(y) else { return nil }
        var cal = Calendar(identifier: .gregorian)

        let dateOnly = params["VALUE"]?.uppercased() == "DATE" || chars.count == 8
        if dateOnly {
            cal.timeZone = defaultTimeZone
            guard let date = cal.date(from: DateComponents(year: y, month: mo, day: d)) else { return nil }
            return EventTime(date: date, isAllDay: true)
        }
        guard chars.count >= 15, chars[8] == "T",
              let h = int(9, 11), let mi = int(11, 13), let s = int(13, 15),
              h < 24, mi < 60, s < 61 else { return nil }
        let isUTC = chars.count > 15 && (chars[15] == "Z" || chars[15] == "z")
        if isUTC { cal.timeZone = TimeZone(identifier: "UTC") ?? defaultTimeZone }
        else if let tzid = params["TZID"], let tz = timeZone(for: tzid) { cal.timeZone = tz }
        else { cal.timeZone = defaultTimeZone }
        guard let date = cal.date(from: DateComponents(year: y, month: mo, day: d,
                                                       hour: h, minute: mi, second: s)) else { return nil }
        return EventTime(date: date, isAllDay: false)
    }

    /// TZID → TimeZone: the IANA identifier when valid, else the common
    /// Windows/Outlook display names, else nil (caller falls back to default).
    static func timeZone(for tzid: String) -> TimeZone? {
        let trimmed = tzid.trimmingCharacters(in: CharacterSet(charactersIn: "\""))
        if let tz = TimeZone(identifier: trimmed) { return tz }
        let windowsNames: [String: String] = [
            "EASTERN STANDARD TIME": "America/New_York",
            "CENTRAL STANDARD TIME": "America/Chicago",
            "MOUNTAIN STANDARD TIME": "America/Denver",
            "PACIFIC STANDARD TIME": "America/Los_Angeles",
            "GMT STANDARD TIME": "Europe/London",
            "W. EUROPE STANDARD TIME": "Europe/Berlin",
            "ROMANCE STANDARD TIME": "Europe/Paris",
            "UTC": "UTC",
        ]
        return windowsNames[trimmed.uppercased()].flatMap { TimeZone(identifier: $0) }
    }

    /// RFC 5545 DURATION ("P1DT2H30M", "PT1H", "P1W") → seconds. Malformed → nil.
    static func seconds(fromDuration raw: String) -> TimeInterval? {
        let chars = Array(raw.trimmingCharacters(in: .whitespaces).uppercased())
        var i = 0
        var sign: Double = 1
        if i < chars.count, chars[i] == "+" { i += 1 }
        else if i < chars.count, chars[i] == "-" { sign = -1; i += 1 }
        guard i < chars.count, chars[i] == "P" else { return nil }
        i += 1
        var total: Double = 0
        var number = ""
        var inTime = false
        var sawComponent = false
        while i < chars.count {
            let c = chars[i]; i += 1
            if c == "T" { inTime = true; continue }
            if c.isNumber { number.append(c); continue }
            guard let n = Double(number) else { return nil }
            number = ""
            sawComponent = true
            switch (c, inTime) {
            case ("W", false): total += n * 604_800
            case ("D", false): total += n * 86_400
            case ("H", true):  total += n * 3_600
            case ("M", true):  total += n * 60
            case ("S", true):  total += n
            default: return nil
            }
        }
        guard number.isEmpty, sawComponent else { return nil }
        return sign * total
    }

    /// TEXT value unescaping (RFC 5545 §3.3.11): `\n`/`\N` → newline; `\,` `\;`
    /// `\\` → the literal character. Unknown escapes degrade to the raw char.
    static func unescape(_ s: String) -> String {
        guard s.contains("\\") else { return s }
        var out = ""
        var escaped = false
        for ch in s {
            if escaped {
                out.append(ch == "n" || ch == "N" ? "\n" : String(ch))
                escaped = false
            } else if ch == "\\" {
                escaped = true
            } else {
                out.append(ch)
            }
        }
        return out
    }

    /// TEXT value escaping for the outgoing REPLY.
    static func escape(_ s: String) -> String {
        var out = ""
        for ch in s {
            switch ch {
            case "\\": out += "\\\\"
            case ";":  out += "\\;"
            case ",":  out += "\\,"
            case "\n": out += "\\n"
            case "\r": break
            default:   out.append(ch)
            }
        }
        return out
    }

    // MARK: - Display

    /// The event card's when-phrase, in FULL day/month names (owner ruling
    /// 2026-07-19; no ordinal suffixes — "July 2" reads fine and DateFormatter
    /// has no clean ordinals): "Thursday, July 23, 6:00–7:00 PM" ·
    /// "Thursday, July 23 (all day)" · "Thursday, July 23 – Saturday, July 25
    /// (all day)" (all-day DTEND is exclusive) · "Thursday, July 23, 6:00 PM –
    /// Friday, July 24, 1:00 AM". Years appear only when not the current one.
    /// CARD-ONLY phrasing — other date renderings in the app keep their own
    /// formats. `timeZone`/`now` injectable for deterministic tests.
    static func whenText(start: EventTime?, end: EventTime?,
                         timeZone: TimeZone = .current, now: Date = Date()) -> String {
        guard let start else { return "" }
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = timeZone
        let currentYear = cal.component(.year, from: now)
        func fmt(_ format: String, _ date: Date) -> String {
            let f = DateFormatter()
            f.locale = Locale(identifier: "en_US_POSIX")
            f.timeZone = timeZone
            f.dateFormat = format
            return f.string(from: date)
        }
        func dayText(_ date: Date) -> String {
            let base = "EEEE, MMMM d"
            let withYear = cal.component(.year, from: date) == currentYear ? base : base + ", yyyy"
            return fmt(withYear, date)
        }
        if start.isAllDay {
            let lastDay = end.flatMap { cal.date(byAdding: .day, value: -1, to: $0.date) }   // DTEND exclusive
            if let lastDay, lastDay > start.date, !cal.isDate(lastDay, inSameDayAs: start.date) {
                return "\(dayText(start.date)) – \(dayText(lastDay)) (all day)"
            }
            return "\(dayText(start.date)) (all day)"
        }
        let startDay = dayText(start.date)
        let startTime = fmt("h:mm a", start.date)
        guard let end, end.date > start.date else { return "\(startDay), \(startTime)" }
        let endTime = fmt("h:mm a", end.date)
        if cal.isDate(start.date, inSameDayAs: end.date) {
            // Same meridiem → "6:00–7:00 PM"; crossing noon → "11:30 AM – 1:00 PM".
            if startTime.suffix(3) == endTime.suffix(3) {
                return "\(startDay), \(startTime.dropLast(3))–\(endTime)"
            }
            return "\(startDay), \(startTime) – \(endTime)"
        }
        return "\(startDay), \(startTime) – \(dayText(end.date)), \(endTime)"
    }

    // MARK: - RSVP identity

    /// Which of the user's addresses the RSVP should come from: the first (in
    /// account order) listed as an ATTENDEE. nil = none listed (a forwarded
    /// invite) — the caller falls back to the receiving account.
    static func attendeeAddress(matching candidates: [String], in attendees: [Attendee]) -> String? {
        let listed = Set(attendees.map { $0.address.lowercased() })
        return candidates.first { listed.contains($0.lowercased()) }
    }

    /// The full three-tier account resolution (pure pin): ATTENDEE-listed
    /// account, else the account that received the message, else the default
    /// sender. All comparisons case-insensitive; returns an element of
    /// `accountAddresses` (or `defaultAddress`).
    static func rsvpAccountAddress(accountAddresses: [String], attendees: [Attendee],
                                   messageRecipients: [String], defaultAddress: String?) -> String? {
        if let listed = attendeeAddress(matching: accountAddresses, in: attendees) { return listed }
        let recipients = Set(messageRecipients.map { $0.lowercased() })
        if let receiver = accountAddresses.first(where: { recipients.contains($0.lowercased()) }) { return receiver }
        return defaultAddress
    }

    // MARK: - Outgoing IMIP REPLY

    /// The METHOD:REPLY iCalendar body: UID/SEQUENCE echoed from the invite,
    /// a DTSTAMP, the organizer, and the user's ATTENDEE line carrying the
    /// PARTSTAT. CRLF line endings per RFC 5545. `dtstamp` injectable so the
    /// golden test pins the exact render.
    static func replyICS(for invite: CalendarInvite, response: Response,
                         attendee: EmailAddress, dtstamp: Date = Date()) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(identifier: "UTC")
        f.dateFormat = "yyyyMMdd'T'HHmmss'Z'"
        var lines = [
            "BEGIN:VCALENDAR",
            "VERSION:2.0",
            "PRODID:-//Vireo//Vireo Mail//EN",
            "METHOD:REPLY",
            "BEGIN:VEVENT",
            "UID:\(invite.uid)",
            "SEQUENCE:\(invite.sequence)",
            "DTSTAMP:\(f.string(from: dtstamp))",
        ]
        if let org = invite.organizer { lines.append("ORGANIZER:mailto:\(org.address)") }
        var att = "ATTENDEE;PARTSTAT=\(response.rawValue)"
        if let name = attendee.name, !name.isEmpty {
            att += ";CN=\"\(name.replacingOccurrences(of: "\"", with: ""))\""
        }
        att += ":mailto:\(attendee.address)"
        lines.append(att)
        if !invite.summary.isEmpty { lines.append("SUMMARY:\(escape(invite.summary))") }
        lines += ["END:VEVENT", "END:VCALENDAR"]
        return lines.joined(separator: "\r\n") + "\r\n"
    }

    /// The complete outgoing RSVP message: organizer-addressed, threaded onto
    /// the invite mail, subject "Accepted: <summary>", a one-line human body,
    /// and the METHOD:REPLY calendar part (Mailer emits it as an extra
    /// alternative — the shape Google/Outlook/Apple replies use).
    static func rsvpOutgoing(invite: CalendarInvite, response: Response,
                             from: EmailAddress, organizer: EmailAddress,
                             inReplyTo: String?, dtstamp: Date = Date()) -> Mailer.Outgoing {
        let title = invite.summary.isEmpty ? "Invitation" : invite.summary
        let who = from.name ?? from.address
        let plain = "\(who) has \(response.sentence) the invitation “\(title)”."
        return Mailer.Outgoing(
            from: from,
            to: [organizer],
            cc: [],
            subject: "\(response.subjectPrefix): \(title)",
            html: "<p>\(htmlEscape(plain))</p>",
            plain: plain,
            inReplyTo: inReplyTo,
            references: inReplyTo.map { [$0] } ?? [],
            calendar: Mailer.Outgoing.CalendarPayload(
                method: "REPLY",
                ics: replyICS(for: invite, response: response, attendee: from, dtstamp: dtstamp)))
    }

    /// Minimal HTML escaping for the reply's one-line body.
    static func htmlEscape(_ s: String) -> String {
        s.replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
    }
}
