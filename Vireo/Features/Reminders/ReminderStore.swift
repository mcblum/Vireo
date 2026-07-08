import Foundation
import UserNotifications

/// A scheduled return: a snoozed conversation coming back to the inbox, or a
/// "remind me about this" ping on a message. Persisted to reminders.json so
/// the schedule survives relaunches; the system notification is scheduled with
/// UserNotifications so the banner fires even if Vireo isn't running (the tag
/// restore for a snooze catches up on next launch — see AppState.processDueReminders).
struct MailReminder: Codable, Identifiable, Hashable {
    enum Kind: String, Codable { case snooze, reminder }
    let id: UUID
    let kind: Kind
    let messageID: String     // the thread's top message — what gets revealed/restored
    let subject: String
    let sender: String
    let fireDate: Date
    /// The notmuch selector the snooze tagged (thread:<id>), replayed inversely
    /// at wake. Empty for plain reminders (they touch no tags).
    var selector: String = ""

    init(kind: Kind, messageID: String, subject: String, sender: String,
         fireDate: Date, selector: String = "") {
        self.id = UUID()
        self.kind = kind
        self.messageID = messageID
        self.subject = subject
        self.sender = sender
        self.fireDate = fireDate
        self.selector = selector
    }
}

/// Owns the reminder list + the matching system notifications. Pure
/// store/schedule layer — the mail side effects (un-snoozing tags, revealing
/// a message) live in AppState, which drains `due()` and calls `complete`.
@MainActor
final class ReminderStore: ObservableObject {
    @Published private(set) var items: [MailReminder] = []

    private let storeURL: URL
    private let wakesURL: URL
    nonisolated static var defaultURL: URL {
        BundledTools.supportDirectory.appendingPathComponent("reminders.json")
    }

    /// Injectable URLs so tests use throwaway files. The wakes map lives in its
    /// own file — reminders.json's shape ([MailReminder]) predates it and old
    /// files must keep decoding.
    init(url: URL = ReminderStore.defaultURL,
         wakesURL: URL? = nil) {
        storeURL = url
        self.wakesURL = wakesURL
            ?? url.deletingLastPathComponent().appendingPathComponent("reminder-wakes.json")
        load()
        loadWakes()
    }

    var snoozedMessageIDs: Set<String> {
        Set(items.filter { $0.kind == .snooze }.map(\.messageID))
    }

    /// Messages with a pending "Remind Me" (not snoozes — those left the inbox).
    /// Drives the list rows' bell and the Reminders smart mailbox.
    var reminderMessageIDs: Set<String> {
        Set(items.filter { $0.kind == .reminder }.map(\.messageID))
    }

    /// Recently-FIRED wakes (messageID → fire time): the list bumps these
    /// threads to the top while they're still unread-since-wake — a reminder's
    /// whole point is attention, and a woken thread buried at its original date
    /// defeats it. Sort overlay only; real message dates are never touched, and
    /// reading the message lets the thread settle back (see MessageListView's
    /// bump pass). Pruned after `wakeRetention`.
    @Published private(set) var recentWakes: [String: Date] = [:]
    static let wakeRetention: TimeInterval = 7 * 24 * 3600

    func recordWake(messageID: String, at date: Date = Date()) {
        recentWakes[messageID] = date
        saveWakes()
    }

    /// Load + prune (entries older than the retention are dead weight — the
    /// unread-since-wake condition has long stopped applying).
    private func loadWakes() {
        guard let data = try? Data(contentsOf: wakesURL),
              let stored = try? JSONDecoder().decode([String: Date].self, from: data) else { return }
        recentWakes = stored.filter { Date().timeIntervalSince($0.value) < Self.wakeRetention }
    }

    private func saveWakes() {
        try? JSONEncoder().encode(recentWakes).write(to: wakesURL)
    }

    func add(_ reminder: MailReminder) {
        items.append(reminder)
        save()
        Task { await Self.scheduleNotification(for: reminder) }
    }

