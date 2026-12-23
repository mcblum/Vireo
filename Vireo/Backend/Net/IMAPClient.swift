import Foundation
import Network

/// Minimal IMAP-over-TLS client used only to VERIFY credentials (LOGIN or
/// AUTHENTICATE XOAUTH2, then LOGOUT). It never reads or modifies mail.
actor IMAPClient {
    enum IMAPError: LocalizedError {
        case connectionClosed
        case auth(String)
        case connectTimeout(String)
        /// Connected, then the server went silent mid-dialogue (see `ioTimeout`).
        case responseTimeout(String)
        case starttlsUnavailable(String)
        var errorDescription: String? {
            switch self {
            case .connectionClosed: return "The IMAP server closed the connection."
            case .auth(let s): return s.isEmpty ? "IMAP authentication failed." : "IMAP: \(s.trimmingCharacters(in: .whitespacesAndNewlines))"
            case .connectTimeout(let host): return "Couldn't reach \(host) — the connection timed out."
            case .responseTimeout(let host): return "\(host) stopped responding — the connection timed out."
            case .starttlsUnavailable(let host): return "\(host) didn't complete the STARTTLS upgrade, so no credentials were sent. Check the server's TLS mode and port."
            }
        }
    }

    /// How the connection is secured. `.implicitTLS` (IMAPS, the default),
    /// `.starttls` (RFC 2595 — plaintext greeting, in-protocol upgrade BEFORE
    /// any credentials), or `.plaintext` — which exists solely for the
    /// localhost integration-test fixture (scripts/integration-test.sh), whose
    /// Dovecot listens in plaintext on 127.0.0.1. Real servers never get it.
    enum Security { case implicitTLS, starttls, plaintext }

    private let host: String
    private let port: UInt16
    private let security: Security
    private var conn: NWConnection?
    private var buffer = Data()

    /// `connectTimeout` is injectable for tests (unroutable-host tests would
    /// otherwise take the full production deadline); `ioTimeout` likewise, so
    /// the silent-server tests don't wait out a production minute.
    private let timeout: TimeInterval
    private let ioTimeout: TimeInterval
    init(host: String, port: UInt16, security: Security,
         connectTimeout: TimeInterval = IMAPClient.connectTimeout,
         ioTimeout: TimeInterval = IMAPClient.ioTimeout) {
        self.host = host; self.port = port; self.security = security
        self.timeout = connectTimeout; self.ioTimeout = ioTimeout
    }

    /// Boolean convenience kept for the fixture + timeout tests.
    init(host: String, port: UInt16, useTLS: Bool = true,
         connectTimeout: TimeInterval = IMAPClient.connectTimeout,
         ioTimeout: TimeInterval = IMAPClient.ioTimeout) {
        self.init(host: host, port: port, security: useTLS ? .implicitTLS : .plaintext,
                  connectTimeout: connectTimeout, ioTimeout: ioTimeout)
    }

    /// The client every app call site should build: security derived from the
    /// server's `imapTLSType`, exactly as `MbsyncConfig` renders it for mbsync.
    /// nil → IMAPS, "STARTTLS" → the in-place upgrade, `"None"` → the plaintext
    /// localhost fixture — without this, server-side ops (spam filing, moves,
    /// LSUB) did a TLS handshake against the plaintext port and failed only in
    /// E2E tests.
    init(server: MailServer) {
        self.init(host: server.imapHost, port: UInt16(server.imapPort),
                  security: Self.security(for: server))
    }

    /// `imapTLSType` → `Security` mapping (nonisolated so tests can pin it).
    nonisolated static func security(for server: MailServer) -> Security {
        if server.imapTLSType?.caseInsensitiveCompare("None") == .orderedSame { return .plaintext }
        return server.imapTLSMode == .starttls ? .starttls : .implicitTLS
    }

    private var connectionParameters: NWParameters {
        switch security {
        case .implicitTLS: return .tls
        case .starttls: return StartTLS.imapParameters()
        case .plaintext: return .tcp
        }
    }

    func verify(username: String, auth: SMTPClient.Auth) async throws {
        guard let nwPort = NWEndpoint.Port(rawValue: port) else { throw IMAPError.connectionClosed }
        let connection = NWConnection(host: NWEndpoint.Host(host), port: nwPort, using: connectionParameters)
        conn = connection
        sessionTimedOut = false
        defer { connection.cancel() }

        try await establish(connection)
        if security != .starttls {
            _ = try await readResponse(tag: nil)        // greeting "* OK …"
        }
        // (STARTTLS: the framer consumed the greeting during the upgrade —
        // the connection is only ready once TLS is established.)

        switch auth {
        case .login(let password):
            try await send("a1 LOGIN \(quote(username)) \(quote(password))")
            try requireOK(try await readResponse(tag: "a1"))
        case .xoauth2(let token):
            let sasl = OAuthService.xoauth2(user: username, accessToken: token)
            try await send("a1 AUTHENTICATE XOAUTH2 \(sasl)")
            var reply = try await readResponse(tag: "a1", continuationOK: true)
            if reply.hasPrefix("+") {                   // error challenge → flush to get tagged status
                try await send("")
                reply = try await readResponse(tag: "a1")
            }
            try requireOK(reply)
        }
        try await send("a2 LOGOUT")
    }

    // MARK: - Session operations (save sent, move to trash, …)

    private var tagSeq = 0
    private func nextTag() -> String { tagSeq += 1; return "t\(tagSeq)" }

    // MARK: - Hierarchy-delimiter mapping (local '/' ↔ server separator)

    /// The server's hierarchy delimiter, probed once per instance via the
    /// RFC 3501 `LIST "" ""` idiom. Local maildir folder names nest with '/'
    /// (mbsync's on-disk rendering of the server tree), but Dovecot commonly
    /// separates with '.' — sending a local name verbatim gets
    /// `NO [CANNOT] Invalid mailbox name` (field find 2026-08-01: every
    /// nested-source batch of a retroactive workflow apply failed against the
    /// '.'-separator servers). Instance-cached: a client is built per server,
    /// whose delimiter never changes. `.some(nil)` = probed, server reported
    /// no hierarchy.
    private var probedDelimiter: String??

    /// The server's advertised capabilities, probed once per instance.
    /// Load-bearing for `removeFrom` (0.0.74): removing a label expunges ONE
    /// message from ONE mailbox, which is only safe with RFC 4315 `UID EXPUNGE`
    /// — a bare `EXPUNGE` would also drop every OTHER `\Deleted` message in
    /// that mailbox. Same instance-cache shape as `probedDelimiter`.
    private var probedCapabilities: Set<String>?

    private func capabilities() async -> Set<String> {
        if let probedCapabilities { return probedCapabilities }
        guard let lines = try? await run("CAPABILITY") else { return [] }   // transient: don't cache
        let caps = Self.capabilities(fromLines: lines)
        probedCapabilities = caps
        return caps
    }

    /// Pure parse of the `* CAPABILITY …` untagged response — unit-tested.
    nonisolated static func capabilities(fromLines lines: [String]) -> Set<String> {
        var out: Set<String> = []
        for line in lines where line.hasPrefix("*") {
            let parts = line.split(separator: " ").map { $0.uppercased() }
            guard parts.count > 1, parts[1] == "CAPABILITY" else { continue }
            out.formUnion(parts.dropFirst(2))
        }
        return out
    }

    private func serverDelimiter() async -> String? {
        if case .some(let cached) = probedDelimiter { return cached }
        // A failed probe (dead connection) is transient — don't cache it.
        guard let lines = try? await run("LIST \"\" \"\"") else { return nil }
        let found = lines.compactMap { Self.delimiter(fromListLine: $0) }.first
        probedDelimiter = .some(found)
        return found
    }

    /// A LOCAL '/'-nested folder name in the server's form. No-op for names
    /// without '/', for '/'-delimiter servers (Gmail), and for already-server-
    /// form names — so it is safe to translate every mailbox argument at the
    /// wire, and slash-free operations never pay the probe round-trip.
    private func serverMailboxName(_ local: String) async -> String {
        guard local.contains("/") else { return local }
        return Self.mappedMailboxName(local, delimiter: await serverDelimiter())
    }

    /// Pure mapping — unit-tested directly.
    nonisolated static func mappedMailboxName(_ local: String, delimiter: String?) -> String {
        guard let delimiter, !delimiter.isEmpty, delimiter != "/" else { return local }
        return local.replacingOccurrences(of: "/", with: delimiter)
    }

    /// The delimiter (the quoted field after the flags) from a
    /// `* LIST (flags) "sep" name` line — `NIL` (no hierarchy) → nil.
    nonisolated static func delimiter(fromListLine line: String) -> String? {
        guard let close = line.firstIndex(of: ")") else { return nil }
        let rest = line[line.index(after: close)...].trimmingCharacters(in: .whitespaces)
        guard rest.hasPrefix("\"") else { return nil }   // NIL or malformed
        let afterQuote = rest.dropFirst()
        guard let end = afterQuote.firstIndex(of: "\"") else { return nil }
        let found = String(afterQuote[..<end])
        return found.isEmpty ? nil : found
    }

    /// Save a copy of a sent message to the account's Sent folder (IMAP APPEND).
    /// Best-effort: callers send first, then save, so a save failure doesn't lose
    /// the sent mail.
    /// `folder` overrides the auto-detected Sent folder (per-account setting).
    func saveToSent(rfc822: String, folder: String?, username: String, auth: SMTPClient.Auth) async throws {
        let connection = try await openSession(username: username, auth: auth)
        defer { connection.cancel(); conn = nil; buffer.removeAll(); tagSeq = 0 }
        let target: String
        if let folder, !folder.isEmpty { target = folder } else { target = await sentFolder() }
        try await append(folder: target, rfc822: rfc822, flags: "(\\Seen)")
    }

    /// Move messages to the account's Trash folder (real delete, like Postbox).
    /// `locations` are (source folder, Message-ID) pairs; `trashFolder` overrides
    /// the auto-detected Trash. Uses UID MOVE, falling back to COPY + mark-deleted.
    /// Returns the Trash folder the mail actually landed in, so undo knows where to
    /// move it back FROM (re-deriving it independently can pick a different folder).
    @discardableResult
    func moveToTrash(locations: [(folder: String, messageID: String)],
                     trashFolder: String?, username: String, auth: SMTPClient.Auth) async throws -> String {
        guard !locations.isEmpty else { return trashFolder ?? "" }
        let connection = try await openSession(username: username, auth: auth)
        defer { connection.cancel(); conn = nil; buffer.removeAll(); tagSeq = 0 }
        let trash: String
        if let trashFolder, !trashFolder.isEmpty { trash = trashFolder } else { trash = await trashMailbox() }
        try await moveLocations(locations, to: trash)
        return trash
    }

    /// The account's Trash folder name — explicit override when configured, else
    /// the same LIST-based auto-detection `moveToTrash` uses. The restore path
    /// (undo of a queued trash) moves mail back OUT of whatever this resolves.
    func trashFolderName(trashFolder: String?, username: String, auth: SMTPClient.Auth) async throws -> String {
        if let trashFolder, !trashFolder.isEmpty { return trashFolder }
        let connection = try await openSession(username: username, auth: auth)
        defer { connection.cancel(); conn = nil; buffer.removeAll(); tagSeq = 0 }
        return await trashMailbox()
    }

    /// Move messages to an arbitrary destination mailbox (right-click → "Move to
    /// Folder"). `locations` are (source folder, Message-ID) pairs; `destination`
    /// is the server mailbox name (== the folder's maildir relativePath, since
    /// mbsync mirrors folders Verbatim). Same UID MOVE + COPY/\Deleted fallback.
    /// A destination the server doesn't have yet is CREATEd on the fly (the
    /// `[TRYCREATE]` idiom), so moving into a brand-new folder just works.
    ///
    /// Returns the locations the server DEFINITIVELY didn't have — SELECT and
    /// SEARCH succeeded but no message with that Message-ID exists in the source
    /// folder (already moved/expunged elsewhere). Connection/transient failures
    /// throw instead, so a returned location is a fact about server state, not a
    /// guess — the spam reconcile uses it to purge stale local orphans.
    /// `stampingJunk` additionally reports the message to the SERVER's spam
    /// filter as it is filed — see `JunkKeyword`. Nil (the default) for an
    /// ordinary move-to-folder, which is not a spam judgment.
    @discardableResult
    func move(locations: [(folder: String, messageID: String)],
              toMailbox destination: String, username: String,
              auth: SMTPClient.Auth,
              stampingJunk: JunkKeyword? = nil) async throws -> [(folder: String, messageID: String)] {
        guard !locations.isEmpty, !destination.isEmpty else { return [] }
        let connection = try await openSession(username: username, auth: auth)
        defer { connection.cancel(); conn = nil; buffer.removeAll(); tagSeq = 0 }
        return try await moveLocations(locations, to: destination, stampingJunk: stampingJunk)
    }

    // MARK: - Labels (0.0.74)

    /// APPLY A LABEL: `UID COPY` the messages into `destination`, leaving every
    /// source copy exactly where it is. That second copy IS the label — it is
    /// how Gmail's IMAP surface represents one message wearing two labels, and
    /// notmuch already folds the copies back into one message by Message-ID.
    ///
    /// Shares `move`'s whole machinery: the same per-source-folder SELECT, the
    /// same Message-ID→UID resolution, the same hierarchy-delimiter mapping (so
    /// a nested "Work/Clients" works), and the same `[TRYCREATE]`
    /// create-and-retry — so labelling into a brand-new label just works.
    /// Returns the locations the server definitively didn't have.
    @discardableResult
    func copy(locations: [(folder: String, messageID: String)],
              toMailbox destination: String, username: String,
              auth: SMTPClient.Auth) async throws -> [(folder: String, messageID: String)] {
        guard !locations.isEmpty, !destination.isEmpty else { return [] }
        let connection = try await openSession(username: username, auth: auth)
        defer { connection.cancel(); conn = nil; buffer.removeAll(); tagSeq = 0 }
        return try await moveLocations(locations, to: destination, mode: .copy)
    }

    /// REMOVE A LABEL: expunge the messages from `mailbox` only, leaving every
    /// other copy untouched.
    ///
    /// **Gated on RFC 4315 UIDPLUS, and the gate is not optional.** Without
    /// `UID EXPUNGE` the only alternative is a bare `EXPUNGE`, which would also
    /// destroy every OTHER `\Deleted` message in that mailbox — someone else's
    /// mail, for our operation. Falling back to "leave it flagged and let
    /// mbsync sort it out" is no better: a message flagged deleted but not
    /// expunged is invisible here and still unread on the phone, which is the
    /// exact split-brain SingleInstanceLock exists to prevent. So an unsupported
    /// server gets a PERMANENT error — `MoveRetryStore.isRetryable` reads
    /// `.auth` as permanent, so it banners at once instead of retrying forever.
    /// Gmail, Fastmail and Dovecot all advertise UIDPLUS.
    ///
    /// Returns the Message-IDs the server didn't have in that mailbox (already
    /// unlabelled elsewhere) — a fact about server state, not a guess.
    @discardableResult
    func removeFrom(mailbox: String, messageIDs: [String], username: String,
                    auth: SMTPClient.Auth) async throws -> [String] {
        guard !messageIDs.isEmpty, !mailbox.isEmpty else { return [] }
        let connection = try await openSession(username: username, auth: auth)
        defer { connection.cancel(); conn = nil; buffer.removeAll(); tagSeq = 0 }
        guard await capabilities().contains("UIDPLUS") else {
            throw IMAPError.auth("server does not support UID EXPUNGE (RFC 4315 UIDPLUS) — "
                                 + "removing one label would risk expunging other deleted mail in “\(mailbox)”")
        }
        try await run("SELECT \(quote(await serverMailboxName(mailbox)))")
        var uids: [String] = []
        var unresolved: [String] = []
        for messageID in messageIDs {
            if let uid = try await uid(forMessageID: messageID) { uids.append(uid) }
            else { unresolved.append(messageID) }
        }
        guard !uids.isEmpty else { return unresolved }
        for command in Self.folderRemoveCommands(uidSet: uids.joined(separator: ",")) {
            try await run(command)
        }
        return unresolved
    }

    /// The wire commands a label removal issues, extracted like
    /// `junkStoreCommands` so they are pinned by tests without a live server.
    nonisolated static func folderRemoveCommands(uidSet: String) -> [String] {
        ["UID STORE \(uidSet) +FLAGS (\\Deleted)",
         "UID EXPUNGE \(uidSet)"]
    }

    /// IMAP has no standard "report spam" verb. `$Junk` / `$NotJunk` (RFC 5788
    /// keyword registry) are what Dovecot's antispam plugin, Fastmail, Zimbra,
    /// and Proton Bridge read as the user's report; Gmail ignores them
    /// harmlessly, where the folder move alone IS the report. Stamping costs
    /// one STORE per batch and is the difference between "I filed this" and
    /// "I told the server this was spam".
    enum JunkKeyword {
        case junk, notJunk

        /// The keyword this stamps, and the one it must clear. They are
        /// mutually exclusive: a rescued message still carrying `$Junk` leaves
        /// the server's filter reading a contradiction, so every stamp clears
        /// its opposite first.
        var setFlag: String { self == .junk ? "$Junk" : "$NotJunk" }
        var clearFlag: String { self == .junk ? "$NotJunk" : "$Junk" }
    }

    /// The STORE commands for a junk stamp, in order (clear the opposite, then
    /// set). Pure — the tests pin the wire strings, since a live assertion
    /// needs a server that permits custom keywords.
    /// On Gmail, the command that takes moved messages out of the Inbox when the
    /// move doesn't start there; nil everywhere else.
    ///
    /// Gmail folders are labels. A `UID MOVE` out of INBOX drops the Inbox
    /// label; a move out of `[Gmail]/All Mail` (or any other label) only ADDS
    /// the destination and leaves Inbox on. That happens whenever the All Mail
    /// copy syncs down before the INBOX copy: the arrival workflow "File Medium"
    /// moved a digest from All Mail on 2026-10-04, the server kept it in the
    /// Inbox, and its INBOX copy then synced down and was re-inboxed. Vireo's
    /// move always means "out of the Inbox" (`moveToFolder` strips the local
    /// `inbox` tag), so the server must agree whichever copy we moved.
    /// Not for a source of INBOX: there the move itself drops the label, and
    /// stripping first would expunge the UIDs the move then needs.
    nonisolated static func gmailInboxStrip(uidSet: String, sourceFolder: String, destination: String,
                                            capabilities: Set<String>) -> String? {
        guard capabilities.contains("X-GM-EXT-1"),
              sourceFolder.caseInsensitiveCompare("INBOX") != .orderedSame,
              destination.caseInsensitiveCompare("INBOX") != .orderedSame else { return nil }
        return "UID STORE \(uidSet) -X-GM-LABELS (\\Inbox)"
    }

    nonisolated static func junkStoreCommands(uidSet: String, keyword: JunkKeyword) -> [String] {
        ["UID STORE \(uidSet) -FLAGS.SILENT (\(keyword.clearFlag))",
         "UID STORE \(uidSet) +FLAGS.SILENT (\(keyword.setFlag))"]
    }

    /// Does this mailbox accept arbitrary keywords? A SELECT response advertises
    /// `* OK [PERMANENTFLAGS (\Answered … \*)]`, and the `\*` is the server
    /// saying "you may create new keywords here" (RFC 3501 §6.3.1). Without it,
    /// `$Junk` will not persist — some servers say NO, others answer OK and
    /// silently drop it, which is why the flag's absence can't be inferred from
    /// the STORE result alone.
    ///
    /// Pure so it's testable; the caller only uses it to LOG, never to skip the
    /// attempt — a server that under-advertises still gets its stamp tried.
    nonisolated static func permitsCustomKeywords(_ selectResponse: [String]) -> Bool {
        for line in selectResponse where line.uppercased().contains("PERMANENTFLAGS") {
            guard let open = line.range(of: "PERMANENTFLAGS", options: .caseInsensitive),
                  let close = line[open.upperBound...].firstIndex(of: ")") else { continue }
            if line[open.upperBound..<close].contains("\\*") { return true }
        }
        return false
    }

    /// The mailboxes the account is SUBSCRIBED to (IMAP LSUB), so the sidebar can hide
    /// folders the user unsubscribed from on the server. Empty → couldn't determine.
    func subscribedMailboxes(username: String, auth: SMTPClient.Auth) async throws -> [String] {
        let connection = try await openSession(username: username, auth: auth)
        defer { connection.cancel(); conn = nil; buffer.removeAll(); tagSeq = 0 }
        let lines = (try? await run("LSUB \"\" \"*\"")) ?? []
        return lines.compactMap { Self.mailbox(fromListLine: $0) }
    }

    /// Server-side subscribe/unsubscribe (RFC 3501). Hide/Show on a custom
    /// folder pushes this, so Vireo's folder list and every other client
    /// (Postbox…) converge on the same subscription state.
    func setSubscribed(_ mailbox: String, _ subscribed: Bool,
                       username: String, auth: SMTPClient.Auth) async throws {
        let connection = try await openSession(username: username, auth: auth)
        defer { connection.cancel(); conn = nil; buffer.removeAll(); tagSeq = 0 }
        try await run("\(subscribed ? "SUBSCRIBE" : "UNSUBSCRIBE") \(quote(await serverMailboxName(mailbox)))")
    }

    /// Save (or replace) a draft on the server Drafts folder via IMAP APPEND with the
    /// `\Draft` flag. `messageID` is a stable id per draft, so re-saving replaces the
    /// previous copy instead of piling up duplicates. `folder` overrides auto-detection.
    func saveToDrafts(rfc822: String, messageID: String, folder: String?,
                      username: String, auth: SMTPClient.Auth) async throws {
        let connection = try await openSession(username: username, auth: auth)
        defer { connection.cancel(); conn = nil; buffer.removeAll(); tagSeq = 0 }
        let drafts = (folder?.isEmpty == false) ? folder! : await draftsMailbox()
        try await deleteByMessageID(messageID, in: drafts)   // replace the previous version
        try await append(folder: drafts, rfc822: rfc822, flags: "(\\Draft \\Seen)")
    }

    /// Remove a draft from the server Drafts folder (it was sent or discarded). No-op if
    /// it was never saved there.
    func deleteDraft(messageID: String, folder: String?, username: String, auth: SMTPClient.Auth) async throws {
        let connection = try await openSession(username: username, auth: auth)
        defer { connection.cancel(); conn = nil; buffer.removeAll(); tagSeq = 0 }
        let drafts = (folder?.isEmpty == false) ? folder! : await draftsMailbox()
        try await deleteByMessageID(messageID, in: drafts)
    }

    /// SELECT `mailbox`, find the message with `messageID`, mark it `\Deleted` + expunge it.
    private func deleteByMessageID(_ messageID: String, in mailbox: String) async throws {
        try await run("SELECT \(quote(await serverMailboxName(mailbox)))")
        guard let uid = try await uid(forMessageID: messageID) else { return }
        try? await run("UID STORE \(uid) +FLAGS (\\Deleted)")
        try? await run("UID EXPUNGE \(uid)")
    }

    /// Pick the Drafts folder — exact "Drafts", then `\Drafts` special-use, then common names.
    private func draftsMailbox() async -> String {
        let lines = (try? await run("LIST \"\" \"*\"")) ?? []
        let names = lines.compactMap { Self.mailbox(fromListLine: $0) }
        if let exact = names.first(where: { $0.caseInsensitiveCompare("Drafts") == .orderedSame }) { return exact }
        for line in lines where line.lowercased().contains("\\drafts") {
            if let name = Self.mailbox(fromListLine: line) { return name }
        }
        for candidate in ["Draft", "[Gmail]/Drafts"] where names.contains(candidate) { return candidate }
        return "Drafts"
    }

    /// Shared mover: group by source folder, SELECT each, resolve the live server
    /// UID for each message (by Message-ID — mbsync's maildir `,U=` is the LOCAL
    /// near-side UID, NOT the server UID), then `UID MOVE` the batch to
    /// `destination` (COPY + mark-deleted fallback for servers without RFC 6851
    /// MOVE). Skips locations already in `destination`. Returns the locations
    /// whose Message-ID resolved to no UID in their source folder (see `move`).
    /// `stampingJunk` writes the `$Junk`/`$NotJunk` keyword BEFORE the move, so
    /// the flag rides along with the message (both `UID MOVE` and the `UID COPY`
    /// fallback carry flags to the destination). **Fail-open on purpose:** custom
    /// keywords are only storable when the mailbox's `PERMANENTFLAGS` advertises
    /// `\*`, and a server that refuses one must not cost us the move — which is
    /// the load-bearing half of filing spam.
    @discardableResult
    private func moveLocations(_ locations: [(folder: String, messageID: String)],
                               to destination: String,
                               stampingJunk: JunkKeyword? = nil,
                               mode: RelocateMode = .move) async throws -> [(folder: String, messageID: String)] {
        var unresolved: [(folder: String, messageID: String)] = []
        var destinationEnsured = false   // CREATE the destination at most once, lazily on [TRYCREATE]
        let dest = await serverMailboxName(destination)
        let byFolder = Dictionary(grouping: locations, by: { $0.folder })
        for (folder, locs) in byFolder where folder.caseInsensitiveCompare(destination) != .orderedSame {
            let selectResponse = try await run("SELECT \(quote(await serverMailboxName(folder)))")
            var uids: [String] = []
            for loc in locs {
                if let uid = try await uid(forMessageID: loc.messageID) { uids.append(uid) }
                else { unresolved.append(loc) }
            }
            guard !uids.isEmpty else { continue }
            let set = uids.joined(separator: ",")
            if let stampingJunk {
                // Fail-open (see the doc comment) but never SILENT: a spam
                // judgment the server quietly discarded is exactly the class of
                // thing TriageEngine logs rather than swallows. The
                // PERMANENTFLAGS note is the decisive half — a server can answer
                // OK to the STORE and still drop an unsupported keyword.
                let permitted = Self.permitsCustomKeywords(selectResponse)
                var refusal: String?
                for command in Self.junkStoreCommands(uidSet: set, keyword: stampingJunk) {
                    do { _ = try await run(command) }
                    catch { refusal = error.localizedDescription }
                }
                if let refusal {
                    DebugLog.log("imap: \(stampingJunk.setFlag) REFUSED on \(folder) "
                                 + "(\(uids.count) msg, permanentflags \\* = \(permitted)) — \(refusal)")
                } else {
                    DebugLog.log("imap: stamped \(stampingJunk.setFlag) on \(uids.count) msg in "
                                 + "\(folder) (server accepts custom keywords: \(permitted))")
                }
            }
            if mode == .move,
               let strip = Self.gmailInboxStrip(uidSet: set, sourceFolder: folder, destination: destination,
                                                capabilities: await capabilities()) {
                // Fail-open like the junk stamp: the move is the load-bearing
                // half — but never silent.
                do { _ = try await run(strip) }
                catch { DebugLog.log("imap: Gmail \\Inbox strip REFUSED on \(folder) (\(uids.count) msg) — \(error.localizedDescription)") }
            }
            do {
                try await relocate(set, to: dest, mode: mode)
            } catch {
                // The server rejected the move because the destination mailbox
                // doesn't exist (`NO [TRYCREATE]`). The RFC 3501 idiom is exactly
                // this: CREATE the mailbox, then retry — so "move to a folder that
                // isn't there yet" MAKES it server-side (mbsync mirrors it back
                // down on the drain sync). CREATE at most once per session.
                guard !destinationEnsured, Self.isTryCreate(error) else { throw error }
                try await run("CREATE \(quote(dest))")
                try? await run("SUBSCRIBE \(quote(dest))")   // so LSUB-filtering clients see it
                destinationEnsured = true
                try await relocate(set, to: dest, mode: mode)
            }
        }
        return unresolved
    }

    /// UID MOVE `set` into `destination`, falling back to COPY + `\Deleted` +
    /// UID-targeted expunge for servers without RFC 6851 MOVE (plain EXPUNGE
    /// would also drop unrelated `\Deleted` mail; UIDPLUS only — if unsupported,
    /// mbsync reconciles on the next sync). A `[TRYCREATE]` failure re-throws
    /// UNCHANGED so the caller can CREATE the mailbox and retry — the COPY
    /// fallback would hit the very same missing-mailbox wall.
    private func moveOrCopy(_ set: String, to destination: String) async throws {
        do {
            try await run("UID MOVE \(set) \(quote(destination))")     // RFC 6851
        } catch {
            if Self.isTryCreate(error) { throw error }
            try await run("UID COPY \(set) \(quote(destination))")
            try await run("UID STORE \(set) +FLAGS (\\Deleted)")
            try? await run("UID EXPUNGE \(set)")
        }
    }

    /// What a relocation does to the SOURCE copy.
    ///
    /// This is the whole difference between "move to folder" and "apply label"
    /// (0.0.74). Gmail models a label as a second copy of the same message, so
    /// adding one is a COPY that leaves the original exactly where it is; a
    /// move is a COPY that then removes it.
    enum RelocateMode { case move, copy }

    private func relocate(_ set: String, to destination: String, mode: RelocateMode) async throws {
        switch mode {
        case .move: try await moveOrCopy(set, to: destination)
        case .copy: try await run("UID COPY \(set) \(quote(destination))")
        }
    }

    /// A tagged `NO [TRYCREATE]` — the server refusing a COPY/MOVE because the
    /// destination mailbox doesn't exist (RFC 3501 §6.4.7–6.4.8). `requireOK`
    /// wraps the whole tagged status line in `.auth`, so match the response code.
    private static func isTryCreate(_ error: Error) -> Bool {
        if case IMAPError.auth(let line) = error {
            return line.localizedCaseInsensitiveContains("TRYCREATE")
        }
        return false
    }

    /// Resolve a message's live server UID in the selected mailbox via
    /// `UID SEARCH HEADER Message-ID`. Returns the first match, or nil if the
    /// header isn't found (e.g. already moved). `messageID` is the bare id (no <>).
    private func uid(forMessageID messageID: String) async throws -> String? {
        let lines = try await run("UID SEARCH HEADER Message-ID \(quote("<\(messageID)>"))")
        for line in lines {
            let parts = line.split(separator: " ")
            guard parts.count >= 2, parts[0] == "*", parts[1].uppercased() == "SEARCH" else { continue }
            if let uid = parts.dropFirst(2).first { return String(uid) }
        }
        return nil
    }

    // MARK: - Folder management (create / rename / empty / delete)

    /// Create a mailbox server-side (RFC 3501 CREATE) and SUBSCRIBE it. The
    /// subscribe is the point: Vireo's own `reconcileSubscriptions` (and clients
    /// like Postbox) hide any custom folder missing from the server's LSUB, so a
    /// freshly created folder that isn't subscribed flickers hidden until a later
    /// sync. A CREATE that fails because the mailbox already exists is fine — the
    /// SUBSCRIBE still runs and is what matters.
    func createMailbox(_ name: String, username: String, auth: SMTPClient.Auth) async throws {
        let connection = try await openSession(username: username, auth: auth)
        defer { connection.cancel(); conn = nil; buffer.removeAll(); tagSeq = 0 }
        let mailbox = await serverMailboxName(name)
        try? await run("CREATE \(quote(mailbox))")   // may already exist; SUBSCRIBE is the goal
        try await run("SUBSCRIBE \(quote(mailbox))")
    }

    /// Rename a mailbox server-side (RFC 3501 RENAME). Caller renames the matching
    /// local maildir in lockstep so mbsync doesn't recreate the old name.
    func renameMailbox(_ name: String, to newName: String,
                       username: String, auth: SMTPClient.Auth) async throws {
        let connection = try await openSession(username: username, auth: auth)
        defer { connection.cancel(); conn = nil; buffer.removeAll(); tagSeq = 0 }
        try await run("RENAME \(quote(await serverMailboxName(name))) \(quote(await serverMailboxName(newName)))")
    }

    /// Empty a mailbox: SELECT, flag every message `\Deleted`, EXPUNGE. No-op on
    /// an already-empty mailbox. mbsync's `Gone` propagation removes the local
    /// copies on the next sync (same model as trashing a message).
    func emptyMailbox(_ name: String, username: String, auth: SMTPClient.Auth) async throws {
        let connection = try await openSession(username: username, auth: auth)
        defer { connection.cancel(); conn = nil; buffer.removeAll(); tagSeq = 0 }
        let selected = try await run("SELECT \(quote(await serverMailboxName(name)))")
        guard Self.existsCount(in: selected) > 0 else { return }
        try await run("STORE 1:* +FLAGS.SILENT (\\Deleted)")
        try await run("EXPUNGE")
    }

    /// Delete a mailbox server-side (RFC 3501 DELETE) — removes it and its
    /// messages. Caller removes the matching local maildir in lockstep so
    /// mbsync's `Create Both` doesn't resurrect an empty folder on the server.
    func deleteMailbox(_ name: String, username: String, auth: SMTPClient.Auth) async throws {
        let connection = try await openSession(username: username, auth: auth)
        defer { connection.cancel(); conn = nil; buffer.removeAll(); tagSeq = 0 }
        try await run("DELETE \(quote(await serverMailboxName(name)))")
    }

    /// Message count from a SELECT response's `* <n> EXISTS` line. Tolerates
    /// extra whitespace by locating the EXISTS token and reading the count before
    /// it (a flaky parse here would silently skip emptying a non-empty mailbox).
    private static func existsCount(in lines: [String]) -> Int {
        for line in lines {
            let parts = line.split(separator: " ", omittingEmptySubsequences: true)
            if let i = parts.firstIndex(where: { $0.uppercased() == "EXISTS" }), i >= 1 {
                return Int(parts[i - 1]) ?? 0
            }
        }
        return 0
    }

    /// Pick the Trash folder — exact "Trash", then `\Trash` special-use, then
    /// common names (mirrors `sentFolder`).
    private func trashMailbox() async -> String {
        let lines = (try? await run("LIST \"\" \"*\"")) ?? []
        let names = lines.compactMap { Self.mailbox(fromListLine: $0) }
        if let exact = names.first(where: { $0.caseInsensitiveCompare("Trash") == .orderedSame }) {
            return exact
        }
        for line in lines where line.lowercased().contains("\\trash") {
            if let name = Self.mailbox(fromListLine: line) { return name }
        }
        for candidate in ["Deleted Messages", "Deleted Items", "Bin"] where names.contains(candidate) {
            return candidate
        }
        return "Trash"
    }

    /// Connect + authenticate, leaving the connection open for commands.
    private func openSession(username: String, auth: SMTPClient.Auth) async throws -> NWConnection {
        guard let nwPort = NWEndpoint.Port(rawValue: port) else { throw IMAPError.connectionClosed }
        let connection = NWConnection(host: NWEndpoint.Host(host), port: nwPort, using: connectionParameters)
        conn = connection
        sessionTimedOut = false
        try await establish(connection)
        if security != .starttls {
            _ = try await readLine()                          // greeting
        }
        switch auth {
        case .login(let password):
            try await run("LOGIN \(quote(username)) \(quote(password))")
        case .xoauth2(let token):
            let sasl = OAuthService.xoauth2(user: username, accessToken: token)
            let tag = nextTag()
            try await send("\(tag) AUTHENTICATE XOAUTH2 \(sasl)")
            while true {
                let line = try await readLine()
                if line.hasPrefix("+") { try await send(""); continue }   // error challenge → flush
                if line.hasPrefix("\(tag) ") { try requireOK(line); break }
            }
        }
        return connection
    }

    /// Pick the Sent folder. A folder named exactly "Sent" is the strong
    /// convention (and what clients like Postbox use), so prefer it over the
    /// `\Sent` special-use flag — which on some servers points at a legacy
    /// "Sent Messages". Fall back to special-use (e.g. Gmail's "[Gmail]/Sent
    /// Mail", where there's no plain "Sent") and then common names.
    private func sentFolder() async -> String {
        let lines = (try? await run("LIST \"\" \"*\"")) ?? []
        let names = lines.compactMap { Self.mailbox(fromListLine: $0) }
        if let exact = names.first(where: { $0.caseInsensitiveCompare("Sent") == .orderedSame }) {
            return exact
        }
        for line in lines where line.lowercased().contains("\\sent") {
            if let name = Self.mailbox(fromListLine: line) { return name }
        }
        for candidate in ["Sent Mail", "Sent Items", "Sent Messages"] where names.contains(candidate) {
            return candidate
        }
        return "Sent"
    }

    /// IMAP APPEND with a literal — send `{n}`, await the `+`, stream n bytes.
    private func append(folder: String, rfc822: String, flags: String) async throws {
        let crlf = rfc822.replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\n", with: "\r\n")
        let bytes = Data(crlf.utf8)
        let tag = nextTag()
        try await send("\(tag) APPEND \(quote(await serverMailboxName(folder))) \(flags) {\(bytes.count)}")
        let cont = try await readLine()
        guard cont.hasPrefix("+") else { throw IMAPError.auth(cont) }   // server ready for literal
        try await sendData(bytes)
        try await send("")                                              // CRLF ends the command
        while true {
            let line = try await readLine()
            if line.hasPrefix("\(tag) ") { try requireOK(line); return }
        }
    }

    /// Run a tagged command, collecting untagged (`* …`) lines, asserting OK.
    @discardableResult
    private func run(_ command: String) async throws -> [String] {
        let tag = nextTag()
        try await send("\(tag) \(command)")
        var untagged: [String] = []
        while true {
            let line = try await readLine()
            if line.hasPrefix("\(tag) ") { try requireOK(line); return untagged }
            untagged.append(line)
        }
    }

    /// Mailbox name (last field) from a `* LIST (flags) "sep" name` line.
    static func mailbox(fromListLine line: String) -> String? {
        let t = line.trimmingCharacters(in: .whitespaces)
        if t.hasSuffix("\""), let open = t.dropLast().lastIndex(of: "\"") {
            return String(t[t.index(after: open)..<t.index(before: t.endIndex)])
        }
        return t.split(separator: " ").last.map(String.init)
    }

    private func sendData(_ data: Data) async throws {
        // Grows with the payload: an APPEND literal is handed over in one piece.
        let deadline = IODeadline.sendDeadline(byteCount: data.count, base: ioTimeout)
        let timeout = IMAPError.responseTimeout(host)
        try await bounded { try await $0.send(data, within: deadline, timeoutError: timeout) }
    }

    /// Read one CRLF-terminated line (proper buffer management, multi-line safe).
    private func readLine() async throws -> String {
        while true {
            if let r = buffer.firstRange(of: Data("\r\n".utf8)) {
                let line = String(decoding: buffer[buffer.startIndex..<r.lowerBound], as: UTF8.self)
                buffer.removeSubrange(buffer.startIndex..<r.upperBound)
                SyncLiveness.pulse()   // the server spoke: a sync pass waiting on this is alive
                return line
            }
            buffer.append(try await receiveChunk())
        }
    }

    // MARK: - Plumbing

    private func quote(_ s: String) -> String {
        "\"" + s.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") + "\""
    }

    private func requireOK(_ line: String) throws {
        let parts = line.split(separator: " ", maxSplits: 2)
        guard parts.count >= 2, parts[1].uppercased() == "OK" else { throw IMAPError.auth(line) }
    }

    private func send(_ line: String) async throws {
        try await sendData(Data((line + "\r\n").utf8))
    }

    /// Read until a complete line tagged `tag` (or, for greeting, the first
    /// complete line; or a "+" continuation when allowed).
    private func readResponse(tag: String?, continuationOK: Bool = false) async throws -> String {
        while true {
            if let s = String(data: buffer, encoding: .utf8) {
                let parts = s.components(separatedBy: "\r\n")
                for line in parts.dropLast() where !line.isEmpty {
                    if let tag {
                        if line.hasPrefix("\(tag) ") { buffer.removeAll(); return line }
                        if continuationOK && line.hasPrefix("+") { buffer.removeAll(); return line }
                    } else {
                        buffer.removeAll(); return line
                    }
                }
            }
            buffer.append(try await receiveChunk())
        }
    }

    private func receiveChunk() async throws -> Data {
        let deadline = ioTimeout
        let timeout = IMAPError.responseTimeout(host)
        return try await bounded {
            try await $0.receive(within: deadline, timeoutError: timeout,
                                 closedError: IMAPError.connectionClosed)
        }
    }

    /// Set once an exchange on the current connection has timed out. The
    /// deadline cancels the connection, so every later read/write would fail
    /// anyway — but with a bare "operation canceled". Several probes swallow
    /// their error (`try? await run(…)`) and carry on to the next command;
    /// this keeps the error that finally surfaces the true one. Cleared when
    /// a new connection is opened.
    private var sessionTimedOut = false

    /// Run one deadline-bounded exchange on the current connection.
    private func bounded<T>(_ exchange: (NWConnection) async throws -> T) async throws -> T {
        guard let conn else { throw IMAPError.connectionClosed }
        guard !sessionTimedOut else { throw IMAPError.responseTimeout(host) }
        do {
            return try await exchange(conn)
        } catch let error as IMAPError {
            if case .responseTimeout = error { sessionTimedOut = true }
            throw error
        }
    }

    /// Read/write deadline for every exchange AFTER the connection is up. A
    /// peer that vanishes without a FIN/RST (the Mac slept mid-dialogue, a
    /// NAT entry aged out) never completes an NWConnection read, so without
    /// this a server op hangs forever — and because the post-sync reconciles
    /// await these ops on the serial sync chain, one dead socket stopped ALL
    /// mail until relaunch (field case 2026-12-22: 26 hours without a sync).
    /// It bounds the gap between chunks, not the whole command, so a long
    /// reply that keeps arriving is never cut off. Generous next to mbsync's
    /// 20s and IDLE's 30s because a `UID SEARCH HEADER` over a large mailbox
    /// can legitimately take a while to produce its first byte.
    static let ioTimeout: TimeInterval = 60

    /// Connect timeout. An unreachable host parks NWConnection in `.waiting`
    /// (NOT `.failed`) and it retries forever — with only ready/failed handled,
    /// a triage op's server move hung silently and the mail never left INBOX
    /// on the server (found live 2026-07-06: spam filed during a network flap
    /// stayed in every other client's inbox). The deadline turns that into a
    /// thrown error the caller can log and the reconcile pass can retry.
    static let connectTimeout: TimeInterval = 15

    /// Run `start` inside the STARTTLS establishment slot when applicable —
    /// the framer reads the server name to validate from there (see
    /// `StartTLS.beginEstablishment`); balanced on every exit path.
    private func establish(_ connection: NWConnection) async throws {
        guard security == .starttls else { return try await start(connection) }
        await StartTLS.beginEstablishment(serverName: host)
        do {
            try await start(connection)
            await StartTLS.endEstablishment()
        } catch {
            await StartTLS.endEstablishment()
            throw error
        }
    }

    private func start(_ connection: NWConnection) async throws {
        let host = self.host, timeout = self.timeout, security = self.security
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            // One serial queue for state callbacks AND the deadline so the
            // resume-once guard needs no lock.
            let queue = DispatchQueue(label: "imap.connect")
            var resumed = false
            func finish(_ result: Result<Void, Error>) {
                guard !resumed else { return }
                resumed = true
                connection.stateUpdateHandler = nil
                cont.resume(with: result)
            }
            connection.stateUpdateHandler = { state in
                queue.async {
                    switch state {
                    case .ready: finish(.success(()))
                    case .failed(let error):
                        // A STARTTLS framer refusal deserves better than a
                        // bare errno — and must say credentials never left.
                        finish(.failure(security == .starttls && StartTLS.isNegotiationFailure(error)
                                        ? IMAPError.starttlsUnavailable(host) : error))
                    case .cancelled: finish(.failure(IMAPError.connectionClosed))
                    case .waiting(let error):
                        // A STARTTLS negotiation refusal surfaces as .waiting
                        // (NWConnection retries establishment) — but it is
                        // deterministic; retrying can't fix a server that
                        // won't do TLS. Fail now with the real cause instead
                        // of burning the connect deadline on a generic error.
                        if security == .starttls && StartTLS.isNegotiationFailure(error) {
                            connection.cancel()
                            finish(.failure(IMAPError.starttlsUnavailable(host)))
                        } else if security == .starttls && StartTLS.isTLSFailure(error) {
                            // A rejected certificate is deterministic too —
                            // surface the TLS error, never a generic timeout
                            // (the 2026-07 iCloud field failure).
                            connection.cancel()
                            finish(.failure(error))
                        }
                        // Other .waiting causes keep retrying until the deadline
                        // (transient blips recover).
                    default: break
                    }
                }
            }
            queue.asyncAfter(deadline: .now() + timeout) {
                guard !resumed else { return }
                connection.cancel()
                finish(.failure(IMAPError.connectTimeout(host)))
            }
            connection.start(queue: queue)
        }
    }
}
