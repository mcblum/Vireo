import Foundation

/// Mail automation: trigger → condition → actions (WORKFLOWS.md). The condition
/// is ONE friendly-syntax query (the search bar's language, compiled through
/// `SearchQueryTranslator`); actions are the existing triage verbs — a workflow
/// is a robot clicking the same buttons, never a second mail-mutation path.
///
/// Declarative JSON in config.json: human-readable (`"folder": "School"`, not
/// UUIDs), editable in Settings ▸ Advanced, and exactly the shape an LLM emits
/// through the MCP server. Agents propose, the user disposes: an MCP-created
/// workflow arrives DISABLED with `pendingReview` set, and nothing runs until
/// the user reads the plain-English summary and clicks Enable.
struct Workflow: Identifiable, Codable, Hashable {
    /// Who authored it — shown as a badge in Settings ▸ Workflows.
    enum Source: String, Codable { case user, mcp }

    /// Which Settings surface owns this workflow. `.workflow` (default) shows in
    /// Settings ▸ Workflows; `.pipeline` is a notify-only rule that renders ONLY
    /// in the Settings ▸ Notifications pipelines lens (§8) — same stored type,
    /// one source of truth, no double-editing. Migrated NotificationPipelines and
    /// pipelines added through that lens carry `.pipeline`.
    enum Presentation: String, Codable { case workflow, pipeline }

    var id: UUID
    var name: String
    /// Off by default everywhere: a missing key never silently enables
    /// standing automation, and MCP-created workflows always start false.
    var enabled: Bool = false
    var source: Source = .user
    var presentation: Presentation = .workflow
    /// Set on MCP create/update; cleared when the user enables (or explicitly
    /// dismisses) in Settings ▸ Workflows.
    var pendingReview: Bool = false
    var trigger: WorkflowTrigger = .messageReceived
    /// When a `scheduled` workflow fires (nil for every other trigger). Absent
    /// on a scheduled workflow ⇒ `WorkflowSchedule.fallback`, so a hand-written
    /// config without the key still behaves deterministically.
    var schedule: WorkflowSchedule?
    /// Friendly search syntax (`from:*@school.org is:unread`) — same language,
    /// same translator as the search bar and the MCP tools. Paste it into the
    /// search bar to SEE what it matches. When `chips` is non-empty this is
    /// the COMPILED form of chips+text (the SavedSearch model): chips are the
    /// editable definition, condition is the executable truth.
    var condition: String
    /// Structured definition (the search bar's chip model), carried over by
    /// "Create Workflow from Search/Nest" so the Settings editor renders the
    /// same pills as the bar. Empty = raw-text condition (MCP/JSON authoring).
    var chips: [SearchChip] = []
    /// Free-text remainder of the structured definition.
    var text: String = ""
    /// Per-field and/or choices for multi-chip groups.
    var groupOps: [String: String] = [:]
    /// Mail.app rules semantics: when this workflow fires on a message, later
    /// workflows in the array skip that message.
    var stopProcessing: Bool = false
    /// Run in order; a failure logs and CONTINUES to the next.
    var actions: [WorkflowAction]

    init(id: UUID = UUID(), name: String, enabled: Bool = false,
         source: Source = .user, presentation: Presentation = .workflow,
         pendingReview: Bool = false,
         trigger: WorkflowTrigger = .messageReceived,
         schedule: WorkflowSchedule? = nil, condition: String,
         chips: [SearchChip] = [], text: String = "", groupOps: [String: String] = [:],
         stopProcessing: Bool = false, actions: [WorkflowAction]) {
        self.id = id
        self.name = name
        self.enabled = enabled
        self.source = source
        self.presentation = presentation
        self.pendingReview = pendingReview
        self.trigger = trigger
        self.schedule = schedule
        self.condition = condition
        self.chips = chips
        self.text = text
        self.groupOps = groupOps
        self.stopProcessing = stopProcessing
        self.actions = actions
    }

