import Foundation

/// The workflow engine's durable seen-watermark (`workflow-state.json`):
/// per-workflow lastmod + a recent message-id ring, guaranteeing at-most-once
/// per message per workflow EVEN ACROSS RELAUNCHES — the NestNotifier seen-set
/// made persistent (its in-memory set re-primes every launch, which is fine
/// for banners but not for actions that move mail).
///
/// Priming: a workflow with no stored watermark (just enabled, first ever run,
/// or the notmuch database was rebuilt under a new UUID) records the current
/// revision SILENTLY and fires on nothing — no retroactive storm over 87k
/// messages (the NestNotifier lesson). Retroactive application is its own
/// explicit, user-confirmed path through the preview pane.
@MainActor
final class WorkflowStateStore: ObservableObject {
    /// One workflow's watermark: everything at or before `lastmod` (in database
    /// incarnation `dbUUID`) has been considered; `seen` rings the most recent
    /// message-ids actually processed, guarding the window where a workflow's
    /// own actions bump lastmod and re-surface the same message next tick.
    struct Mark: Codable {
        var dbUUID: String
        var lastmod: Int
        var seen: [String] = []
        /// `scheduled` trigger only: the slot the last run covered (or the
        /// priming stamp at enable). For scheduled workflows `seen` is the
        /// per-WINDOW acted ring — reset each run by `beginScheduledRun` — not
        /// the forever-ring the arrival triggers keep.
        var lastScheduledFire: Date?

