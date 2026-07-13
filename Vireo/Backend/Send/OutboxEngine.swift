import Foundation

/// The network-facing outgoing-mail machinery, extracted from AppState
/// (decomposition cut #6): credential/auth resolution (the password cache +
/// credential files mbsync shares), SMTP send with the optimistic local Sent
/// append, and the server-side draft lifecycle (APPEND / supersede / delete).
///
/// What stays in AppState: the composer's BOUND UI state (composeDraft,
/// minimized pills, windowed drafts, pendingSends and its undo-send
/// choreography — they're two-way-bound into views), the reply/forward
/// prefill, and `draftMessageID` (a pure static tests pin). Same split as
/// every other cut: machinery out, observed UI state stays.
@MainActor
final class OutboxEngine {

    enum AuthError: LocalizedError {
        case noServer, noCredential(String), noOAuthClient(String)
        var errorDescription: String? {
            switch self {
            case .noServer: return "No server configured for this account."
            case .noCredential(let u): return "No app password in Keychain for \(u)."
            case .noOAuthClient(let s): return "Server \(s) has no OAuth client ID/secret."
            }
        }
    }

    struct Hooks {
        var accounts: @MainActor () -> [Account]
        var sendingAccount: @MainActor () -> Account?
        var mailServer: @MainActor (Account) -> MailServer?
        /// Index + refresh after the optimistic local Sent append.
        var indexNewMail: @MainActor () async -> Void
        /// Delete already-synced local maildir copies of a (superseded) draft.
        var purgeLocalDraftFiles: @MainActor (_ messageID: String) -> Void
    }

    private let mailer: Mailer
    private let oauth: OAuthService
    private let hooks: Hooks

    init(mailer: Mailer, oauth: OAuthService, hooks: Hooks) {
        self.mailer = mailer
        self.oauth = oauth
        self.hooks = hooks
    }

    // MARK: - Auth resolution

    /// OAuth client for a server: its own override, else the app's embedded default.
    func oauthClient(for server: MailServer) -> (id: String, secret: String)? {
        if let id = server.oauthClientID, !id.isEmpty,
           let secret = server.oauthClientSecret, !secret.isEmpty {
            return (id, secret)
        }
        return OAuthClient.embedded
    }

    /// In-memory password cache so the Keychain is read once per account per launch,
    /// not on every IMAP move/delete/send. Without it the system re-prompts constantly
    /// (each op re-reads the item, and in a debug build the "Always Allow" grant doesn't
    /// persist because the app's code signature changes on every rebuild). Cleared when a
    /// password is saved or an account is removed. Not cached for OAuth (tokens expire).
    private var passwordCache: [String: String] = [:]

    /// A credential changed (password saved / account edited) — re-read on next use.
    func clearPasswordCache() { passwordCache.removeAll() }
    /// An account was removed — drop just its cached password.
    func clearPasswordCache(username: String) { passwordCache.removeValue(forKey: username) }

    /// Resolve SMTP/IMAP auth for an account (password or a fresh OAuth token).
    func smtpAuth(for account: Account, server: MailServer) async throws -> SMTPClient.Auth {
        switch account.auth {
        case .password:
            if let cached = passwordCache[account.username], !cached.isEmpty { return .login(password: cached) }
            // Prefer the per-account credential file (the same one mbsync reads) over the
            // Keychain, so a triage op (delete/move/send) never triggers a keychain prompt
            // for an item the current build didn't create. The Keychain is the fallback
            // that BOOTSTRAPS that file (first run), after which the file is authoritative.
            let url = MbsyncConfig.tokenURL(for: account)
            if let pw = (try? String(contentsOf: url, encoding: .utf8))?
                .trimmingCharacters(in: .whitespacesAndNewlines), !pw.isEmpty {
                passwordCache[account.username] = pw
                return .login(password: pw)
            }
            guard let pw = try Keychain.get(account: account.username, service: account.keychainService),
                  !pw.isEmpty else { throw AuthError.noCredential(account.username) }
            try? Self.writeCredentialFile(pw, to: url)   // seed the file so future ops skip the Keychain
            passwordCache[account.username] = pw
            return .login(password: pw)
        case .oauth:
            guard let creds = oauthClient(for: server) else { throw AuthError.noOAuthClient(server.name) }
            let token = try await oauth.accessToken(email: account.address, clientID: creds.id, clientSecret: creds.secret)
            return .xoauth2(accessToken: token)
        }
    }