    // Tolerant decode (the NotificationPipeline pattern): unknown keys ignored,
    // missing optionals defaulted. An unknown trigger or action type does NOT
    // fail the whole config — it decodes as `.unknown`, and `needsNewerVireo`
    // disables the workflow with a visible note instead.
    enum CodingKeys: String, CodingKey {
        case id, name, enabled, source, presentation, pendingReview, trigger, schedule, condition, chips, text, groupOps, stopProcessing, actions
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        name = try c.decode(String.self, forKey: .name)
        enabled = try c.decodeIfPresent(Bool.self, forKey: .enabled) ?? false
        source = try c.decodeIfPresent(Source.self, forKey: .source) ?? .user
        presentation = try c.decodeIfPresent(Presentation.self, forKey: .presentation) ?? .workflow
        pendingReview = try c.decodeIfPresent(Bool.self, forKey: .pendingReview) ?? false
        trigger = WorkflowTrigger(rawValue: try c.decodeIfPresent(String.self, forKey: .trigger) ?? "messageReceived")
        schedule = try c.decodeIfPresent(WorkflowSchedule.self, forKey: .schedule)
        condition = try c.decode(String.self, forKey: .condition)
        chips = try c.decodeIfPresent([SearchChip].self, forKey: .chips) ?? []
        text = try c.decodeIfPresent(String.self, forKey: .text) ?? ""
        groupOps = try c.decodeIfPresent([String: String].self, forKey: .groupOps) ?? [:]
        stopProcessing = try c.decodeIfPresent(Bool.self, forKey: .stopProcessing) ?? false
        actions = try c.decodeIfPresent([WorkflowAction].self, forKey: .actions) ?? []
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode(name, forKey: .name)
        try c.encode(enabled, forKey: .enabled)
        try c.encode(source, forKey: .source)
        if presentation != .workflow { try c.encode(presentation, forKey: .presentation) }
        if pendingReview { try c.encode(pendingReview, forKey: .pendingReview) }
        try c.encode(trigger.rawValue, forKey: .trigger)
        try c.encodeIfPresent(schedule, forKey: .schedule)
        try c.encode(condition, forKey: .condition)
        if !chips.isEmpty { try c.encode(chips, forKey: .chips) }
        if !text.isEmpty { try c.encode(text, forKey: .text) }
        if !groupOps.isEmpty { try c.encode(groupOps, forKey: .groupOps) }
        if stopProcessing { try c.encode(stopProcessing, forKey: .stopProcessing) }
        try c.encode(actions, forKey: .actions)
    }

    /// This config was written by a newer Vireo — don't run what we can't
    /// faithfully execute, don't destroy what we can't represent. The UI shows
    /// a "needs a newer Vireo" note instead of the enable toggle.
    var needsNewerVireo: Bool {
        if case .unknown = trigger { return true }
        // A scheduled workflow whose schedule SHAPE we don't recognize (a newer
        // Vireo's weekly/cron form) parks too — running it daily would misfire.
        if trigger == .scheduled, effectiveSchedule.isUnknown { return true }
        return actions.contains { if case .unknown = $0 { return true } else { return false } }
    }

    /// What a `scheduled` workflow's timing means, config key or not — the
    /// engine, summary, and UI all read this so a missing key can never
    /// diverge between them.
    var effectiveSchedule: WorkflowSchedule { schedule ?? .fallback }

    /// A notify-only rule that belongs in the pipelines lens (§8): marked
    /// `.pipeline`, a single `notify` action, arrival-triggered. The extra
    /// action/trigger checks keep a hand-edited `.pipeline` workflow that grew
    /// real actions VISIBLE in Settings ▸ Workflows rather than vanishing.
    var isPipelineShaped: Bool {
        guard presentation == .pipeline, trigger == .messageReceived,
              actions.count == 1, case .notify = actions[0] else { return false }
        return true
    }

    /// Every distinct host this workflow's webhook actions target — the
    /// per-host consent unit (each must be authorized once, at enable time).
    var webhookHosts: [String] {
        var hosts: [String] = []
        for action in actions {
            if case let .webhook(url, _, _, _) = action,
               let host = URL(string: url)?.host, !hosts.contains(host) {
                hosts.append(host)
            }
        }
        return hosts
    }

    /// Plain-English rendering for the review list:
    /// "When mail matching `from:*@x.org` arrives → move to School, notify, mark read".
    var summary: String {
        let verb: String
        switch trigger {
        case .messageReceived:   verb = "When mail matching “\(condition)” arrives"
        case .messageSent:       verb = "When you send mail matching “\(condition)”"
        case .scheduled:         verb = "Every day at \(effectiveSchedule.timeLabel), for mail matching “\(condition)”"
        case .reminderFired:     verb = "When a reminder or snooze wakes on mail matching “\(condition)”"
        case .unknown(let raw):  verb = "On \(raw) (needs a newer Vireo)"
        }
        guard !actions.isEmpty else { return verb }
        return verb + " → " + actions.map(\.summary).joined(separator: ", ")
    }
}

