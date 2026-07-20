import SwiftUI

/// The reader's calendar EVENT CARD — shown when the open message carries a
/// `text/calendar` part. A full-width accent-washed BAND in the strip stack
/// (spec in STYLEGUIDE.md): flat edges like the summary strip — no border, no
/// radius, no inset (owner rulings 2026-07-19, rounds 1–2) — with a leading
/// mini date tile at the summary strip's exact left gutter, and the event
/// split into title / when / where / notes-preview lines. The wash stays on
/// the accent side, stronger than the summary strip's, so the invite — the
/// message's whole point — reads as its own surface without floating.
///
/// METHOD:REQUEST (not self-organized) carries the RSVP: Accept (accent) /
/// Tentative / Decline `TextPillButton`s + a quiet Open in Calendar. After
/// replying, the row becomes quiet "Accepted ✓" text + a `TriageMenu` to
/// change it. Self-organized invites, REPLYs, and CANCELs render the SAME card
/// minus RSVP, with a caption header ("Your event" / "Bob accepted" /
/// "Cancelled") — no second-class variant. Still one card, and the ROADMAP
/// fence holds: no calendar UI beyond it.
/// A parsed invite pinned to the exact (message, part) it came from — held by
/// ReaderView, which owns the resolve task, so the card and the attachment
/// bar's .ics-chip suppression agree on which part the card is presenting.
struct ResolvedCalendarInvite: Equatable {
    let messageID: String
    let partID: Int
    let invite: CalendarInvite
}

struct CalendarInviteCard: View {
    @EnvironmentObject var state: AppState
    /// Resolved by ReaderView (see ResolvedCalendarInvite) — the card renders
    /// only for an invite that actually parsed.
    let invite: CalendarInvite
    let message: ParsedMessage
    /// Observed HERE (not on AppState) so an RSVP flip re-renders only this card.
    @ObservedObject var rsvps: CalendarRSVPStore

    var body: some View { card(invite) }

    /// The user organized this event themselves (their own invite echoed back,
    /// e.g. from Sent) — offering them an RSVP to their own event is nonsense.
    private func isOwnInvite(_ invite: CalendarInvite) -> Bool {
        guard let organizer = invite.organizer else { return false }
        return state.accounts.contains { $0.address.lowercased() == organizer.address.lowercased() }
    }

    // MARK: - The card

