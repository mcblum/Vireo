import SwiftUI

/// The reader's subject/metadata box (#29 split out of `ReaderView`):
/// subject + caption chips, the view-rendering cluster (Load Images, the
/// Reader/Original toggle, the saved-view pin) and the From/To/Cc rows with
/// the date and receiving account. Observes AppState itself — it reads
/// several of its properties (the message-actions oracle, `accounts`, the
/// user's folders, the view memory) — and takes the reader's mode/images
/// state as values, reporting changes back through the closures.
struct ReaderMetadataBox: View {
    @EnvironmentObject var state: AppState
    let message: ParsedMessage
    /// Messages in the open conversation (the "N messages" caption).
    let count: Int
    let mode: ReaderView.Mode
    let loadRemote: Bool
    /// `ReaderView.userSetMode` — a user flip, remembered for the sender.
    let onSetMode: (ReaderView.Mode) -> Void
    /// The Load Images pill: turn remote images on + remember the choice.
    let onLoadImages: () -> Void
    /// A saved-view rule changed from the pin menu (`ReaderView.pinTick`).
    let onPinChanged: () -> Void

    var body: some View {
        metadataBox(message, count: count)
    }

    /// Message metadata box — subject + mode toggle on top; then a bar with
    /// From/To/Cc as chips on the left and the date + "account | folder" on the
    /// right. Lives *under* the veil, so it re-renders freely while masked.
    private func metadataBox(_ m: ParsedMessage, count: Int) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .top, spacing: 10) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(m.subject.isEmpty ? "(no subject)" : m.subject)
                        .font(Theme.title).lineLimit(2)
                    // The caption line under the subject — the message count
                    // and the message's labels share it (0.0.74). FlowLayout so
                    // a long label set wraps within the subject column instead
                    // of pushing the header controls off the right edge.
                    //
                    // Gated so the line isn't rendered at all when it would be
                    // empty: the VStack has spacing, so an empty row would add
                    // a few points under every plain single-message subject.
                    // (The single-message "‹ Conversation · Message N of M" caption is
                    // gone with the collapse it navigated back from — 2026-10-02.)
                    let hasCaption = count > 1
                        || !state.messageActions(for: m).currentFolders.isEmpty
                    if hasCaption {
                    FlowLayout(spacing: 6) {
                        if count > 1 {
                            Text("\(count) messages").font(.caption).foregroundStyle(.secondary)
                        }
                        folderChips(m)
                    }
                    }
                }
                Spacer()
                // The view-rendering cluster: Load Images beside the mode
                // toggle it belongs with (both decide what this message looks
                // like), plus the saved-view-per-sender menu. One controlSize
                // across the cluster so the three read as a unit — the pill
                // was .small next to a .regular segmented control, and the pin
                // floated at its own 24pt (field screenshot 2026-07-29).
                HStack(spacing: 10) {
                    // Gated on the message ACTUALLY carrying remote images —
                    // the pill used to show for every message while remote
                    // loading was off, conveying nothing (2026-08-03 audit).
                    if !loadRemote, ReaderView.hasRemoteImages(m) {
                        loadImagesButton()
                    }
                    CapsulePicker(selection: Binding(get: { mode }, set: { onSetMode($0) }),
                                  options: ReaderView.Mode.allCases) {
                        Text($0.rawValue)
                    }
                    senderViewMenu(m)
                }
                .controlSize(.regular)
            }
            HStack(alignment: .top, spacing: 12) {
                VStack(alignment: .leading, spacing: 5) {
                    // The quiet in-context Unsubscribe flows right after the
                    // sender chip (owner's placement) — the LINK styling, not
                    // position, is what keeps it from reading as a second
                    // sender chip. Same oracle + engine flow as the menus.
                    RecipientRow(label: "From", people: [m.from], showsAddress: true) {
                        ReaderUnsubscribeAffordance(state: state,
                                                    subscriptions: state.subscriptions,
                                                    engine: state.unsubscribeEngine, message: m)
                    }
                    if !m.to.isEmpty { RecipientRow(label: "To", people: m.to) }
                    if !m.cc.isEmpty { RecipientRow(label: "Cc", people: m.cc) }
                }
                Spacer(minLength: 12)
                VStack(alignment: .trailing, spacing: 3) {
                    Text(ReaderView.fullDateString(m.date))
                        .font(.caption).foregroundStyle(.secondary)
                    Text("\(receivingAccount(m))  |  \(m.folderLabel)")
                        .font(.caption).foregroundStyle(.tertiary)
                }
                .fixedSize()
            }
        }
        .padding(Theme.gutter)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.secondary.opacity(0.07))
    }

    /// The account of ours this message was addressed to (for the metadata bar).
    private func receivingAccount(_ m: ParsedMessage) -> String {
        let recip = Set((m.to + m.cc).map { $0.address.lowercased() })
        if let acct = state.accounts.first(where: { recip.contains($0.address.lowercased()) }) {
            return acct.address
        }
        // Sent by us → show our sending address; otherwise the first recipient.
        if state.accounts.contains(where: { $0.address.lowercased() == m.from.address.lowercased() }) {
            return m.from.address
        }
        return m.to.first?.address ?? m.from.address
    }

    /// The labels the open message carries (0.0.74) — inline under the subject,
    /// beside the message count.
    ///
    /// NOT its own full-width band, and NOT folded into the summary strip
    /// (which was the first instinct). The summary strip is assistant-gated —
    /// `showsSummaryStrip` needs summaries configured AND enabled AND a
    /// non-suspected-spam thread — so labels would vanish for anyone with the
    /// assistant off, which has nothing to do with labels. Its constant height
    /// is load-bearing too: it exists so the body doesn't jump as you arrow
    /// through messages, and wrapping pills would reintroduce exactly that.
    ///
    /// The subject block is the real "about this message" surface, and it
    /// already carries a secondary caption line ("3 messages"), so the chips
    /// join that line for free — no new band, no new height.
    @ViewBuilder private func folderChips(_ m: ParsedMessage) -> some View {
        let actions = state.messageActions(for: m)
        if !actions.currentFolders.isEmpty {
            let all = state.userFolders(forMessageFiles: m.filenames)
            ForEach(all.filter { actions.currentFolders.contains($0.relativePath) }) { folder in
                // Same palette colour as the label's list pill, so a label is
                // recognisable at a glance in both places (NestStyle.stableColor
                // is derived from the path, so it never drifts between them).
                TextPillButton(title: folder.leaf,
                               tint: NestStyle.stableColor(for: folder.leaf),
                               filled: true) {
                    state.sidebarSelection = folder.route   // click → show that label
                }
                // The full path, so a subfolder's parent is legible without
                // spelling "Work/Clients" into every chip.
                .help(folder.display)
                .contextMenu {
                    // Always available: when this label holds the message's
                    // only copy, TriageEngine moves the message to the
                    // account's archive rather than expunging it, and the
                    // toast says where it went. Not destructive, so no
                    // destructive role.
                    Button("Remove from Folder") {
                        state.removeFromFolder(messageID: m.id, folder: folder)
                    }
                }
            }
        }
    }

    /// The standing per-sender view rule (Gmail's "always display images
    /// from…" shape, extended to the view mode). Saving is explicit — nothing
    /// is inferred from reading habits.
    ///
    /// Pin states (owner feedback 2026-07-29 — the state was illegible):
    /// outline = no rule for this sender; filled + ACCENT = rule saved and the
    /// current view IS it; filled + AMBER (Theme.flag, the app's "needs your
    /// attention" color) = rule saved but you've flipped away from it — the
    /// unsaved-changes signal, with the menu offering the save. All saved
    /// rules are listed in Settings ▸ Appearance ▸ Saved sender views.
    @ViewBuilder private func senderViewMenu(_ m: ParsedMessage?) -> some View {
        if let m {
            let sender = m.from.address
            let saved = state.readerViewMemory.senderPref(for: sender)
            let current = ReaderViewMemoryStore.ViewChoice(original: mode == .original,
                                                           loadImages: loadRemote)
            let drifted = saved != nil && saved != current
            TriageMenu(systemName: saved == nil ? "pin" : "pin.fill",
                       help: saved == nil
                           ? "Save this view for \(sender)"
                           : "Saved view for \(sender): \(saved!.summary)"
                             + (drifted ? " — current view differs" : ""),
                       side: 28,                                  // flush with the cluster's
                       iconFont: .system(size: 13, weight: .medium),   // .regular controls
                       activeTint: saved == nil ? nil : (drifted ? Theme.flag : Theme.accent),
                       capsuleTrack: true) {                      // visible hitbox beside the capsules
                if let saved {
                    // State first, verbs after — the menu answers "what's
                    // saved?" before offering to change it.
                    Text("Saved: \(saved.summary)")
                    if drifted { Text("Current: \(current.summary)") }
                    Divider()
                    if drifted {
                        Button("Save Current View for This Sender") {
                            state.readerViewMemory.setSenderPref(current, for: sender)
                            onPinChanged()
                        }
                    }
                    Button("Stop Saving View for This Sender") {
                        state.readerViewMemory.setSenderPref(nil, for: sender)
                        onPinChanged()
                    }
                } else {
                    Button("Always Show \(sender) Like This") {
                        state.readerViewMemory.setSenderPref(current, for: sender)
                        onPinChanged()
                    }
                }
            }
        }
    }

    /// 0.0.76 — "pink's roles" review: Load Images used to be the ONE
    /// accent-filled capsule in this cluster, which made it read as the
    /// primary action beside Reply/Reply All/Forward rather than the quiet,
    /// occasional escape hatch it actually is (most mail never needs it).
    /// A neutral `TextPillButton` — same shape STYLEGUIDE already uses for
    /// every other quiet capsule action — replaces the old accent-filled
    /// `CapsuleActionButton`. Accent stays reserved for Reply and selection.
    private func loadImagesButton() -> some View {
        TextPillButton(title: "Load Images", tint: .secondary, filled: true) {
            onLoadImages()
        }
        .help("Load remote images in this message")
    }
}

extension ReaderView {
    private static let fullDateFormatter: DateFormatter = {
        let f = DateFormatter(); f.dateFormat = "MM/dd/yy, h:mm a"; return f
    }()
    static func fullDateString(_ d: Date) -> String { fullDateFormatter.string(from: d) }

    /// Does this HTML body carry any remote image the Load Images pill could
    /// reveal? Cheap regex probe; pure test pin.
    nonisolated static func hasRemoteImages(_ m: ParsedMessage) -> Bool {
        guard m.isHTML else { return false }
        return m.body.range(of: #"<img[^>]{0,2000}?src\s*=\s*["']?(https?:)?//"#,
                            options: [.regularExpression, .caseInsensitive]) != nil
    }
}
