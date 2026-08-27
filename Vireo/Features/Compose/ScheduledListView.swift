import SwiftUI

/// The Scheduled nest's list pane (0.0.55): every Send Later draft, soonest
/// first, with its fire time — or its failure — on the row. Replaces the
/// message list when the sidebar's Scheduled row is selected; these are DRAFT
/// records (ScheduledSendEngine), not notmuch messages, so the search bar and
/// filter row don't apply here. NativeList per the table standard (never
/// SwiftUI List); rows are HoverRow-built with the shared verbs on both the
/// context menu and the hover ⋯ (one @ViewBuilder, per DESIGN.md).
struct ScheduledListView: View {
    @EnvironmentObject var state: AppState
    @ObservedObject var engine: ScheduledSendEngine
    @State private var discarding: ComposeDraft?

    private static let rowHeight: CGFloat = 56

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            if engine.drafts.isEmpty {
                ContentUnavailableView {
                    Label("Nothing scheduled", systemImage: "clock")
                } description: {
                    Text("Mail you schedule with Send Later waits here until it goes out.")
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                NativeList(items: engine.drafts,
                           version: listVersion,
                           rowHeight: Self.rowHeight) { draft in
                    row(draft)
                }
            }
        }
        .background(Color(nsColor: .windowBackgroundColor))
        // The one destructive verb needs the standard confirm — its OWN node
        // (one alert presenter per view node on macOS).
        .alert("Discard this scheduled message?",
               isPresented: Binding(get: { discarding != nil },
                                    set: { if !$0 { discarding = nil } })) {
            Button("Discard", role: .destructive) {
                if let d = discarding { state.discard(d) }
                discarding = nil
            }
            Button("Cancel", role: .cancel) { discarding = nil }
        } message: {
            Text("It won't be sent, and the draft will be deleted. This can't be undone.")
        }
    }

    /// Data-change token for NativeList: reload when membership, order, fire
    /// dates, or error states change.
    private var listVersion: Int {
        var hasher = Hasher()
        for d in engine.drafts {
            hasher.combine(d.id)
            hasher.combine(d.scheduledAt)
            hasher.combine(d.sendError != nil)
        }
        return hasher.finalize()
    }

    private var header: some View {
        HStack(spacing: 8) {
            Text("Scheduled").font(.headline)
            Spacer()
            // The local-only promise, stated where the waiting happens.
            Text("Sends while Vireo is running")
                .font(.caption).foregroundStyle(.secondary)
        }
        .padding(.horizontal, 16)
        .frame(height: Theme.toolbarHeight)
    }

    private func row(_ draft: ComposeDraft) -> some View {
        // Opening KEEPS the schedule (ruling 2026-07-30): the composer shows
        // the booked time with Send Now / Cancel Send; closing comes back here.
        // Full-bleed SQUARE row chrome, not HoverRow — this column must read
        // like the main message list (edge-to-edge hover, no rounded inset).
        ScheduledRowChrome(onTap: { state.openScheduledDraft(draft.id) }) {
            HStack(spacing: 10) {
                Image(systemName: draft.sendError == nil ? "paperplane" : "exclamationmark.triangle")
                    .font(.body)
                    .foregroundStyle(draft.sendError == nil ? AnyShapeStyle(.secondary)
                                                            : AnyShapeStyle(Theme.flag))
                    .frame(width: 20)
                VStack(alignment: .leading, spacing: 2) {
                    Text(draft.subject.isEmpty ? "(no subject)" : draft.subject)
                        .font(.callout).lineLimit(1)
                    Text(subtitle(draft))
                        .font(.caption)
                        .foregroundStyle(draft.sendError == nil ? AnyShapeStyle(.secondary)
                                                                : AnyShapeStyle(Theme.flag))
                        .lineLimit(1)
                }
                Spacer(minLength: 8)
                if let fireDate = draft.scheduledAt, draft.sendError == nil {
                    Text(fireDate.formatted(date: .abbreviated, time: .shortened))
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
        } trailing: {
            // TriageMenu — the blessed hover-bg + hand-cursor menu (Rule #0;
            // a bare borderless Menu is the exact anti-pattern DESIGN.md names).
            TriageMenu(systemName: "ellipsis", help: "Actions") { verbs(draft) }
        }
        .contextMenu { verbs(draft) }
    }

    private func subtitle(_ draft: ComposeDraft) -> String {
        if let error = draft.sendError { return error }
        // List chips count as recipients here — a "To: Book Club" scheduled
        // row must not read as "no recipients".
        let names = draft.toLists.map(\.name) + draft.to.map(\.display)
        let to = names.isEmpty ? "no recipients" : names.joined(separator: ", ")
        return "To: \(to)"
    }

    /// Main-list-style row chrome: FULL-BLEED square hover wash (the message
    /// list's language — no rounded inset, edge to edge), whole-row hit
    /// target, pointing hand, trailing control revealed on hover with its
    /// space reserved. HoverRow deliberately not used here: it's the
    /// small-list component (rounded, inset) and this column must read like
    /// ThreadTableView.
    private struct ScheduledRowChrome<Content: View, Trailing: View>: View {
        let onTap: () -> Void
        @ViewBuilder var content: () -> Content
        @ViewBuilder var trailing: () -> Trailing

        @State private var hovering = false
        @State private var pushedCursor = false

        var body: some View {
            HStack(spacing: 8) {
                content()
                Spacer(minLength: 6)
                trailing()
                    .opacity(hovering ? 1 : 0)
                    .allowsHitTesting(hovering)
            }
            .padding(.horizontal, 16)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
            .background(Rectangle().fill(Color.secondary.opacity(hovering ? 0.12 : 0)))
            .contentShape(Rectangle())
            .onTapGesture { onTap() }
            .onHover { inside in
                hovering = inside
                if inside {
                    if !pushedCursor { NSCursor.pointingHand.push(); pushedCursor = true }
                } else if pushedCursor {
                    NSCursor.pop(); pushedCursor = false
                }
            }
        }
    }

    /// The row's verbs — shared between the context menu and the hover ⋯.
    /// Edit opens WITH the schedule intact (ruling 2026-07-30); Cancel
    /// Schedule is the explicit unbooking, back to an ordinary draft pill.
    @ViewBuilder private func verbs(_ draft: ComposeDraft) -> some View {
        Button(draft.sendError == nil ? "Send Now" : "Retry Send") {
            engine.sendNow(draft.id)
        }
        Button("Edit Draft") { state.openScheduledDraft(draft.id) }
        Button("Cancel Schedule") { state.cancelScheduledSend(draft.id) }
        Divider()
        Button("Discard\u{2026}", role: .destructive) { discarding = draft }
    }
}
