import CryptoKit
import Foundation
import SQLite3

/// SQLite home for AI-assist OUTPUT the user paid a model call for — reader
/// translations (keyed by message + language, so re-opening a translated
/// message never re-translates), compose-verb results (keyed by an input
/// hash, so the identical rewrite is never bought twice), and the learned
/// writing-style sketches (user knowledge, not configuration). Same doctrine
/// as CorrectionStore: growing data lives in SQLite, config.json stays small
/// (owner ruling 2026-08-15: "all of that content should be saved somewhere").
///
/// Opens lazily at `directory ?? BundledTools.supportDirectory` (the test
/// seam); SQLite runs in its default serialized mode, and several instances
/// may open the same file (each engine holds its own connection).
final class AssistStore {
    static let filename = "assist.sqlite"
    /// Compose-verb results kept; translations are per-message so they keep
    /// themselves bounded, but verb results can grow without limit.
    static let resultCap = 300

    private let directory: URL?
    private var db: OpaquePointer?

    init(directory: URL? = nil) {
        self.directory = directory
    }

    deinit { sqlite3_close(db) }

    // MARK: - Translations (reader: one per message + language)

    func translation(messageID: String, language: String) -> (text: String, engine: String)? {
        guard let db = open() else { return nil }
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, "SELECT output, engine FROM translations WHERE message_id = ?1 AND language = ?2", -1, &stmt, nil) == SQLITE_OK else { return nil }
        defer { sqlite3_finalize(stmt) }
        bindTexts(stmt, [messageID, language])
        guard sqlite3_step(stmt) == SQLITE_ROW else { return nil }
        return (text(stmt, 0), text(stmt, 1))
    }

    func saveTranslation(messageID: String, language: String, text output: String, engine: String) {
        run("INSERT OR REPLACE INTO translations(message_id, language, output, engine, created) VALUES(?1,?2,?3,?4,?5)",
            binds: [.text(messageID), .text(language), .text(output), .text(engine),
                    .double(Date().timeIntervalSince1970)])
    }

    /// The message's most recent translation in ANY language — what the
    /// reader re-shows when the user returns to a translated message.
    func latestTranslation(messageID: String) -> (language: String, text: String, engine: String)? {
        guard let db = open() else { return nil }
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, "SELECT language, output, engine FROM translations WHERE message_id = ?1 ORDER BY created DESC LIMIT 1", -1, &stmt, nil) == SQLITE_OK else { return nil }
        defer { sqlite3_finalize(stmt) }
        bindTexts(stmt, [messageID])
        guard sqlite3_step(stmt) == SQLITE_ROW else { return nil }
        return (text(stmt, 0), text(stmt, 1), text(stmt, 2))
    }

    // MARK: - Compose-verb result cache (keyed by input hash)

    /// The cache key: everything that determines the output — the full system
    /// prompt (which carries context, style, and the verb), the user text,
    /// and which engine would answer.
    nonisolated static func cacheKey(system: String, user: String, engine: String) -> String {
        let joined = [system, user, engine].joined(separator: "\u{1F}")
        return SHA256.hash(data: Data(joined.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    func cachedResult(key: String) -> (output: String, engine: String)? {
        guard let db = open() else { return nil }
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, "SELECT output, engine FROM result_cache WHERE key = ?1", -1, &stmt, nil) == SQLITE_OK else { return nil }
        defer { sqlite3_finalize(stmt) }
        bindTexts(stmt, [key])
        guard sqlite3_step(stmt) == SQLITE_ROW else { return nil }
        return (text(stmt, 0), text(stmt, 1))
    }

    func saveResult(key: String, verb: String, output: String, engine: String) {
        run("INSERT OR REPLACE INTO result_cache(key, verb, output, engine, created) VALUES(?1,?2,?3,?4,?5)",
            binds: [.text(key), .text(verb), .text(output), .text(engine),
                    .double(Date().timeIntervalSince1970)])
        run("DELETE FROM result_cache WHERE key NOT IN (SELECT key FROM result_cache ORDER BY created DESC LIMIT \(Self.resultCap))")
    }

    // MARK: - Writing-style sketches (user knowledge, per sending address)

    func sketch(for address: String) -> WritingStyleSketch? {
        guard let db = open() else { return nil }
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, "SELECT json FROM style_sketches WHERE address = ?1", -1, &stmt, nil) == SQLITE_OK else { return nil }
        defer { sqlite3_finalize(stmt) }
        bindTexts(stmt, [address.lowercased()])
        guard sqlite3_step(stmt) == SQLITE_ROW else { return nil }
        return try? JSONDecoder().decode(WritingStyleSketch.self, from: Data(text(stmt, 0).utf8))
    }

    func allSketches() -> [String: WritingStyleSketch] {
        guard let db = open() else { return [:] }
        var out: [String: WritingStyleSketch] = [:]
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, "SELECT address, json FROM style_sketches", -1, &stmt, nil) == SQLITE_OK else { return [:] }
        defer { sqlite3_finalize(stmt) }
        while sqlite3_step(stmt) == SQLITE_ROW {
            if let sketch = try? JSONDecoder().decode(WritingStyleSketch.self,
                                                      from: Data(text(stmt, 1).utf8)) {
                out[text(stmt, 0)] = sketch
            }
        }
        return out
    }

    func saveSketch(_ sketch: WritingStyleSketch, for address: String) {
        guard let data = try? JSONEncoder().encode(sketch),
              let json = String(data: data, encoding: .utf8) else { return }
        run("INSERT OR REPLACE INTO style_sketches(address, json, built) VALUES(?1,?2,?3)",
            binds: [.text(address.lowercased()), .text(json),
                    .double(sketch.builtAt.timeIntervalSince1970)])
    }

    func deleteSketch(for address: String) {
        run("DELETE FROM style_sketches WHERE address = ?1", binds: [.text(address.lowercased())])
    }

    // MARK: - Plumbing (CorrectionStore's idiom)

    private enum Bind { case text(String), double(Double) }

    @discardableResult
    private func run(_ sql: String, binds: [Bind] = []) -> Bool {
        guard let db = open() else { return false }
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            DebugLog.error("assist-store: prepare failed: \(String(cString: sqlite3_errmsg(db)))")
            return false
        }
        defer { sqlite3_finalize(stmt) }
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        for (i, bind) in binds.enumerated() {
            let idx = Int32(i + 1)
            switch bind {
            case .text(let s): sqlite3_bind_text(stmt, idx, s, -1, transient)
            case .double(let d): sqlite3_bind_double(stmt, idx, d)
            }
        }
        guard sqlite3_step(stmt) == SQLITE_DONE else {
            DebugLog.error("assist-store: step failed: \(String(cString: sqlite3_errmsg(db)))")
            return false
        }
        return true
    }

    private func bindTexts(_ stmt: OpaquePointer?, _ values: [String]) {
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        for (i, v) in values.enumerated() {
            sqlite3_bind_text(stmt, Int32(i + 1), v, -1, transient)
        }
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
            DebugLog.error("assist-store: cannot open \(path)")
            sqlite3_close(handle)
            return nil
        }
        db = handle
        sqlite3_busy_timeout(handle, 2_000)   // several engines share the file
        for sql in [
            "CREATE TABLE IF NOT EXISTS translations(message_id TEXT NOT NULL, language TEXT NOT NULL, output TEXT NOT NULL, engine TEXT NOT NULL, created REAL NOT NULL, PRIMARY KEY(message_id, language))",
            "CREATE TABLE IF NOT EXISTS result_cache(key TEXT PRIMARY KEY, verb TEXT NOT NULL, output TEXT NOT NULL, engine TEXT NOT NULL, created REAL NOT NULL)",
            "CREATE TABLE IF NOT EXISTS style_sketches(address TEXT PRIMARY KEY, json TEXT NOT NULL, built REAL NOT NULL)",
        ] {
            var err: UnsafeMutablePointer<CChar>?
            if sqlite3_exec(handle, sql, nil, nil, &err) != SQLITE_OK {
                DebugLog.error("assist-store: schema failed: \(err.map { String(cString: $0) } ?? "?")")
                sqlite3_free(err)
            }
        }
        migrate(handle)
        return db
    }

    /// user_version migrations. v1 (2026-08-15): the first builds fed HTML
    /// through a crude tag-stripper that kept `<style>` contents, poisoning
    /// stored translations (and possibly sketches) with raw CSS — discard
    /// them; they rebuild cleanly on demand.
    private func migrate(_ handle: OpaquePointer) {
        var stmt: OpaquePointer?
        var version: Int32 = 0
        if sqlite3_prepare_v2(handle, "PRAGMA user_version", -1, &stmt, nil) == SQLITE_OK,
           sqlite3_step(stmt) == SQLITE_ROW {
            version = sqlite3_column_int(stmt, 0)
        }
        sqlite3_finalize(stmt)
        guard version < 1 else { return }
        for sql in ["DELETE FROM translations", "DELETE FROM style_sketches",
                    "DELETE FROM result_cache", "PRAGMA user_version = 1"] {
            sqlite3_exec(handle, sql, nil, nil, nil)
        }
    }
}
