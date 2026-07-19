import SwiftUI

/// The reader's calendar-invite bar — the full-width reader-top strip (the
/// summary strip's geometry idiom: 24pt content row, gutter padding, a quiet
/// wash), shown when the open message carries a `text/calendar` part.
///
/// METHOD:REQUEST gets the full bar: calendar icon + "TITLE · Thu Jul 23,
/// 6:00–7:00 PM · from ORGANIZER · LOCATION" + a trailing `TriageMenu`
/// (Accept / Tentative / Decline / Open in Calendar — the reminder strip's
/// exact trailing-menu treatment). After an RSVP the response shows as quiet
/// "Accepted ✓" text where the menu sits; the menu stays to change it.
/// METHOD:REPLY / CANCEL (and plain PUBLISH .ics) get a quieter informational
/// strip with just an open-in-Calendar affordance. One bar, no card — sparse
/// per DESIGN.md, and the ROADMAP fence holds: no calendar UI beyond this.
struct CalendarInviteBar: View {
    @EnvironmentObject var state: AppState
    let message: ParsedMessage
    /// Observed HERE (not on AppState) so an RSVP flip re-renders only this bar.
    @ObservedObject var rsvps: CalendarRSVPStore

    @State private var invite: CalendarInvite?

    var body: some View {
        // A VStack (never EmptyView) so `.task` runs even before the part is
        // parsed — the resolve itself decides whether anything renders.
        VStack(spacing: 0) {
            if let invite {
                if invite.method == .request && !isOwnInvite(invite) {
                    requestBar(invite)
                } else {
                    infoBar(invite)
                }
            }
        }
        .task(id: message.id) {
            invite = await state.calendarInvite(for: message)
        }
    }

    /// The user organized this event themselves (their own invite echoed back,
    /// e.g. from Sent) — offering them an RSVP to their own event is nonsense.
    private func isOwnInvite(_ invite: CalendarInvite) -> Bool {
        guard let organizer = invite.organizer else { return false }
        return state.accounts.contains { $0.address.lowercased() == organizer.address.lowercased() }
    }

    // MARK: - METHOD:REQUEST — the RSVP bar

    private func requestBar(_ invite: CalendarInvite) -> some View {
        let text = Self.barText(summary: invite.summary,
                                when: CalendarInvite.whenText(start: invite.start, end: invite.end),
                                organizer: invite.organizer?.name ?? invite.organizer?.address,
                                location: invite.location)
        let response = rsvps.response(forUID: invite.uid)
        return HStack(spacing: 8) {
            Image(systemName: "calendar")
                .font(.caption)
                .foregroundStyle(Theme.accent)
            Text(text)
                .font(.callout)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.middle)
                .help(text)
            Spacer(minLength: 8)
            if let response {
                Text(response.stateLabel)
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            // Same trailing-menu treatment as the reminder strip.
            TriageMenu(systemName: "ellipsis",
                       help: response == nil ? "Accept, decline, or open in Calendar"
                                             : "Change your response or open in Calendar",
                       side: 22, iconFont: .caption2) {
                ForEach(CalendarInvite.Response.allCases, id: \.rawValue) { r in
                    Button(r.menuLabel) { state.rsvp(r, to: invite, in: message) }
                }
                Divider()
                Button("Open in Calendar") { state.openInviteInCalendar(invite, message: message) }
            }
        }
        .frame(height: 24)
        .padding(.horizontal, Theme.gutter).padding(.vertical, 4)
        .background(Theme.accent.opacity(0.08))
    }

    // MARK: - REPLY / CANCEL / PUBLISH — the informational strip

    private func infoBar(_ invite: CalendarInvite) -> some View {
        HStack(spacing: 8) {
            Image(systemName: invite.method == .cancel ? "calendar.badge.minus" : "calendar")
                .font(.caption)
                .foregroundStyle(.secondary)
            Text(Self.infoText(for: invite))
                .font(.callout)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.middle)
                .help(Self.infoText(for: invite))
            Spacer(minLength: 8)
            // Opening the .ics lets the calendar app apply the reply/cancel too.
            HoverIconButton(size: CGSize(width: 22, height: 22),
                            action: { state.openInviteInCalendar(invite, message: message) }) {
                Image(systemName: "arrow.up.right.square")
                    .font(.caption2)
                    .foregroundStyle(Color.secondary)
            }
            .help("Open in Calendar")
        }
        .frame(height: 24)
        .padding(.horizontal, Theme.gutter).padding(.vertical, 4)
        .background(Color.secondary.opacity(0.05))
    }

    // MARK: - Pure text pins (CalendarInviteTests)

    /// "TITLE · Thu Jul 23, 6:00–7:00 PM · from ORGANIZER · LOCATION" — empty
    /// pieces drop out; a summary-less event still reads as "Event".
    static func barText(summary: String, when: String, organizer: String?, location: String?) -> String {
        var parts = [summary.isEmpty ? "Event" : summary]
        if !when.isEmpty { parts.append(when) }
        if let organizer, !organizer.isEmpty { parts.append("from \(organizer)") }
        if let location, !location.isEmpty { parts.append(location) }
        return parts.joined(separator: " · ")
    }

    /// The informational strip's line: a cancellation, someone's RSVP, or a
    /// plain shared event.
    static func infoText(for invite: CalendarInvite) -> String {
        let title = invite.summary.isEmpty ? "Event" : invite.summary
        let when = CalendarInvite.whenText(start: invite.start, end: invite.end)
        switch invite.method {
        case .cancel:
            return when.isEmpty ? "Cancelled: \(title)" : "Cancelled: \(title) · \(when)"
        case .reply:
            if let a = invite.attendees.first(where: { $0.partstat != nil }),
               let partstat = a.partstat,
               let response = CalendarInvite.Response(rawValue: partstat) {
                return "\(a.name ?? a.address) \(response.sentence): \(title)"
            }
            return "Reply to invitation: \(title)"
        case .request, .publish:
            return when.isEmpty ? title : "\(title) · \(when)"
        }
    }
}
