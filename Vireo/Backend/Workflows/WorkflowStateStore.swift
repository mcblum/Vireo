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

    private var marks: [UUID: Mark] = [:]
    private var seenSets: [UUID: Set<String>] = [:]   // fast lookup mirror of each ring

    private var storeURL: URL {
        BundledTools.supportDirectory.appendingPathComponent("workflow-state.json")
    }

    init() { load() }

    func watermark(for id: UUID) -> Mark? { marks[id] }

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

    /// Forget a disabled/deleted workflow's state — re-enabling re-primes
    /// (the NestNotifier toggle semantics).
    func drop(_ id: UUID) {
        guard marks[id] != nil else { return }
        marks[id] = nil
        seenSets[id] = nil
        persist()
    }

    /// Prune state for workflows that no longer exist in config.
    func retain(ids: [UUID]) {
        let keep = Set(ids)
        let stale = marks.keys.filter { !keep.contains($0) }
        guard !stale.isEmpty else { return }
        stale.forEach { marks[$0] = nil; seenSets[$0] = nil }
        persist()
    }

    private func load() {
        guard let data = try? Data(contentsOf: storeURL),
              let decoded = try? JSONDecoder().decode([UUID: Mark].self, from: data) else { return }
        marks = decoded
        seenSets = decoded.mapValues { Set($0.seen) }
    }

    private func persist() {
        guard let data = try? JSONEncoder().encode(marks) else { return }
        try? data.write(to: storeURL, options: .atomic)
    }
}
