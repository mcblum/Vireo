import SwiftUI

/// The message list's triage verbs, keyboard triage and confirmation targets (#29 —
/// moved verbatim from `MessageListView`). A plain value the column shell builds per
/// body pass and hands to the table host: it holds references (the list model, the
/// store, `openWindow`) and the two confirmation bindings whose dialogs live on the
/// shell's node — it observes nothing, so building it costs nothing.
@MainActor
struct ThreadListActions {
    let model: ThreadListModel
    let state: AppState
    let openWindow: OpenWindowAction
    /// Pending Discard Draft confirmation (menus / Delete key) — presented by the shell.
    @Binding var draftToDiscard: DraftDiscardTarget?
    /// Pending Delete Forever confirmation (Fallen) — presented by the shell.
    @Binding var deleteForeverTarget: FallenDeleteTarget?

    /// The account(s) a right-click target set lives in, for scoping the Label
    /// menu (0.0.74).
    ///
    /// In a unified view the sidebar names no account and a ThreadSummary
    /// carries none, so this reads the background-built `FolderMembershipIndex`, which
    /// maps every thread to its account. Falls back to the sidebar context
    /// (an account or folder view) and then to nothing — which lets the menu
    /// show every account rather than guessing wrong.
    func folderAccounts(for targets: [ThreadSummary]) -> [String] {
        let resolved = Set(targets.flatMap { state.membershipIndex.accounts(forThreadID: $0.threadID) })
        if !resolved.isEmpty { return resolved.sorted() }
        return [state.accountMaildirInContext].compactMap { $0 }
    }

    // MARK: - Triage actions

    enum Action { case archive, trash, restore, restoreFromFallen, restoreFromFallenToOriginal, move(MailFolder), addToFolder(MailFolder), removeFromFolder(MailFolder), markSpam, notSpam, toggleFlag, toggleUnread, setUnread(Bool), reply, replyAll, forward, snooze(Date), remind(Date) }

    /// Run a triage verb on one or more threads (a single row, the whole
    /// selection, or a right-click target set). For actions that remove threads
    /// from the view (archive/trash), advance the selection past them first so
    /// triage keeps flowing.
    func perform(_ action: Action, on targets: [ThreadSummary]) {
        guard !targets.isEmpty else { return }
        // Record the touched threads so the reload they trigger reconciles just these
        // (re-fetch + splice), instead of re-querying the whole mailbox. Reply/forward
        // don't change the list, so they don't dirty anything.
        switch action {
        case .reply, .replyAll, .forward: break
        default:                          model.dirty.append(contentsOf: targets)
        }
        switch action {
        case .archive:
            model.dismiss(targets)
            state.archive(targets)
        case .trash:
            model.dismiss(targets)
            state.trash(targets)
        case .restore:
            // Un-delete: the thread leaves the Trash view for the Inbox.
            model.dismiss(targets)
            state.restore(targets)
        case .restoreFromFallen:
            // Hardlink-back, not an IMAP move — see AppState.restoreFromFallen.
            model.dismiss(targets)
            state.restoreFromFallen(targets)
        case .restoreFromFallenToOriginal:
            model.dismiss(targets)
            state.restoreFromFallenToOriginal(targets)
        case .move(let folder):
            model.dismiss(targets)
            state.move(targets, to: folder)
        // Labels do NOT dismiss: the mail is still in this view — it just
        // gained (or lost) a label. Dismissing would be the same bug the
        // ListEventVeil fix exists to prevent, one layer up.
        case .addToFolder(let folder):
            state.addToFolder(targets, folder: folder)
        case .removeFromFolder(let folder):
            state.removeFromFolder(targets, folder: folder)
        case .markSpam:
            model.dismiss(targets)
            state.markSpam(targets)
        case .notSpam:
            // In a spam view (smart view or junk-role folder), not-spam moves it
            // out → hide it. In the inbox it's just dismissing the assistant's
            // flag — the message stays put.
            if state.isSpamContext(state.sidebarSelection) { model.dismiss(targets) }
            state.markNotSpam(targets)
        case .toggleFlag:
            // Stage the pop for rows being flagged ON — the star that appears
            // on the reload consumes it (IconPop; never fires on a mere
            // re-render or scroll-in) — and set the optimistic overlay so the
            // star shows NOW, not when the tag write clears the queue.
            model.pops.stageFlags(targets.filter { !$0.isFlagged }.map(\.id))
            for t in targets { state.optimisticFlagState[t.topMessageID] = !t.isFlagged }
            targets.forEach { state.toggleFlag($0) }
        case .toggleUnread:
            // One batched write, not N concurrent ones (which collide on notmuch's
            // single-writer lock and silently fail). The whole selection takes one
            // state: if any are unread, mark all read; otherwise mark all unread.
            // Reached only from label-less surfaces (the `u` key) since the menu
            // moved to explicit verbs — a label can't contradict what this does.
            state.setUnread(!targets.contains { $0.isUnread }, threads: targets)
        case .setUnread(let unread):
            // The explicit direction from the menu's paired verbs — same single
            // batched write, no vote.
            state.setUnread(unread, threads: targets)
        case .snooze(let date):
            // Leaves every view until the wake (like archive, but with a return
            // ticket) — hide optimistically like the other removals.
            model.dismiss(targets)
            state.snooze(targets, until: date)
        case .remind(let date):
            model.pops.stageReminders(targets.map(\.topMessageID))   // the bell appears — let it pop
            state.remind(targets, at: date)   // nothing moves; just the scheduled ping
        case .reply, .replyAll, .forward:
            if let t = targets.first { openReply(action, for: t) }   // only meaningful for one
        }
    }