    private func card(_ invite: CalendarInvite) -> some View {
        let own = isOwnInvite(invite)
        let showsRSVP = invite.method == .request && !own
        return HStack(alignment: .top, spacing: 12) {
            dateTile(invite.start)
            VStack(alignment: .leading, spacing: 3) {
                if let header = Self.headerText(for: invite, isOwnInvite: own) {
                    Text(header)
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.secondary)
                }
                Text(invite.summary.isEmpty ? "Event" : invite.summary)
                    .font(Theme.subject)
                    .strikethrough(invite.method == .cancel)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .help(invite.summary)
                let when = CalendarInvite.whenText(start: invite.start, end: invite.end)
                if !when.isEmpty {
                    Text(when)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                if let location = invite.location {
                    Text(location)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .help(location)
                }
                if let notes = Self.notesPreview(invite.notes) {
                    Text(notes)
                        .font(.callout)
                        .foregroundStyle(.tertiary)
                        .lineLimit(2)
                        .help(invite.notes ?? "")
                }
                controls(invite, showsRSVP: showsRSVP)
                    .padding(.top, 6)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        // A full-width BAND, not a floating card (owner ruling, round 2): flat
        // edges like the summary strip, no border, no radius. Gutter padding
        // puts the date tile's left edge exactly under the summary strip's ✳
        // icon. The accent wash is deliberately stronger than the summary
        // strip's 0.05 so the two read as different surfaces in both modes.
        .padding(.horizontal, Theme.gutter)
        .padding(.vertical, 10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Theme.accent.opacity(0.10))
    }

    /// The leading mini-calendar block: month in accent caps over the day
    /// number, on a system-background tile so it reads as a calendar page
    /// against the card's accent wash in both appearances. Falls back to a
    /// plain calendar glyph when the event has no parseable date.
    @ViewBuilder private func dateTile(_ start: CalendarInvite.EventTime?) -> some View {
        Group {
            if let parts = Self.dateTileParts(for: start) {
                VStack(spacing: 0) {
                    Text(parts.month)
                        .font(.caption2.weight(.semibold))
                        .kerning(0.5)
                        .foregroundStyle(Theme.accent)
                    Text(parts.day)
                        .font(Theme.title)
                        .foregroundStyle(.primary)
                }
            } else {
                Image(systemName: "calendar")
                    .font(.title3)
                    .foregroundStyle(Theme.accent)
            }
        }
        .frame(width: 44, height: 46)
        .background(RoundedRectangle(cornerRadius: Theme.controlRadius).fill(.background))
        .overlay(RoundedRectangle(cornerRadius: Theme.controlRadius)
            .strokeBorder(Theme.accent.opacity(0.35), lineWidth: 1))
    }

    // MARK: - Controls row

    @ViewBuilder private func controls(_ invite: CalendarInvite, showsRSVP: Bool) -> some View {
        if showsRSVP {
            if let response = rsvps.response(forUID: invite.uid) {
                // Replied: quiet state text; the menu stays to change it.
                HStack(spacing: 8) {
                    Text(response.stateLabel)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                    TriageMenu(systemName: "ellipsis",
                               help: "Change your response or open in Calendar",
                               side: 22, iconFont: .caption2) {
                        ForEach(CalendarInvite.Response.allCases, id: \.rawValue) { r in
                            Button(r.menuLabel) { state.rsvp(r, to: invite, in: message) }
                        }
                        Divider()
                        Button("Open in Calendar") { state.openInviteInCalendar(invite, message: message) }
                    }
                }
            } else {
                // FlowLayout so the pills wrap as whole items in a squeezed reader.
                FlowLayout(spacing: 8) {
                    TextPillButton(title: "Accept", tint: Theme.accent, filled: true) {
                        state.rsvp(.accepted, to: invite, in: message)
                    }
                    TextPillButton(title: "Tentative", tint: .secondary, filled: true) {
                        state.rsvp(.tentative, to: invite, in: message)
                    }
                    TextPillButton(title: "Decline", tint: .secondary, filled: true) {
                        state.rsvp(.declined, to: invite, in: message)
                    }
                    // Filled like its siblings — an unfilled pill here read as
                    // floating, misaligned text (owner addendum 2026-07-19).
                    TextPillButton(title: "Open in Calendar", tint: .secondary, filled: true) {
                        state.openInviteInCalendar(invite, message: message)
                    }
                }
            }
        } else {
            // Informational variants keep only the calendar hand-off (opening a
            // REPLY/CANCEL .ics lets the calendar app apply it too). Filled —
            // as the lone action, an unfilled pill read as floating text.
            TextPillButton(title: "Open in Calendar", tint: .secondary, filled: true) {
                state.openInviteInCalendar(invite, message: message)
            }
        }
    }

    // MARK: - Pure text pins (CalendarInviteTests)

    /// The caption header above the title. REQUEST → "Invitation from Jane
    /// Doe" ("Your event" when self-organized); REPLY → "Bob accepted";
    /// CANCEL → "Cancelled"; a plain shared .ics (PUBLISH) gets no header.
    static func headerText(for invite: CalendarInvite, isOwnInvite: Bool) -> String? {
        switch invite.method {
        case .cancel:
            return "Cancelled"
        case .reply:
            if let a = invite.attendees.first(where: { $0.partstat != nil }),
               let partstat = a.partstat,
               let response = CalendarInvite.Response(rawValue: partstat) {
                return "\(a.name ?? a.address) \(response.sentence)"
            }
            return "Invitation reply"
        case .request:
            if isOwnInvite { return "Your event" }
            if let organizer = invite.organizer {
                return "Invitation from \(organizer.name ?? organizer.address)"
            }
            return "Invitation"
        case .publish:
            return isOwnInvite ? "Your event" : nil
        }
    }

    /// The date tile's two lines ("JUL", "23"), in the display time zone.
    /// nil when the event has no parseable start (tile falls back to a glyph).
    static func dateTileParts(for time: CalendarInvite.EventTime?,
                              timeZone: TimeZone = .current) -> (month: String, day: String)? {
        guard let time else { return nil }
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = timeZone
        f.dateFormat = "MMM"
        let month = f.string(from: time.date).uppercased()
        f.dateFormat = "d"
        return (month, f.string(from: time.date))
    }

    /// Notes → a preview-safe single stream: whitespace runs and newlines
    /// collapse to single spaces (the card line-limits it to 2); empty → nil.
    static func notesPreview(_ notes: String?) -> String? {
        guard let notes else { return nil }
        let collapsed = notes.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        return collapsed.isEmpty ? nil : collapsed
    }
}
