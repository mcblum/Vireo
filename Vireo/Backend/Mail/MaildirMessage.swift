import Foundation
import CryptoKit

/// Pure maildir-file helpers: locating a file inside the maildir tree and
/// reading message identity/headers straight off disk. Stateless statics with
/// test pins, shared by the triage engine, the spam pipeline, the composer and
/// the LLM layers — moved off AppState per DESIGN.md's "AppState stays spare"
/// (pure logic is owned by the type whose domain it is).
enum MaildirMessage {

    /// SHA-1 streaming chunk size for the no-Message-ID fallback: the whole
    /// file is hashed, but never held in memory at once.
    private static let hashChunkSize = 64 * 1024

    /// Bounded head read: at most `limit` bytes from the START of the file —
    /// never the read-everything-then-`prefix` pattern this replaced, which
    /// pulled a whole 25 MB attachment-heavy message into memory for a header
    /// peek. Returns empty data for an empty file and nil when the file is
    /// missing or unreadable (the same shape `FileManager.contents(atPath:)`
    /// gave the old pattern, so callers' nil paths are unchanged).
    static func headData(atPath path: String, limit: Int) -> Data? {
        guard let handle = FileHandle(forReadingAtPath: path) else { return nil }
        defer { try? handle.close() }
        do {
            return try handle.read(upToCount: limit) ?? Data()
        } catch {
            return nil
        }
    }

    /// (account maildir, IMAP folder) from a maildir file path — no UID needed.
    /// `<root>/<acct>/<folder…>/{cur|new}/<name>`
    ///
    /// Vault hardlinks (`<root>/Vault/…`) resolve nil: a vault copy is a backup,
    /// not a mailbox location — parsing it would yield a phantom "Vault" account.
    /// (Field find 2026-08-01: `notmuch files` can list the vault copy FIRST for
    /// vaulted mail, so a retroactive workflow apply resolved every message to
    /// account "Vault" and the move's auto-create never fired.)
    static func folderLocation(_ path: String) -> (accountMaildir: String, folder: String)? {
        let root = MbsyncConfig.maildirRoot + "/"
        guard path.hasPrefix(root) else { return nil }
        let comps = path.dropFirst(root.count).split(separator: "/").map(String.init)
        guard comps.count >= 3, let box = comps.lastIndex(where: { $0 == "cur" || $0 == "new" }), box >= 2,
              comps[0] != "Vault" else { return nil }
        return (comps[0], comps[1..<box].joined(separator: "/"))
    }

    /// The first of a message's files that resolves to a real mailbox location —
    /// vault copies and foreign paths skipped. Use this wherever ONE file stands
    /// in for "where does this message live" (`filenames.first` is a trap: file
    /// order is arbitrary and a vault hardlink may come first).
    static func locatableFile(_ files: [String]) -> String? {
        files.first(where: { folderLocation($0) != nil }) ?? files.first
    }

    /// Of a message's files, only those physically inside one of the junk
    /// folders — a duplicate copy in INBOX / All Mail / Archive is already
    /// where it belongs and must not be dragged into INBOX by a reconcile.
    static func junkFolderFiles(_ files: [String], junkPaths: [String]) -> [String] {
        let junk = Set(junkPaths)
        return files.filter { path in
            guard let (acct, folder) = folderLocation(path) else { return false }
            return junk.contains("\(acct)/\(folder)")
        }
    }

