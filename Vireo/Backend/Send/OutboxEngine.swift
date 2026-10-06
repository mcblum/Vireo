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
            // Since 0.0.78 this is an expected state, not a defect: public
            // builds embed no Google client, so an upgrading Gmail account
            // lands here until the user supplies one. Say what to do.
            case .noOAuthClient(let s):
                return "\(s) has no Google OAuth client. Add your client ID and secret in Settings ▸ Servers ▸ \(s), or switch this account to an app password."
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
        /// The lane names the caller: user-gesture paths ride interactive, the
        /// post-sync reconcile rides background (ARCHITECTURE.md rule 1).
        var purgeLocalDraftFiles: @MainActor (_ messageID: String, _ lane: NotmuchClient.Lane) -> Void
        /// The local maildir files a message-id still resolves to — the
        /// reconcile's "did the ghost sync back down?" probe (background lane).
        var localDraftFiles: @MainActor (_ messageID: String) async -> [String]
    }

    private let mailer: Mailer
    private let oauth: OAuthService
    private let hooks: Hooks
    /// Shared with AppState (which writes tombstones on discard); this engine
    /// guards saves against them and runs the post-sync reconcile.
    private let tombstones: DraftTombstones

    init(mailer: Mailer, oauth: OAuthService, tombstones: DraftTombstones, hooks: Hooks) {
        self.mailer = mailer
        self.oauth = oauth
        self.tombstones = tombstones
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
            // main-actor I/O: a few-byte file, read once per account per session (cached below).
            if let pw = (try? String(contentsOf: url, encoding: .utf8))?
                .trimmingCharacters(in: .whitespacesAndNewlines), !pw.isEmpty {
                passwordCache[account.username] = pw
                return .login(password: pw)
            }
            guard let pw = try Keychain.get(account: account.username, service: account.keychainService),
                  !pw.isEmpty else { throw AuthError.noCredential(account.username) }
            // main-actor I/O: first-run bootstrap of a few-byte file, once per account.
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
    ///
    /// Runs before every sync, so its file work (mkdir/chmod, stats, writes)
    /// happens off the main actor (#21).
    func prepareCredentialFiles(accounts: [Account], servers: [MailServer]) async throws {
        let dir = BundledTools.supportDirectory.appendingPathComponent("tokens", isDirectory: true)
        await Task.detached(priority: .utility) {
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true,
                                                     attributes: [.posixPermissions: 0o700])
            try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dir.path)   // lock an already-existing dir too
        }.value
        for account in accounts {
            let url = MbsyncConfig.tokenURL(for: account)
            switch account.auth {
            case .oauth:
                guard let server = servers.first(where: { $0.name == account.server }),
                      let creds = oauthClient(for: server) else { continue }
                let token = try await oauth.accessToken(email: account.address, clientID: creds.id, clientSecret: creds.secret)
                try await Task.detached(priority: .utility) { try Self.writeCredentialFile(token, to: url) }.value
            case .password:
                // The file persists between syncs (refreshed in saveAccount on a password
                // change), so we touch the Keychain only to CREATE a missing one. After
                // that mbsync reads the file — never the Keychain — so syncs stop prompting.
                // Read off the main actor so the one-time create can't freeze the UI.
                let exists = await Task.detached(priority: .utility) {
                    FileManager.default.fileExists(atPath: url.path)
                }.value
                guard !exists else { continue }
                let acct = account.username, svc = account.keychainService
                let pw = await Task.detached(priority: .utility) {
                    (try? Keychain.get(account: acct, service: svc)) ?? nil
                }.value
                guard let pw, !pw.isEmpty else { continue }   // missing password → that account's sync error
                try await Task.detached(priority: .utility) { try Self.writeCredentialFile(pw, to: url) }.value
            }
        }
    }

    /// Write a credential file atomically, then lock it to owner-only (0600).
    nonisolated static func writeCredentialFile(_ contents: String, to url: URL) throws {
        try contents.write(to: url, atomically: true, encoding: .utf8)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }

    // MARK: - Send

    func sendMessage(_ outgoing: Mailer.Outgoing, account: Account) async throws {
        guard let server = hooks.mailServer(account) else { throw AuthError.noServer }
        let auth = try await smtpAuth(for: account, server: server)
        let raw = try await mailer.send(outgoing, server: server,
                                        username: account.username, auth: auth)
        // OPTIMISTIC local copy first: the reply shows in the open conversation
        // NOW, not after the next sync round-trips the server's Sent copy.
        let wroteLocalCopy = await appendToLocalSent(raw: raw, account: account)
        // Exactly ONE carrier puts the copy in the server's Sent folder (see
        // sentCopyPlan). Best-effort: the mail is already sent; a save failure
        // only logs.
        guard Self.sentCopyPlan(serverAutoSavesSent: Self.serverAutoSavesSent(server),
                                wroteLocalCopy: wroteLocalCopy) == .appendOverIMAP else { return }
        do {
            try await IMAPClient(server: server)
                .saveToSent(rfc822: raw, folder: account.folder(for: .sent),
                            username: account.username, auth: auth)
        } catch {
            DebugLog.log("save-to-Sent failed: \(error.localizedDescription)")
        }
    }

    /// Who carries a just-sent message into the server's Sent folder. Pure
    /// decision seam for tests.
    enum SentCopyPlan: Equatable {
        /// The server stored it on SMTP submit (Gmail).
        case serverKeepsIt
        /// The optimistic local Sent file rides the next sync up.
        case syncPushesLocalCopy
        /// Nothing local to push — APPEND it ourselves.
        case appendOverIMAP
    }

    /// The mbsync channel is `Sync Pull Push New …` (MbsyncConfig, since
    /// 0.0.74), so a file written into the local Sent maildir IS uploaded on
    /// the next sync. Appending the same bytes over IMAP as well stored every
    /// non-Gmail send twice on the server — one copy with mbsync's X-TUID,
    /// one without (2026-10-04). The APPEND is now only the fallback for a
    /// send that left nothing local for sync to push.
    nonisolated static func sentCopyPlan(serverAutoSavesSent: Bool, wroteLocalCopy: Bool) -> SentCopyPlan {
        if serverAutoSavesSent { return .serverKeepsIt }
        return wroteLocalCopy ? .syncPushesLocalCopy : .appendOverIMAP
    }

    /// Write the just-sent RFC822 into the account's LOCAL Sent maildir and
    /// index it, so the open conversation/thread updates immediately (the
    /// reply used to appear only after a full sync pulled the server's Sent
    /// copy back down). Returns whether the file was written. Best-effort:
    /// a failure just means the reply shows up after the next sync instead.
    @discardableResult
    func appendToLocalSent(raw: String, account: Account) async -> Bool {
        let maildir = account.maildir, sentOverride = account.folder(for: .sent)
        let root = MbsyncConfig.maildirRoot
        // The folder scan walks the account's maildir, so it and the write run
        // off main (#21).
        let wrote = await Task.detached(priority: .userInitiated) {
            Self.writeLocalSentCopy(raw: raw, accountMaildir: maildir, sentOverride: sentOverride,
                                    maildirRoot: root)
        }.value
        guard wrote else { return false }
        // Index + hygiene retag + cache clear + list bump — the same pass new
        // mail takes, so the reader and thread pick the reply up right away.
        await hooks.indexNewMail()
        return true
    }

    /// The file half of `appendToLocalSent`. Never on main.
    nonisolated static func writeLocalSentCopy(raw: String, accountMaildir: String, sentOverride: String?,
                                               maildirRoot: String) -> Bool {
        let folders = FolderScanner.folders(accountMaildir: accountMaildir)
        let sent = sentOverride
            .flatMap { override in folders.first { $0.relativePath == override } }
            ?? folders.first { $0.common == .sent }
        guard let sent else { return false }   // no local Sent folder yet (fresh account)
        let dir = "\(maildirRoot)/\(sent.notmuchPath)/cur"
        guard FileManager.default.fileExists(atPath: dir) else { return false }
        // Maildir name: unique, already-read (:2,S). No ,U= — the channel's
        // `Push New` uploads the file on the next sync and stamps the UID.
        let name = "\(Int(Date().timeIntervalSince1970)).vireo\(UUID().uuidString.prefix(8)).local:2,S"
        guard let data = raw.data(using: .utf8) else { return false }
        do { try data.write(to: URL(fileURLWithPath: "\(dir)/\(name)")) }
        catch { DebugLog.log("local sent append failed: \(error.localizedDescription)"); return false }
        return true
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

    /// One serialized chain of server ops per draft id. Two unordered
    /// fire-and-forget Tasks let a discard's DELETE overtake the minimize's
    /// in-flight APPEND — the late APPEND then re-created the draft the user
    /// had just discarded, and the next sync showed it as a ghost thread item
    /// (field bug 2026-08-07). Save and delete for the SAME draft now run in
    /// issue order; ops on different drafts stay concurrent.
    private var draftOpChains: [UUID: Task<Void, Never>] = [:]

    private func chainDraftOp(for id: UUID, _ op: @escaping @MainActor () async -> Void) {
        let previous = draftOpChains[id]
        let task = Task { @MainActor in
            await previous?.value
            await op()
        }
        draftOpChains[id] = task
        Task { @MainActor [weak self] in
            await task.value
            if self?.draftOpChains[id] == task { self?.draftOpChains[id] = nil }
        }
    }

    /// Push (or replace) the draft on the account's server Drafts folder. Best-effort and
    /// off the send path — drafts already autosave locally; this adds cross-client sync.
    func serverSaveDraft(_ draft: ComposeDraft) {
        guard !draft.isEmpty, let account = draftAccount(for: draft),
              let server = hooks.mailServer(account) else { return }
        let mid = AppState.draftMessageID(for: draft)
        guard !tombstones.contains(mid) else { return }   // discarded — never resurrect it
        let (html, plain, inline) = OutgoingContent.assemble(from: draft)
        let outgoing = Mailer.Outgoing(
            // The server copy carries the chosen send-as identity too, so a
            // draft resumed on another client (or via DraftOpener) keeps it.
            from: account.outgoingFrom(as: draft.fromIdentity),
            to: draft.to, cc: draft.cc, subject: draft.subject,
            html: html, plain: plain,
            inReplyTo: draft.inReplyTo, references: draft.references,
            attachments: draft.attachments.map { .init(filename: $0.filename, mimeType: $0.mimeType, data: $0.data) },
            inlineImages: inline,
            messageID: mid)
        chainDraftOp(for: draft.id) { [weak self] in
            guard let self else { return }
            // Re-check at execution: a discard may have queued behind this
            // save's enqueue — the APPEND must lose to it.
            guard !self.tombstones.contains(mid) else { return }
            guard let auth = try? await self.smtpAuth(for: account, server: server) else { return }
            let raw = await self.mailer.rfc822(outgoing)
            do {
                try await IMAPClient(server: server)
                    .saveToDrafts(rfc822: raw, messageID: mid, folder: account.folder(for: .drafts),
                                  username: account.username, auth: auth)
                // Our copy is on the server — retire the foreign original this
                // session was opened from, or the Drafts folder shows both.
                // Background lane: this is the save's async completion, not a
                // user gesture.
                self.supersedeOrigin(of: draft, lane: .background)
            } catch { DebugLog.log("save-to-Drafts failed: \(error.localizedDescription)") }
        }
    }

    /// Remove the foreign draft original a compose session was opened from
    /// (see `ComposeDraft.Origin`) — server copy and already-synced maildir
    /// files. Runs after the first successful re-save under our own id, and
    /// again from `discard` (send/discard) in case that save never happened
    /// (offline minimize, send straight from the composer). Clearing `origin`
    /// first makes it idempotent. Tombstoned first: if the server delete
    /// fails (unreachable server), the reconcile finishes the job.
    func supersedeOrigin(of draft: ComposeDraft, lane: NotmuchClient.Lane = .interactive) {
        guard let origin = draft.origin else { return }
        draft.origin = nil
        let account = hooks.accounts().first { $0.id == origin.accountAddress } ?? draftAccount(for: draft)
        tombstones.add(messageID: origin.messageID,
                       accountAddress: origin.accountAddress ?? account?.id)
        if let account, let server = hooks.mailServer(account) {
            Task {
                do {
                    let auth = try await smtpAuth(for: account, server: server)
                    try await IMAPClient(server: server)
                        .deleteDraft(messageID: origin.messageID, folder: account.folder(for: .drafts),
                                     username: account.username, auth: auth)
                } catch {
                    DebugLog.log("drafts: origin delete failed (\(origin.messageID)) — reconcile will retry: \(error.localizedDescription)")
                }
            }
        }
        hooks.purgeLocalDraftFiles(origin.messageID, lane)
    }

    /// Remove the draft's server copy (it was sent or discarded). No-op if never
    /// synced. Chained behind any in-flight save of the same draft, and never
    /// silent: the caller already tombstoned the id, so a failure here just
    /// means the post-sync reconcile finishes the job.
    func serverDeleteDraft(_ draft: ComposeDraft) {
        guard let account = draftAccount(for: draft), let server = hooks.mailServer(account) else { return }
        let mid = AppState.draftMessageID(for: draft)
        chainDraftOp(for: draft.id) { [weak self] in
            guard let self else { return }
            do {
                let auth = try await self.smtpAuth(for: account, server: server)
                try await IMAPClient(server: server)
                    .deleteDraft(messageID: mid, folder: account.folder(for: .drafts),
                                 username: account.username, auth: auth)
            } catch {
                DebugLog.log("drafts: server delete failed (\(mid)) — reconcile will retry: \(error.localizedDescription)")
            }
        }
    }

    // MARK: - Discarded-draft reconcile (post-sync, the ghost killer)

    /// Finish owed draft deletions the server never heard about — the drafts
    /// peer of `reconcileSpamRouting` and friends. For every tombstone: if the
    /// just-completed sync pulled the dead draft back down, purge it again
    /// (background lane — no user gesture here), then retry the server
    /// delete. The tombstone falls only after a CLEAN pass — the server heard
    /// the delete AND no local copy existed when the pass began — so a ghost
    /// can't slip through between a purge and the delete landing.
    func reconcileDiscardedDrafts() async {
        let entries = tombstones.all()
        guard !entries.isEmpty else { return }
        for entry in entries {
            let files = await hooks.localDraftFiles(entry.messageID)
            if !files.isEmpty {
                DebugLog.log("drafts: tombstoned draft resurfaced locally (\(entry.messageID)) — purging \(files.count) file(s)")
                hooks.purgeLocalDraftFiles(entry.messageID, .background)
            }
            guard let account = hooks.accounts().first(where: { $0.id == entry.accountAddress })
                    ?? hooks.sendingAccount(),
                  let server = hooks.mailServer(account) else {
                // No account left to delete from (removed account) — the
                // tombstone has nothing further to do.
                tombstones.remove(messageID: entry.messageID)
                continue
            }
            do {
                let auth = try await smtpAuth(for: account, server: server)
                try await IMAPClient(server: server)
                    .deleteDraft(messageID: entry.messageID, folder: account.folder(for: .drafts),
                                 username: account.username, auth: auth)
                if files.isEmpty { tombstones.remove(messageID: entry.messageID) }
            } catch {
                DebugLog.log("drafts: tombstone delete retry failed (\(entry.messageID)): \(error.localizedDescription)")
            }
        }
    }
}