    /// Delete / forward-delete on the selection. A LONE selected draft asks to
    /// discard it instead (unsent mail shouldn't silently land in Trash — and
    /// Discard also cleans up the server copy); everything else trashes as before.
    func deleteKeyPressed() {
        let t = model.selectedThreads
        guard !t.isEmpty else { return }
        // Fallen: Delete Forever is destructive and menu-only (it always
        // confirms) — the bare key must not silently Trash vault-only mail,
        // which has no live copy for Trash to act on (owner ruling 2026-07-23).
        if state.sidebarSelection == .fallen { return }
        if t.count == 1, let only = t.first, only.isDraftOnly {
            draftToDiscard = .thread(only)
            return
        }
        perform(.trash, on: t)
    }

    /// What a pending list Discard acts on: a whole draft thread row (menu /
    /// Delete key), or ONE sub-message of an expanded thread (child-row menu).
    enum DraftDiscardTarget {
        case thread(ThreadSummary)
        case message(ParsedMessage)
    }

    /// What a pending Delete Forever acts on: a batched thread selection (the
    /// list's own selector, right-click on a Fallen row) or specific
    /// message-ids (the sub-message child-row menu, one zoom level down —
    /// same shape as `DraftDiscardTarget`).
    enum FallenDeleteTarget {
        case threads([ThreadSummary])
        case messageIDs([String])
    }
    static func fallenDeleteTargetCount(_ target: FallenDeleteTarget) -> Int {
        switch target {
        case .threads(let t):    return t.count
        case .messageIDs(let i): return i.count
        }
    }
    /// Delete Forever, CONFIRMED: hide the row(s) now (thread targets only —
    /// a sub-message delete doesn't remove the parent row) and hand off to
    /// the engine.
    func deleteForeverConfirmed(_ target: FallenDeleteTarget) {
        switch target {
        case .threads(let threads):
            model.dismiss(threads)
            model.dirty.append(contentsOf: threads)
            state.deleteForeverFromFallen(threads)
        case .messageIDs(let ids):
            state.deleteForeverFromFallen(messageIDs: ids)
        }
    }

    /// Discard a CONFIRMED draft: a draft-only thread leaves every view, so hide
    /// its row now (the triage convention); a mixed thread's row (or an expanded
    /// thread losing one sub-message) stays — only the draft disappears on the
    /// reindex. The deletion itself is always the composer's discard path.
    func discardDraft(_ target: DraftDiscardTarget) {
        switch target {
        case .thread(let thread):
            model.dirty.append(thread)
            if thread.isDraftOnly { model.dismiss([thread]) }
            Task { await state.discardDraft(inThread: thread.topMessageID) }
        case .message(let m):
            state.discardDraftMessage(m)
        }
    }

    private func openReply(_ action: Action, for thread: ThreadSummary) {
        Task {
            // Target the latest message NOT sent by us, so the quote is the most recent
            // inbound reply — not the thread's root message (which `topMessageID` is).
            let msgs = (try? await state.notmuch.showThread(messageID: thread.topMessageID)) ?? []
            guard let m = state.replyTarget(in: msgs) else { return }
            switch action {
            case .reply:    state.reply(to: m, all: false)
            case .replyAll: state.reply(to: m, all: true)
            case .forward:  state.forward(m)
            default: break
            }
        }
    }

    /// Single-key triage from the table (e/#/s/u/r/a/f), acting on the whole selection.
    /// Returns whether the key was consumed (j/k/arrows/delete/⌘A are handled in the
    /// table view itself). Never fires while the search field or composer has focus —
    /// the table only receives keys when it's first responder.
    func handleTriageChar(_ ch: Character) -> Bool {
        let targets = model.selectedThreads
        guard !targets.isEmpty else { return false }
        // Fallen suppresses every one of these keys — vault-only mail has
        // no live server copy for any of them to act on (owner ruling
        // 2026-07-23). Restore/Delete Forever stay mouse-only (context
        // menu), matching this view's existing keyboard scope (Trash's own
        // Restore has no key either).
        if state.sidebarSelection == .fallen { return false }
        switch ch {
        case "e": perform(.archive, on: targets);      return true
        case "#": perform(.trash, on: targets);        return true
        case "s": perform(.toggleFlag, on: targets);   return true
        case "u": perform(.toggleUnread, on: targets); return true
        case "r": perform(.reply, on: targets);        return true
        case "a": perform(.replyAll, on: targets);     return true
        case "f": perform(.forward, on: targets);      return true
        case "!":
            // Gmail's spam key, context-aware like the menu's spam slot: in a
            // spam view the meaningful verb is the rescue (the oracle
            // decides, so key and menu can never disagree).
            let spam = state.messageActions(for: targets[0], count: targets.count).spamAction
            perform(spam.isRescue ? .notSpam : .markSpam, on: targets)
            return true
        default:  return false
        }
    }
}
