import SwiftUI

/// The message list's row context menus (#29 — moved verbatim from `MessageListView`):
/// the thread-row menu (draft-only, Fallen, and live variants) and the expanded
/// sub-message menu. Built EAGERLY per hosted cell and rebuilt on right-click
/// (`RowHostingView.onContextMenu`), so everything here reads live state at build
/// time through plain references — the hosted row tree carries no SwiftUI
/// environment, and observing AppState from every cell would re-render them all.
extension ThreadListActions {
    /// Right-click acts on the whole selection if the clicked row is part of it,
    /// otherwise just that row (standard macOS behaviour).
    func contextTargets(_ thread: ThreadSummary) -> [ThreadSummary] {
        let sel = state.selection.selectedMessageIDs
        // Only a genuine multi-selection needs the O(n) gather over all threads; the
        // common case (single selection, or right-clicking a non-selected row) is just
        // this one row. The context menu is built eagerly per cell on every rebuild, so
        // this must stay cheap.
        guard sel.count > 1, sel.contains(thread.id) else { return [thread] }
        return model.threads.filter { sel.contains($0.id) }
    }

    @ViewBuilder func contextMenu(for thread: ThreadSummary) -> some View {
        let targets = contextTargets(thread)
        let n = targets.count
        if n == 1, thread.isDraftOnly {
            draftOnlyContextMenu(for: thread)
        } else {
            standardContextMenu(for: thread, targets: targets, n: n)
        }
    }

    /// The menu for a lone unsent draft: thread triage (flag/snooze/archive/
    /// spam/trash) would act on the draft itself, so the surface collapses to
    /// the draft verbs — exactly the reader toolbar's (Edit / Open in New
    /// Window / Discard). Mixed threads keep `standardContextMenu` for their
    /// received mail.
    @ViewBuilder private func draftOnlyContextMenu(for thread: ThreadSummary) -> some View {
        Button { openDraftEditor(thread) } label: {
            Label("Edit Draft", systemImage: "square.and.pencil")
        }
        Button { openWindow(id: "message", value: MessageWindowRequest(messageID: thread.topMessageID)) } label: {
            Label("Open in New Window", systemImage: "macwindow.on.rectangle")
        }
        Divider()
        // Confirmed via the list's DraftDiscardConfirm dialog — never delete
        // without confirming.
        Button(role: .destructive) { draftToDiscard = .thread(thread) } label: {
            Label("Discard Draft…", systemImage: "trash")
        }
        Divider()
        // Inspection is exempt from the draft collapse (it inspects, it
        // doesn't triage) — see RawSourceView.
        Button {
            openWindow(id: "raw-source", value: RawSourceRequest(messageID: thread.topMessageID, subject: thread.subject))
        } label: {
            Label("View Raw Source", systemImage: "doc.plaintext")
        }
    }

    @ViewBuilder private func standardContextMenu(for thread: ThreadSummary,
                                                  targets: [ThreadSummary], n: Int) -> some View {
        // Labels come from the shared oracle (live state + one wording),
        // rebuilt fresh on right-click via the eager-menu rebuild seam.
        let actions = state.messageActions(for: thread, count: n)
        if actions.isFallen {
            fallenContextMenu(actions: actions, targets: targets)
        } else {
            standardContextMenuLive(for: thread, targets: targets, n: n, actions: actions)
        }
    }

    /// Fallen collapses the WHOLE context menu to Restore to Inbox +
    /// Delete Forever (owner ruling 2026-07-23) — every other verb assumes a
    /// live server copy. Mixed selections: gated by the CLICKED thread +
    /// view context, same precedent `isTrashed`/`spamAction` already use
    /// above (decide off the clicked row, apply to the whole `targets`) — safe
    /// here because `AppState.restoreFromFallen`/`deleteForeverFromFallen`
    /// already resolve to just the fallen-tagged message-ids WITHIN
    /// `targets` (Stage 3a's `thread:… and tag:vireo::fallen` selector), so
    /// an incidental non-fallen thread caught in a mixed selection is a
    /// no-op, never touched. (A mixed fallen/live selection is already an
    /// edge case in this app: fallen-tagged mail is excluded from every
    /// view except the Fallen nest itself, whose query is exactly
    /// `tag:vireo::fallen` — reachable only via a raw tag-naming search.)
    @ViewBuilder private func fallenContextMenu(actions: MessageActions, targets: [ThreadSummary]) -> some View {
        Button { perform(.restoreFromFallen, on: targets) } label: {
            Label(actions.restoreFallenLabel, systemImage: "arrow.uturn.backward")
        }
        Button { perform(.restoreFromFallenToOriginal, on: targets) } label: {
            Label(actions.restoreOriginalLabel, systemImage: "folder")
        }
        Button(role: .destructive) { deleteForeverTarget = .threads(targets) } label: {
            Label(actions.deleteForeverLabel, systemImage: "trash.slash")
        }
    }

