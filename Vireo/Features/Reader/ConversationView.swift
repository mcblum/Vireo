import SwiftUI

/// A thread shown as a stack of per-message blocks on one continuous timeline rail —
/// so the whole thread reads as a single cohesive unit, yet any message can be selected
/// in place (highlighted, made the toolbar's target) with no web-view reload. Each
/// message body is its own self-sizing `MailWebView`; the SwiftUI `ScrollView` scrolls
/// the stack. Newest message on top, matching the rest of the app.
struct ConversationView: View {
    @EnvironmentObject var state: AppState
    /// System appearance — Reader mode follows it; Original mode pins to light.
    @Environment(\.colorScheme) private var colorScheme
    let messages: [ParsedMessage]              // oldest → newest
    @Binding var selected: String?             // selectedInThread (message id)
    let mode: ReaderView.Mode
    let loadRemote: Bool
    let readerCSS: String?
    /// Body HTML for one message (ReaderView owns quote-stripping / mode).
    let htmlFor: (ParsedMessage) -> String
    /// Right-click reply/triage actions for one message.
    let actionsFor: (ParsedMessage) -> MailContextActions

    private var ordered: [ParsedMessage] { messages.reversed() }   // newest first

    var body: some View {
        ScrollView {
            VStack(spacing: 0) {
                ForEach(Array(ordered.enumerated()), id: \.element.id) { i, m in
                    MessageBlock(
                        message: m,
                        selected: selected == m.id,
                        isFirst: i == 0,
                        isLast: i == ordered.count - 1,
                        mode: mode,
                        loadRemote: loadRemote,
                        readerCSS: readerCSS,
                        html: htmlFor(m),
                        recipients: recipientLine(for: m),
                        contextActions: actionsFor(m),
                        // ⌘P prints the active message: the in-thread selection,
                        // else the newest (the same message the toolbar acts on).
                        isPrintTarget: m.id == (selected ?? ordered.first?.id),
                        onSelect: { selected = (selected == m.id) ? nil : m.id }
                    )
                    .environmentObject(state)
                }
            }
            .padding(.vertical, 10)
            .padding(.trailing, 16)
        }
        // Reader mode follows the app appearance, so the native chrome (headers, rail)
        // and the web-rendered bodies share one surface — the whole thread reads as a
        // single cohesive sheet, light or dark. Original mode shows sender markup
        // (designed for white), so it stays pinned to a light scheme on white.
        .background(mode == .reader ? Theme.readerSurfaceColor(for: colorScheme) : Color.white)
        .environment(\.colorScheme, mode == .reader ? colorScheme : .light)
    }

    /// "to you", "to you, Katy", "to Katy + 3" — helps tell apart who each message went to.
    private func recipientLine(for m: ParsedMessage) -> String {
        let mine = Set(state.accounts.map { $0.address.lowercased() })
        let labels = m.to.map { addr -> String in
            if mine.contains(addr.address.lowercased()) { return "you" }
            return addr.display.split(separator: " ").first.map(String.init) ?? addr.display
        }
        guard !labels.isEmpty else { return "" }
        if labels.count <= 2 { return "to " + labels.joined(separator: ", ") }
        return "to " + labels[0] + " + \(labels.count - 1)"
    }
}

/// One message in the conversation: a timeline node + rail segment on the left, the
/// sender/recipients/date header, and the message body in a self-sizing web view.
private struct MessageBlock: View {
    @EnvironmentObject var state: AppState
    /// Effective scheme (the conversation pins this to .light in Original mode).
    @Environment(\.colorScheme) private var colorScheme
    /// Fronts an already-windowed compose session ("Edit Draft") and opens
    /// auxiliary windows (View Raw Source).
    @Environment(\.openWindow) private var openWindow
    /// Text Size setting — a change rebuilds this block's document with the new
    /// `--body-size`, re-typesetting the open conversation live.
    @AppStorage(TextSize.storageKey) private var textSizeRaw = TextSize.standard.rawValue
    let message: ParsedMessage
    let selected: Bool
    let isFirst: Bool
    let isLast: Bool
    let mode: ReaderView.Mode
    let loadRemote: Bool
    let readerCSS: String?
    let html: String
    let recipients: String
    let contextActions: MailContextActions
    let isPrintTarget: Bool
    let onSelect: () -> Void

    @State private var bodyHeight: CGFloat = 24
    @State private var hovering = false
    // "Discard Draft…" pending confirmation (destructive → always confirm).
    @State private var confirmingDraftDiscard = false

    private static let railWidth: CGFloat = 30
    private static let nodeY: CGFloat = 16        // node center, aligned to the sender line (8pt pad + ~half-line)

    var body: some View {
        HStack(alignment: .top, spacing: 0) {
            rail
            content
        }
    }

    // MARK: Rail (continuous line + per-message node)

