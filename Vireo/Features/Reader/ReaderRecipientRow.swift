import SwiftUI

/// One labelled line of recipient chips (From / To / Cc). Caps at 10 with an
/// "and N more" chip that expands the rest in place.
/// The reader header's Unsubscribe affordance — the reader's ONLY
/// non-menu Unsubscribe surface (the triage-cluster icon was removed by
/// owner ruling 2026-07-19; menus keep the verb). Observes BOTH live
/// sources the oracle reads (AppState publishes neither): the
/// `SubscriptionStore` — so the link appears the moment the open message
/// is harvested and re-renders when the unsubscribed flag flips, whichever
/// surface flipped it (header, menu, drawer, one-click 2xx) — and the
/// `UnsubscribeEngine` — whose hand-off acknowledgment turns the link into
/// quiet "Opened in browser" text after an unverifiable click (owner
/// feedback 2026-07-19: the link silently staying put read as
/// nothing-happened). `HoverLinkText` per the STYLEGUIDE — plain text, no
/// fill (a pill here read as a second sender chip); once done, calm
/// tertiary "Unsubscribed" state text (menus keep the live verb).
/// Vertical padding matches the ContactChip text line so the link sits on
/// the chips' baseline inside the flow row.
struct ReaderUnsubscribeAffordance: View {
    let state: AppState
    @ObservedObject var subscriptions: SubscriptionStore
    @ObservedObject var engine: UnsubscribeEngine
    let message: ParsedMessage

    var body: some View {
        let actions = state.messageActions(for: message)
        if let header = actions.headerUnsubscribe {
            Group {
                if header.isActionable, let sub = state.knownSubscription(for: message) {
                    HoverLinkText(text: header.text, font: .caption, tint: .secondary,
                                  help: actions.unsubscribeAction.help) {
                        state.unsubscribe(sub)
                    }
                } else if !header.isActionable {
                    Text(header.text).font(.caption).foregroundStyle(.tertiary)
                }
            }
            .padding(.vertical, 3)
        }
    }
}

struct RecipientRow<Trailing: View>: View {
    let label: String
    let people: [EmailAddress]
    /// Show each chip's raw address beneath its display name — the From row's
    /// sender-identity pass (0.0.76). Off by default for To/Cc, which can carry
    /// many chips.
    var showsAddress: Bool = false
    /// Optional affordance flowed IMMEDIATELY AFTER the recipients (the From
    /// row's Unsubscribe link) — adjacent to the sender by owner's ruling;
    /// the LINK styling (plain text, no fill) is what keeps it from reading
    /// as a second sender chip (a filled pill there did, 2026-07-19).
    @ViewBuilder var trailing: Trailing
    @State private var expanded = false
    private let cap = 10

    init(label: String, people: [EmailAddress], showsAddress: Bool = false) where Trailing == EmptyView {
        self.label = label
        self.people = people
        self.showsAddress = showsAddress
        self.trailing = EmptyView()
    }

    init(label: String, people: [EmailAddress], showsAddress: Bool = false,
         @ViewBuilder trailing: () -> Trailing) {
        self.label = label
        self.people = people
        self.showsAddress = showsAddress
        self.trailing = trailing()
    }

    var body: some View {
        let shown = expanded ? people : Array(people.prefix(cap))
        let overflow = people.count - shown.count
        HStack(alignment: .top, spacing: 6) {
            Text(label)
                .font(.caption).foregroundStyle(.secondary)
                .frame(width: 34, alignment: .leading).padding(.top, 3)
            FlowLayout(spacing: 5) {
                ForEach(Array(shown.enumerated()), id: \.offset) { _, person in
                    ContactChip(person: person, showsAddress: showsAddress)
                }
                if overflow > 0 {
                    Button { expanded = true } label: {
                        Text("and \(overflow) more")
                            .font(.caption)
                            .padding(.horizontal, 8).padding(.vertical, 3)
                            .background(Capsule().fill(Color.secondary.opacity(0.12)))
                    }
                    .buttonStyle(.plain).foregroundStyle(.secondary)
                }
                trailing
            }
        }
    }
}
