import Foundation
import SQLite3

/// Durable, ranked contacts store backed by SQLite in WAL mode.
///
/// At our scale (a few thousand unique correspondents) this table is tiny: on
/// launch we load it all into memory and fuzzy-match in-process. SQLite is just
/// the persistent, ranked source of truth — never the hot path for matching.
actor ContactsStore {
    private var db: OpaquePointer?

    private let schema = """
    PRAGMA journal_mode = WAL;      -- concurrent reads while indexing writes
    PRAGMA synchronous  = NORMAL;   -- safe with WAL, much faster writes

    CREATE TABLE IF NOT EXISTS contacts (
      address    TEXT PRIMARY KEY,            -- normalized lowercase email
      name       TEXT,                        -- best display name seen
      seen_count INTEGER NOT NULL DEFAULT 0,
      last_seen  INTEGER NOT NULL DEFAULT 0   -- unix ts, for recency rank
    );
    CREATE INDEX IF NOT EXISTS idx_contacts_rank
      ON contacts(seen_count DESC, last_seen DESC);
    """

    func open(at url: URL) throws {
        guard sqlite3_open(url.path, &db) == SQLITE_OK else { throw err() }
        try exec(schema)
    }

    /// Upsert a batch of harvested addresses in ONE transaction.
    /// One-at-a-time inserts without this wrapper are ~100x slower.
    func upsert(_ addresses: [EmailAddress], seenAt: Date) throws {
        try exec("BEGIN")
        defer { try? exec("COMMIT") }
        let sql = """
        INSERT INTO contacts(address, name, seen_count, last_seen)
        VALUES (?, ?, 1, ?)
        ON CONFLICT(address) DO UPDATE SET
          seen_count = seen_count + 1,
          last_seen  = MAX(last_seen, excluded.last_seen),
          name       = COALESCE(excluded.name, name);
        """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { throw err() }
        defer { sqlite3_finalize(stmt) }
        let ts = Int64(seenAt.timeIntervalSince1970)
        for a in addresses {
            sqlite3_bind_text(stmt, 1, a.address.lowercased(), -1, SQLITE_TRANSIENT)
            if let n = a.name { sqlite3_bind_text(stmt, 2, n, -1, SQLITE_TRANSIENT) }
            else { sqlite3_bind_null(stmt, 2) }
            sqlite3_bind_int64(stmt, 3, ts)
            sqlite3_step(stmt)
            sqlite3_reset(stmt)
        }
    }

    /// Load every contact, highest-ranked first, for the in-memory matcher.
    func loadAll() throws -> [Contact] {
        var out: [Contact] = []
        var stmt: OpaquePointer?
        let sql = "SELECT address, name, seen_count, last_seen FROM contacts ORDER BY seen_count DESC, last_seen DESC"
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { throw err() }
        defer { sqlite3_finalize(stmt) }
        while sqlite3_step(stmt) == SQLITE_ROW {
            let addr = String(cString: sqlite3_column_text(stmt, 0))
            let name = sqlite3_column_text(stmt, 1).map { String(cString: $0) }
            let count = Int(sqlite3_column_int64(stmt, 2))
            let seen = Date(timeIntervalSince1970: Double(sqlite3_column_int64(stmt, 3)))
            out.append(Contact(address: addr, name: name, seenCount: count, lastSeen: seen))
        }
        return out
    }

    // MARK: - helpers
    private func exec(_ sql: String) throws {
        guard sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK else { throw err() }
    }
    private func err() -> NSError {
        NSError(domain: "sqlite", code: Int(sqlite3_errcode(db)),
                userInfo: [NSLocalizedDescriptionKey: String(cString: sqlite3_errmsg(db))])
    }
}

// SQLite wants this transient-destructor constant for bound Swift strings.
private let SQLITE_TRANSIENT = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
