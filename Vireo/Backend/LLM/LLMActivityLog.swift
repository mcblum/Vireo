import Foundation
import Combine

/// The assistant's decisions. The durable record is `byMessage` — the latest
/// verdict per Message-ID — persisted to a JSON file in Application Support and
/// kept forever (the verdict ALSO lives in the mail DB as notmuch `llm-*` tags;
/// this store adds the model's reason/confidence). It is never auto-cleared; only
/// `reset()` (an explicit user action) wipes it. `recent` is the session timeline
/// shown in the Assistant panel (includes transient errors, newest first).
@MainActor
final class LLMActivityLog: ObservableObject {
    @Published private(set) var recent: [LLMActivity] = []
    /// Latest verdict per Message-ID — durable; drives the inline verdict pills.
    @Published private(set) var byMessage: [String: LLMActivity] = [:]
    /// Bumps on every mutation (insert / resolve / outcome / reset) so a list backed
    /// by `NativeList` knows to reload — `recent` changing in place isn't a scalar.
    @Published private(set) var revision = 0
    /// Message-IDs with a summary call in flight — drives the reader's spinner.
    /// Session-only. Lives here (not on AppState) so the churn of a batch
    /// summarize pass re-renders only the views that show the spinner.
    @Published private(set) var summarizing: Set<String> = []

    func beginSummarizing(_ id: String) { summarizing.insert(id) }
    func endSummarizing(_ id: String) { summarizing.remove(id) }

    // MARK: - The live queue (session-only, never persisted)

    /// Message-IDs the running pass has claimed but not yet reached — the list's
    /// "waiting" dot. Deliberately NOT persisted: a queue is a claim about what is
    /// about to happen, and one that survived a relaunch would promise work no
    /// pass is going to do.
    @Published private(set) var queued: Set<String> = []
    /// Message-IDs with a classification call in flight right now. Distinct from
    /// `summarizing` (which the reader's own spinner keys off) so neither pass has
    /// to know about the other's UI; the list treats them as one "working" state.
    @Published private(set) var processing: Set<String> = []

    /// Claim a pass's message-ids. `revision` carries the change so every existing
    /// observer picks it up — the message list already debounces on it, which is
    /// what keeps a 25-message pass from driving 25 full badge rebuilds.
    func enqueue(_ ids: [String]) {
        guard !ids.isEmpty else { return }
        queued.formUnion(ids)
        revision += 1
    }

    func beginProcessing(_ id: String) {
        queued.remove(id)
        processing.insert(id)
        revision += 1
    }

    /// Done with this message however it went — verdict, skip, abstain or error.
    /// What it shows now is whatever the verdict store says.
    func endProcessing(_ id: String) {
        queued.remove(id)
        processing.remove(id)
        revision += 1
    }

    /// A pass ended — finished, halted on an unreachable model, or bailed. Anything
    /// still claimed is not getting processed, and a dot that outlives its pass is
    /// a lie the user can't dismiss.
    func clearQueue() {
        guard !queued.isEmpty || !processing.isEmpty else { return }
        queued.removeAll()
        processing.removeAll()
        revision += 1
    }

    private static let recentCap = 1000
    private let storeURL: URL

    /// `url` is injectable so tests (and the model eval) use a throwaway store instead
    /// of the maintainer's real `llm-verdicts.json`.
    init(url: URL = BundledTools.supportDirectory.appendingPathComponent("llm-verdicts.json")) {
        storeURL = url
        load()
    }