    /// Change Flock — correct the assistant's mail-kind. Rows have only a
    /// display sender, so the "Always File …" rule resolves addresses lazily.
    /// A multi-select re-files EVERY selected message; "Always File …" then
    /// writes one rule per distinct sender in the selection. Shared by the
    /// single-select and multi-select mounts in `standardContextMenuLive`.
    @ViewBuilder private func changeFlockMenu(targets: [ThreadSummary], n: Int,
                                              actions: MessageActions) -> some View {
        if actions.showsChangeFlock {
            Menu {
                ChangeFlockItems(current: actions.currentKind,
                                 senderLabel: n > 1 ? "These Senders" : "This Sender") { kind, remember in
                    if remember {
                        Task {
                            for target in targets {
                                let addr = await state.senderAddress(ofMessageID: target.topMessageID)
                                state.setMessageKind(messageID: target.topMessageID, kind: kind, sender: addr, remember: true)
                            }
                        }
                    } else {
                        for target in targets {
                            state.setMessageKind(messageID: target.topMessageID, kind: kind, sender: nil, remember: false)
                        }
                    }
                }
            } label: {
                Label(actions.changeFlockLabel, systemImage: "square.grid.2x2")
            }
        }
    }

    @ViewBuilder private func standardContextMenuLive(for thread: ThreadSummary,
                                                       targets: [ThreadSummary], n: Int,
                                                       actions: MessageActions) -> some View {
        Button { perform(.toggleFlag, on: targets) } label: {
            Label(actions.flagToggle.label, systemImage: actions.flagToggle.systemImage)
        }
        .keyboardShortcut("s", modifiers: [])
        // Read state: a single row gets the live toggle; a multi-select gets
        // BOTH explicit verbs — the old single toggle labeled itself from the
        // clicked row while the batched action took its own any-unread vote,
        // so on a mixed selection the menu could say one thing and do the
        // other (field find 2026-08-03; the oracle decides, rule #6).
        if actions.showsBothReadActions {
            Button { perform(.setUnread(false), on: targets) } label: {
                Label(actions.markReadAction.label, systemImage: actions.markReadAction.systemImage)
            }
            Button { perform(.setUnread(true), on: targets) } label: {
                Label(actions.markUnreadAction.label, systemImage: actions.markUnreadAction.systemImage)
            }
        } else {
            Button { perform(.toggleUnread, on: targets) } label: {
                Label(actions.readToggle.label, systemImage: actions.readToggle.systemImage)
            }
            .keyboardShortcut("u", modifiers: [])
        }
        if n == 1 {
            Divider()
            Button { openWindow(id: "message", value: MessageWindowRequest(messageID: thread.topMessageID)) } label: {
                Label("Open in New Window", systemImage: "macwindow.on.rectangle")
            }
            // Export the thread's top message as a raw .eml (a copy of its
            // maildir file) — parity with File ▸ Save As….
            Button { state.exportMessage(messageID: thread.topMessageID, subject: thread.subject) } label: {
                Label("Save As…", systemImage: "square.and.arrow.down")
            }
            // Headers, body, MIME structure exactly as stored — see RawSourceView.
            Button {
                openWindow(id: "raw-source", value: RawSourceRequest(messageID: thread.topMessageID, subject: thread.subject))
            } label: {
                Label("View Raw Source", systemImage: "doc.plaintext")
            }
            // Datadog-style include/exclude: turn a property of THIS message into a
            // search chip. Sender address is resolved lazily (the row only has a
            // display string).
            Menu {
                Button { addSenderChip(thread, domain: false, negated: false) } label: {
                    Label("Mail from this Sender", systemImage: "person.crop.circle.badge.checkmark")
                }
                Button { addSenderChip(thread, domain: false, negated: true) } label: {
                    Label("Exclude this Sender", systemImage: "person.crop.circle.badge.minus")
                }
                Divider()
                Button { addSenderChip(thread, domain: true, negated: false) } label: {
                    Label("Mail from this Domain", systemImage: "at.circle")
                }
                Button { addSenderChip(thread, domain: true, negated: true) } label: {
                    Label("Exclude this Domain", systemImage: "at.circle.fill")
                }
            } label: {
                Label("Search", systemImage: "magnifyingglass")
            }
            // Screening correction loop — the row only has a display string, so
            // (like the Search items) the address resolves lazily on click and
            // no checkmark is shown; the reader's sender menu has the stateful
            // version.
            Menu {
                Button { setSenderOverride(.automated, for: thread) } label: {
                    Label("as Automated", systemImage: "gearshape.2")
                }
                Button { setSenderOverride(.person, for: thread) } label: {
                    Label("as a Person", systemImage: "person.fill.checkmark")
                }
                Divider()
                Button { setSenderOverride(nil, for: thread) } label: {
                    Label("Use Heuristics", systemImage: "wand.and.stars")
                }
            } label: {
                Label("Treat Sender", systemImage: "person.crop.circle.badge.questionmark")
            }
            // Change Flock — mounted here for single-select so it keeps its
            // spot beside Treat Sender; the multi-select mount is below,
            // OUTSIDE this n == 1 cluster (the 2026-08-21 miss: the block
            // lived only in here, so a multi-selection never reached it).
            changeFlockMenu(targets: targets, n: n, actions: actions)
            Divider()
            if thread.hasDraft {
                // The thread holds an unsent draft — offer the draft verbs
                // instead of reply verbs (which are meaningless on unsent
                // mail; on a mixed thread the reader toolbar still offers
                // them per received message). Discard confirms via the list's
                // DraftDiscardConfirm dialog.
                Button { openDraftEditor(thread) } label: {
                    Label("Edit Draft", systemImage: "square.and.pencil")
                }
                Button(role: .destructive) { draftToDiscard = .thread(thread) } label: {
                    Label("Discard Draft…", systemImage: "trash")
                }
            } else {
                Button { perform(.reply, on: targets) } label: { Label("Reply", systemImage: "arrowshape.turn.up.left") }
                    .keyboardShortcut("r", modifiers: [])
                Button { perform(.replyAll, on: targets) } label: { Label("Reply All", systemImage: "arrowshape.turn.up.left.2") }
                    .keyboardShortcut("a", modifiers: [])
                Button { perform(.forward, on: targets) } label: { Label("Forward", systemImage: "arrowshape.turn.up.right") }
                    .keyboardShortcut("f", modifiers: [])
            }
        }
        // Multi-select mount for Change Flock (single-select mounts inside the
        // n == 1 cluster above, beside Treat Sender).
        if n > 1 {
            changeFlockMenu(targets: targets, n: n, actions: actions)
        }
        Divider()
        if state.sidebarSelection == .snoozed {
            // Already sleeping — the only time verb that makes sense is waking it.
            Button {
                targets.forEach { t in
                    if let pending = state.reminders.pending(forMessageID: t.topMessageID) {
                        state.cancelReminder(pending)
                    }
                }
                model.dismiss(targets)
            } label: {
                Label(n > 1 ? "Wake \(n) Now" : "Wake Now", systemImage: "sunrise")
            }
        } else {
            // Snooze = archive with a return ticket; Remind Me leaves it in place
            // and pings later. Both post a system notification at the chosen time.
            Menu {
                SnoozeMenuItems { date in perform(.snooze(date), on: targets) } custom: {
                    state.customSnoozeRequest = CustomSnoozeRequest(kind: .snooze) { date in
                        perform(.snooze(date), on: targets)
                    }
                }
            } label: {
                Label(n > 1 ? "Snooze \(n)" : "Snooze", systemImage: "clock")
            }
            Menu {
                SnoozeMenuItems { date in perform(.remind(date), on: targets) } custom: {
                    state.customSnoozeRequest = CustomSnoozeRequest(kind: .reminder) { date in
                        perform(.remind(date), on: targets)
                    }
                }
            } label: {
                Label("Remind Me", systemImage: "bell")
            }
            // Live pending reminders on the selection — right-click rebuilds the
            // row's menu (the eager-menu rule), so this reads current state.
            let withReminders = targets.compactMap { t in
                state.reminders.pending(forMessageID: t.topMessageID)
                    .flatMap { $0.kind == .reminder ? $0 : nil }
            }
            if !withReminders.isEmpty {
                Button(role: .destructive) {
                    withReminders.forEach { state.cancelReminder($0) }
                } label: {
                    Label(withReminders.count > 1 ? "Cancel \(withReminders.count) Reminders"
                                                  : "Cancel Reminder",
                          systemImage: "bell.slash")
                }
            }
        }
        Divider()
        Button { perform(.archive, on: targets) } label: { Label(actions.archiveLabel, systemImage: "archivebox") }
            .keyboardShortcut("e", modifiers: [])
        Menu {
            MoveToFolderItems(state: state) { folder in perform(.move(folder), on: targets) }
        } label: {
            Label(actions.moveLabel, systemImage: "folder")
        }
        // Applies AND removes, including across a multi-selection. The row
        // can't know which labels a message already carries (a ThreadSummary
        // has no filenames, and resolving them per row would put a second
        // notmuch query on the reload hot path), so nothing shows as checked
        // here — but either verb is safe to issue: TriageEngine resolves the
        // per-message reality, and a removal that would take the last copy
        // becomes a move to the archive instead.
        if actions.showsAddToFolder {
            Menu {
                AddToFolderItems(state: state,
                           accountMaildirs: folderAccounts(for: targets),
                           current: Set(actions.currentFolders)) { folder in
                    perform(.addToFolder(folder), on: targets)
                } onRemove: { folder in
                    perform(.removeFromFolder(folder), on: targets)
                }
            } label: {
                Label(actions.addToFolderLabel, systemImage: "tag")
            }
        }
        let spam = actions.spamAction
        if spam.isRescue {
            // In any spam view (smart view OR a junk-role folder) the only
            // meaningful move is rescuing it.
            Button { perform(.notSpam, on: targets) } label: {
                Label(spam.label, systemImage: spam.systemImage)
            }
            .keyboardShortcut("!", modifiers: [])
        } else {
            Button { perform(.markSpam, on: targets) } label: {
                Label(spam.label, systemImage: spam.systemImage)
            }
            .keyboardShortcut("!", modifiers: [])
            // The assistant flagged one of these (Flag?) or a heuristic layer
            // suspects one (Spam?) but it's still in the inbox — it's unsure,
            // so also offer to dismiss the suspicion as not spam.
            if targets.contains(where: { model.verdicts[$0.id]?.kind == .wouldFlag || $0.isSuspectedSpam }) {
                Button { perform(.notSpam, on: targets) } label: {
                    Label(n > 1 ? "Mark \(n) as not spam" : "Mark as not spam", systemImage: "checkmark.shield")
                }
            }
        }
        // isFallen never reaches here — `standardContextMenu` branches to
        // `fallenContextMenu` before this function is ever called.
        if actions.isTrashed {
            // In a Trash view the destructive slot flips to rescue: trashing
            // what's already trashed is meaningless — Restore un-deletes.
            Button { perform(.restore, on: targets) } label: {
                Label(actions.restoreLabel, systemImage: "arrow.uturn.backward")
            }
        } else {
            Button(role: .destructive) { perform(.trash, on: targets) } label: { Label(actions.trashLabel, systemImage: "trash") }
                .keyboardShortcut("#", modifiers: [])
        }
        // Manual "run on selection" (WORKFLOWS.md §3 "manual"): every eligible
        // workflow — including disabled ones, the "macro that never
        // auto-fires" pattern — runs its actions on the selection as-is; the
        // condition is never re-evaluated. Built fresh off `state.workflows`
        // each time the menu opens (the eager-menu-rebuild-on-right-click rule).
        let runnableWorkflows = AppState.eligibleForManualRun(state.workflows)
        if !runnableWorkflows.isEmpty {
            Menu {
                ForEach(runnableWorkflows) { workflow in
                    Button {
                        let ids = targets.map(\.threadID)
                        Task { await state.runWorkflowOnSelection(workflow, threadIDs: ids) }
                    } label: {
                        Text(workflow.name)
                    }
                    .help(workflow.summary)
                }
            } label: {
                Label("Run Workflow", systemImage: "bolt")
            }
        }
        // Unsubscribe — the ORACLE decides (known list sender, single
        // selection, not a spam context; `AppState.knownSubscription` is the
        // lookup it resolved), so this menu and every other surface agree.
        if actions.showsUnsubscribe, let sub = state.knownSubscription(for: thread) {
            Divider()
            Button { state.unsubscribe(sub) } label: {
                Label(actions.unsubscribeAction.label, systemImage: actions.unsubscribeAction.systemImage)
            }
        }
        // Report Spam — the tier below unsubscribe. The oracle allows it only on
        // a single-message thread, where `topMessageID` names the ONE message
        // whose headers get reported. This is the surface that matters: the Spam
        // folder is a LIST, and scoping the verb to the reader alone made it
        // invisible exactly where a user goes to act on junk (field find
        // 2026-08-02).
        if actions.showsReportAbuse {
            if !actions.showsUnsubscribe { Divider() }
            Button { state.reportAbuse(messageID: thread.topMessageID) } label: {
                Label(actions.reportAbuseAction.label,
                      systemImage: actions.reportAbuseAction.systemImage)
            }
            .disabled(!actions.reportAbuseEnabled)
        }
    }