    /// Refresh the per-account credential files mbsync's PassCmd reads (`cat <file>`)
    /// so mbsync never calls `/usr/bin/security` — that's what stops the keychain
    /// prompt on every sync. OAuth accounts get a fresh access token; password
    /// accounts get the Keychain password (read by the app, which is silent — only
    /// `/usr/bin/security` was prompting). Files are written owner-only (0600).
    func prepareCredentialFiles(accounts: [Account], servers: [MailServer]) async throws {
        let dir = BundledTools.supportDirectory.appendingPathComponent("tokens", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true,
                                                 attributes: [.posixPermissions: 0o700])
        try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dir.path)   // lock an already-existing dir too
        for account in accounts {
            let url = MbsyncConfig.tokenURL(for: account)
            switch account.auth {
            case .oauth:
                guard let server = servers.first(where: { $0.name == account.server }),
                      let creds = oauthClient(for: server) else { continue }
                let token = try await oauth.accessToken(email: account.address, clientID: creds.id, clientSecret: creds.secret)
                try Self.writeCredentialFile(token, to: url)
            case .password:
                // The file persists between syncs (refreshed in saveAccount on a password
                // change), so we touch the Keychain only to CREATE a missing one. After
                // that mbsync reads the file — never the Keychain — so syncs stop prompting.
                // Read off the main actor so the one-time create can't freeze the UI.
                guard !FileManager.default.fileExists(atPath: url.path) else { continue }
                let acct = account.username, svc = account.keychainService
                let pw = await Task.detached(priority: .utility) {
                    (try? Keychain.get(account: acct, service: svc)) ?? nil
                }.value
                guard let pw, !pw.isEmpty else { continue }   // missing password → that account's sync error
                try Self.writeCredentialFile(pw, to: url)
            }
        }
    }

    /// Write a credential file atomically, then lock it to owner-only (0600).
    static func writeCredentialFile(_ contents: String, to url: URL) throws {
        try contents.write(to: url, atomically: true, encoding: .utf8)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }

    // MARK: - Send

    func sendMessage(_ outgoing: Mailer.Outgoing, account: Account) async throws {
        guard let server = hooks.mailServer(account) else { throw AuthError.noServer }
        let auth = try await smtpAuth(for: account, server: server)
        let raw = try await mailer.send(outgoing, smtpHost: server.smtpHost, smtpPort: UInt16(server.smtpPort),
                                        username: account.username, auth: auth)
        // OPTIMISTIC local copy first: the reply shows in the open conversation
        // NOW, not after the next sync round-trips the server's Sent copy.
        await appendToLocalSent(raw: raw, account: account)
        // Save a copy to the Sent folder via IMAP APPEND — but NOT on Gmail, which
        // already stores sent mail server-side (a second copy would duplicate).
        // Best-effort: the mail is already sent; a save failure only logs.
        if !Self.serverAutoSavesSent(server) {
            do {
                try await IMAPClient(server: server)
                    .saveToSent(rfc822: raw, folder: account.folder(for: .sent),
                                username: account.username, auth: auth)
            } catch {
                DebugLog.log("save-to-Sent failed: \(error.localizedDescription)")
            }
        }
    }

    /// Write the just-sent RFC822 into the account's LOCAL Sent maildir and
    /// index it, so the open conversation/thread updates immediately (the
    /// reply used to appear only after a full sync pulled the server's Sent
    /// copy back down). When that copy does arrive, notmuch dedups by
    /// Message-ID — two files, one message, the same shape as Gmail All Mail
    /// duplicates. mbsync (pull channels) leaves the extra near-side file
    /// alone. Best-effort: any failure just means the old behavior.
    private func appendToLocalSent(raw: String, account: Account) async {
        let folders = FolderScanner.folders(accountMaildir: account.maildir)
        let sent = account.folder(for: .sent)
            .flatMap { override in folders.first { $0.relativePath == override } }
            ?? folders.first { $0.common == .sent }
        guard let sent else { return }   // no local Sent folder yet (fresh account)
        let dir = "\(MbsyncConfig.maildirRoot)/\(sent.notmuchPath)/cur"
        guard FileManager.default.fileExists(atPath: dir) else { return }
        // Maildir name: unique, already-read (:2,S). No ,U= — mbsync assigns
        // UIDs only to messages it syncs; a local-only file is left alone.
        let name = "\(Int(Date().timeIntervalSince1970)).vireo\(UUID().uuidString.prefix(8)).local:2,S"
        guard let data = raw.data(using: .utf8) else { return }
        do { try data.write(to: URL(fileURLWithPath: "\(dir)/\(name)")) }
        catch { DebugLog.log("local sent append failed: \(error.localizedDescription)"); return }
        // Index + hygiene retag + cache clear + list bump — the same pass new
        // mail takes, so the reader and thread pick the reply up right away.
        await hooks.indexNewMail()
    }

    /// Gmail (and Google Workspace) save sent mail automatically on SMTP submit,
    /// so Vireo must not also APPEND a copy.
    static func serverAutoSavesSent(_ server: MailServer) -> Bool {
        let h = server.imapHost.lowercased()
        return h.contains("gmail") || h.contains("googlemail") || h.contains("google.com")
    }

    // MARK: - Server drafts (IMAP APPEND to the Drafts folder)

    private func draftAccount(for draft: ComposeDraft) -> Account? {
        hooks.accounts().first { $0.id == draft.fromAddress } ?? hooks.sendingAccount()
    }

    /// Push (or replace) the draft on the account's server Drafts folder. Best-effort and
    /// off the send path — drafts already autosave locally; this adds cross-client sync.
    func serverSaveDraft(_ draft: ComposeDraft) {
        guard !draft.isEmpty, let account = draftAccount(for: draft),
              let server = hooks.mailServer(account) else { return }
        let mid = AppState.draftMessageID(for: draft)
        let (html, inline) = RichTextSerializer.htmlWithInline(from: draft.body)
        let outgoing = Mailer.Outgoing(
            from: EmailAddress(name: account.outgoingName, address: account.address),
            to: draft.to, cc: draft.cc, subject: draft.subject,
            html: html, plain: RichTextSerializer.plain(from: draft.body),
            inReplyTo: draft.inReplyTo, references: draft.references,
            attachments: draft.attachments.map { .init(filename: $0.filename, mimeType: $0.mimeType, data: $0.data) },
            inlineImages: inline.map { .init(cid: $0.cid, mimeType: $0.mimeType, data: $0.data) },
            messageID: mid)
        Task {
            guard let auth = try? await smtpAuth(for: account, server: server) else { return }
            let raw = await mailer.rfc822(outgoing)
            do {
                try await IMAPClient(server: server)
                    .saveToDrafts(rfc822: raw, messageID: mid, folder: account.folder(for: .drafts),
                                  username: account.username, auth: auth)
                // Our copy is on the server — retire the foreign original this
                // session was opened from, or the Drafts folder shows both.
                supersedeOrigin(of: draft)
            } catch { DebugLog.log("save-to-Drafts failed: \(error.localizedDescription)") }
        }
    }

    /// Remove the foreign draft original a compose session was opened from
    /// (see `ComposeDraft.Origin`) — server copy and already-synced maildir
    /// files. Runs after the first successful re-save under our own id, and
    /// again from `discard` (send/discard) in case that save never happened
    /// (offline minimize, send straight from the composer). Clearing `origin`
    /// first makes it idempotent.
    func supersedeOrigin(of draft: ComposeDraft) {
        guard let origin = draft.origin else { return }
        draft.origin = nil
        let account = hooks.accounts().first { $0.id == origin.accountAddress } ?? draftAccount(for: draft)
        if let account, let server = hooks.mailServer(account) {
            Task {
                guard let auth = try? await smtpAuth(for: account, server: server) else { return }
                try? await IMAPClient(server: server)
                    .deleteDraft(messageID: origin.messageID, folder: account.folder(for: .drafts),
                                 username: account.username, auth: auth)
            }
        }
        hooks.purgeLocalDraftFiles(origin.messageID)
    }

    /// Remove the draft's server copy (it was sent or discarded). No-op if never synced.
    func serverDeleteDraft(_ draft: ComposeDraft) {
        guard let account = draftAccount(for: draft), let server = hooks.mailServer(account) else { return }
        let mid = AppState.draftMessageID(for: draft)
        Task {
            guard let auth = try? await smtpAuth(for: account, server: server) else { return }
            try? await IMAPClient(server: server)
                .deleteDraft(messageID: mid, folder: account.folder(for: .drafts),
                             username: account.username, auth: auth)
        }
    }
}