        enum CodingKeys: String, CodingKey { case dbUUID, lastmod, seen, lastScheduledFire }
        init(dbUUID: String, lastmod: Int, seen: [String] = [],
             lastScheduledFire: Date? = nil) {
            self.dbUUID = dbUUID
            self.lastmod = lastmod
            self.seen = seen
            self.lastScheduledFire = lastScheduledFire
        }
        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            dbUUID = try c.decodeIfPresent(String.self, forKey: .dbUUID) ?? ""
            lastmod = try c.decodeIfPresent(Int.self, forKey: .lastmod) ?? 0
            seen = try c.decodeIfPresent([String].self, forKey: .seen) ?? []
            lastScheduledFire = try c.decodeIfPresent(Date.self, forKey: .lastScheduledFire)
        }
    }

    /// Cap on the per-workflow id ring. One index tick fires on at most
    /// `WorkflowEngine` caps' worth of messages, so a thousand ids of memory
    /// comfortably outlasts any window where lastmod could re-offer them.
    static let seenRingLimit = 1000

    /// One workflow's model-call spend for one local calendar day — the
    /// `llm` action's daily-budget counter. Deliberately NOT inside `Mark`:
    /// disabling a workflow drops its Mark (re-enable re-primes), and an
    /// enable/disable toggle must never reset the day's spend — that would be
    /// a one-click budget bypass. Spend is dropped only with the workflow
    /// itself (`purge`/`retain`).
    struct LLMSpend: Codable {
        var day: String
        var calls: Int
    }

    private var marks: [UUID: Mark] = [:]
    private var seenSets: [UUID: Set<String>] = [:]   // fast lookup mirror of each ring
    private var llmSpend: [UUID: LLMSpend] = [:]
    /// The store incarnation (notmuch DB UUID) whose initial download has
    /// settled — nil until the first full sync EVER completes (or after the
    /// index is rebuilt under a new UUID). While the CURRENT incarnation is
    /// unsettled, the arrival pass adopts every window silently; once settled,
    /// windows come from each workflow's persisted mark alone, which is what
    /// lets mail that arrived while Vireo was closed still fire on the next
    /// launch (the 0.0.64 offline-gap fix).
    private var settledDBUUID: String?
    /// An account-add backfill is streaming in: suppress arrivals exactly like
    /// the unsettled state until the next settle. PERSISTED (not session
    /// state) — quitting mid-download must not turn the rest of the new
    /// account's history into "arrivals" on relaunch.
    private var backfillSettling = false

    private var storeURL: URL {
        BundledTools.supportDirectory.appendingPathComponent("workflow-state.json")
    }

    init() { load() }

    // MARK: - LLM spend (the daily budget's counter)

    /// The local calendar day spend is bucketed by ("2026-07-12"). Injected
    /// into the calls below for tests; rollover = the stored day differing
    /// from the asked-about day.
    nonisolated static func day(of date: Date = Date(), calendar: Calendar = .current) -> String {
        let c = calendar.dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", c.year ?? 0, c.month ?? 0, c.day ?? 0)
    }

    /// Model calls this workflow has spent today. A stored entry from an
    /// earlier day reads as 0 (rollover happens at check time, no timer).
    func llmCallsToday(_ id: UUID, day: String = WorkflowStateStore.day()) -> Int {
        guard let spend = llmSpend[id], spend.day == day else { return 0 }
        return spend.calls
    }

    /// Count spent model calls (call BEFORE the model call — an attempt spends
    /// the budget whether or not the server answers; fail-closed accounting).
    func recordLLMSpend(_ id: UUID, calls: Int = 1, day: String = WorkflowStateStore.day()) {
        let current = llmCallsToday(id, day: day)
        llmSpend[id] = LLMSpend(day: day, calls: current + calls)
        persist()
    }

    func watermark(for id: UUID) -> Mark? { marks[id] }

    // MARK: - Settle state (the arrival pass's suppression gate, 0.0.64)

    /// Has the initial download of THIS store incarnation ever settled?
    /// False for a fresh store, a pre-0.0.64 state file (no stamp — the first
    /// launch after upgrading adopts one last gap silently, then settles),
    /// and a rebuilt index's new UUID.
    func hasSettled(dbUUID: String) -> Bool { settledDBUUID == dbUUID }

    /// An account-add backfill window is open (see `beginBackfillWindow`).
    var isBackfillSettling: Bool { backfillSettling }

    /// An account was added: its whole history is about to stream in as
    /// genuinely-fresh sub-cap ticks that must not fire. Closed by the next
    /// `recordSettle` (the full sync that finishes the download).
    func beginBackfillWindow() {
        guard !backfillSettling else { return }
        backfillSettling = true
        persist()
    }

    /// The download settled (AppState's afterSync, the same moment the
    /// notification fire-floor arms): carry every current-incarnation mark to
    /// the settle revision FIRST, then stamp the store settled and close any
    /// backfill window. The order is the race-freedom — a pass that started
    /// suppressed can only advance marks monotonically below the settle
    /// revision, so nothing adopted can re-fire once the stamp lands.
    func recordSettle(dbUUID: String, revision: Int) {
        for (id, mark) in marks where mark.dbUUID == dbUUID && mark.lastmod < revision {
            marks[id]?.lastmod = revision
        }
        settledDBUUID = dbUUID
        backfillSettling = false
        persist()
    }

    /// First pass after enabling primes silently: record where the index is
    /// now, fire on nothing before it.
    func prime(_ id: UUID, revision: Int, dbUUID: String) {
        marks[id] = Mark(dbUUID: dbUUID, lastmod: revision)
        seenSets[id] = []
        persist()
    }

    func hasSeen(_ messageID: String, workflow id: UUID) -> Bool {
        seenSets[id]?.contains(messageID) ?? false
    }

    /// Record processed ids (ring-capped) — call for every message a workflow
    /// matched this tick, including ones another workflow's `stopProcessing`
    /// skipped (the message was considered; it must not fire late).
    func markSeen(_ messageIDs: [String], workflow id: UUID) {
        guard var mark = marks[id], !messageIDs.isEmpty else { return }
        var set = seenSets[id] ?? Set(mark.seen)
        for mid in messageIDs where !set.contains(mid) {
            mark.seen.append(mid)
            set.insert(mid)
        }
        if mark.seen.count > Self.seenRingLimit {
            let dropped = mark.seen.prefix(mark.seen.count - Self.seenRingLimit)
            dropped.forEach { set.remove($0) }
            mark.seen.removeFirst(mark.seen.count - Self.seenRingLimit)
        }
        marks[id] = mark
        seenSets[id] = set
        persist()
    }

    /// Advance the watermark after a tick's evaluation completed.
    func advance(_ id: UUID, to revision: Int) {
        guard var mark = marks[id], revision > mark.lastmod else { return }
        mark.lastmod = revision
        marks[id] = mark
        persist()
    }

    // MARK: - Scheduled trigger (window stamp + per-window ring)

    /// The slot the last scheduled run covered, or the priming stamp — nil
    /// means "never primed" (the scheduler primes before ever firing).
    func lastScheduledFire(for id: UUID) -> Date? { marks[id]?.lastScheduledFire }

    /// Enabling a scheduled workflow stamps "considered up to now" WITHOUT
    /// running — the first real run is the NEXT scheduled time (no storm at
    /// enable; the arrival prime's twin). Existing mark fields are kept.
    func primeSchedule(_ id: UUID, at date: Date) {
        var mark = marks[id] ?? Mark(dbUUID: "", lastmod: 0)
        mark.lastScheduledFire = date
        marks[id] = mark
        if seenSets[id] == nil { seenSets[id] = Set(mark.seen) }
        persist()
    }

    /// A scheduled run begins: record the window and reset the acted ring,
    /// BEFORE any action runs. Recording the slot first is what makes the run
    /// at-most-once per window even across a mid-run crash + relaunch (skip,
    /// never double-act — the arrival bias). Resetting the ring is the
    /// dedupe-BY-WINDOW semantics: a sweep must be able to act on a message it
    /// acted on yesterday (still unread ⇒ still matches), never twice in one
    /// window.
    func beginScheduledRun(_ id: UUID, at slot: Date) {
        var mark = marks[id] ?? Mark(dbUUID: "", lastmod: 0)
        mark.lastScheduledFire = slot
        mark.seen = []
        marks[id] = mark
        seenSets[id] = []
        persist()
    }

    /// Forget a DISABLED workflow's watermark — re-enabling re-primes
    /// (the NestNotifier toggle semantics). The day's llm spend deliberately
    /// SURVIVES this: a disable/enable toggle must not reset the budget
    /// (see `LLMSpend`). Deleting a workflow goes through `purge`.
    func drop(_ id: UUID) {
        guard marks[id] != nil else { return }
        marks[id] = nil
        seenSets[id] = nil
        persist()
    }

    /// Forget EVERYTHING about a deleted workflow — watermark and spend.
    func purge(_ id: UUID) {
        guard marks[id] != nil || llmSpend[id] != nil else { return }
        marks[id] = nil
        seenSets[id] = nil
        llmSpend[id] = nil
        persist()
    }

    /// Prune state for workflows that no longer exist in config.
    func retain(ids: [UUID]) {
        let keep = Set(ids)
        let stale = Set(marks.keys).union(llmSpend.keys).filter { !keep.contains($0) }
        guard !stale.isEmpty else { return }
        stale.forEach { marks[$0] = nil; seenSets[$0] = nil; llmSpend[$0] = nil }
        persist()
    }

    /// On-disk shape since the llm action: `{marks, llmSpend}`. Files written
    /// before that were the bare marks dictionary (which UUID keys encode as a
    /// flat JSON array), so the legacy decode below can never false-match.
    /// `settledDBUUID`/`backfillSettling` joined in 0.0.64 — absent in older
    /// files, which therefore read as "never settled" (see `hasSettled`).
    private struct StoreFile: Codable {
        var marks: [UUID: Mark]
        var llmSpend: [UUID: LLMSpend]?
        var settledDBUUID: String?
        var backfillSettling: Bool?
    }

    // main-actor I/O: launch-only read, before the engine's first tick; ordered behind pending writes.
    private func load() {
        guard let data = StoreWriter.shared.readSynchronously(storeURL) else { return }
        if let decoded = try? JSONDecoder().decode(StoreFile.self, from: data) {
            marks = decoded.marks
            llmSpend = decoded.llmSpend ?? [:]
            settledDBUUID = decoded.settledDBUUID
            backfillSettling = decoded.backfillSettling ?? false
        } else if let legacy = try? JSONDecoder().decode([UUID: Mark].self, from: data) {
            marks = legacy   // pre-llm file: watermarks only, no spend yet
        } else {
            return
        }
        seenSets = marks.mapValues { Set($0.seen) }
    }

    /// Snapshot on main (value copies), encode + write on the store writer's
    /// serial queue — this ran inline after every workflow firing (#21).
    private func persist() {
        StoreWriter.shared.write(StoreFile(marks: marks, llmSpend: llmSpend,
                                           settledDBUUID: settledDBUUID,
                                           backfillSettling: backfillSettling),
                                 to: storeURL)
    }
}