    /// Turn this row's sender (or sender domain) into a search chip — the
    /// include/exclude affordance. The summary row has no structured address, so
    /// resolve it from the message file first; a failed lookup just does nothing.
    private func addSenderChip(_ thread: ThreadSummary, domain: Bool, negated: Bool) {
        Task {
            guard let addr = await state.senderAddress(ofMessageID: thread.topMessageID) else { return }
            let value = domain
                ? "*" + (addr.split(separator: "@").last.map(String.init) ?? addr)
                : addr
            state.addSearchChip(field: "from", value: value, negated: negated)
        }
    }

    /// Record a screening override for this row's sender. Same lazy address
    /// resolution as `addSenderChip`; a failed lookup just does nothing.
    private func setSenderOverride(_ verdict: SenderOverrideStore.Verdict?, for thread: ThreadSummary) {
        Task {
            guard let addr = await state.senderAddress(ofMessageID: thread.topMessageID) else { return }
            state.setSenderOverride(verdict, for: addr)
        }
    }

    /// Reply/forward need the parsed message; the list only holds a summary, so
    /// load the thread's top message on demand, then hand off to the composer.
    /// Resume the draft inside this thread in the composer (context-menu path).
    /// A session already open in its own window is FRONTED, not duplicated.
    private func openDraftEditor(_ thread: ThreadSummary) {
        Task {
            if let windowID = await state.editDraft(inThread: thread.topMessageID) {
                openWindow(id: "compose", value: windowID)
            }
        }
    }

    /// Right-click menu for an expanded thread's SUB-MESSAGE row — the shared
    /// message-scoped menu (the same object as a conversation block, at a
    /// different zoom level). Drafts collapse to the draft verbs; discard
    /// confirms via the list's DraftDiscardConfirm dialog. `state`/`openWindow`
    /// ride in explicitly: the hosted row tree carries no SwiftUI environment.
    @ViewBuilder func childContextMenu(for m: ParsedMessage) -> some View {
        MessageMenuItems(state: state, openWindow: openWindow, message: m,
                         onDiscardDraft: { draftToDiscard = .message(m) },
                         onDeleteForever: { deleteForeverTarget = .messageIDs([m.id]) })
    }
}
