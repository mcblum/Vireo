import Foundation
import AppKit

/// Snooze & reminder machinery, extracted from AppState (decomposition cut
/// #7): the snooze/remind verb cores, the per-reminder precise wakes, the due
/// sweep, and cancellation. The `ReminderStore` (persistence + system
/// banners) was always separate; this engine is the choreography between it,
/// the notmuch tags, and the list.
///
/// Stays in AppState: the selection-resolving menu verbs (they read the
/// current selection), the observed counts (`snoozedCount`/`reminderCount` —
/// the bell and sidebar watch AppState), and the alert-style-tip /
/// custom-snooze sheet state (bound UI).
@MainActor
final class ReminderEngine {

    struct Hooks {
        var bumpInboxVersion: @MainActor () -> Void
        var refreshUnreadCounts: @MainActor () -> Void
        /// The `reminderFired` workflow trigger (WorkflowReminderTrigger) —
        /// runs AFTER the wake's tag writes land so conditions see post-wake state.
        var reminderFired: @MainActor (MailReminder) async -> Void
        /// One-time "switch to Alerts-style notifications" tip (UI state).
        var offerAlertStyleTip: @MainActor () -> Void
    }

    private let notmuch: NotmuchClient
    private let store: ReminderStore
    private let hooks: Hooks

    init(notmuch: NotmuchClient, store: ReminderStore, hooks: Hooks) {
        self.notmuch = notmuch
        self.store = store
        self.hooks = hooks
    }

    // MARK: - Verbs (cores — AppState's wrappers resolve selections/summaries)

    func snooze(_ threads: [ThreadSummary], until date: Date) {
        for t in threads {
            let sel = "thread:\(t.threadID)"
            let reminder = MailReminder(kind: .snooze, messageID: t.topMessageID,
                                        subject: t.subject, sender: t.authors,
                                        fireDate: date, selector: sel)
            store.add(reminder)
            scheduleWake(for: reminder)
            Task {
                try? await notmuch.tag(add: ["snoozed"], remove: ["inbox"], matching: sel)
                await notmuch.clearThreadCache()
                hooks.bumpInboxVersion()
                hooks.refreshUnreadCounts()
            }
        }
    }

    /// Reader variant — snooze the conversation containing `id`.
    func snoozeThread(messageID id: String, until date: Date, subject: String, sender: String) {
        let sel = "thread:{\(NotmuchClient.idTerm(id))}"
        let reminder = MailReminder(kind: .snooze, messageID: id, subject: subject,
                                    sender: sender, fireDate: date, selector: sel)
        store.add(reminder)
        scheduleWake(for: reminder)
        Task {
            try? await notmuch.tag(add: ["snoozed"], remove: ["inbox"], matching: sel)
            await notmuch.clearThreadCache()
            hooks.bumpInboxVersion()
            hooks.refreshUnreadCounts()
        }
    }

    /// Remind Me: no tags move — just a scheduled banner that reveals the
    /// conversation when clicked.
    func remind(_ threads: [ThreadSummary], at date: Date) {
        for t in threads {
            store.add(MailReminder(kind: .reminder, messageID: t.topMessageID,
                                   subject: t.subject, sender: t.authors, fireDate: date))
        }
        hooks.offerAlertStyleTip()
    }

    func remindThread(messageID id: String, at date: Date, subject: String, sender: String) {
        store.add(MailReminder(kind: .reminder, messageID: id, subject: subject,
                               sender: sender, fireDate: date))
        hooks.offerAlertStyleTip()
    }

    // MARK: - Wakes

    /// Wake everything due: snoozes restore their tags (back to the inbox,
    /// unread so they surface); reminders just clear (their banner was the
    /// payload — the system fired it even if Vireo was closed). Runs at launch,
    /// on a 60s timer, and when a notification is clicked — the SAFETY NET.
    /// The primary path while the app runs is `scheduleWake(for:)`, which
    /// restores each snooze a few seconds BEFORE its banner.
    func processDueReminders() {
        for reminder in store.due() { wake(reminder, cancelBanner: true) }
    }

    /// Per-reminder precise wakes, keyed by reminder id. Armed on add and at
    /// launch; cancelled on wake/cancel.
    private var reminderWakeTasks: [UUID: Task<Void, Never>] = [:]

