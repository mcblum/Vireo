import Foundation
import SQLite3

/// SQLite home for the assistant's learned corrections — the user's 👎/👍
/// rulings the classifier injects into prompts. These lived in config.json
/// (`corrections` / `structuredCorrections`), but they are user FEEDBACK,
/// not configuration: unbounded-ish, append-mostly lists that bloated every
/// config read/write (owner ruling 2026-08-10 — growing lists go in SQLite).
///
/// The database opens LAZILY on first use at `directory ??
/// BundledTools.supportDirectory` (the test seam: with
/// `supportDirectoryOverride` set, everything lands in the test's sandbox;
/// an engine that never touches corrections never opens a database at all).
/// Callers are main-actor (AssistantEngine); SQLite runs in its default
/// serialized mode.
final class CorrectionStore {
    static let filename = "corrections.sqlite"

    private let directory: URL?
    private var db: OpaquePointer?

    init(directory: URL? = nil) {
        self.directory = directory
    }

    deinit { sqlite3_close(db) }

    // MARK: - Structured corrections

    /// Every stored correction, oldest first (the classifier re-sorts newest-
    /// first itself when it budgets the prompt).
    func all() -> [AssistantCorrection] {
        guard let db = open() else { return [] }
        var out: [AssistantCorrection] = []
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, "SELECT sender, domain, is_spam, subject, reason, date FROM corrections ORDER BY date ASC", -1, &stmt, nil) == SQLITE_OK else { return [] }
        defer { sqlite3_finalize(stmt) }
        while sqlite3_step(stmt) == SQLITE_ROW {
            out.append(AssistantCorrection(
                sender: text(stmt, 0), domain: text(stmt, 1),
                isSpam: sqlite3_column_int(stmt, 2) != 0,
                subject: text(stmt, 3),
                reason: sqlite3_column_type(stmt, 4) == SQLITE_NULL ? nil : text(stmt, 4),
                date: Date(timeIntervalSince1970: sqlite3_column_double(stmt, 5))))
        }
        return out
    }

    /// Record a ruling. One correction per (sender, subject): a re-correction
    /// replaces the old ruling instead of piling contradictions into the
    /// prompt; the newest 200 are kept (both rules moved verbatim from the
    /// old config-array path in AssistantEngine).
    func record(_ c: AssistantCorrection) {
        guard let db = open() else { return }
        run("DELETE FROM corrections WHERE sender = ?1 AND subject = ?2",
            binds: [.text(c.sender), .text(c.subject)])
        run("INSERT INTO corrections(sender, domain, is_spam, subject, reason, date) VALUES(?1,?2,?3,?4,?5,?6)",
            binds: [.text(c.sender), .text(c.domain), .int(c.isSpam ? 1 : 0),
                    .text(c.subject), c.reason.map { .text($0) } ?? .null,
                    .double(c.date.timeIntervalSince1970)])
        run("DELETE FROM corrections WHERE id NOT IN (SELECT id FROM corrections ORDER BY date DESC, id DESC LIMIT 200)")
        _ = db
    }

    // MARK: - Legacy free-text corrections

    /// The pre-0.0.39 free-text corrections — still injected as fallback
    /// filler by the classifier.
    func freeTexts() -> [String] {
        guard let db = open() else { return [] }
        var out: [String] = []
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, "SELECT text FROM free_corrections ORDER BY id ASC", -1, &stmt, nil) == SQLITE_OK else { return [] }
        defer { sqlite3_finalize(stmt) }
        while sqlite3_step(stmt) == SQLITE_ROW { out.append(text(stmt, 0)) }
        return out
    }

    // MARK: - Shared

    var count: Int {
        guard let db = open() else { return 0 }
        var total = 0
        for sql in ["SELECT COUNT(*) FROM corrections", "SELECT COUNT(*) FROM free_corrections"] {
            var stmt: OpaquePointer?
            if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK,
               sqlite3_step(stmt) == SQLITE_ROW {
                total += Int(sqlite3_column_int(stmt, 0))
            }
            sqlite3_finalize(stmt)
        }
        return total
    }

    func clear() {
        guard open() != nil else { return }
        run("DELETE FROM corrections")
        run("DELETE FROM free_corrections")
    }

    /// One-time import from config.json's arrays. Additive and idempotent-
    /// enough: the caller zeroes the config arrays only after this returns,
    /// so a crash in between re-imports rather than losing rulings (the
    /// structured REPLACE rule dedupes on re-import).
    func importLegacy(free: [String], structured: [AssistantCorrection]) {
        for text in free where !text.isEmpty {
            run("INSERT INTO free_corrections(text) VALUES(?1)", binds: [.text(text)])
        }
        for c in structured { record(c) }
    }

    // MARK: - Plumbing

    private enum Bind { case text(String), int(Int), double(Double), null }

    @discardableResult
    private func run(_ sql: String, binds: [Bind] = []) -> Bool {
        guard let db = open() else { return false }
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            DebugLog.error("corrections: prepare failed: \(String(cString: sqlite3_errmsg(db)))")
            return false
        }
        defer { sqlite3_finalize(stmt) }
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        for (i, bind) in binds.enumerated() {
            let idx = Int32(i + 1)
            switch bind {
            case .text(let s): sqlite3_bind_text(stmt, idx, s, -1, transient)
            case .int(let n): sqlite3_bind_int64(stmt, idx, Int64(n))
            case .double(let d): sqlite3_bind_double(stmt, idx, d)
            case .null: sqlite3_bind_null(stmt, idx)
            }
        }
        guard sqlite3_step(stmt) == SQLITE_DONE else {
            DebugLog.error("corrections: step failed: \(String(cString: sqlite3_errmsg(db)))")
            return false
        }
        return true
    }

    private func text(_ stmt: OpaquePointer?, _ col: Int32) -> String {
        sqlite3_column_text(stmt, col).map { String(cString: $0) } ?? ""
    }

    private func open() -> OpaquePointer? {
        if let db { return db }
        let dir = directory ?? BundledTools.supportDirectory
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let path = dir.appendingPathComponent(Self.filename).path
        var handle: OpaquePointer?
        guard sqlite3_open(path, &handle) == SQLITE_OK, let handle else {
            DebugLog.error("corrections: cannot open \(path)")
            sqlite3_close(handle)
            return nil
        }
        db = handle
        for sql in [
            "CREATE TABLE IF NOT EXISTS corrections(id INTEGER PRIMARY KEY AUTOINCREMENT, sender TEXT NOT NULL, domain TEXT NOT NULL, is_spam INTEGER NOT NULL, subject TEXT NOT NULL, reason TEXT, date REAL NOT NULL)",
            "CREATE TABLE IF NOT EXISTS free_corrections(id INTEGER PRIMARY KEY AUTOINCREMENT, text TEXT NOT NULL)",
        ] {
            var err: UnsafeMutablePointer<CChar>?
            if sqlite3_exec(handle, sql, nil, nil, &err) != SQLITE_OK {
                DebugLog.error("corrections: schema failed: \(err.map { String(cString: $0) } ?? "?")")
                sqlite3_free(err)
            }
        }
        return db
    }
}
