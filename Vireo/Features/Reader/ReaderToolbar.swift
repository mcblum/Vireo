import SwiftUI

/// The reader's fixed action toolbar (#29 split out of `ReaderView`): the
/// respond cluster, the file cluster, the labeled More menu and the
/// Inspector toggle. Observes AppState itself — it reads several of its
/// properties (`showAssistantDrawer`, `sidebarSelection`, the message-actions
/// oracle) — and owns only its measured width; everything else is the
/// reader's state, passed in as values and bindings.
struct ReaderToolbar: View {
    @EnvironmentObject var state: AppState
    /// The toolbar's target (`ReaderView.activeMessage`); nil before the
    /// first load lands — the cluster then renders disabled.
    let message: ParsedMessage?
    let isWindow: Bool
    /// One message (a collapsed focus or an in-thread selection) vs the
    /// whole thread — `ReaderView.actsOnSingleMessage`.
    let actsOnSingleMessage: Bool
    /// What Reply/Forward quote — resolved at tap time, like the original
    /// computed property (`ReaderView.replyTarget`).
    let replyTarget: () -> ParsedMessage?
    /// The reader's translator — the More menu's Translate items drive it.
    let translator: MessageTranslationEngine
    @Binding var flagged: Bool
    @Binding var unread: Bool
    @Binding var flagPop: Int
    @Binding var draftToDiscard: ParsedMessage?
    @Binding var deleteForeverTarget: [String]?
    let onEditDraft: (ParsedMessage) -> Void
    /// `ReaderView.advancePastCurrent` — triage flows to the next message.
    let onAdvance: () -> Void

    var body: some View {
        toolbar(message)
    }

    /// Fixed action toolbar: Reply / Reply All / Forward (the "respond" group)
    /// and Flag / Read-Unread / Archive / Trash / Spam (the "file" group,
    /// STYLEGUIDE's top-frequency verbs — `ShortcutCatalog` ▸ Triage) sit
    /// close together on the left; the labeled **More** menu (occasional
    /// actions) and the Inspector toggle sit at the trailing edge (0.0.76
    /// decluttering pass). Stays mounted across message switches (it sits
    /// above the veil), so its layout never re-flows — only the button state
    /// updates. Takes an optional message so it can render (disabled) before
    /// the first load lands.
    /// Toolbar folding rides the READER COLUMN's measured width (the toolbar
    /// lays out at the true pane width, above the squeeze scroller — never
    /// the window), through the pure thresholds in `ReaderColumnLayout`
    /// (ListColumnLayout's pattern; tests pin the stages + no-dead-zone
    /// arithmetic). Stage 1 (compact): the labeled Reply / Reply All /
    /// Forward buttons and the Load Images pill go icon-only with .help.
    /// Stage 2 (overflow): the file cluster folds into the SAME More menu
    /// (`moreMenuContent`'s `includeFrequent`) rather than a second "…".
    /// Everything label-bearing is `.fixedSize()` — the toolbar folds
    /// earlier rather than EVER wrapping a button onto two lines or
    /// truncating a label (field screenshot, 2026-07-19).
    @State private var toolbarWidth: CGFloat = .infinity
    private var compactActions: Bool { ReaderColumnLayout.isCompact(width: toolbarWidth) }
    private var overflowActions: Bool { ReaderColumnLayout.isOverflow(width: toolbarWidth) }

    /// One reader action: full label when there's room, icon-only when the
    /// column is narrow. The tooltip always names the action. `.fixedSize()`
    /// so a mis-fitting label clips at the pane edge instead of wrapping —
    /// the thresholds are sized so that never actually renders.
    private func actionButton(_ title: String, systemImage: String,
                              action: @escaping () -> Void) -> some View {
        HoverChipButton(title: title, systemImage: systemImage,
                        iconOnly: compactActions, action: action)
    }

