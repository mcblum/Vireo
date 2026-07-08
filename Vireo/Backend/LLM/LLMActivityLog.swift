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

    private static let recentCap = 1000
    private var storeURL: URL { BundledTools.supportDirectory.appendingPathComponent("llm-verdicts.json") }

    init() { load() }

    func record(_ entry: LLMActivity) {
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
    /// No-op for mail the assistant never reviewed (nothing to sync).
    func setUserDecision(messageID mid: String, spam: Bool) {
        guard var entry = byMessage[mid] else { return }
        entry.verdict = spam ? "spam" : "ham"
        entry.applied = spam       // spam → it's in the Spam folder now; ham → it isn't
        entry.resolved = true
        entry.outcome = nil        // it's now exactly where the user put it
        byMessage[mid] = entry
        for i in recent.indices where recent[i].messageID == mid {
            recent[i].verdict = entry.verdict
            recent[i].applied = entry.applied
            recent[i].resolved = true
            recent[i].outcome = nil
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
