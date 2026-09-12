import Foundation
import UserNotifications

/// Per-nest new-mail notifications: a nest with `notify` on posts a system
/// banner when a NEW unread conversation starts matching its query.
///
/// "New" is tracked by message-id against what the nest matched last time —
/// no date math (late-arriving mail with old Date headers still counts) and
/// no lastmod noise (retag passes don't fire it). The first check after
/// launch PRIMES silently: mail can only arrive while the app runs (it owns
/// the sync), so pre-existing unread at launch was either already announced
/// or predates the toggle.
@MainActor
final class NestNotifier {
    private var seen: [String: Set<String>] = [:]   // nest name → announced/primed ids

    func check(nests: [SavedSearch], notmuch: NotmuchClient, suppressBanners: Bool = false) async {
        let watching = nests.filter(\.notify)
        // Dropping the toggle also drops its memory — re-enabling re-primes.
        for name in seen.keys where !watching.contains(where: { $0.name == name }) {
            seen[name] = nil
        }
        for nest in watching {
            let scope = nest.inboxOnly ? " and tag:inbox" : ""
            let query = "(\(nest.query))\(scope) and tag:unread"
            // Background per ARCHITECTURE.md rule 2 — no user gesture: this runs
            // per notify-enabled nest on every changed sync tick. Limit matches
            // the workflow arrival cap so priming adopts a wide-enough set and a
            // backfill-sized window is observable (a 50-cap hid both).
            guard let threads = try? await notmuch.search(.freeText(query),
                                                          limit: AppState.workflowArrivalCap,
                                                          lane: .background) else { continue }
            let prior = seen[nest.name]
            seen[nest.name, default: []].formUnion(threads.map(\.topMessageID))
            guard let prior else { continue }   // first pass primes silently
            // Initial sync still settling (arrival fire-floor unset): the
            // formUnion above already adopted this window into `seen`, so post
            // nothing — a new account's backfill must never banner a nest either
            // (Matt's ruling 2026-08-06). Steady state passes `false`.
            guard !suppressBanners else { continue }
            // Announce only threads carrying the fresh-arrival marker: the
            // seen-set alone couldn't tell a new message from OLD mail newly
            // MATCHING the query — the v4 re-screen heal re-tagged weeks-old
            // unread mail into notify nests and every one announced as if
            // just sent (field find 2026-08-04). Old mail drifting into a
            // nest is silently adopted (the formUnion above), never bannered.
            let fresh = threads.filter {
                !prior.contains($0.topMessageID) && $0.tags.contains(NotmuchClient.freshTag)
            }
            guard !fresh.isEmpty else { continue }
            // Backfill guard, mirroring the workflow arrival pass: a new
            // account's history streaming in (or a mass re-tag) can dump a
            // cap-sized batch of fresh-marked matches into a notify nest —
            // priming silences only the first tick. A window this large is
            // never organic arrival; it's already adopted into `seen` above, so
            // just don't banner it ("thousands of banners for old mail", field
            // report 2026-08-06).
            guard fresh.count < AppState.workflowArrivalCap else {
                DebugLog.log("nest notify: “\(nest.name)” \(fresh.count) fresh (backfill-sized) — adopting silently")
                continue
            }
            await Self.post(nest: nest, fresh: fresh)
        }
    }

    private static func post(nest: SavedSearch, fresh: [ThreadSummary]) async {
        guard await ReminderStore.ensureAuthorized() else { return }
        let content = UNMutableNotificationContent()
        content.title = "New in \(nest.name)"
        let first = fresh[0]
        content.subtitle = ReminderStore.cleanSender(first.authors)
        content.body = fresh.count == 1 ? first.subject : "\(first.subject)  (+\(fresh.count - 1) more)"
        content.sound = .default
        content.userInfo = ["nestID": nest.id,
                            "messageIDs": fresh.map(\.topMessageID)]
        content.categoryIdentifier = NotificationCategory.nestAlert
        let request = UNNotificationRequest(identifier: "nest-\(nest.name)-\(UUID().uuidString)",
                                            content: content, trigger: nil)   // deliver now
        try? await UNUserNotificationCenter.current().add(request)
    }