    func record(_ entry: LLMActivity) {
        // A USER decision is inviolable: once the user has said spam/not-spam, a
        // later automatic verdict must never replace it (a re-review after a tag
        // wipe, a duplicate-file pass, a retry — none of them outrank the user).
        if let mid = entry.messageID, let existing = byMessage[mid], existing.userDecided == true {
            // …but a TRUSTED re-review AGREES with a user's not-spam call — it's
            // the Not-Spam rescue earning its Flock. Discarding it wholesale left
            // the row wearing the STALE SPAM REASON with no summary and no flock
            // glyph forever (field find 2026-08-06: a rescued Airbnb mail kept
            // "why it was flagged" while its kind/summary vanished into this
            // guard). Merge instead: adopt the fresh summary, kind, and "trusted
            // sender" reason; the verdict (and userDecided) stay the user's, and
            // a user-chosen Flock is never overwritten. Anything that would flip
            // the decision — or follow a user-SPAM call — is still discarded.
            if entry.verdict == "trusted", existing.verdict != "spam" {
                var merged = entry
                merged.verdict = existing.verdict
                merged.userDecided = true
                merged.resolved = existing.resolved
                merged.applied = existing.applied
                merged.outcome = existing.outcome
                merged.kindUserDecided = existing.kindUserDecided
                if existing.kindUserDecided == true { merged.kind = existing.kind }
                if merged.summary == nil { merged.summary = existing.summary }
                recent.removeAll { $0.messageID == mid }
                recent.insert(merged, at: 0)
                if recent.count > Self.recentCap { recent.removeLast(recent.count - Self.recentCap) }
                revision += 1
                byMessage[mid] = merged
                persist()
                return
            }
            // Only a fresh summary is adopted, additively.
            if existing.summary == nil, let summary = entry.summary {
                setSummary(messageID: mid, summary: summary)
            }
            return
        }
        // One timeline row per message: a re-review (or a retry after an error)
        // replaces the prior row rather than stacking a duplicate.
        if let mid = entry.messageID { recent.removeAll { $0.messageID == mid } }
        recent.insert(entry, at: 0)
        if recent.count > Self.recentCap { recent.removeLast(recent.count - Self.recentCap) }
        revision += 1
        // Persist per message, kept forever. Errors are persisted too (so a message
        // the model couldn't process shows a durable "couldn't process" state) — a
        // later successful re-scan overwrites it.
        if let mid = entry.messageID {
            byMessage[mid] = entry
            persist()
        }
    }

    /// Message-ids of user-rescued (Not Spam) mail whose trusted re-review never
    /// completed: verdict is the user's ham, but no kind was ever recorded. A
    /// COMPLETED re-review always records a kind (`.other` included), so
    /// `kind == nil` here reliably means the re-review was dropped — the
    /// 0.0.59/0.0.60 rescue races left exactly this state in the field. Newest
    /// first, capped: the launch heal (AssistantEngine.healDroppedRescues)
    /// re-runs them; anything beyond the cap heals on a later launch.
    func rescuedWithoutKind(limit: Int = 25) -> [String] {
        byMessage.values
            .filter { $0.userDecided == true && $0.verdict == "ham" && $0.kind == nil }
            .sorted { $0.date > $1.date }
            .prefix(limit)
            .compactMap(\.messageID)
    }

    /// Mark a flagged message as handled, so it drops out of the "awaiting review"
    /// list. `applied` records whether it ended up moved to Spam (false when
    /// dismissed or un-spammed).
    func resolve(messageID mid: String, applied: Bool) {
        if var entry = byMessage[mid] {
            entry.resolved = true
            entry.applied = applied
            byMessage[mid] = entry
            persist()
        }
        for i in recent.indices where recent[i].messageID == mid {
            recent[i].resolved = true
            recent[i].applied = applied
        }
        revision += 1
    }

    /// Apply the user's explicit spam / not-spam decision (from the message list or
    /// context menu) to a recorded verdict. The user is ground truth, so the verdict
    /// flips to match — keeping the inline badge and this log in sync with the mailbox.
    /// Marks the entry `userDecided` so no automatic verdict can ever replace it, and
    /// UPSERTS when the assistant never reviewed the message: this store is the
    /// durable watermark (notmuch `llm-*` tags die with a maildir re-download), so a
    /// user decision must be persisted here even for never-reviewed mail.
    func setUserDecision(messageID mid: String, spam: Bool) {
        if var entry = byMessage[mid] {
            entry.verdict = spam ? "spam" : "ham"
            entry.applied = spam       // spam → it's in the Spam folder now; ham → it isn't
            entry.resolved = true
            entry.outcome = nil        // it's now exactly where the user put it
            entry.userDecided = true
            byMessage[mid] = entry
        } else {
            byMessage[mid] = LLMActivity(date: Date(), from: "", subject: "",
                                         messageID: mid, model: "user",
                                         verdict: spam ? "spam" : "ham",
                                         confidence: nil, category: nil, reason: nil,
                                         latencyMs: nil, applied: spam, resolved: true,
                                         userDecided: true)
        }
        for i in recent.indices where recent[i].messageID == mid {
            recent[i].verdict = spam ? "spam" : "ham"
            recent[i].applied = spam
            recent[i].resolved = true
            recent[i].outcome = nil
            recent[i].userDecided = true
        }
        revision += 1
        persist()
    }

