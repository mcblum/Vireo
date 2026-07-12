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

    var body: some View {
        if message.isDraft { draftItems } else { standardItems }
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
        Button { state.markSpam(messageID: message.id) } label: {
            Label("Mark as Spam", systemImage: "xmark.bin")
        }
        Button(role: .destructive) { state.trash(messageID: message.id) } label: {
            Label("Trash", systemImage: "trash")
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
