import SwiftUI

/// The reader toolbar's labeled **"More"** menu content (#29 split out of
/// `ReaderView`). Built inside `MoreActionsChip`'s `Menu`, so — like
/// `MoveToFolderItems` — it takes `state` explicitly rather than from the
/// environment. Rebuilt whenever the toolbar body runs (it carries a
/// closure), exactly as the old `@ViewBuilder` function was.
struct ReaderMoreMenuContent: View {
    let state: AppState
    let message: ParsedMessage
    let focused: Bool
    let includeFrequent: Bool
    let isWindow: Bool
    let translator: MessageTranslationEngine
    @Binding var flagged: Bool
    @Binding var unread: Bool
    @Binding var flagPop: Int
    let onAdvance: () -> Void

    var body: some View {
        moreMenuContent(message, focused: focused, includeFrequent: includeFrequent)
    }

    /// The reader toolbar's labeled **"More"** menu (0.0.76 decluttering pass
    /// — a design review of 0.0.75's toolbar found "the long sequence of
    /// small icons on the right… much harder to scan" than Reply/Reply All/
    /// Forward). Everything that ISN'T a top-frequency verb — open in new
    /// window, translate, snooze/remind, move, labels, change flock, save as
    /// .eml, view raw source, print, unsubscribe, report abuse — lives here
    /// instead of its own toolbar icon, built from the `MessageActions`
    /// oracle so labels/availability never drift from the right-click menu's
    /// (`MessageMenuItems`, the same shape at message-block zoom). Every
    /// shortcut these carry (⌘P, ⇧⌘S) fires from the global `.commands` menu,
    /// not this button, so folding the action in here never breaks it.
    ///
    /// `includeFrequent` additionally folds the visible flag/read/archive/
    /// trash/spam cluster in here too — the narrow reader column
    /// (`ReaderColumnLayout.isOverflow`) has no room to show them separately,
    /// so this ONE menu becomes the toolbar's entire action surface there.
    @ViewBuilder private func moreMenuContent(_ m: ParsedMessage, focused: Bool,
                                              includeFrequent: Bool) -> some View {
        let inSpam = state.isSpamContext(state.sidebarSelection)
        if !isWindow {
            Button(MessageActions.readerLabel(.openInWindow)) {
                state.openMessageWindow?(MessageWindowRequest(messageID: m.id, solo: focused))
            }
            Divider()
        }
        if includeFrequent {
            let actions = state.messageActions(for: m)
            Button(actions.flagToggle.label) {
                flagged.toggle(); if flagged { flagPop += 1 }
                state.setFlag(flagged, messageID: m.id)
            }
            Button(actions.readToggle.label) {
                unread.toggle(); state.setUnread(unread, messageID: m.id)
            }
        }
        // Translate the open message through the translate-assigned engine;
        // results are stored per (message, language) in assist.sqlite, so a
        // revisit shows the same translation with no new call. The band
        // above the conversation displays it.
        if state.llm.isTranslateConfigured {
            Menu("Translate") {
                ForEach(ComposeAssistEngine.translationLanguages, id: \.self) { language in
                    Button(language) { translator.translate(m, into: language, config: state.llm) }
                }
            }
        }
        // Snooze / Remind Me — always thread-level (a return ticket for the
        // conversation); the system banner brings it back. Same two-item
        // shape as the right-click menu (MessageMenuItems), not the single
        // combined "Snooze or Remind" the old icon-cluster pulldown used.
        Menu("Snooze") {
            SnoozeMenuItems { date in
                state.snoozeThread(messageID: m.id, until: date,
                                   subject: m.subject, sender: m.from.display)
                onAdvance()
            } custom: {
                state.customSnoozeRequest = CustomSnoozeRequest(kind: .snooze) { [weak state] date in
                    state?.snoozeThread(messageID: m.id, until: date,
                                        subject: m.subject, sender: m.from.display)
                }
            }
        }
        Menu("Remind Me") {
            SnoozeMenuItems { date in
                state.remindThread(messageID: m.id, at: date,
                                   subject: m.subject, sender: m.from.display)
            } custom: {
                state.customSnoozeRequest = CustomSnoozeRequest(kind: .reminder) { [weak state] date in
                    state?.remindThread(messageID: m.id, at: date,
                                        subject: m.subject, sender: m.from.display)
                }
            }
        }
        // Move to a folder — whole thread (conversation) or just the focused
        // message, mirroring archive/trash. Leaves the current view afterward.
        Menu(MessageActions.readerLabel(.moveToFolder)) {
            MoveToFolderItems(state: state) { folder in
                if focused { state.move(messageID: m.id, to: folder) }
                else { state.moveThread(messageID: m.id, to: folder) }
                onAdvance()
            }
        }
        // The reader is where REMOVAL lives: it holds the real message, so
        // its files can answer the last-copy question the list can't.
        // Labelling never advances past the message — the mail didn't go
        // anywhere, and jumping away would misreport what just happened.
        let labelActions = state.messageActions(for: m)
        if labelActions.showsAddToFolder {
            Menu(MessageActions.readerLabel(.addToFolder)) {
                AddToFolderItems(state: state,
                           accountMaildirs: MessageFolders.locations(files: m.filenames).map(\.accountMaildir),
                           current: Set(labelActions.currentFolders)) { folder in
                    if focused { state.addToFolder(messageID: m.id, folder: folder) }
                    else { state.addToFolderForThread(messageID: m.id, folder: folder) }
                } onRemove: { folder in
                    if focused { state.removeFromFolder(messageID: m.id, folder: folder) }
                    else { state.removeFromFolderForThread(messageID: m.id, folder: folder) }
                }
            }
        }
        // Change Flock — correct the assistant's mail-kind for this message; the
        // nested "Always File … Here" pins the sender. Assistant-only.
        let flockActions = state.messageActions(for: m)
        if flockActions.showsChangeFlock {
            Menu("Change Flock") {
                ChangeFlockItems(current: flockActions.currentKind, senderLabel: m.from.address) { kind, remember in
                    state.setMessageKind(messageID: m.id, kind: kind,
                                         sender: remember ? m.from.address : nil, remember: remember)
                }
            }
        }
        Divider()
        // Inspection verbs (0.0.76: pulled in from the toolbar's right-click
        // sibling, MessageMenuItems, for discoverability without a dedicated
        // icon) — each already has its own global shortcut (⇧⌘S, ⌘P), which
        // fires independently of this menu ever being opened.
        Button("Save As…") { state.exportMessage(m) }
        Button("View Raw Source") {
            state.openRawSourceWindow?(RawSourceRequest(messageID: m.id, subject: m.subject))
        }
        Button("Print…") { MessagePrinter.printCurrentMessage() }
        if includeFrequent {
            Divider()
            Button(MessageActions.readerLabel(.archive)) {
                if focused { state.archive(messageID: m.id) } else { state.archiveThread(messageID: m.id) }
                onAdvance()
            }
            // isFallen never reaches here — the toolbar branches to
            // `fallenOverflowMenu` before this function is ever called.
            if state.messageActions(for: m).isTrashed {
                Button("Restore to Inbox") {
                    state.restore(messageID: m.id)
                    onAdvance()
                }
            } else {
                Button(MessageActions.readerLabel(.trash)) {
                    if focused { state.trash(messageID: m.id) } else { state.trashThread(messageID: m.id) }
                    onAdvance()
                }
            }
            Button(inSpam ? "Not Spam" : "Mark as Spam") {
                if inSpam { state.markNotSpam(messageID: m.id) } else { state.markSpam(messageID: m.id) }
                onAdvance()
            }
        }
        // Same oracle-driven Unsubscribe/Report as the right-click menu —
        // resolved when the menu opens (menu content builds lazily).
        let actions = state.messageActions(for: m)
        if actions.showsUnsubscribe, let sub = state.knownSubscription(for: m) {
            Divider()
            Button(actions.unsubscribeAction.label) { state.unsubscribe(sub) }
        }
        if actions.showsReportAbuse {
            if !actions.showsUnsubscribe { Divider() }
            Button(actions.reportAbuseAction.label) { state.reportAbuse(messageID: m.id) }
                .disabled(!actions.reportAbuseEnabled)
        }
    }
}
