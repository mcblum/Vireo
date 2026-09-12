import SwiftUI

/// The message-scoped right-click menu — ONE component (DESIGN.md: shared
/// components, no one-off menus) used by the conversation's message blocks and
/// the message list's expanded sub-rows (the same object at two zoom levels).
/// Message-scoped where the reader toolbar is (archive/trash/move THIS
/// message); snooze/remind stay thread-level by design — a return ticket for
/// the conversation.
///
/// Drafts collapse to the draft verbs (Edit / Discard) plus inspection —
/// "View Raw Source" is exempt from the collapse (it inspects, it doesn't
/// triage). Discard is destructive and must always confirm: this menu only
/// reports the intent via `onDiscardDraft`; the CALLER presents the
/// confirmation on its own node (one alert-family modifier per node).
///
/// `state` and `openWindow` are passed explicitly (the `MoveToFolderItems`
/// pattern): the message list hosts rows in NSHostingView trees that carry no
/// SwiftUI environment, so `@EnvironmentObject` would crash there.
struct MessageMenuItems: View {
    let state: AppState
    let openWindow: OpenWindowAction
    let message: ParsedMessage
    let onDiscardDraft: () -> Void
    /// Report the intent only — the caller presents the confirmation on its
    /// own node (the `DraftDiscardConfirm` pattern; DESIGN.md: destructive
    /// actions always confirm).
    var onDeleteForever: () -> Void = {}

    var body: some View {
        if message.isDraft { draftItems }
        else if state.messageActions(for: message).isFallen { fallenItems }
        else { standardItems }
    }

    /// Fallen collapses the whole menu to Restore to Inbox + Delete
    /// Forever (owner ruling 2026-07-23) — every other verb (reply/flag/
    /// read/snooze/move/archive/spam/etc.) assumes a live server copy and
    /// would no-op or corrupt state on vault-only mail. Reading is
    /// unaffected (the reader still renders the message normally); this is
    /// the ACTION menu only. Reply/Forward stay out here too for now — see
    /// `MessageActions.fallenAllowsReplyForward` for the one-flag re-enable.
    @ViewBuilder private var fallenItems: some View {
        let actions = state.messageActions(for: message)
        Button { state.restoreFromFallen(messageID: message.id) } label: {
            Label(actions.restoreFallenLabel, systemImage: "arrow.uturn.backward")
        }
        Button { state.restoreFromFallenToOriginal(messageID: message.id) } label: {
            Label(actions.restoreOriginalLabel, systemImage: "folder")
        }
        Button(role: .destructive) { onDeleteForever() } label: {
            Label(actions.deleteForeverLabel, systemImage: "trash.slash")
        }
    }

    /// Unsent draft — resume it, discard it, or inspect it. Triage verbs
    /// (flag/snooze/archive/spam/trash) are meaningless or misleading on
    /// unsent mail; trash folds into Discard, which also cleans up the
    /// server copy.
    @ViewBuilder private var draftItems: some View {
        Button {
            if let windowID = state.editDraft(message) {
                openWindow(id: "compose", value: windowID)
            }
        } label: {
            Label("Edit Draft", systemImage: "square.and.pencil")
        }
        Divider()
        Button(role: .destructive) { onDiscardDraft() } label: {
            Label("Discard Draft…", systemImage: "trash")
        }
        Divider()
        viewRawSource
    }

    @ViewBuilder private var standardItems: some View {
        // ONE source for every state-dependent label/verb (the oracle): this
        // menu used to hardcode "Mark as Spam" — no rescue inside the Spam
        // folder — and read labels straight off a possibly-stale snapshot.
        let actions = state.messageActions(for: message)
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
        Button { state.setFlag(actions.flagToggle.flag, messageID: message.id) } label: {
            Label(actions.flagToggle.label, systemImage: actions.flagToggle.systemImage)
        }
        Button { state.setUnread(actions.readToggle.markUnread, messageID: message.id) } label: {
            Label(actions.readToggle.label, systemImage: actions.readToggle.systemImage)
        }
        // Export THIS message as a raw .eml (a copy of its maildir file).
        Button { state.exportMessage(message) } label: {
            Label("Save As…", systemImage: "square.and.arrow.down")
        }
        viewRawSource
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
        // Labels sit beside Move on purpose: same shape of decision ("which
        // folder"), opposite effect on where the mail lives.
        if actions.showsAddToFolder {
            Menu {
                AddToFolderItems(state: state,
                           accountMaildirs: MessageFolders.locations(files: message.filenames).map(\.accountMaildir),
                           current: Set(actions.currentFolders)) { folder in
                    state.addToFolder(messageID: message.id, folder: folder)
                } onRemove: { folder in
                    state.removeFromFolder(messageID: message.id, folder: folder)
                }
            } label: {
                Label(actions.addToFolderLabel, systemImage: "tag")
            }
        }
        Button {
            if state.messageActions(for: message).spamAction.isRescue {
                state.markNotSpam(messageID: message.id)
            } else {
                state.markSpam(messageID: message.id)
            }
        } label: {
            let spam = state.messageActions(for: message).spamAction
            Label(spam.label, systemImage: spam.systemImage)
        }
        if actions.isTrashed {
            Button { state.restore(messageID: message.id) } label: {
                Label("Restore to Inbox", systemImage: "arrow.uturn.backward")
            }
        } else {
            // isFallen never reaches here — `body` branches to
            // `fallenItems` before `standardItems` is ever built.
            Button(role: .destructive) { state.trash(messageID: message.id) } label: {
                Label("Trash", systemImage: "trash")
            }
        }
        // Change Flock — correct the assistant's mail-kind for this message; the
        // nested "Always File … Here" pins the sender. Assistant-only. Adding it
        // here gives the conversation blocks + expanded thread sub-rows parity with
        // the reader overflow and the collapsed list-row menu.
        if actions.showsChangeFlock {
            Divider()
            Menu {
                ChangeFlockItems(current: actions.currentKind, senderLabel: message.from.address) { kind, remember in
                    state.setMessageKind(messageID: message.id, kind: kind,
                                         sender: remember ? message.from.address : nil, remember: remember)
                }
            } label: {
                Label("Change Flock", systemImage: "square.grid.2x2")
            }
        }
        // Unsubscribe — the oracle decides (known list sender, not a spam
        // context), same item as the thread-row menu and the reader surfaces.
        if actions.showsUnsubscribe, let sub = state.knownSubscription(for: message) {
            Divider()
            Button { state.unsubscribe(sub) } label: {
                Label(actions.unsubscribeAction.label, systemImage: actions.unsubscribeAction.systemImage)
            }
        }
        // Report Spam — the tier BELOW unsubscribe, for mail whose unsubscribe
        // is dead or was never real. Opens the review sheet; nothing is sent
        // until the user clicks Send there. Greyed when the forensics already
        // know there is nowhere real to send a report (everything spoofed).
        if actions.showsReportAbuse {
            if !actions.showsUnsubscribe { Divider() }
            Button { state.reportAbuse(messageID: message.id) } label: {
                Label(actions.reportAbuseAction.label,
                      systemImage: actions.reportAbuseAction.systemImage)
            }
            .disabled(!actions.reportAbuseEnabled)
        }
    }

    /// Headers, body, MIME structure exactly as stored — see RawSourceView.
    private var viewRawSource: some View {
        Button {
            openWindow(id: "raw-source",
                       value: RawSourceRequest(messageID: message.id, subject: message.subject))
        } label: {
            Label("View Raw Source", systemImage: "doc.plaintext")
        }
    }
}