    /// Entries due now (or overdue — the app may have been closed at fire time).
    func due(asOf now: Date = Date()) -> [MailReminder] {
        items.filter { $0.fireDate <= now }
    }

    /// Drop a fired (or cancelled) entry. `cancelNotification: false` keeps the
    /// scheduled banner — the precise pre-fire wake restores the mail a few
    /// seconds early and lets macOS still announce it on schedule.
    func remove(_ id: UUID, cancelNotification: Bool = true) {
        guard items.contains(where: { $0.id == id }) else { return }
        items.removeAll { $0.id == id }
        save()
        if cancelNotification {
            UNUserNotificationCenter.current()
                .removePendingNotificationRequests(withIdentifiers: [id.uuidString])
        }
    }

    /// The pending snooze/reminder for a message, if any (menus show its state).
    func pending(forMessageID id: String) -> MailReminder? {
        items.first { $0.messageID == id }
    }

    // MARK: - System notification

    /// True when Vireo's notifications are Banners-style (auto-dismiss).
    /// The style is a USER setting apps can't change — this only powers the
    /// "want them to stay on screen?" hint (prompt + Settings ▸ Notifications).
    static func alertStyleIsBanner() async -> Bool {
        await UNUserNotificationCenter.current().notificationSettings().alertStyle == .banner
    }

    /// Ask once, lazily — the first snooze/reminder/nest-notify is the moment
    /// the user has expressed intent, not app launch.
    static func ensureAuthorized() async -> Bool {
        let center = UNUserNotificationCenter.current()
        let settings = await center.notificationSettings()
        switch settings.authorizationStatus {
        case .authorized, .provisional: return true
        case .notDetermined:
            return (try? await center.requestAuthorization(options: [.alert, .sound, .badge])) ?? false
        default: return false
        }
    }

    /// Drop notification-center state that has no matching reminder — a stale
    /// pending request (crashed session, an injected test reminder) re-fires
    /// with sound on later launches otherwise. Reminder requests are keyed by
    /// the reminder's UUID; nest/pipeline banners ("nest-…"/"pipeline-…") are
    /// delivered immediately and never pend, so they're left alone.
    static func reconcileNotificationCenter(with items: [MailReminder]) {
        let valid = Set(items.map { $0.id.uuidString })
        let center = UNUserNotificationCenter.current()
        center.getPendingNotificationRequests { pending in
            let orphans = pending.map(\.identifier).filter {
                !valid.contains($0) && UUID(uuidString: $0) != nil
            }
            guard !orphans.isEmpty else { return }
            DebugLog.log("reminders: removing \(orphans.count) orphaned scheduled banner(s)")
            center.removePendingNotificationRequests(withIdentifiers: orphans)
        }
        // DELIVERED notifications are deliberately left alone: a fired
        // reminder's store entry is gone by the next launch, so "orphaned
        // delivered banner" describes every legitimately-fired reminder — the
        // old cleanup erased them from Notification Center before the user
        // could act (field report 2026-07-08). Stale test banners can be
        // cleared by hand; a user's paper trail can't be re-created.
    }

    private static func scheduleNotification(for reminder: MailReminder) async {
        guard await ensureAuthorized() else { return }
        // Never schedule a banner already in the past — UNCalendarNotification-
        // Trigger's behavior there is undefined-ish across versions (immediate
        // fire), which reads as a phantom "back in your inbox" at launch.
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
        content.subtitle = Self.cleanSender(reminder.sender)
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
        content.categoryIdentifier = NotificationCategory.mailReminder
        let comps = Calendar.current.dateComponents([.year, .month, .day, .hour, .minute, .second],
                                                    from: reminder.fireDate)
        let trigger = UNCalendarNotificationTrigger(dateMatching: comps, repeats: false)
        let request = UNNotificationRequest(identifier: reminder.id.uuidString,
                                            content: content, trigger: trigger)
        try? await UNUserNotificationCenter.current().add(request)
    }

