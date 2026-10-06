import SwiftUI

/// A request to scroll one message's block into view — a jump from the
/// message list's expanded child rows (2026-10-02). Each request carries its
/// own token, so jumping to the same message twice scrolls twice.
struct ConversationReveal: Equatable {
    let messageID: String
    let token = UUID()
}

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
    /// Scroll this message's block to the top of the pane (nil = no jump).
    var reveal: ConversationReveal? = nil
    @State private var currentRevealToken: UUID?
    let mode: ReaderView.Mode
    let loadRemote: Bool
    let readerCSS: String?
    /// True when this conversation is the MAIN reader's — its blocks register
    /// as ⌘F find targets and it wires the find model's scroll-to-reveal.
    /// False in standalone message windows (⌘F drives the main window's
    /// reader; a window registering would clobber the main reader's search).
    let findHost: Bool
    /// Body HTML for one message (ReaderView owns quote-stripping / mode —
    /// and the translation text swap, which happens inside this closure).
    let htmlFor: (ParsedMessage) -> String
    /// Right-click reply/triage actions for one message.
    let actionsFor: (ParsedMessage) -> MailContextActions
    /// The block's translation strip ("Translated to X — Show original"),
    /// nil for untouched messages. See MessageTranslation.swift.
    let translationFor: (ParsedMessage) -> TranslationStrip.Model?

    private var ordered: [ParsedMessage] { messages.reversed() }   // newest first

    var body: some View {
        ScrollViewReader { proxy in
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
                            translation: translationFor(m),
                            // ⌘P prints the active message: the in-thread selection,
                            // else the newest (the same message the toolbar acts on).
                            isPrintTarget: m.id == (selected ?? ordered.first?.id),
                            // ⌘F searches EVERY rendered block (owner ruling
                            // 2026-07-19: find spans the whole thread), ordered
                            // by position. This VStack renders eagerly, so the
                            // count covers the full thread; if it ever goes
                            // lazy, only rendered blocks would register (and
                            // the counter would honestly shrink to match).
                            findIndex: findHost ? i : nil,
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
            .onAppear { installFindRevealHook(proxy); scrollToReveal(proxy) }
            .onChange(of: ordered.map(\.id)) { installFindRevealHook(proxy) }
            .onChange(of: reveal) { scrollToReveal(proxy) }
            .onDisappear { if findHost { state.readerFind.revealBlock = nil } }
        }
    }

    /// Wires ⌘F's scroll-to-reveal: stepping lands on a match in block N and
    /// the find model calls back with N plus the match's vertical fraction
    /// within that block; anchoring the SAME UnitPoint on both sides puts
    /// that fraction of the block at that fraction of the viewport — so the
    /// active match itself (not just its block's top edge) lands on-screen,
    /// even inside a block taller than the pane. Setting the closure doesn't
    /// publish (it's not `@Published`), so find churn never re-renders the
    /// conversation. Reinstalled whenever the thread's membership changes
    /// (a sync splice) so the captured id order never goes stale.
    private func installFindRevealHook(_ proxy: ScrollViewProxy) {
        guard findHost else { return }
        let ids = ordered.map(\.id)
        state.readerFind.revealBlock = { block, fraction in
            guard ids.indices.contains(block) else { return }
            withAnimation(.easeInOut(duration: 0.2)) {
                proxy.scrollTo(ids[block], anchor: UnitPoint(x: 0.5, y: fraction))
            }
        }
    }

    /// Bring the requested block to the top. Blocks above it size their web
    /// views asynchronously after first layout, which can push the target down
    /// again — so the scroll is re-applied once those heights have had a beat
    /// to settle (only while the same request is still current).
    private func scrollToReveal(_ proxy: ScrollViewProxy) {
        guard let reveal, ordered.contains(where: { $0.id == reveal.messageID }) else { return }
        currentRevealToken = reveal.token
        proxy.scrollTo(reveal.messageID, anchor: .top)
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.revealSettleDelay) {
            // @State reads through to live storage — a newer jump wins.
            guard currentRevealToken == reveal.token else { return }
            proxy.scrollTo(reveal.messageID, anchor: .top)
        }
    }
    /// Long enough for the blocks above to finish their first self-size.
    private static let revealSettleDelay: TimeInterval = 0.35

    private func recipientLine(for m: ParsedMessage) -> String {
        Self.recipientLine(to: m.to, cc: m.cc,
                           mine: Set(state.accounts.map { $0.address.lowercased() }))
    }

    /// "to you", "to you, Katy", "to Katy + 3" — helps tell apart who each message went to.
    /// Copied people follow in the same shape ("to Luan · cc Aaron + 17"): a
    /// reply-all to one person with a crowd on Cc read as "to Luan", a
    /// private reply it was not.
    /// Pure seam for tests; `mine` is the accounts' own addresses, lowercased.
    nonisolated static func recipientLine(to: [EmailAddress], cc: [EmailAddress], mine: Set<String>) -> String {
        func part(_ prefix: String, _ people: [EmailAddress]) -> String? {
            let labels = people.map { addr -> String in
                if mine.contains(addr.address.lowercased()) { return "you" }
                return addr.display.split(separator: " ").first.map(String.init) ?? addr.display
            }
            guard !labels.isEmpty else { return nil }
            if labels.count <= 2 { return "\(prefix) " + labels.joined(separator: ", ") }
            return "\(prefix) " + labels[0] + " + \(labels.count - 1)"
        }
        return [part("to", to), part("cc", cc)].compactMap { $0 }.joined(separator: " · ")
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
    /// "Translated to X — Show original" strip, nil for untouched messages.
    let translation: TranslationStrip.Model?
    let isPrintTarget: Bool
    /// This block's ⌘F registration position (0 = top); nil in windows that
    /// never host find. See ConversationView.findHost / ReaderFindModel.
    let findIndex: Int?
    let onSelect: () -> Void

    @State private var bodyHeight: CGFloat = 24
    @State private var didSizeBody = false
    @State private var hovering = false
    // "Discard Draft…" pending confirmation (destructive → always confirm).
    @State private var draftToDiscard: ParsedMessage?
    // "Delete Forever…" pending confirmation (Fallen's escape hatch).
    @State private var deleteForeverTarget: [String]?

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
            if let translation { TranslationStrip(model: translation) }
            MailWebView(html: html,
                        readerCSS: mode == .reader ? readerCSS : nil,
                        themeVars: mode == .reader
                            ? Theme.cssVariables(for: colorScheme, textSize: TextSize.from(textSizeRaw)) : [:],
                        prefersDark: mode == .reader && colorScheme == .dark,
                        allowRemote: loadRemote,
                        inlineImages: message.inlineImageResources,
                        onExternalLink: { state.handleUnsubscribeClick($0, in: message) },
                        onOpenEmbedded: { partID in
                            let subject = message.embeddedMessages
                                .first(where: { $0.partID == partID })?.subject ?? ""
                            openWindow(id: "embedded-message",
                                       value: EmbeddedMessageWindowRequest(
                                           parentMessageID: message.id,
                                           source: .rfc822Part(partID), subject: subject))
                        },
                        onOpenForwardCard: { index in
                            openWindow(id: "embedded-message",
                                       value: EmbeddedMessageWindowRequest(
                                           parentMessageID: message.id,
                                           source: .inlineCard(index),
                                           subject: message.subject))
                        },
                        onHeight: { h in
                            let new = max(h, 16)
                            // First measurement sizes the block in place (no
                            // grow-from-placeholder jank); later changes — a
                            // quote chip toggling, late images — animate.
                            if didSizeBody { withAnimation(.easeOut(duration: 0.18)) { bodyHeight = new } }
                            else { bodyHeight = new; didSizeBody = true }
                        },
                        compact: true,
                        contextActions: contextActions,
                        printTarget: isPrintTarget,
                        findIndex: findIndex)
                .frame(height: bodyHeight)
        }
        .padding(.vertical, 8)
        .padding(.horizontal, 10)
        .frame(maxWidth: .infinity, alignment: .leading)
        // Hover gets a faint wash; selection is just a thin brand outline (no fill),
        // so the body text keeps its exact position whether or not it's selected.
        .background(
            RoundedRectangle(cornerRadius: Theme.cardRadius)
                .fill(hovering && !selected ? Color.black.opacity(0.035) : Color.clear)
        )
        .overlay(
            RoundedRectangle(cornerRadius: Theme.cardRadius)
                .strokeBorder(selected ? Theme.accent : Color.clear, lineWidth: 1.5)
        )
        .contentShape(Rectangle())
        .onTapGesture { onSelect() }
        .onHover { hovering = $0 }
        // Right-click anywhere on the message block = the shared message-scoped
        // menu (parity with the list's sub-rows — see MessageMenuItems for the
        // verb set and the draft collapse). The sender-name menu (search
        // include/exclude) stays its own, more specific target.
        .contextMenu {
            MessageMenuItems(state: state, openWindow: openWindow, message: message,
                             onDiscardDraft: { draftToDiscard = message },
                             onDeleteForever: { deleteForeverTarget = [message.id] })
        }
        // Discard is destructive → always confirm. The dialog lives on this
        // block's own node (one alert-family modifier per node — macOS drops
        // extras silently).
        .modifier(DraftDiscardConfirm(item: $draftToDiscard,
                                      discard: { state.discardDraftMessage($0) }))
        .modifier(FallenDeleteForeverConfirm(item: $deleteForeverTarget, count: { $0.count },
                                                deleteForever: { state.deleteForeverFromFallen(messageIDs: $0) }))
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