    private var rail: some View {
        GeometryReader { geo in
            let x = Self.railWidth / 2
            Path { p in
                p.move(to: CGPoint(x: x, y: isFirst ? Self.nodeY : 0))
                p.addLine(to: CGPoint(x: x, y: isLast ? Self.nodeY : geo.size.height))
            }
            .stroke(Color.secondary.opacity(0.28), lineWidth: 1.5)

            Circle()
                .fill(selected ? Theme.accent : Color.secondary.opacity(0.5))
                .frame(width: 9, height: 9)
                // Ring masks the rail line behind the node, so it matches the sheet
                // surface (white in light/Original, dark surface in dark Reader).
                .overlay(Circle().stroke(Theme.readerSurfaceColor(for: colorScheme), lineWidth: 3).frame(width: 13, height: 13))
                .position(x: x, y: Self.nodeY)
        }
        .frame(width: Self.railWidth)
    }

    // MARK: Content (header + body), with the selection highlight

    private var content: some View {
        VStack(alignment: .leading, spacing: 8) {
            header
            MailWebView(html: html,
                        readerCSS: mode == .reader ? readerCSS : nil,
                        themeVars: mode == .reader
                            ? Theme.cssVariables(for: colorScheme, textSize: TextSize.from(textSizeRaw)) : [:],
                        prefersDark: mode == .reader && colorScheme == .dark,
                        allowRemote: loadRemote,
                        onHeight: { bodyHeight = max($0, 16) },
                        compact: true,
                        contextActions: contextActions,
                        printTarget: isPrintTarget)
                .frame(height: bodyHeight)
        }
        .padding(.vertical, 8)
        .padding(.horizontal, 10)
        .frame(maxWidth: .infinity, alignment: .leading)
        // Hover gets a faint wash; selection is just a thin brand outline (no fill),
        // so the body text keeps its exact position whether or not it's selected.
        .background(
            RoundedRectangle(cornerRadius: 12)
                .fill(hovering && !selected ? Color.black.opacity(0.035) : Color.clear)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 12)
                .strokeBorder(selected ? Theme.accent : Color.clear, lineWidth: 1.5)
        )
        .contentShape(Rectangle())
        .onTapGesture { onSelect() }
        .onHover { hovering = $0 }
        // Right-click anywhere on the message block = the reader toolbar's verbs
        // (parity with the list's row menu). Message-scoped where the toolbar is
        // (archive/trash/move THIS message); snooze/remind are thread-level by
        // design — a return ticket for the conversation. The sender-name menu
        // (search include/exclude) stays its own, more specific target.
        .contextMenu {
            if message.isDraft {
                // Unsent draft — the surface collapses to the draft verbs
                // (mirrors the reader toolbar): resume it, or discard it.
                // Triage verbs (flag/snooze/archive/spam/trash) are meaningless
                // or misleading on unsent mail; trash folds into Discard, which
                // also cleans up the server copy.
                Button {
                    if let windowID = state.editDraft(message) {
                        openWindow(id: "compose", value: windowID)
                    }
                } label: {
                    Label("Edit Draft", systemImage: "square.and.pencil")
                }
                Divider()
                Button(role: .destructive) { confirmingDraftDiscard = true } label: {
                    Label("Discard Draft…", systemImage: "trash")
                }
            } else {
                Button { state.reply(to: message, all: false) } label: {
                    Label("Reply", systemImage: "arrowshape.turn.up.left")
                }
                Button { state.reply(to: message, all: true) } label: {
                    Label("Reply All", systemImage: "arrowshape.turn.up.left.2")
                }
                Button { state.forward(message) } label: {
                    Label("Forward", systemImage: "arrowshape.turn.up.right")
                }
                Divider()
                Button { state.setFlag(!message.isFlagged, messageID: message.id) } label: {
                    Label(message.isFlagged ? "Unflag" : "Flag",
                          systemImage: message.isFlagged ? "star.slash" : "star")
                }
                Button { state.setUnread(!message.isUnread, messageID: message.id) } label: {
                    Label(message.isUnread ? "Mark as Read" : "Mark as Unread",
                          systemImage: message.isUnread ? "envelope.open" : "envelope.badge")
                }
                // Export THIS message as a raw .eml (a copy of its maildir file).
                Button { state.exportMessage(message) } label: {
                    Label("Save As…", systemImage: "square.and.arrow.down")
                }
                // Headers, body, MIME structure exactly as stored — see RawSourceView.
                Button {
                    openWindow(id: "raw-source", value: RawSourceRequest(messageID: message.id, subject: message.subject))
                } label: {
                    Label("View Raw Source", systemImage: "doc.plaintext")
                }
                Divider()
                Menu {
                    SnoozeMenuItems { date in
                        state.snoozeThread(messageID: message.id, until: date,
                                           subject: message.subject, sender: message.from.display)
                    } custom: {
                        state.customSnoozeRequest = CustomSnoozeRequest(kind: .snooze) { [weak state] date in
                            state?.snoozeThread(messageID: message.id, until: date,
                                                subject: message.subject, sender: message.from.display)
                        }
                    }
                } label: {
                    Label("Snooze", systemImage: "clock")
                }
                Menu {
                    SnoozeMenuItems { date in
                        state.remindThread(messageID: message.id, at: date,
                                           subject: message.subject, sender: message.from.display)
                    } custom: {
                        state.customSnoozeRequest = CustomSnoozeRequest(kind: .reminder) { [weak state] date in
                            state?.remindThread(messageID: message.id, at: date,
                                                subject: message.subject, sender: message.from.display)
                        }
                    }
                } label: {
                    Label("Remind Me", systemImage: "bell")
                }
                Divider()
                Button { state.archive(messageID: message.id) } label: {
                    Label("Archive", systemImage: "archivebox")
                }
                Menu {
                    MoveToFolderItems(state: state) { folder in
                        state.move(messageID: message.id, to: folder)
                    }
                } label: {
                    Label("Move to Folder", systemImage: "folder")
                }
                Button { state.markSpam(messageID: message.id) } label: {
                    Label("Mark as Spam", systemImage: "xmark.bin")
                }
                Button(role: .destructive) { state.trash(messageID: message.id) } label: {
                    Label("Trash", systemImage: "trash")
                }
            }
        }
        // Discard is destructive → always confirm. The dialog lives on this
        // block's own node (one alert-family modifier per node — macOS drops
        // extras silently).
        .confirmationDialog("Discard this draft?",
                            isPresented: $confirmingDraftDiscard,
                            titleVisibility: .visible) {
            Button("Discard Draft", role: .destructive) { state.discardDraftMessage(message) }
            Button("Keep Draft", role: .cancel) {}
        } message: {
            Text("The draft will be deleted from the Drafts folder. This can't be undone.")
        }
        // A little breathing room between messages. It's outside the highlight (so the
        // selection stays tight) and inside the block (so the rail spans it and the
        // timeline line stays continuous).
        .padding(.bottom, isLast ? 0 : 14)
    }

    private var header: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(message.from.display)
                .font(.system(size: 14, weight: message.isUnread ? .bold : .semibold))
                .foregroundStyle(.primary)
                .lineLimit(1)
                // Include/exclude affordance — right-click the sender to turn them
                // (or their domain) into a search chip, Datadog-style.
                .contextMenu {
                    let addr = message.from.address
                    let domain = addr.split(separator: "@").last.map(String.init) ?? addr
                    Button { state.addSearchChip(field: "from", value: addr) } label: {
                        Label("Mail from \(addr)", systemImage: "person.crop.circle.badge.checkmark")
                    }
                    Button { state.addSearchChip(field: "from", value: addr, negated: true) } label: {
                        Label("Exclude \(addr)", systemImage: "person.crop.circle.badge.minus")
                    }
                    Divider()
                    Button { state.addSearchChip(field: "from", value: "*" + domain) } label: {
                        Label("Mail from @\(domain)", systemImage: "at.circle")
                    }
                    Button { state.addSearchChip(field: "from", value: "*" + domain, negated: true) } label: {
                        Label("Exclude @\(domain)", systemImage: "at.circle.fill")
                    }
                    // Screening correction loop: the user's verdict beats the
                    // header heuristics (self-hosted services read as people;
                    // see SenderOverrideStore). Checkmarks show the active
                    // override; switching one on replaces the other.
                    Divider()
                    Toggle(isOn: Binding(
                        get: { state.senderOverrides.verdict(for: addr) == .automated },
                        set: { on in state.setSenderOverride(on ? .automated : nil, for: addr) })) {
                        Label("Treat Sender as Automated", systemImage: "gearshape.2")
                    }
                    Toggle(isOn: Binding(
                        get: { state.senderOverrides.verdict(for: addr) == .person },
                        set: { on in state.setSenderOverride(on ? .person : nil, for: addr) })) {
                        Label("Treat Sender as a Person", systemImage: "person.fill.checkmark")
                    }
                }
            if !recipients.isEmpty {
                Text(recipients)
                    .font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
            if message.isDraft {
                // A draft must never impersonate sent mail — an unbadged stale
                // draft in the timeline reads as "my email lost a paragraph".
                Text("Draft")
                    .font(.system(size: 9, weight: .semibold))
                    .padding(.horizontal, 5).padding(.vertical, 1)
                    .background(Capsule().fill(Color.orange.opacity(0.18)))
                    .foregroundStyle(.orange)
            }
            if message.isFlagged {
                Image(systemName: "star.fill").font(.caption2).foregroundStyle(Theme.flag)
            }
            Spacer(minLength: 8)
            Text(ReaderView.dateString(message.date))
                .font(.caption).foregroundStyle(.secondary)
        }
    }
}