    /// notmuch thread author strings use "|" to split matched from unmatched
    /// authors ("Margaret Gordon| Matt Blum") — banner text and the list row's
    /// authors line both want a plain comma list. Pure (nonisolated): also
    /// called from NotmuchClient's off-main decode.
    nonisolated static func cleanSender(_ s: String) -> String {
        s.replacingOccurrences(of: "|", with: ",")
            .replacingOccurrences(of: ", ,", with: ",")
            .trimmingCharacters(in: .whitespaces)
    }

    // MARK: - Persistence

    private func save() {
        try? JSONEncoder().encode(items).write(to: storeURL)
    }

    private func load() {
        guard let data = try? Data(contentsOf: storeURL),
              let stored = try? JSONDecoder().decode([MailReminder].self, from: data) else { return }
        items = stored
    }
}

/// Notification category / action identifiers, shared with the delegate.
enum NotificationCategory {
    static let mailReminder = "vireo.mail-reminder"
    static let nestAlert = "vireo.nest-alert"
    static let openAction = "vireo.open"
    static let snoozeHourAction = "vireo.snooze-1h"
    static let archiveAction = "vireo.archive"
    static let markReadAction = "vireo.mark-read"

    /// The categories WITH their banner actions — registered once at launch.
    /// A wake/reminder banner offers Snooze 1 Hour / Archive; a nest or
    /// pipeline alert offers Mark as Read. (Identifiers alone do nothing:
    /// macOS only shows buttons for categories registered via
    /// `setNotificationCategories`.)
    static func registerAll() {
        let snooze = UNNotificationAction(identifier: snoozeHourAction, title: "Snooze 1 Hour")
        let archive = UNNotificationAction(identifier: archiveAction, title: "Archive")
        let markRead = UNNotificationAction(identifier: markReadAction, title: "Mark as Read")
        UNUserNotificationCenter.current().setNotificationCategories([
            UNNotificationCategory(identifier: mailReminder, actions: [snooze, archive],
                                   intentIdentifiers: []),
            UNNotificationCategory(identifier: nestAlert, actions: [markRead],
                                   intentIdentifiers: []),
        ])
    }
}

/// The snooze/remind preset menu — tasteful fixed choices, computed against a
/// clock so they're testable. Presets already in the past are dropped; anything
/// else is the Custom… picker (any date + time).
enum SnoozePreset: CaseIterable {
    case thirtyMinutes     // +30 min
    case oneHour           // +1 hour
    case thisEvening       // today 18:00
    case tomorrowMorning   // tomorrow 08:00

    var label: String {
        switch self {
        case .thirtyMinutes:   return "30 Minutes"
        case .oneHour:         return "1 Hour"
        case .thisEvening:     return "This Evening"
        case .tomorrowMorning: return "Tomorrow Morning"
        }
    }

    func date(from now: Date = Date(), calendar: Calendar = .current) -> Date? {
        switch self {
        case .thirtyMinutes:
            return now.addingTimeInterval(30 * 60)
        case .oneHour:
            return now.addingTimeInterval(3600)
        case .thisEvening:
            let evening = calendar.date(bySettingHour: 18, minute: 0, second: 0, of: now)!
            return evening > now.addingTimeInterval(15 * 60) ? evening : nil   // too close/past → drop
        case .tomorrowMorning:
            let tomorrow = calendar.date(byAdding: .day, value: 1, to: now)!
            return calendar.date(bySettingHour: 8, minute: 0, second: 0, of: tomorrow)
        }
    }

    /// The presets worth offering right now, with their resolved dates.
    static func available(from now: Date = Date(), calendar: Calendar = .current) -> [(preset: SnoozePreset, date: Date)] {
        allCases.compactMap { p in p.date(from: now, calendar: calendar).map { (p, $0) } }
    }
}