    /// Attach (or replace) the one-line summary on an existing entry — used by the
    /// on-demand paths ("Summarize recent", the reader's Re-summarize) to fill
    /// summaries onto mail that was already reviewed. When the message has no
    /// entry at all (mail predating the assistant, summarized on demand), a
    /// minimal summary-only record is created so the list/reader can show it —
    /// verdict "summary" renders no pill, just the line.
    func setSummary(messageID mid: String, summary: String?,
                    from: String = "", subject: String = "", model: String = "") {
        if var entry = byMessage[mid] {
            entry.summary = summary
            byMessage[mid] = entry
        } else {
            guard let summary else { return }
            byMessage[mid] = LLMActivity(date: Date(), from: from, subject: subject,
                                         messageID: mid, model: model, verdict: "summary",
                                         confidence: nil, category: nil, reason: nil,
                                         latencyMs: nil, applied: false, summary: summary)
        }
        for i in recent.indices where recent[i].messageID == mid { recent[i].summary = summary }
        revision += 1
        persist()
    }

    /// Fill an entry's empty from/subject (the `setUserDecision` placeholder
    /// path — deciding on never-reviewed mail used to leave a blank row).
    /// `from`/`subject` are lets on `LLMActivity`, so the entry is rebuilt.
    func fillHeaders(messageID mid: String, from: String, subject: String) {
        guard let entry = byMessage[mid], entry.from.isEmpty, !from.isEmpty else { return }
        var filled = LLMActivity(date: entry.date, from: from, subject: subject,
                                 messageID: entry.messageID, model: entry.model,
                                 verdict: entry.verdict, confidence: entry.confidence,
                                 category: entry.category, reason: entry.reason,
                                 latencyMs: entry.latencyMs, applied: entry.applied,
                                 resolved: entry.resolved, userDecided: entry.userDecided)
        filled.id = entry.id
        filled.outcome = entry.outcome
        filled.raw = entry.raw
        filled.summary = entry.summary
        filled.kind = entry.kind
        filled.kindUserDecided = entry.kindUserDecided
        byMessage[mid] = filled
        for i in recent.indices where recent[i].messageID == mid { recent[i] = filled }
        revision += 1
        persist()
    }

    /// Stamp canonical kind slugs onto existing entries — the one-time Flock backfill
    /// upgrading pre-taxonomy verdicts. Only fills entries whose `kind` is still empty
    /// (never overwrites a fresh classification); persists once.
    func stampKinds(_ slugByMessage: [String: String]) {
        guard !slugByMessage.isEmpty else { return }
        var changed = false
        for (mid, slug) in slugByMessage {
            if var entry = byMessage[mid], entry.kind == nil {
                entry.kind = slug
                byMessage[mid] = entry
                changed = true
            }
        }
        for i in recent.indices {
            guard let mid = recent[i].messageID, recent[i].kind == nil, let slug = slugByMessage[mid] else { continue }
            recent[i].kind = slug
        }
        if changed { persist() }
    }