/// The trigger enum exists so new triggers slot in without migration.
/// Anything unrecognized (a newer Vireo's trigger) parks the workflow with a
/// "needs a newer Vireo" note rather than misfiring.
enum WorkflowTrigger: Hashable {
    case messageReceived
    /// The user's own SENT copy lands (local Sent APPEND or a Sent-folder
    /// sync — both funnel through the same index tick). Auto-file sent mail
    /// by recipient; with `setReminder`, follow-up tracking.
    case messageSent
    /// Re-evaluate the condition on a timer (`Workflow.schedule`): retention
    /// sweeps ("nightly: archive read newsletters older than 7d") and digests
    /// ("unread newsletters at 5pm" — ONE batched banner for N matches). The
    /// wake source is the engine's timer (WorkflowScheduler.swift), never the
    /// index tick.
    case scheduled
    /// A reminder or snooze WAKES on a message matching the condition — the
    /// escalation trigger ("a reminder on mail from the client fires → also
    /// hit the webhook that pages me"). Wake source: `AppState.wake(_:
    /// cancelBanner:)` (WorkflowReminderTrigger.swift), the single
    /// implementation both the precise pre-banner timer and the launch/sweep
    /// catch-up share — never the index tick. Scope is the ONE fired message;
    /// the condition IS evaluated (unlike a manual run, which never re-asks
    /// it). Repeatable-by-firing: a re-snoozed reminder that fires again later
    /// can run its workflows again — an intentional escalation semantic, not a
    /// duplicate-suppression bug (WORKFLOWS.md §3).
    case reminderFired
    case unknown(String)

    init(rawValue: String) {
        switch rawValue {
        case "messageReceived": self = .messageReceived
        case "messageSent":     self = .messageSent
        case "scheduled":       self = .scheduled
        case "reminderFired":   self = .reminderFired
        default:                self = .unknown(rawValue)
        }
    }

    var rawValue: String {
        switch self {
        case .messageReceived:  return "messageReceived"
        case .messageSent:      return "messageSent"
        case .scheduled:        return "scheduled"
        case .reminderFired:    return "reminderFired"
        case .unknown(let raw): return raw
        }
    }

    /// Triggers evaluated per index tick over the lastmod window — the ONE
    /// engine pass in `runWorkflows()`. They differ only in which slice of the
    /// store they see (`AppState.workflowScopedSelector`): received mail vs.
    /// the user's own sent copies. Triggers with their own wake sources return
    /// false and enter the shared executor elsewhere — `scheduled` through the
    /// engine timer (WorkflowScheduler.swift), `reminderFired` through the
    /// reminder store's wake (WorkflowReminderTrigger.swift).
    var isIndexDriven: Bool {
        switch self {
        case .messageReceived, .messageSent:  return true
        case .scheduled, .reminderFired, .unknown: return false
        }
    }
}

/// When a `scheduled` workflow fires. v1 is ONE shape — daily at a time of day
/// (the spec's canonical cases: "nightly", "at 5pm") — but it decodes
/// tolerantly by `kind`, so a future Vireo's shape (weekly, cron) parks the
/// workflow with "needs a newer Vireo" instead of silently misfiring daily.
/// Encoded `{"kind": "daily", "at": "17:00"}`; a missing kind means daily, so
/// an LLM emitting just `{"at": "17:00"}` does the obvious thing.
enum WorkflowSchedule: Hashable, Codable {
    /// Every day at `at` — a 24-hour clock time like "17:00", local time.
    case daily(at: String)
    case unknown(kind: String)

    /// What a scheduled workflow with NO schedule key means. Deterministic and
    /// boring by design — never a reason to park a workflow.
    static let fallback = WorkflowSchedule.daily(at: "09:00")

    enum CodingKeys: String, CodingKey { case kind, at }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let kind = try c.decodeIfPresent(String.self, forKey: .kind) ?? "daily"
        switch kind {
        case "daily":
            self = .daily(at: try c.decodeIfPresent(String.self, forKey: .at) ?? "09:00")
        default:
            self = .unknown(kind: kind)
        }
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .daily(let at):
            try c.encode("daily", forKey: .kind)
            try c.encode(at, forKey: .at)
        case .unknown(let kind):
            try c.encode(kind, forKey: .kind)
        }
    }

    /// "17:00" for the daily shape — the summary/UI label.
    var timeLabel: String {
        switch self {
        case .daily(let at):     return at
        case .unknown(let kind): return kind
        }
    }

    var isUnknown: Bool {
        if case .unknown = self { return true }
        return false
    }
}

/// One workflow step. All local verbs ride AppState's triage machinery (undo,
/// spam training, the activity log all keep working); `webhook` is the one
/// gated egress. Encoded as `{"type": "move", "folder": "School", …}` — the
/// shape an LLM emits. Unknown types decode as `.unknown` (tolerated, never run).
enum WorkflowAction: Hashable, Codable {
    case move(folder: String)
    case archive
    case trash
    case markSpam
    case markRead
    case flag
    case tag(add: [String], remove: [String])
    /// `sound` carries the pipeline's independent sound toggle (§8 fidelity):
    /// a banner plays a sound only when `sound` is set AND the priority isn't
    /// quiet. Absent in JSON ⇒ true, so pre-§8 notify actions are unchanged.
    case notify(priority: NotificationPipeline.Priority, body: String?, sound: Bool)
    case setReminder(after: String?, at: String?)
    case webhook(url: String, method: String, body: String?, headers: [String: String]?)
    case unknown(type: String)