    /// A workflow `notify` action's banner — the same delivery machinery that
    /// nests and pipelines share, generalized so the engine can post ONE banner
    /// for a whole arrival tick (§8 batching). The caller owns:
    /// - `title` — "New in <name>" for a pipeline-lens rule (unchanged from the
    ///   old pipeline banner), the bare workflow name otherwise;
    /// - `body` — a fully rendered template for a single match, or the pipeline
    ///   "<subject>  (+N more)" shape for a batch (a batch can't render N
    ///   templates, and must never wait on N summaries);
    /// - `messageIDs` — every message the banner stands for, so the banner's
    ///   Mark Read action clears them all.
    /// `sound` mirrors the pipeline's independent toggle: a sound plays only
    /// when set AND the priority isn't quiet.
    static func postWorkflow(title: String, body: String, subtitle: String,
                             condition: String, messageIDs: [String],
                             priority: NotificationPipeline.Priority, sound: Bool) async {
        guard await ReminderStore.ensureAuthorized() else { return }
        let content = UNMutableNotificationContent()
        content.title = title
        if !subtitle.isEmpty { content.subtitle = ReminderStore.cleanSender(subtitle) }
        content.body = body
        // Delivery style is the rule's whole point: time-sensitive banners for
        // people, a silent Notification Center entry for machinery. macOS
        // downgrades .timeSensitive gracefully where it isn't allowed.
        switch priority {
        case .timeSensitive: content.interruptionLevel = .timeSensitive
        case .standard:      content.interruptionLevel = .active
        case .quiet:         content.interruptionLevel = .passive
        }
        if sound && priority != .quiet { content.sound = .default }
        content.userInfo = ["pipelineQuery": condition, "messageIDs": messageIDs]
        content.categoryIdentifier = NotificationCategory.nestAlert
        // A stable-ish identifier in the nest/pipeline family; the UUID keeps
        // rapid ticks from coalescing into one system banner.
        let request = UNNotificationRequest(identifier: "workflow-\(UUID().uuidString)",
                                            content: content, trigger: nil)   // deliver now
        try? await UNUserNotificationCenter.current().add(request)
    }

    /// A queued folder move was ABANDONED: the server refused it outright
    /// (missing/renamed folder, permissions), or the post-sync retry lane
    /// (MoveRetryStore) exhausted its attempt/age caps. Transient network
    /// failures no longer banner — they park and retry once the account's
    /// channel syncs again (owner ruling 2026-09-05) — but a move Vireo is
    /// giving up on must be said out loud: the mail is still in the Inbox,
    /// NOT where a rule or workflow already reported it went, and staying
    /// silent is exactly "said it worked when it didn't".
    /// `noun` names the abandoned VERB (0.0.74): "move", "label", or
    /// "label removal". A label that never landed must not report itself as a
    /// failed move — the mail did not stay in the Inbox, it simply never gained
    /// (or lost) the label.
    static func postMoveFailed(count: Int, folder: String, account: String,
                               noun verb: String = "move") async {
        guard await ReminderStore.ensureAuthorized() else { return }
        let content = UNMutableNotificationContent()
        if !account.isEmpty { content.subtitle = account }
        let noun = count == 1 ? "message" : "messages"
        switch verb {
        case "label":
            content.title = "Filing failed"
            content.body = "Couldn’t add \(count) \(noun) to “\(folder)”. Nothing else changed."
        case "label removal":
            content.title = "Removal failed"
            content.body = "Couldn’t remove \(count) \(noun) from “\(folder)”. They’re still in it."
        default:
            content.title = "Move failed"
            content.body = "Couldn’t move \(count) \(noun) to “\(folder)”. They’re still in your Inbox."
        }
        content.interruptionLevel = .active
        content.sound = .default
        content.categoryIdentifier = NotificationCategory.nestAlert
        let request = UNNotificationRequest(identifier: "move-failed-\(UUID().uuidString)",
                                            content: content, trigger: nil)   // deliver now
        try? await UNUserNotificationCenter.current().add(request)
    }

    /// A scheduled send failed at fire time (0.0.55). The draft is parked in
    /// the Scheduled nest with the error — this banner is how an unattended
    /// user finds out the mail did NOT go. Identifier prefix "send-failed-"
    /// is non-UUID-shaped on purpose: reconcileNotificationCenter must never
    /// mistake it for an orphaned reminder. Fire-and-forget from a MainActor
    /// hook, hence the wrapping Task inside.
    static func postScheduledSendFailed(subject: String, error: String) {
        Task {
            guard await ReminderStore.ensureAuthorized() else { return }
            let content = UNMutableNotificationContent()
            content.title = "Scheduled send failed"
            content.subtitle = subject
            content.body = "\(error) The message is waiting in Scheduled — open Vireo to retry."
            content.interruptionLevel = .timeSensitive
            content.sound = .default
            content.categoryIdentifier = NotificationCategory.nestAlert
            let request = UNNotificationRequest(identifier: "send-failed-\(UUID().uuidString)",
                                                content: content, trigger: nil)   // deliver now
            try? await UNUserNotificationCenter.current().add(request)
        }
    }
}