    private func toolbar(_ m: ParsedMessage?) -> some View {
        HStack(spacing: 14) {
            if let m, m.isDraft {
                // The displayed message is an UNSENT draft — its action surface
                // collapses to Edit / Open in New Window / Discard. Edit is the
                // primary action (the Load Images pattern).
                Button { onEditDraft(m) } label: {
                    Label("Edit Draft", systemImage: "square.and.pencil")
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .tint(Theme.accent)
                .font(.callout)
                .fixedSize()   // labels never wrap/truncate (toolbar rule)
                // Discard = the composer's discard semantics (server copy +
                // local files + any live compose session), always behind the
                // reader's shared confirmation (see the DraftDiscardConfirm
                // modifier on the body).
                Button { draftToDiscard = m } label: {
                    Label("Discard Draft", systemImage: "trash")
                }
                .buttonStyle(.borderless)
                .font(.callout)
                .tint(.red)
                .fixedSize()   // labels never wrap/truncate (toolbar rule)
            } else if m.map({ state.messageActions(for: $0).showsReplyCluster }) ?? true {
                // Fallen suppresses Reply/Reply All/Forward too (owner ruling
                // 2026-07-23, strict reading) — `showsReplyCluster` is the one
                // seam that flips both this and every other surface back on.
                // `m == nil` (nothing loaded yet) still shows the cluster, disabled.
                Group {
                    actionButton("Reply", systemImage: "arrowshape.turn.up.left") {
                        if let m = replyTarget() { state.reply(to: m, all: false) }
                    }
                    actionButton("Reply All", systemImage: "arrowshape.turn.up.left.2") {
                        if let m = replyTarget() { state.reply(to: m, all: true) }
                    }
                    actionButton("Forward", systemImage: "arrowshape.turn.up.right") {
                        if let m = replyTarget() { state.forward(m) }
                    }
                }
                .font(.callout)
                .disabled(m == nil)   // action buttons need a message; the Assistant toggle below doesn't
            }
            // Respond (Reply/Reply All/Forward, above) and File (flag/unread/
            // archive/trash/spam, right below) sit close together as ONE
            // primary-action cluster (0.0.76 decluttering pass: a design
            // review of 0.0.75 found "the long sequence of small icons on the
            // right… much harder to scan" than Reply/Reply All/Forward) — the
            // small gap between them is just this HStack's own 14pt spacing,
            // not a Spacer. Occasional actions (open in window, translate,
            // snooze, move, labels, save as, view source, print, unsubscribe,
            // report) live in the labeled More menu instead of a cluster icon
            // each. Drafts keep their two named buttons above (they fit; no
            // file/More cluster for a draft).
            if let m, !m.isDraft {
                let actions = state.messageActions(for: m)
                // The pure partitioning rule (ReaderToolbarPartitionTests
                // pins it) decides what shows where — the view just follows.
                switch ReaderToolbarPartition.decide(isDraft: false, isFallen: actions.isFallen,
                                                     columnWidth: toolbarWidth) {
                case .draftOnly:
                    EmptyView()   // unreachable here (guarded by !m.isDraft above)
                case .fallen(let overflowed):
                    if overflowed {
                        fallenOverflowMenu(m)
                    } else {
                        if !isWindow {
                            // Acting-message semantics, like every other toolbar
                            // verb: a selected conversation block (or collapsed
                            // sub-message focus) opens THAT message solo;
                            // otherwise the whole thread.
                            TriageButton(side: Theme.headerControlHeight, systemName: "macwindow.on.rectangle",
                                         help: MessageActions.readerLabel(.openInWindow)) {
                                state.openMessageWindow?(MessageWindowRequest(messageID: m.id, solo: actsOnSingleMessage))
                            }
                        }
                        triageBar(m)
                    }
                case .standard(let fileClusterVisible):
                    // NARROW pane: the file cluster folds into the SAME labeled
                    // More menu (which then also carries open-in-window, flag,
                    // and read/unread) rather than a second "…" — one
                    // occasional-actions destination, not two.
                    if fileClusterVisible { triageBar(m) }
                    moreActionsMenu(m, focused: actsOnSingleMessage, includeFrequent: !fileClusterVisible)
                }
            }
            Spacer()
            // Load Images moved OUT of this bar and next to the Reader/Original
            // picker (owner ruling 2026-07-29): the three controls all govern
            // how the message is rendered, and the triage bar was crowded.
            // Assistant/inspector toggle — pops the right-side drawer. Shown regardless of
            // whether the AI assistant is enabled, because the drawer also hosts Logs and
            // the assistant setup (the AI tabs prompt you to enable it). Hidden only in the
            // standalone message window (which has no inspector).
            if !isWindow {
                TriageButton(side: Theme.headerControlHeight, systemName: "sidebar.right", help: "Inspector",
                             active: state.showAssistantDrawer) {
                    state.showAssistantDrawer.toggle()
                }
                .padding(.leading, 4)
            }
        }
        .padding(.horizontal, Theme.gutter)
        .frame(height: Theme.toolbarHeight)
        // Width feed for the compact-action switch (see compactActions).
        .background(GeometryReader { g in
            Color.clear.onChange(of: g.size.width, initial: true) { _, w in
                if abs(w - toolbarWidth) > 0.5 { toolbarWidth = w }
            }
        })
    }

    /// Fallen mail's overflow menu (narrow reader column, `overflowActions`):
    /// the same 3 verbs `triageBar`'s fallen branch shows as icons, folded
    /// into one "…" pulldown so the toolbar still fits the pane's 380pt
    /// floor. "Open in New Window" stays — reading isn't an action that
    /// assumes a live server copy. Unlike the standard path below, Fallen
    /// mail's action surface is already minimal (`MessageActions.showsTriage`
    /// collapses it to Restore/Delete Forever), so it keeps its own small
    /// icon-only menu rather than folding into the labeled More menu.
    @ViewBuilder private func fallenOverflowMenu(_ m: ParsedMessage) -> some View {
        let focused = actsOnSingleMessage
        let actions = state.messageActions(for: m)
        TriageMenu(systemName: "ellipsis.circle", help: "More actions",
                   side: Theme.headerControlHeight) {
            if !isWindow {
                Button(MessageActions.readerLabel(.openInWindow)) {
                    state.openMessageWindow?(MessageWindowRequest(messageID: m.id, solo: focused))
                }
                Divider()
            }
            Button(actions.restoreFallenLabel) {
                state.restoreFromFallen(messageID: m.id)
                onAdvance()
            }
            Button(actions.restoreOriginalLabel) {
                state.restoreFromFallenToOriginal(messageID: m.id)
                onAdvance()
            }
            Button(actions.deleteForeverLabel, role: .destructive) {
                deleteForeverTarget = [m.id]
            }
        }
    }

    /// The toolbar's labeled "More" pulldown — `MoreActionsChip` wraps
    /// `ReaderMoreMenuContent` in the hover-chip contract (STYLEGUIDE Rule #0).
    private func moreActionsMenu(_ m: ParsedMessage, focused: Bool, includeFrequent: Bool) -> some View {
        MoreActionsChip(iconOnly: compactActions) {
            ReaderMoreMenuContent(state: state, message: m, focused: focused,
                                  includeFrequent: includeFrequent, isWindow: isWindow,
                                  translator: translator,
                                  flagged: $flagged, unread: $unread, flagPop: $flagPop,
                                  onAdvance: onAdvance)
        }
    }

    @ViewBuilder private func triageBar(_ m: ParsedMessage) -> some View {
        let focused = actsOnSingleMessage   // one message (collapsed focus or in-thread selection) vs whole thread
        let actions = state.messageActions(for: m)
        if actions.isFallen {
            // Fallen collapses the ENTIRE cluster to Restore/Delete
            // Forever (owner ruling 2026-07-23) — see `MessageActions
            // .showsTriage`. Always message-scoped, like the trash/restore
            // slot below: you restore/delete the copy you're looking at.
            HStack(spacing: 2) {
                TriageButton(side: Theme.headerControlHeight, systemName: "arrow.uturn.backward", help: actions.restoreFallenLabel) {
                    state.restoreFromFallen(messageID: m.id)
                    onAdvance()
                }
                TriageButton(side: Theme.headerControlHeight, systemName: "folder", help: actions.restoreOriginalLabel) {
                    state.restoreFromFallenToOriginal(messageID: m.id)
                    onAdvance()
                }
                TriageButton(side: Theme.headerControlHeight, systemName: "trash.slash", help: actions.deleteForeverLabel) {
                    deleteForeverTarget = [m.id]
                }
            }
        } else {
            triageBarStandard(m, focused: focused)
        }
    }

    /// The always-visible "file" cluster (0.0.76 decluttering pass): just the
    /// top-frequency verbs — the single-key, no-modifier triage shortcuts
    /// (`ShortcutCatalog` ▸ Triage: E/#/!/S/U) — grouped a small gap after the
    /// Reply / Reply All / Forward "respond" cluster. Everything else
    /// (translate, snooze/remind, move, labels, change flock…) moved into the
    /// labeled `moreMenuContent` — STYLEGUIDE ▸ Button taxonomy.
    private func triageBarStandard(_ m: ParsedMessage, focused: Bool) -> some View {
        HStack(spacing: 2) {
            // `pop` increments only in the gesture closures (here + the More
            // menu) and only when flagging ON — the selection-change reseeds of
            // `flagged` can never replay it (STYLEGUIDE ▸ Motion).
            TriageButton(side: Theme.headerControlHeight, systemName: flagged ? "star.fill" : "star",
                         help: flagged ? "Unflag" : "Flag", active: flagged, activeTint: Theme.flag,
                         pop: flagPop) {
                flagged.toggle(); if flagged { flagPop += 1 }
                state.setFlag(flagged, messageID: m.id)
            }
            // Icon + label preview the resulting state: read shows a closed envelope
            // ("Mark as Unread"); unread shows an open one ("Mark as Read").
            TriageButton(side: Theme.headerControlHeight, systemName: unread ? "envelope.open" : "envelope",
                         help: unread ? "Mark as Read" : "Mark as Unread") {
                unread.toggle(); state.setUnread(unread, messageID: m.id)
            }
            // Conversation view → act on the whole thread; a focused sub-message →
            // act on just that message.
            TriageButton(side: Theme.headerControlHeight, systemName: "archivebox",
                         help: focused ? "Archive" : "Archive (e)") {
                if focused { state.archive(messageID: m.id) } else { state.archiveThread(messageID: m.id) }
                onAdvance()
            }
            // Already in Trash (the message's own state OR a Trash-folder view —
            // the oracle folds both) → the trash slot becomes Restore (un-delete).
            // Always message-scoped: you restore the copy you're looking at.
            // isFallen never reaches here — `triageBar` branches to its own
            // collapsed bar before this function is ever called.
            if state.messageActions(for: m).isTrashed {
                TriageButton(side: Theme.headerControlHeight, systemName: "arrow.uturn.backward", help: "Restore to Inbox") {
                    state.restore(messageID: m.id)
                    onAdvance()
                }
            } else {
                TriageButton(side: Theme.headerControlHeight, systemName: "trash",
                             help: focused ? "Trash" : "Trash (#)") {
                    if focused { state.trash(messageID: m.id) } else { state.trashThread(messageID: m.id) }
                    onAdvance()
                }
            }
            // Spam: in the Spam view this rescues (Not Spam); elsewhere it files to spam.
            let inSpam = state.isSpamContext(state.sidebarSelection)
            TriageButton(side: Theme.headerControlHeight, systemName: inSpam ? "checkmark.shield" : "xmark.bin",
                         help: inSpam ? "Not spam" : "Mark as spam") {
                if inSpam { state.markNotSpam(messageID: m.id) } else { state.markSpam(messageID: m.id) }
                onAdvance()
            }
        }
    }
}