    enum CodingKeys: String, CodingKey {
        case type, folder, add, remove, priority, body, sound, after, at, url, method, headers
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let type = try c.decodeIfPresent(String.self, forKey: .type) ?? ""
        switch type {
        case "move":
            self = .move(folder: try c.decodeIfPresent(String.self, forKey: .folder) ?? "")
        case "archive":  self = .archive
        case "trash":    self = .trash
        case "markSpam": self = .markSpam
        case "markRead": self = .markRead
        case "flag":     self = .flag
        case "tag":
            self = .tag(add: try c.decodeIfPresent([String].self, forKey: .add) ?? [],
                        remove: try c.decodeIfPresent([String].self, forKey: .remove) ?? [])
        case "notify":
            let raw = try c.decodeIfPresent(String.self, forKey: .priority)
            self = .notify(priority: raw.flatMap(NotificationPipeline.Priority.init(rawValue:)) ?? .standard,
                           body: try c.decodeIfPresent(String.self, forKey: .body),
                           sound: try c.decodeIfPresent(Bool.self, forKey: .sound) ?? true)
        case "setReminder":
            self = .setReminder(after: try c.decodeIfPresent(String.self, forKey: .after),
                                at: try c.decodeIfPresent(String.self, forKey: .at))
        case "webhook":
            self = .webhook(url: try c.decodeIfPresent(String.self, forKey: .url) ?? "",
                            method: try c.decodeIfPresent(String.self, forKey: .method) ?? "POST",
                            body: try c.decodeIfPresent(String.self, forKey: .body),
                            headers: try c.decodeIfPresent([String: String].self, forKey: .headers))
        default:
            self = .unknown(type: type)
        }
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case let .move(folder):
            try c.encode("move", forKey: .type)
            try c.encode(folder, forKey: .folder)
        case .archive:  try c.encode("archive", forKey: .type)
        case .trash:    try c.encode("trash", forKey: .type)
        case .markSpam: try c.encode("markSpam", forKey: .type)
        case .markRead: try c.encode("markRead", forKey: .type)
        case .flag:     try c.encode("flag", forKey: .type)
        case let .tag(add, remove):
            try c.encode("tag", forKey: .type)
            if !add.isEmpty { try c.encode(add, forKey: .add) }
            if !remove.isEmpty { try c.encode(remove, forKey: .remove) }
        case let .notify(priority, body, sound):
            try c.encode("notify", forKey: .type)
            try c.encode(priority.rawValue, forKey: .priority)
            try c.encodeIfPresent(body, forKey: .body)
            if !sound { try c.encode(sound, forKey: .sound) }
        case let .setReminder(after, at):
            try c.encode("setReminder", forKey: .type)
            try c.encodeIfPresent(after, forKey: .after)
            try c.encodeIfPresent(at, forKey: .at)
        case let .webhook(url, method, body, headers):
            try c.encode("webhook", forKey: .type)
            try c.encode(url, forKey: .url)
            try c.encode(method, forKey: .method)
            try c.encodeIfPresent(body, forKey: .body)
            try c.encodeIfPresent(headers, forKey: .headers)
        case let .unknown(type):
            try c.encode(type, forKey: .type)
        }
    }

    /// Short phrase for the plain-English workflow summary and per-message
    /// action plans ("move to School", "webhook hooks.slack.com").
    var summary: String {
        switch self {
        case let .move(folder):       return "move to \(folder)"
        case .archive:                return "archive"
        case .trash:                  return "trash"
        case .markSpam:               return "mark as spam"
        case .markRead:               return "mark read"
        case .flag:                   return "flag"
        case let .tag(add, remove):
            let parts = add.map { "+\($0)" } + remove.map { "-\($0)" }
            return "tag \(parts.joined(separator: " "))"
        case let .notify(priority, _, _): return priority == .standard ? "notify" : "notify (\(priority.label.lowercased()))"
        case let .setReminder(after, at):
            if let after { return "remind after \(after)" }
            if let at { return "remind at \(at)" }
            return "remind"
        case let .webhook(url, _, _, _):
            return "webhook \(URL(string: url)?.host ?? url)"
        case let .unknown(type):      return "\(type) (needs a newer Vireo)"
        }
    }
}