    /// Arm the precise wake. Snoozes: the tag restore runs a few seconds BEFORE
    /// the scheduled banner, so the conversation is already sitting in the inbox
    /// when the banner sends the user looking (the 60s sweep alone let the
    /// banner lead the mail by up to a minute). Plain reminders: no tags to
    /// restore, but the store entry must clear AT fire time — the bell/strip/
    /// Reminders nest otherwise showed a fired reminder as pending for up to a
    /// sweep (or, before a sweep ran, until relaunch — field report 2026-07-08).
    func scheduleWake(for reminder: MailReminder) {
        guard reminderWakeTasks[reminder.id] == nil else { return }
        // Snooze lead 15s: the tag writes queue behind the notmuch single-writer
        // lock (a sync can hold it for seconds) — measured 5s lead left the
        // restore landing AT the banner, not before it. Reminders trail by 2s
        // instead so the wake can't race the banner's delivery.
        let lead: TimeInterval = reminder.kind == .snooze ? 15 : -2
        let delay = reminder.fireDate.timeIntervalSinceNow - lead
        reminderWakeTasks[reminder.id] = Task { [weak self] in
            if delay > 0 { try? await Task.sleep(for: .seconds(delay)) }
            guard !Task.isCancelled else { return }
            self?.wake(reminder, cancelBanner: false)   // banner still fires on schedule
        }
    }

    /// The single wake implementation. `cancelBanner: false` = the pre-fire
    /// path (mail restores now, macOS announces it seconds later); `true` = the
    /// sweep path (overdue — the banner already fired or should be dropped).
    /// This is also the `reminderFired` workflow trigger's wake source: both
    /// branches below kick off the evaluation AFTER their own tag writes land,
    /// so a condition like `is:unread` sees the post-wake state.
    private func wake(_ reminder: MailReminder, cancelBanner: Bool) {
        guard store.items.contains(where: { $0.id == reminder.id }) else { return }   // already woken
        // Both kinds: remember the wake so the list bumps the thread to the top
        // while it's still unread-since-wake (sort overlay — see prepared()).
        store.recordWake(messageID: reminder.messageID)
        if reminder.kind == .reminder {
            // The banner is gone in seconds (macOS controls banner duration) —
            // the FIRED reminder must leave a mark in the app itself. Same move
            // as a snooze wake: the reminded message comes back unread, so the
            // row re-bolds and the badge ticks until the user looks at it.
            Task {
                // Background per ARCHITECTURE.md rule 2 — no user gesture: wakes
                // fire from the 60s sweep / the armed timer, not a click.
                try? await notmuch.tag(add: ["unread"],
                                       matching: NotmuchClient.idTerm(reminder.messageID),
                                       lane: .background)
                await notmuch.clearThreadCache()
                hooks.bumpInboxVersion()
                hooks.refreshUnreadCounts()
                await hooks.reminderFired(reminder)
            }
        }
        if reminder.kind == .snooze {
            let sel = reminder.selector.isEmpty
                ? "thread:{\(NotmuchClient.idTerm(reminder.messageID))}"
                : reminder.selector
            let wakeSelector = "(\(sel) or thread:{\(NotmuchClient.idTerm(reminder.messageID))}) and tag:snoozed"
            Task {
                // The whole conversation returns to the inbox, but only the
                // MESSAGE THE USER SNOOZED comes back unread (the row still
                // bolds, the badge ticks +1) — waking a 19-message thread
                // all-unread read as an explosion of new mail.
                // Background per ARCHITECTURE.md rule 2 — no user gesture: wakes
                // fire from the 60s sweep / the armed timer, not a click.
                try? await notmuch.tag(add: ["inbox"], remove: ["snoozed"], matching: wakeSelector,
                                       lane: .background)
                try? await notmuch.tag(add: ["unread"],
                                       matching: NotmuchClient.idTerm(reminder.messageID),
                                       lane: .background)
                await notmuch.clearThreadCache()
                hooks.bumpInboxVersion()
                hooks.refreshUnreadCounts()
                await hooks.reminderFired(reminder)
            }
        }
        store.remove(reminder.id, cancelNotification: cancelBanner)
        reminderWakeTasks[reminder.id]?.cancel()
        reminderWakeTasks[reminder.id] = nil
    }

    /// Cancel a pending snooze/reminder and (for snoozes) restore the thread now.
    func cancelReminder(_ reminder: MailReminder) {
        reminderWakeTasks[reminder.id]?.cancel()
        reminderWakeTasks[reminder.id] = nil
        if reminder.kind == .snooze {
            let sel = reminder.selector.isEmpty
                ? "thread:{\(NotmuchClient.idTerm(reminder.messageID))}" : reminder.selector
            Task {
                try? await notmuch.tag(add: ["inbox"], remove: ["snoozed"], matching: "(\(sel)) and tag:snoozed")
                await notmuch.clearThreadCache()
                hooks.bumpInboxVersion()
                hooks.refreshUnreadCounts()
            }
        }
        store.remove(reminder.id)
    }
}
