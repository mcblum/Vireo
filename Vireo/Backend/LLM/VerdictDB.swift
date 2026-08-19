import Foundation
import SQLite3

/// The verdict store's SQLite sidecar (0.0.64) — raw SQLite3 in WAL mode, the
/// VaultStore/ContactsStore/SnippetDB shape. One table, message-id keyed; the
/// value is the row's `LLMActivity` JSON (verdict entries are mutable and the
/// model's fields evolve per release, so a JSON column beats a wide schema —
/// tolerant decode stays in exactly one place, the Codable model).
///
/// Unlike SnippetDB this upserts with INSERT OR REPLACE: a verdict legitimately
/// changes (re-review, user decision, outcome strike, summary fill). The
/// write-once rule for USER decisions is the store's domain logic
/// (`LLMActivityLog.record`), never the DB's.
actor VerdictDB {
    private let url: URL
    private var db: OpaquePointer?

    private static let schema = """
    PRAGMA journal_mode = WAL;
    PRAGMA synchronous  = NORMAL;

    CREATE TABLE IF NOT EXISTS verdicts (
      message_id TEXT PRIMARY KEY,
      entry      TEXT NOT NULL
    );
    """

    init(url: URL) { self.url = url }

    private func ensureOpen() -> OpaquePointer? {
        if let db { return db }
        var handle: OpaquePointer?
        guard sqlite3_open(url.path, &handle) == SQLITE_OK, let opened = handle else {
            if let handle { sqlite3_close(handle) }
            return nil
        }
        sqlite3_exec(opened, Self.schema, nil, nil, nil)
        db = opened
        return opened
    }

    /// Encode + upsert a batch in one transaction. Encoding happens HERE — off
    /// the main actor — so a burst of verdicts (the catch-up pass) or the
    /// one-time kind backfill never does per-row JSON work on the UI thread.
    func upsert(_ entries: [String: LLMActivity]) {
        guard !entries.isEmpty, let db = ensureOpen() else { return }
        let encoder = JSONEncoder(); encoder.dateEncodingStrategy = .iso8601
        sqlite3_exec(db, "BEGIN IMMEDIATE", nil, nil, nil)
        var stmt: OpaquePointer?
        let sql = "INSERT OR REPLACE INTO verdicts (message_id, entry) VALUES (?, ?)"
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            sqlite3_exec(db, "ROLLBACK", nil, nil, nil)
            return
        }
        defer { sqlite3_finalize(stmt) }
        for (mid, entry) in entries {
            guard let data = try? encoder.encode(entry),
                  let json = String(data: data, encoding: .utf8) else { continue }
            sqlite3_bind_text(stmt, 1, mid, -1, SQLITE_TRANSIENT)
            sqlite3_bind_text(stmt, 2, json, -1, SQLITE_TRANSIENT)
            sqlite3_step(stmt)
            sqlite3_reset(stmt)
            sqlite3_clear_bindings(stmt)
        }
        sqlite3_exec(db, "COMMIT", nil, nil, nil)
    }

    /// The prewarm's one full read — a table scan + per-row decode off the
    /// main actor, replacing the launch-time whole-file JSON decode. Rows
    /// that no longer decode are skipped, never fatal (the tolerant-decode
    /// posture the JSON store already had).
    func all() -> [String: LLMActivity] {
        guard let db = ensureOpen() else { return [:] }
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, "SELECT message_id, entry FROM verdicts",
                                 -1, &stmt, nil) == SQLITE_OK else { return [:] }
        defer { sqlite3_finalize(stmt) }
        let decoder = JSONDecoder(); decoder.dateDecodingStrategy = .iso8601
        var out: [String: LLMActivity] = [:]
        while sqlite3_step(stmt) == SQLITE_ROW {
            guard let mid = sqlite3_column_text(stmt, 0),
                  let json = sqlite3_column_text(stmt, 1),
                  let entry = try? decoder.decode(LLMActivity.self,
                                                 from: Data(String(cString: json).utf8))
            else { continue }
            out[String(cString: mid)] = entry
        }
        return out
    }

    /// ONE-SHOT summary-leak heal (user_version 0→1): until the deterministic
    /// firewall landed, a HAM verdict's inline summary could carry the judging
    /// call's rationale ("Domain mismatch; …") — and those rows wear the
    /// indictment as their preview line forever. Null the summary on every
    /// stored row that reads as analysis; the row falls back to the honest body
    /// snippet, and any later Summarize refills it on the clean path. Gated by
    /// user_version so honest CLEAN-path summaries that merely mention these
    /// words (a real phishing-warning email) are never re-purged later —
    /// post-firewall, no new leaked row can be written, so once is enough.
    func healLeakedSummaries() {
        guard let db = ensureOpen(), userVersion() < 1 else { return }
        var healed: [String: LLMActivity] = [:]
        for (mid, entry) in all()
        where entry.summary.map(LLMClassifier.summaryLeaksAnalysis) == true {
            var e = entry
            e.summary = nil
            healed[mid] = e
        }
        upsert(healed)
        sqlite3_exec(db, "PRAGMA user_version = 1", nil, nil, nil)
    }

    private func userVersion() -> Int32 {
        guard let db = ensureOpen() else { return 0 }
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, "PRAGMA user_version", -1, &stmt, nil) == SQLITE_OK else { return 0 }
        defer { sqlite3_finalize(stmt) }
        return sqlite3_step(stmt) == SQLITE_ROW ? sqlite3_column_int(stmt, 0) : 0
    }

    /// `reset()` — forget every recorded decision.
    func deleteAll() {
        guard let db = ensureOpen() else { return }
        sqlite3_exec(db, "DELETE FROM verdicts", nil, nil, nil)
    }
}

private let SQLITE_TRANSIENT = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
