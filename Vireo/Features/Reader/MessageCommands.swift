import SwiftUI

/// The Message menu's items — reply/snooze/triage verbs for the current
/// selection; every `.disabled` reads the live selection from the model.
struct MessageMenuCommands: View {
    @ObservedObject var state: AppState
    @ObservedObject var selection: SelectionModel
    // Observed directly — AppState's `composeDraft` forwarder is non-published
    // (see ComposeModel).
    @ObservedObject var compose: ComposeModel
    /// Fallen suppresses every verb below — vault-only mail has no live
    /// server copy for reply/snooze/archive/trash to act on (owner ruling
    /// 2026-07-23). This generic Message menu has never carried a
    /// Trash-aware Restore item either, so Restore/Delete Forever stay
    /// menu/toolbar-only for now — same scope, same precedent.
    private var isFallenContext: Bool { state.sidebarSelection == .fallen }
    var body: some View {
        Button("Reply") { state.replyToSelection(all: false) }
            .keyboardShortcut("r", modifiers: .command)
            .disabled(selection.selectedMessageID == nil || compose.composeDraft != nil || isFallenContext)
        Button("Reply All") { state.replyToSelection(all: true) }
            .keyboardShortcut("r", modifiers: [.command, .shift])
            .disabled(selection.selectedMessageID == nil || compose.composeDraft != nil || isFallenContext)
        // ⇧⌘F belongs to the search bar (focus search), so Forward takes ⌥⌘F;
        // the bare `f` key still works in the list.
        Button("Forward") { state.forwardSelection() }
            .keyboardShortcut("f", modifiers: [.command, .option])
            .disabled(selection.selectedMessageID == nil || compose.composeDraft != nil || isFallenContext)
        Divider()
        // Explicit pairs, not state-reading toggles (the multi-select menu
        // ruling 2026-08-03: a pair can't lie) — the menu bar can't cheaply
        // read the selected thread's live flag/read state.
        Button("Flag") {
            if let id = selection.selectedMessageID { state.setFlaggedThread(true, messageID: id) }
        }
        .keyboardShortcut("l", modifiers: [.command, .shift])
        .disabled(selection.selectedMessageID == nil || isFallenContext)
        Button("Unflag") {
            if let id = selection.selectedMessageID { state.setFlaggedThread(false, messageID: id) }
        }
        .disabled(selection.selectedMessageID == nil || isFallenContext)
        Button("Mark as Read") {
            if let id = selection.selectedMessageID { state.setUnreadThread(false, messageID: id) }
        }
        .keyboardShortcut("u", modifiers: [.command, .shift])
        .disabled(selection.selectedMessageID == nil || isFallenContext)
        Button("Mark as Unread") {
            if let id = selection.selectedMessageID { state.setUnreadThread(true, messageID: id) }
        }
        .disabled(selection.selectedMessageID == nil || isFallenContext)
        Divider()
        // Parity with the row / message context menus — every triage verb
        // reachable from the menu bar, acting on the selected conversation.
        Menu("Snooze") {
            SnoozeMenuItems { date in state.snoozeSelection(until: date) } custom: {
                state.customSnoozeRequest = CustomSnoozeRequest(kind: .snooze) { date in
                    state.snoozeSelection(until: date)
                }
            }
        }
        .disabled(selection.selectedMessageID == nil || isFallenContext)
        Menu("Remind Me") {
            SnoozeMenuItems { date in state.remindSelection(at: date) } custom: {
                state.customSnoozeRequest = CustomSnoozeRequest(kind: .reminder) { date in
                    state.remindSelection(at: date)
                }
            }
        }
        .disabled(selection.selectedMessageID == nil || isFallenContext)
        Divider()
        Button("Archive") {
            if let id = selection.selectedMessageID { state.archiveThread(messageID: id) }
        }
        .disabled(selection.selectedMessageID == nil || isFallenContext)
        Menu("Move to Folder") {
            MoveToFolderItems(state: state) { folder in
                if let id = selection.selectedMessageID { state.moveThread(messageID: id, to: folder) }
            }
        }
        .disabled(selection.selectedMessageID == nil || isFallenContext)
        // Menu-bar parity with the context menus (the 0.0.68 rule). Nothing
        // shows as checked — the menu bar holds only a message id, and
        // resolving its files would mean a notmuch query on every menu open —
        // but both verbs are safe to issue: TriageEngine resolves the
        // per-message reality when the op runs.
        Menu("Add to Folder") {
            AddToFolderItems(state: state,
                       accountMaildirs: [state.accountMaildirInContext].compactMap { $0 }) { folder in
                if let id = selection.selectedMessageID { state.addToFolderForThread(messageID: id, folder: folder) }
            } onRemove: { folder in
                if let id = selection.selectedMessageID { state.removeFromFolderForThread(messageID: id, folder: folder) }
            }
        }
        .disabled(selection.selectedMessageID == nil || isFallenContext)
        // Context flip, not a pair: in a spam view the ONLY meaningful spam
        // verb is rescue (the `MessageActions.spamAction` rule) — and unlike
        // flag/read state, the view context IS cheaply observable here.
        if state.isSpamContext(state.sidebarSelection) {
            Button("Not Spam") {
                if let id = selection.selectedMessageID { state.markNotSpamThread(messageID: id) }
            }
            .keyboardShortcut("j", modifiers: [.command, .shift])
            .disabled(selection.selectedMessageID == nil || isFallenContext)
        } else {
            Button("Mark as Spam") {
                if let id = selection.selectedMessageID { state.markSpamThread(messageID: id) }
            }
            .keyboardShortcut("j", modifiers: [.command, .shift])
            .disabled(selection.selectedMessageID == nil || isFallenContext)
        }
        Button("Trash") {
            if let id = selection.selectedMessageID { state.trashThread(messageID: id) }
        }
        .disabled(selection.selectedMessageID == nil || isFallenContext)
        // Change Flock — the assistant's mail-kind correction, when Flocks
        // exist. Current kind isn't cheaply known here, so nothing is
        // disabled in the submenu (the multi-select precedent).
        if state.llm.isConfigured {
            Divider()
            Menu("Change Flock") {
                ChangeFlockItems(current: nil, senderLabel: "This Sender") { kind, remember in
                    guard let id = selection.selectedMessageID else { return }
                    if remember {
                        Task {
                            let addr = await state.senderAddress(ofMessageID: id)
                            state.setMessageKind(messageID: id, kind: kind, sender: addr, remember: true)
                        }
                    } else {
                        state.setMessageKind(messageID: id, kind: kind, sender: nil, remember: false)
                    }
                }
            }
            .disabled(selection.selectedMessageID == nil || isFallenContext)
        }
    }
}
