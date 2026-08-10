import Foundation
import UserNotifications

extension ProcessInfo {
    /// True inside an XCTest run. The unit-test HOST is the real (installed,
    /// notification-authorized) Vireo, so `UNUserNotificationCenter.current()`
    /// is the user's live center — a banner scheduled from a test fires on the
    /// developer's Mac later (the phantom "Mail reminder — b / s2" of
    /// 2026-07-09), and a cancel/reconcile can erase real pending reminders.
    var isTestHost: Bool { environment["XCTestConfigurationFilePath"] != nil }
}

/// The seam between ReminderStore and the system notification center: the
/// store schedules/cancels through this protocol so tests inject a spy and
/// never touch `UNUserNotificationCenter` (see `ProcessInfo.isTestHost`).
@MainActor
protocol NotificationScheduling {
    func schedule(_ reminder: MailReminder)
    func cancel(identifiers: [String])
}

/// The production scheduler. Also carries the belt-and-suspenders test-host
/// guard: a store built with this default under XCTest (any OTHER test that
/// never opted into a spy) still must not reach the real center.
@MainActor
final class SystemNotificationScheduler: NotificationScheduling {

    /// Nonisolated so it can be ReminderStore.init's default argument (default
    /// arguments evaluate outside the actor); the class holds no state.
    nonisolated init() {}

    func schedule(_ reminder: MailReminder) {
        guard !ProcessInfo.processInfo.isTestHost else { return }
        Task { await Self.post(reminder) }
    }

    func cancel(identifiers: [String]) {
        guard !ProcessInfo.processInfo.isTestHost else { return }
        UNUserNotificationCenter.current()
            .removePendingNotificationRequests(withIdentifiers: identifiers)
    }

    private static func post(_ reminder: MailReminder) async {
        guard await ReminderStore.ensureAuthorized() else { return }
        // Past fire dates are filtered in ReminderStore.add (the seam is where
        // tests observe it); re-checked here because UNCalendarNotification-
        // Trigger's past-date behavior is undefined-ish across versions
        // (immediate fire), and this class must hold that line for any caller.
        guard reminder.fireDate > Date() else { return }
        let content = UNMutableNotificationContent()
        // Proper notification anatomy (like Mail's): title = what happened,
        // subtitle = who, body = the subject. Cramming "sender — subject" into
        // one body line read as a dash pile-up, especially with notmuch's
        // multi-author strings.
        switch reminder.kind {
        case .snooze:   content.title = "Back in your inbox"
        case .reminder: content.title = "Mail reminder"
        }
        content.subtitle = ReminderStore.cleanSender(reminder.sender)
        content.body = reminder.subject
        content.sound = .default
        // A reminder is something the user explicitly asked to be interrupted
        // for — let it break through Focus and persist on the lock screen
        // (same level the notification pipelines already use).
        if reminder.kind == .reminder { content.interruptionLevel = .timeSensitive }
        // subject/sender ride along so banner ACTIONS (Snooze 1 Hour) can
        // rebuild a reminder without a notmuch round-trip.
        content.userInfo = ["messageID": reminder.messageID, "kind": reminder.kind.rawValue,
                            "subject": reminder.subject, "sender": reminder.sender]
        // A reminder's ping gets its own category: the defer button reads
        // "Remind Me in 1 Hour" there — a reminder's "snooze" defers the PING,
        // never the mail (NotificationDelegate.hourDefer).
        content.categoryIdentifier = reminder.kind == .reminder
            ? NotificationCategory.mailReminderPing
            : NotificationCategory.mailReminder
        let comps = Calendar.current.dateComponents([.year, .month, .day, .hour, .minute, .second],
                                                    from: reminder.fireDate)
        let trigger = UNCalendarNotificationTrigger(dateMatching: comps, repeats: false)
        let request = UNNotificationRequest(identifier: reminder.id.uuidString,
                                            content: content, trigger: trigger)
        try? await UNUserNotificationCenter.current().add(request)
    }
}