    /// The bare `Message-ID` (no angle brackets) from a maildir file's headers, to
    /// resolve the live server UID for IMAP commands. Reads only the header block —
    /// a bounded head read, never the whole file. A pure file read, also called
    /// off the main actor (LLM).
    static func messageID(fromFile path: String) -> String? {
        guard let handle = FileHandle(forReadingAtPath: path) else { return nil }
        defer { try? handle.close() }
        let head: Data
        do {
            head = try handle.read(upToCount: 16384) ?? Data()
        } catch {
            return nil
        }
        if let text = String(data: head, encoding: .utf8) ?? String(data: head, encoding: .isoLatin1) {
            let headerText = text.replacingOccurrences(of: "\r\n", with: "\n")
            let block = headerText.range(of: "\n\n").map { String(headerText[..<$0.lowerBound]) } ?? headerText
            var value: String?
            var capturing = false
            for line in block.components(separatedBy: "\n") {
                if capturing {
                    if line.first == " " || line.first == "\t" { value? += line; continue }
                    break
                }
                if line.lowercased().hasPrefix("message-id:") {
                    value = String(line.dropFirst("message-id:".count)); capturing = true
                }
            }
            if let v = value {
                let id: String
                if let lt = v.firstIndex(of: "<"),
                   let gt = v[lt...].firstIndex(of: ">"), v.index(after: lt) <= gt {
                    // notmuch normalizes bracketed ids by stripping internal whitespace —
                    // some malformed senders emit e.g. `<a."LOCAL SERVICE"@b>`, and notmuch
                    // indexes it as `a."LOCALSERVICE"@b`.
                    id = String(v[v.index(after: lt)..<gt]).filter { !$0.isWhitespace }
                } else {
                    // NO angle brackets: notmuch does NOT fall back to the file hash —
                    // it indexes the raw trimmed value verbatim (spaces and case kept).
                    // Hashing here instead gave an id the DB doesn't know, so every
                    // id:-keyed tag write silently no-opped and bogofilter re-classified
                    // the same bracket-less-id spam every sync, forever (field find
                    // 2026-07-16: 448 messages × 12 passes/day on Kess's machine).
                    id = v.trimmingCharacters(in: .whitespaces)
                }
                if !id.isEmpty { return normalizedNotmuchID(id) }
            }
        }
        // No usable Message-ID header at all. notmuch synthesizes a stable id as
        // "notmuch-sha1-<sha1 of the whole file>", so we reproduce that EXACT scheme:
        // our id then equals the DB's id, and tag writes, the assistant verdict store,
        // and the inline badge all resolve instead of silently dropping the message.
        // Streamed so a huge message never sits in memory whole: the digest covers
        // the SAME whole-file bytes as ever (ids are persisted — they must not change
        // across versions), fed to SHA-1 incrementally — `head` first, then the rest
        // of the file from the still-open handle.
        var hasher = Insecure.SHA1()
        hasher.update(data: head)
        while true {
            let chunk: Data?
            do {
                chunk = try handle.read(upToCount: hashChunkSize)
            } catch {
                return nil   // a mid-stream failure must not yield a WRONG id
            }
            guard let chunk, !chunk.isEmpty else { break }
            hasher.update(data: chunk)
        }
        return "notmuch-sha1-" + hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    /// notmuch caps message-id terms: an id longer than 189 bytes is stored as
    /// "notmuch-sha1-<sha1 of the id INCLUDING its trailing NUL>" (the C
    /// `_notmuch_sha1_of_string` hashes strlen+1 bytes). Verified against the
    /// bundled notmuch: ≤189 kept verbatim, ≥190 compressed.
    static func normalizedNotmuchID(_ id: String) -> String {
        var bytes = Array(id.utf8)
        guard bytes.count > 189 else { return id }
        bytes.append(0)
        let digest = Insecure.SHA1.hash(data: Data(bytes))
        return "notmuch-sha1-" + digest.map { String(format: "%02x", $0) }.joined()
    }

    /// Raw header map of a maildir file (Bcc / In-Reply-To / References — the
    /// fields notmuch's JSON omits). Header block only, never the body.
    static func rawHeaders(atPath path: String) -> [String: String]? {
        guard let data = headData(atPath: path, limit: 65536) else { return nil }
        return NotmuchClient.headerBlock(data)
    }

    // MARK: - File-arrival forensics (inbox adoption)

    /// Whether a maildir file is an UNSEEN copy: delivered into `new/` (bare
    /// name, pre-flags) or carrying no `S` in its `:2,` flag section. Drives
    /// the adopt-with-`unread` call in `InboxAdoptionEngine`.
    static func isUnseen(_ path: String) -> Bool {
        !ParsedMessage.maildirFlags(of: path).contains("S")
    }

    /// The file's creation date (APFS birthtime) — nil when the file is gone.
    /// Birthtime survives the `synchronize_flags` renames that churn
    /// mtime/ctime, so it's the one timestamp that still says "this copy was
    /// DELIVERED recently" after notmuch has re-flagged the filename.
    static func creationDate(_ path: String) -> Date? {
        (try? URL(fileURLWithPath: path).resourceValues(forKeys: [.creationDateKey]))?.creationDate
    }

    // MARK: - Maildir-unique filenames + hardlinking (Vault + Restore-to-Inbox)

    /// Process-local monotonic counter — the "Q<n>" component below. Guards
    /// against two links generated within the same wall-clock microsecond on
    /// the same process (a tight VaultKeeper loop over many small files).
    private static let uniqueCounterLock = NSLock()
    nonisolated(unsafe) private static var uniqueCounter: Int = 0

    /// A fresh maildir-unique filename: `<seconds>.M<micros>P<pid>Q<n>.<host>` —
    /// no flag suffix (`:2,...`). The vault is not a live mailbox, so flags are
    /// notmuch's job, not the filename's; Restore-to-Inbox also wants a bare
    /// name since the file lands in `new/`, pre-flags. `host` is sanitized the
    /// way qmail-style generators do (maildir filenames are `/`/`:`-delimited).
    static func uniqueFilename(now: Date = Date(),
                               pid: Int32 = ProcessInfo.processInfo.processIdentifier,
                               host: String = ProcessInfo.processInfo.hostName) -> String {
        uniqueCounterLock.lock()
        uniqueCounter += 1
        let n = uniqueCounter
        uniqueCounterLock.unlock()
        let seconds = Int(now.timeIntervalSince1970)
        let micros = Int((now.timeIntervalSince1970 - Double(seconds)) * 1_000_000)
        let safeHost = host
            .replacingOccurrences(of: "/", with: "\\057")
            .replacingOccurrences(of: ":", with: "\\072")
        return "\(seconds).M\(micros)P\(pid)Q\(n).\(safeHost)"
    }

    /// Hardlink `sourcePath` into `destDir` under a fresh unique name (creating
    /// `destDir` if needed) and return the full destination path. `link(2)`
    /// (via `FileManager.linkItem`) keeps the same inode — zero extra bytes,
    /// and the original can be deleted/renamed afterward without touching the
    /// link. An `EEXIST` collision (astronomically unlikely given the counter
    /// above, but maildir tooling always assumes it can happen) retries with a
    /// freshly generated name; every other error (notably `EXDEV` — the
    /// destination isn't on the same volume, which must never happen since the
    /// Vault lives under the same `~/Mail` root by construction) is rethrown.
    @discardableResult
    static func hardlink(from sourcePath: String, intoDir destDir: String) throws -> String {
        let fm = FileManager.default
        try fm.createDirectory(atPath: destDir, withIntermediateDirectories: true)
        var attempts = 0
        while true {
            attempts += 1
            let destPath = (destDir as NSString).appendingPathComponent(uniqueFilename())
            do {
                try fm.linkItem(atPath: sourcePath, toPath: destPath)
                return destPath
            } catch let error as NSError
                where error.code == NSFileWriteFileExistsError && attempts < 5 {
                continue
            }
        }
    }
}