    /// Record the user's explicit Flock choice — ground truth (the kind analog of
    /// `setUserDecision`). Upserts: a Flock can be corrected even on mail the assistant
    /// never reviewed. Marks `kindUserDecided` so no automatic pass overwrites it.
    func setUserKind(messageID mid: String, slug: String) {
        if var entry = byMessage[mid] {
            entry.kind = slug
            entry.kindUserDecided = true
            byMessage[mid] = entry
        } else {
            var e = LLMActivity(date: Date(), from: "", subject: "", messageID: mid,
                                model: "user", verdict: "summary", confidence: nil,
                                category: nil, reason: nil, latencyMs: nil)
            e.kind = slug
            e.kindUserDecided = true
            byMessage[mid] = e
        }
        for i in recent.indices where recent[i].messageID == mid {
            recent[i].kind = slug
            recent[i].kindUserDecided = true
        }
        revision += 1
        persist()
    }

    /// Record what happened to messages *outside* the assistant (trashed, archived,
    /// moved, filed as spam from the list) so the log shows reality — those rows read
    /// as struck-through with the label. No-op for messages with no logged verdict.
    func note(messageIDs: Set<String>, outcome: String) {
        guard !messageIDs.isEmpty else { return }
        var changed = false
        for mid in messageIDs {
            if var entry = byMessage[mid] {
                entry.outcome = outcome
                byMessage[mid] = entry
                changed = true
            }
        }
        for i in recent.indices where recent[i].messageID.map(messageIDs.contains) == true {
            recent[i].outcome = outcome
        }
        if changed { persist() }
        revision += 1
    }

    /// Clear the `outcome` strike on the given messages — the triage that set it was
    /// undone, so the logged verdict reads as live again. No-op for unlogged messages.
    func clearOutcome(_ ids: [String]) {
        guard !ids.isEmpty else { return }
        let set = Set(ids)
        var changed = false
        for mid in set {
            if var entry = byMessage[mid], entry.outcome != nil {
                entry.outcome = nil
                byMessage[mid] = entry
                changed = true
            }
        }
        for i in recent.indices where recent[i].messageID.map(set.contains) == true {
            recent[i].outcome = nil
        }
        if changed { persist() }
        revision += 1
    }

    /// Explicit reset only — forget every recorded decision.
    func reset() {
        recent.removeAll()
        byMessage.removeAll()
        queued.removeAll()
        processing.removeAll()
        revision += 1
        try? FileManager.default.removeItem(at: storeURL)
    }

    // MARK: - Persistence (a single JSON dict, message-id → verdict; uncapped)

    private func load() {
        guard let data = try? Data(contentsOf: storeURL) else { return }
        let decoder = JSONDecoder(); decoder.dateDecodingStrategy = .iso8601
        guard let stored = try? decoder.decode([String: LLMActivity].self, from: data) else { return }
        // Migrate entries keyed by un-normalized message-ids (older builds kept internal
        // whitespace; notmuch strips it). Re-key + restamp so existing badges/tags line up
        // with notmuch again. Keep the newest entry on a collision.
        var migrated: [String: LLMActivity] = [:]
        var didMigrate = false
        for (key, entry) in stored {
            let norm = key.filter { !$0.isWhitespace }
            if norm != key { didMigrate = true }
            var e = entry
            if let mid = e.messageID { e.messageID = mid.filter { !$0.isWhitespace } }
            // Heal contaminated summaries (0.0.63, SnippetStore-heal pattern —
            // idempotent, runs every load): a spam verdict's stored summary is
            // the judging call's rationale in disguise (see
            // LLMClassifier.storableSummary), written by pre-63 builds. Drop it
            // so still-flagged mail shows the honest body snippet; a rescue
            // records a fresh clean entry that stops matching this predicate.
            if e.verdict == "spam", e.summary != nil { e.summary = nil; didMigrate = true }
            if let existing = migrated[norm], existing.date >= e.date { continue }
            migrated[norm] = e
        }
        byMessage = migrated
        recent = migrated.values.sorted { $0.date > $1.date }   // newest first
        if didMigrate { persist() }
    }

    private func persist() {
        let encoder = JSONEncoder(); encoder.dateEncodingStrategy = .iso8601
        guard let data = try? encoder.encode(byMessage) else { return }
        try? data.write(to: storeURL, options: .atomic)
    }
}
