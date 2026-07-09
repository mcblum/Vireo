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
    private var seenPipelines: [UUID: Set<String>] = [:]   // pipeline id → same

    func check(nests: [SavedSearch], notmuch: NotmuchClient) async {
        let watching = nests.filter(\.notify)
        // Dropping the toggle also drops its memory — re-enabling re-primes.
        for name in seen.keys where !watching.contains(where: { $0.name == name }) {
            seen[name] = nil
        }
        for nest in watching {
            let scope = nest.inboxOnly ? " and tag:inbox" : ""
            let query = "(\(nest.query))\(scope) and tag:unread"
            guard let threads = try? await notmuch.search(.freeText(query), limit: 50) else { continue }
            let prior = seen[nest.name]
            seen[nest.name, default: []].formUnion(threads.map(\.topMessageID))
            guard let prior else { continue }   // first pass primes silently
            let fresh = threads.filter { !prior.contains($0.topMessageID) }
            guard !fresh.isEmpty else { continue }
            await Self.post(nest: nest, fresh: fresh)
        }
    }

    /// Pipeline pass — same new-by-message-id semantics as nests, keyed by
    /// pipeline id. `compiled` is the query already through the translator
    /// (the caller owns the newsletter-sender context).
    func check(pipelines: [(pipeline: NotificationPipeline, compiled: String)],
               notmuch: NotmuchClient) async {
        let active = pipelines.filter { $0.pipeline.enabled }
        for id in seenPipelines.keys where !active.contains(where: { $0.pipeline.id == id }) {
            seenPipelines[id] = nil
        }
        for (pipeline, compiled) in active {
            let query = "(\(compiled)) and tag:unread"
            guard let threads = try? await notmuch.search(.freeText(query), limit: 50) else { continue }
            let prior = seenPipelines[pipeline.id]
            seenPipelines[pipeline.id, default: []].formUnion(threads.map(\.topMessageID))
            guard let prior else { continue }   // first pass primes silently
            let fresh = threads.filter { !prior.contains($0.topMessageID) }
            guard !fresh.isEmpty else { continue }
            await Self.post(pipeline: pipeline, fresh: fresh)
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

    /// A workflow `notify` action's banner — same delivery-style vocabulary as
    /// pipelines, but the body is the workflow's rendered template and the
    /// click reveals the workflow's condition as a search (the same view the
    /// rule watches). Public: the engine posts one per firing message.
    static func postWorkflow(named name: String, body: String, subtitle: String,
                             condition: String, messageID: String,
                             priority: NotificationPipeline.Priority) async {
        guard await ReminderStore.ensureAuthorized() else { return }
        let content = UNMutableNotificationContent()
        content.title = name
        if !subtitle.isEmpty { content.subtitle = ReminderStore.cleanSender(subtitle) }
        content.body = body
        switch priority {
        case .timeSensitive: content.interruptionLevel = .timeSensitive
        case .standard:      content.interruptionLevel = .active
        case .quiet:         content.interruptionLevel = .passive
        }
        if priority != .quiet { content.sound = .default }
        content.userInfo = ["pipelineQuery": condition, "messageIDs": [messageID]]
        content.categoryIdentifier = NotificationCategory.nestAlert
        let request = UNNotificationRequest(identifier: "workflow-\(name)-\(UUID().uuidString)",
                                            content: content, trigger: nil)   // deliver now
        try? await UNUserNotificationCenter.current().add(request)
    }

    /// A queued folder move failed server-side (missing/renamed folder,
    /// connectivity, permissions). Unlike trash/spam, a move has no reconcile to
    /// self-heal it — the mail is still in the Inbox, NOT where a rule or workflow
    /// already reported it went. Staying silent here is exactly "said it worked
    /// when it didn't", so tell the user.
    static func postMoveFailed(count: Int, folder: String, account: String) async {
        guard await ReminderStore.ensureAuthorized() else { return }
        let content = UNMutableNotificationContent()
        content.title = "Move failed"
        if !account.isEmpty { content.subtitle = account }
        let noun = count == 1 ? "message" : "messages"
        content.body = "Couldn’t move \(count) \(noun) to “\(folder)”. They’re still in your Inbox."
        content.interruptionLevel = .active
        content.sound = .default
        content.categoryIdentifier = NotificationCategory.nestAlert
        let request = UNNotificationRequest(identifier: "move-failed-\(UUID().uuidString)",
                                            content: content, trigger: nil)   // deliver now
        try? await UNUserNotificationCenter.current().add(request)
    }

    private static func post(pipeline: NotificationPipeline, fresh: [ThreadSummary]) async {
        guard await ReminderStore.ensureAuthorized() else { return }
        let content = UNMutableNotificationContent()
        content.title = "New in \(pipeline.name)"
        let first = fresh[0]
        content.subtitle = ReminderStore.cleanSender(first.authors)
        content.body = fresh.count == 1 ? first.subject : "\(first.subject)  (+\(fresh.count - 1) more)"
        // Delivery style is the pipeline's whole point: time-sensitive banners
        // for people, a silent Notification Center entry for machinery. macOS
        // downgrades .timeSensitive gracefully where it isn't allowed.
        switch pipeline.priority {
        case .timeSensitive: content.interruptionLevel = .timeSensitive
        case .standard:      content.interruptionLevel = .active
        case .quiet:         content.interruptionLevel = .passive
        }
        if pipeline.sound && pipeline.priority != .quiet { content.sound = .default }
        content.userInfo = ["pipelineQuery": pipeline.query,
                            "messageIDs": fresh.map(\.topMessageID)]
        content.categoryIdentifier = NotificationCategory.nestAlert
        let request = UNNotificationRequest(identifier: "pipeline-\(pipeline.id)-\(UUID().uuidString)",
                                            content: content, trigger: nil)   // deliver now
        try? await UNUserNotificationCenter.current().add(request)
    }
}
