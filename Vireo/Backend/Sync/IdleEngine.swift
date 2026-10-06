import Foundation
import AppKit
import Network

/// IMAP IDLE (RFC 2177) — instant new mail. A doorbell, not a delivery truck:
/// one long-lived read-only IMAP session per enabled account listens on INBOX,
/// and a server push (untagged EXISTS/EXPUNGE/FETCH) only *requests a sync*
/// through the same serialized entry points the auto-sync timer uses. IDLE
/// never touches notmuch, never moves mail, and never carries message data —
/// mbsync remains the sole delivery mechanism.
///
/// Sync-trigger contract (ARCHITECTURE.md → "Rules for new features" #3:
/// "Syncs belong to: the timer, the ↻ button, the queue's drain"): this engine
/// is wired as a PEER of the timer — its hooks forward to SyncEngine, so an
/// IDLE-triggered sync rides the engine's serialized chain exactly like a
/// timer tick. The doorbell's normal payload is a SCOPED pass —
/// `SyncEngine.syncScoped` runs `mbsync <channel>:INBOX` for just the ringing
/// account (the push identifies exactly that mailbox; a full every-channel ×
/// every-folder walk was the slow part) — with promotion to ONE full refresh
/// when several accounts ring inside a single coalesce window. The auto-sync
/// timer stays exactly as configured: it remains the reconciliation net for
/// non-INBOX changes. (Future stretch, deliberately not built: IDLE
/// additional folders, or NOTIFY — RFC 5465 — for multi-mailbox push.)
///
/// Engine per DESIGN.md "AppState stays spare": hooks struct for the AppState
/// touchpoints, owns all of its state, no `@Published` anywhere — nothing
/// observes it; it only logs (DebugLog `idle:` lines) and rings the sync bell.
@MainActor
final class IdleEngine {

    /// Everything the engine needs from the app, injected so it stays
    /// AppState-free (the SyncEngine hooks pattern).
    struct Hooks {
        /// Current servers + accounts, with built-in presets (Gmail) folded in
        /// — same shape as SyncEngine's `configuration`.
        var configuration: @MainActor () -> (servers: [MailServer], accounts: [Account])
        /// Resolve IMAP credentials for an account. Passwords come from the
        /// same credential-file/Keychain path every IMAPClient caller uses;
        /// OAuth goes through the existing token machinery
        /// (OutboxEngine.smtpAuth → OAuthService), which mints a fresh access
        /// token from the stored refresh token. Called before EVERY
        /// (re)connect, so a reconnect never presents an expired (~hourly)
        /// OAuth token.
        var auth: @MainActor (Account, MailServer) async throws -> SMTPClient.Auth
        /// Request a sync scoped to ONE account's INBOX — the doorbell's
        /// normal payload. Wired to `SyncEngine.syncScoped(account:)`, which
        /// joins the SAME serialized chain the auto-sync timer uses (see the
        /// sync-trigger contract in the type doc above). Never a private
        /// mbsync/notmuch run.
        var requestScopedSync: @MainActor (Account) -> Void
        /// Request a full sync (every account, every folder) — the promotion
        /// path when many accounts ring inside one coalesce window. Wired to
        /// `SyncEngine.refresh()`, the timer's own entry point.
        var requestFullSync: @MainActor () -> Void
    }

    // MARK: - Preference (Settings ▸ Advanced)

    /// "Instant new mail (IMAP IDLE)" — @AppStorage on the settings pane
    /// (appearance-pref pattern: settings flips never route through an
    /// AppState @Published), read here at session-reconcile time.
    nonisolated static let enabledKey = "pmIdleEnabled"

    /// Default ON; a stored `false` is the explicit opt-out.
    nonisolated static func isEnabled(from defaults: UserDefaults = .standard) -> Bool {
        defaults.object(forKey: enabledKey) as? Bool ?? true
    }

    // MARK: - State

    private let hooks: Hooks
    /// Coalescing window: a burst of pushes (one message fanned into
    /// EXISTS+FETCH, or five arrivals in two seconds) = ONE sync request.
    private let debounce: TimeInterval
    /// How the coalesce window waits out `debounce`. Production sleeps; tests
    /// inject a window they close by hand, so "these rings fell in one
    /// window" never depends on how loaded the host is.
    private let coalesceWait: @MainActor (TimeInterval) async -> Void
    /// DONE + re-IDLE cadence. RFC 2177 lets servers drop an idle connection
    /// after 29 minutes; re-issuing every 25 keeps well inside that.
    private let reIdleInterval: TimeInterval
    /// account id → (connection fingerprint, session-loop task).
    private var sessions: [String: (fingerprint: String, task: Task<Void, Never>)] = [:]
    private var observers: [NSObjectProtocol] = []
    private(set) var isRunning = false

    init(hooks: Hooks, debounce: TimeInterval = 3, reIdleInterval: TimeInterval = 25 * 60,
         coalesceWait: @escaping @MainActor (TimeInterval) async -> Void = {
             try? await Task.sleep(for: .seconds($0))
         }) {
        self.hooks = hooks
        self.debounce = debounce
        self.coalesceWait = coalesceWait
        self.reIdleInterval = reIdleInterval
    }

    // MARK: - Lifecycle

    /// Launch orchestration — called from `AppState.startAutoSync()`, as a
    /// peer of the auto-sync timer. Idempotent.
    func start() {
        guard !isRunning else { return }
        // Copy of the startAutoSync test-host guard: under `xcodebuild test`
        // the full app hosts the test bundle, and `--smoke` boots the real app
        // for ~2s — neither may open live IMAP connections to the user's real
        // accounts. (The protocol tests drive IMAPIdleSession directly against
        // a scripted localhost socket; they never go through here.)
        if ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil { return }
        if SmokeTest.isActive { return }
        isRunning = true
        registerLifecycleObservers()
        ensureSessions()
    }

    /// Settings ▸ Advanced flipped the toggle. Live effect, no relaunch.
    func settingChanged() {
        guard isRunning else { return }
        if Self.isEnabled() {
            ensureSessions()
        } else {
            DebugLog.log("idle: disabled in Settings — closing connections")
            stopAllSessions()
        }
    }

    /// Config was saved — reconcile sessions against the current account list.
    /// Cheap when nothing connection-relevant changed (fingerprint diff), so
    /// it's safe to call from every `saveConfig()`.
    func accountsChanged() {
        guard isRunning else { return }
        ensureSessions()
    }

    /// Reconcile running sessions with the configured accounts: stop sessions
    /// whose account vanished or whose connection settings changed, start the
    /// missing ones. No-op for accounts already listening unchanged.
    private func ensureSessions() {
        guard Self.isEnabled() else { return }
        let (servers, accounts) = hooks.configuration()
        var desired: [String: (account: Account, server: MailServer, fingerprint: String)] = [:]
        for account in accounts {
            guard let server = servers.first(where: { $0.name == account.server }) else { continue }
            desired[account.id] = (account, server, Self.fingerprint(account: account, server: server))
        }
        for (id, session) in sessions where desired[id]?.fingerprint != session.fingerprint {
            session.task.cancel()
            sessions[id] = nil
        }
        for (id, entry) in desired where sessions[id] == nil {
            let (account, server, fingerprint) = entry
            let task = Task { [weak self] in
                guard let self else { return }
                await self.sessionLoop(account: account, server: server)
            }
            sessions[id] = (fingerprint, task)
        }
    }

    private func stopAllSessions() {
        for (_, session) in sessions { session.task.cancel() }
        sessions.removeAll()
    }

    /// The connection-relevant slice of an account's config. A change here =
    /// tear down + reconnect; anything else (display name, icon, groups)
    /// leaves the live session alone. Pure — pinned in tests.
    ///
    /// The OAuth client belongs in here. A Gmail account signing in with Google
    /// authenticates with it on EVERY reconnect (`sessionLoop` calls
    /// `hooks.auth` each pass), and `sessionLoop` captures its `server` BY
    /// VALUE when the task starts. Before 0.0.79 the client was absent from the
    /// fingerprint, so pasting one into Settings ▸ Servers ▸ Gmail left the
    /// live session reconnecting against its launch-time copy forever: the
    /// remedy the "no Google OAuth client" error names did nothing at all until
    /// the app was relaunched.
    ///
    /// The secret enters as a hash, never verbatim — a fingerprint is an
    /// equality key, and one should not become a way to leak a credential if it
    /// is ever logged. Per-process seeding is fine: fingerprints are only ever
    /// compared against live sessions inside the same run.
    nonisolated static func fingerprint(account: Account, server: MailServer) -> String {
        [account.address, account.username, account.auth.rawValue,
         server.imapHost, String(server.imapPort), server.imapTLSType ?? "IMAPS",
         server.oauthClientID ?? "",
         String((server.oauthClientSecret ?? "").hashValue)]
            .joined(separator: "|")
    }

    // MARK: - One account's session loop

    private func sessionLoop(account: Account, server: MailServer) async {
        var failures = 0
        while !Task.isCancelled {
            let connectedAt = Date()
            do {
                // Fresh credentials on every (re)connect — see Hooks.auth.
                let auth = try await hooks.auth(account, server)
                let session = IMAPIdleSession(
                    host: server.imapHost, port: UInt16(server.imapPort),
                    security: IMAPClient.security(for: server),
                    username: account.username, auth: auth,
                    label: account.address, reIdleInterval: reIdleInterval)
                try await session.run(onMailboxChange: { [weak self] in
                    Task { @MainActor [weak self] in self?.noteMailboxChanged(account) }
                })
                return   // run() only exits by throwing; belt-and-braces
            } catch is CancellationError {
                return
            } catch IMAPIdleSession.SessionError.idleUnsupported {
                // Capability gate: no IDLE advertised → stay on polling.
                // Silently — one log line, no reconnect churn, no UI.
                DebugLog.log("idle: \(account.address) server doesn't advertise IDLE — staying on polling")
                return
            } catch {
                guard !Task.isCancelled else { return }
                // A session that held for a while was healthy — restart the
                // backoff ladder instead of climbing toward the cap forever.
                failures = Date().timeIntervalSince(connectedAt) > 60 ? 1 : failures + 1
                let delay = Self.backoffDelay(attempt: failures)
                DebugLog.warn("idle: \(account.address) connection lost (\(error.localizedDescription)) — reconnecting in \(Int(delay))s")
                try? await Task.sleep(for: .seconds(delay))
            }
        }
    }

    /// Reconnect backoff: 5s, 10s, 20s, 40s, 80s, 160s, then capped at 5
    /// minutes. Pure — pinned in tests.
    nonisolated static func backoffDelay(attempt: Int) -> TimeInterval {
        let step = min(max(attempt, 1), 7)
        return min(300, 5 * pow(2, Double(step - 1)))
    }

    // MARK: - Coalescing (a burst of pushes = one batch of sync requests)

    private var coalesceTask: Task<Void, Never>?
    /// Accounts that rang during the current coalesce window (id → account —
    /// a second ring from the same account is naturally absorbed).
    private var pendingRings: [String: Account] = [:]

    /// Promote the window's rings to ONE full sync when at least this many
    /// DISTINCT accounts rang together. Rationale: each scoped pass costs an
    /// mbsync connect for its channel, run serially on the sync chain — at 3+
    /// ringing accounts (a cross-account blast: one list delivering to every
    /// address, or a post-wake catch-up burst) a single full pass that walks
    /// all channels once is both cheaper and simpler than N scoped connects
    /// trickling through the chain.
    nonisolated static let fullSyncPromotionThreshold = 3

    /// Pure decision — pinned in tests.
    nonisolated static func promoteToFullSync(ringingAccounts: Int) -> Bool {
        ringingAccounts >= fullSyncPromotionThreshold
    }

    /// An untagged EXISTS/EXPUNGE/FETCH arrived mid-IDLE on `account`'s
    /// session. The first push arms a short window; everything else inside it
    /// is collected; then the window flushes into scoped sync requests (or
    /// one promoted full sync) on the serialized chain. Internal (not
    /// private) so the debounce tests can drive it without a socket.
    func noteMailboxChanged(_ account: Account) {
        pendingRings[account.id] = account
        guard coalesceTask == nil else { return }
        DebugLog.log("idle: \(account.address) server push — sync in \(Int(debounce))s")
        coalesceTask = Task { @MainActor [weak self] in
            guard let self else { return }
            await self.coalesceWait(self.debounce)
            self.coalesceTask = nil
            guard !Task.isCancelled else { return }
            self.flushRings()
        }
    }

    /// The coalesce window closed — turn the collected rings into sync work.
    /// ARCHITECTURE.md "Rules for new features" #3: syncs belong to the timer,
    /// the ↻ button, the queue's drain — and this doorbell, a peer of the
    /// timer. Both branches below go through SyncEngine's ONE serialized
    /// chain: scoped passes queue on it serially, and the promotion path is
    /// the timer's own `refresh()`.
    private func flushRings() {
        let ringing = pendingRings
        pendingRings = [:]
        guard !ringing.isEmpty else { return }
        if Self.promoteToFullSync(ringingAccounts: ringing.count) {
            DebugLog.log("idle: \(ringing.count) accounts rang together — promoting to one full sync")
            hooks.requestFullSync()
            return
        }
        // Sorted for deterministic order (and deterministic tests).
        for account in ringing.values.sorted(by: { $0.id < $1.id }) {
            DebugLog.log("idle: \(account.address) new-mail push — scoped INBOX sync requested")
            hooks.requestScopedSync(account)
        }
    }

    // MARK: - Sleep / wake / quit

    /// Reminders survive sleep through their 60s sweep (ReminderEngine's
    /// timers simply resume on wake and catch up). A parked TCP connection
    /// has no such net — the peer may have silently dropped us — so IDLE gets
    /// explicit NSWorkspace hooks: tear down before sleep, rebuild on wake.
    /// (Mid-sleep network death is also covered by the viability handler +
    /// backoff, but the wake hook reconnects immediately instead of waiting
    /// for a read to fail.)
    private func registerLifecycleObservers() {
        let workspace = NSWorkspace.shared.notificationCenter
        observers.append(workspace.addObserver(
            forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, !self.sessions.isEmpty else { return }
                DebugLog.log("idle: system sleep — closing connections")
                self.stopAllSessions()
            }
        })
        observers.append(workspace.addObserver(
            forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, Self.isEnabled() else { return }
                DebugLog.log("idle: system wake — reconnecting")
                self.ensureSessions()
            }
        })
        // Teardown on quit: cancelling a session task cancels its NWConnection
        // (the cancellation handler inside IMAPIdleSession.run). Dropping the
        // socket without DONE/LOGOUT is legal — the server reaps the session.
        observers.append(NotificationCenter.default.addObserver(
            forName: NSApplication.willTerminateNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.stopAllSessions() }
        })
    }
}

// MARK: - One long-lived IDLE session

/// A single connect → authenticate → capability-gate → EXAMINE INBOX → IDLE
/// conversation, held open for server pushes.
///
/// Built on IMAPClient's primitives — its `Security` mapping (implicit TLS /
/// STARTTLS via the same framer / fixture-only plaintext), its connect
/// deadline contract, and `OAuthService.xoauth2` SASL assembly — but NOT on
/// IMAPClient itself: that actor is a per-operation client (open, run tagged
/// commands, cancel) whose request/response layer can't hold a session that
/// waits minutes for unsolicited data. The minimal long-lived line loop lives
/// here instead; credential RESOLUTION stays entirely with the caller
/// (IdleEngine's `auth` hook), so no auth machinery is duplicated.
actor IMAPIdleSession {

    enum SessionError: LocalizedError {
        case connectTimeout
        case connectionClosed
        case commandTimeout
        case notViable
        case rejected(String)
        case idleUnsupported
        var errorDescription: String? {
            switch self {
            case .connectTimeout: return "connect timed out"
            case .connectionClosed: return "the server closed the connection"
            case .commandTimeout: return "the server stopped responding"
            case .notViable: return "the network path went away"
            case .rejected(let line): return "the server refused: \(line.trimmingCharacters(in: .whitespaces))"
            case .idleUnsupported: return "the server doesn't support IDLE"
            }
        }
    }

    private let host: String
    private let port: UInt16
    private let security: IMAPClient.Security
    private let username: String
    private let auth: SMTPClient.Auth
    /// Account address, for `idle:` log lines only — never credentials.
    private let label: String
    private let reIdleInterval: TimeInterval
    private let connectTimeout: TimeInterval
    private let channel = LineChannel()
    private var tagSeq = 0
    private static let commandTimeout: TimeInterval = 30

    init(host: String, port: UInt16, security: IMAPClient.Security,
         username: String, auth: SMTPClient.Auth, label: String,
         reIdleInterval: TimeInterval = 25 * 60,
         connectTimeout: TimeInterval = IMAPClient.connectTimeout) {
        self.host = host
        self.port = port
        self.security = security
        self.username = username
        self.auth = auth
        self.label = label
        self.reIdleInterval = reIdleInterval
        self.connectTimeout = connectTimeout
    }

    /// Connect, authenticate, verify the IDLE capability, EXAMINE INBOX
    /// (read-only — the doorbell never modifies the mailbox), then hold the
    /// IDLE loop: server pushes → `onMailboxChange`; DONE + re-IDLE every
    /// `reIdleInterval`. Exits only by throwing — connection loss, protocol
    /// refusal, `.idleUnsupported`, or cancellation (the engine cancels the
    /// task; the handler below cancels the connection, which errors the
    /// in-flight read — the only way to interrupt an NWConnection wait).
    func run(onMailboxChange: @escaping @Sendable () -> Void) async throws {
        guard let nwPort = NWEndpoint.Port(rawValue: port) else { throw SessionError.connectionClosed }
        let connection = NWConnection(host: NWEndpoint.Host(host), port: nwPort, using: parameters)
        currentConnection = connection
        defer { connection.cancel() }
        try await withTaskCancellationHandler {
            try await establish(connection)
            startPump(connection)
            if security != .starttls {
                _ = try await nextLine()   // greeting (STARTTLS: the framer consumed it)
            }
            try await authenticate()
            try await verifyIdleCapability()
            try await examineInbox()
            try await idleLoop(onMailboxChange: onMailboxChange)
        } onCancel: {
            connection.cancel()
        }
    }

    // MARK: - Protocol phases

    private func authenticate() async throws {
        let tag = nextTag()
        switch auth {
        case .login(let password):
            try await send("\(tag) LOGIN \(Self.quote(username)) \(Self.quote(password))")
        case .xoauth2(let token):
            try await send("\(tag) AUTHENTICATE XOAUTH2 \(OAuthService.xoauth2(user: username, accessToken: token))")
        }
        while true {
            let line = try await nextLine()
            if line.hasPrefix("+") { try await send(""); continue }   // XOAUTH2 error challenge → flush
            if line.hasPrefix("\(tag) ") { try Self.requireOK(line); return }
        }
    }

    /// Capability gate, checked after auth (capabilities can differ pre- vs
    /// post-login). No IDLE → polite LOGOUT and `.idleUnsupported`, which the
    /// engine turns into "stay on polling" with no retry churn.
    private func verifyIdleCapability() async throws {
        let tag = nextTag()
        try await send("\(tag) CAPABILITY")
        var untagged: [String] = []
        while true {
            let line = try await nextLine()
            if line.hasPrefix("\(tag) ") { try Self.requireOK(line); break }
            untagged.append(line)
        }
        guard Self.advertisesIDLE(untagged) else {
            try? await send("\(nextTag()) LOGOUT")
            throw SessionError.idleUnsupported
        }
    }

    /// EXAMINE = read-only SELECT (RFC 3501 §6.3.2): observe INBOX without
    /// ever being able to affect flags. The EXISTS/RECENT lines in the
    /// response are the baseline, not news — they don't ring the bell.
    private func examineInbox() async throws {
        let tag = nextTag()
        try await send("\(tag) EXAMINE INBOX")
        while true {
            let line = try await nextLine()
            if line.hasPrefix("\(tag) ") { try Self.requireOK(line); return }
        }
    }

    private func idleLoop(onMailboxChange: @escaping @Sendable () -> Void) async throws {
        var announced = false
        while true {
            try Task.checkCancellation()
            let tag = nextTag()
            try await send("\(tag) IDLE")
            // The server accepts with a "+" continuation and starts pushing.
            while true {
                let line = try await nextLine()
                if line.hasPrefix("+") { break }
                if Self.isUntaggedMailboxChange(line) { onMailboxChange(); continue }
                if line.hasPrefix("\(tag) ") { throw SessionError.rejected(line) }   // NO/BAD
            }
            if !announced {
                announced = true
                DebugLog.log("idle: \(label) listening (INBOX)")
            }
            // The push window: anything the server volunteers rings the bell.
            let deadline = Date().addingTimeInterval(reIdleInterval)
            while true {
                let remaining = deadline.timeIntervalSinceNow
                guard remaining > 0 else { break }
                // Short slices: LineChannel.next parks one expiry task per
                // wait, so a wait must never pin a 25-minute sleeper per line.
                guard let line = try await channel.next(timeout: min(remaining, 30)) else { continue }
                if Self.isUntaggedMailboxChange(line) { onMailboxChange(); continue }
                if line.uppercased().hasPrefix("* BYE") { throw SessionError.rejected(line) }
                if line.hasPrefix("\(tag) ") { throw SessionError.rejected(line) }   // server ended IDLE
            }
            // RFC 2177: servers may drop an idle connection after 29 minutes
            // of inactivity — end and re-issue comfortably inside that.
            try await send("DONE")
            while true {
                let line = try await nextLine()
                if Self.isUntaggedMailboxChange(line) { onMailboxChange(); continue }
                if line.hasPrefix("\(tag) ") { try Self.requireOK(line); break }
            }
        }
    }

    // MARK: - Parsing (pure, pinned in tests)

    /// Does an untagged response report a mailbox change worth a sync?
    /// `* <n> EXISTS` (new mail), `* <n> EXPUNGE` (something removed),
    /// `* <n> FETCH …` (a flag change pushed mid-IDLE).
    nonisolated static func isUntaggedMailboxChange(_ line: String) -> Bool {
        let parts = line.split(separator: " ")
        guard parts.count >= 3, parts[0] == "*", Int(parts[1]) != nil else { return false }
        let kind = parts[2].uppercased()
        return kind == "EXISTS" || kind == "EXPUNGE" || kind == "FETCH"
    }

    /// Does a CAPABILITY response advertise IDLE (RFC 2177)? Exact-token
    /// match on `* CAPABILITY …` lines, so IDLETEST/UNIDLE never count.
    nonisolated static func advertisesIDLE(_ untaggedLines: [String]) -> Bool {
        untaggedLines.contains { line in
            let up = line.uppercased()
            guard up.hasPrefix("* CAPABILITY") else { return false }
            return up.split(separator: " ").contains("IDLE")
        }
    }

    // MARK: - Plumbing

    private var parameters: NWParameters {
        switch security {
        case .implicitTLS: return .tls
        case .starttls: return StartTLS.imapParameters()   // same framer as IMAPClient
        case .plaintext: return .tcp                       // scripted-socket protocol tests only
        }
    }

    /// Run `start` inside the STARTTLS establishment slot when applicable —
    /// the framer reads the server name to validate from there and FAILS
    /// CLOSED on an empty slot (see `StartTLS.beginEstablishment`; the framer
    /// must never pin SNI/validation to `framer.remote`, the resolved IP).
    /// Balanced on every exit path — success, error, and cancellation (a
    /// cancelled connection resolves `start` through its `.cancelled` state,
    /// which lands in the catch): the gate is a FIFO; an unbalanced path
    /// would wedge every later STARTTLS establishment. Same shape as
    /// IMAPClient.establish / SMTPClient.establish.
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

    /// Same establishment contract as IMAPClient.start: a hard deadline (an
    /// unreachable host parks NWConnection in `.waiting` forever), and a
    /// STARTTLS negotiation refusal fails immediately with the honest cause.
    private func start(_ connection: NWConnection) async throws {
        let host = self.host, timeout = self.connectTimeout, security = self.security
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            let queue = DispatchQueue(label: "imap.idle.connect")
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
                        finish(.failure(security == .starttls && StartTLS.isNegotiationFailure(error)
                                        ? IMAPClient.IMAPError.starttlsUnavailable(host) : error))
                    case .cancelled: finish(.failure(SessionError.connectionClosed))
                    case .waiting(let error):
                        if security == .starttls && StartTLS.isNegotiationFailure(error) {
                            connection.cancel()
                            finish(.failure(IMAPClient.IMAPError.starttlsUnavailable(host)))
                        } else if security == .starttls && StartTLS.isTLSFailure(error) {
                            // A rejected certificate is deterministic —
                            // surface the TLS error, never a generic timeout
                            // (the 2026-07 iCloud field failure; mirrors
                            // IMAPClient.start).
                            connection.cancel()
                            finish(.failure(error))
                        }
                        // Other .waiting causes retry until the deadline.
                    default: break
                    }
                }
            }
            queue.asyncAfter(deadline: .now() + timeout) {
                guard !resumed else { return }
                connection.cancel()
                finish(.failure(SessionError.connectTimeout))
            }
            connection.start(queue: queue)
        }
    }

    /// Post-establish plumbing: route later connection failures into the
    /// channel (so a parked read throws instead of hanging), surface path
    /// viability loss (Wi-Fi off/VPN flip may never error a quiet TCP read),
    /// and arm the receive pump.
    private func startPump(_ connection: NWConnection) {
        let channel = self.channel
        connection.stateUpdateHandler = { state in
            switch state {
            case .failed(let error): channel.finish(error)
            case .cancelled: channel.finish(SessionError.connectionClosed)
            default: break
            }
        }
        connection.viabilityUpdateHandler = { viable in
            if !viable { channel.finish(SessionError.notViable) }
        }
        Self.receiveNext(connection, into: channel)
    }

    /// Exactly one receive in flight, re-armed from its own completion, so
    /// every byte lands in the channel in order (an abandoned receive would
    /// drop whatever it had already read).
    private static func receiveNext(_ connection: NWConnection, into channel: LineChannel) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { data, _, isComplete, error in
            if let data, !data.isEmpty { channel.receive(data) }
            if let error { channel.finish(error); return }
            if isComplete { channel.finish(SessionError.connectionClosed); return }
            receiveNext(connection, into: channel)
        }
    }

    private var currentConnection: NWConnection?

    private func nextTag() -> String { tagSeq += 1; return "i\(tagSeq)" }

    /// One line during a command exchange. A server that goes silent
    /// mid-command is a dead session — distinct from the IDLE window, which
    /// legitimately stays quiet for the whole re-IDLE interval.
    private func nextLine() async throws -> String {
        guard let line = try await channel.next(timeout: Self.commandTimeout) else {
            throw SessionError.commandTimeout
        }
        return line
    }

    private func send(_ line: String) async throws {
        guard let conn = currentConnection else { throw SessionError.connectionClosed }
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            conn.send(content: Data((line + "\r\n").utf8), completion: .contentProcessed { error in
                if let error { cont.resume(throwing: error) } else { cont.resume() }
            })
        }
    }

    private nonisolated static func requireOK(_ line: String) throws {
        let parts = line.split(separator: " ", maxSplits: 2)
        guard parts.count >= 2, parts[1].uppercased() == "OK" else { throw SessionError.rejected(line) }
    }

    private nonisolated static func quote(_ s: String) -> String {
        "\"" + s.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") + "\""
    }
}

// MARK: - Line channel

/// The buffer between the connection's receive pump and the session's
/// protocol loop, with deadline-aware waits. NWConnection can't offer an
/// interruptible read — an abandoned `receive` drops bytes — so the pump
/// keeps exactly one receive in flight and the *waits* park here instead,
/// where a timeout can resolve them with nil. Lock-based (not an actor):
/// `receive`/`finish` run on the connection's serial queue and must resume a
/// parked continuation synchronously, in arrival order.
private final class LineChannel: @unchecked Sendable {
    private let lock = NSLock()
    private var buffer = Data()
    private var lines: [String] = []
    private var terminal: Error?
    private var waiter: (id: UUID, continuation: CheckedContinuation<String?, Error>)?

    /// Raw bytes from the wire → complete CRLF lines, waking a parked `next`.
    func receive(_ data: Data) {
        lock.lock()
        buffer.append(data)
        while let r = buffer.firstRange(of: Data("\r\n".utf8)) {
            lines.append(String(decoding: buffer[buffer.startIndex..<r.lowerBound], as: UTF8.self))
            buffer.removeSubrange(buffer.startIndex..<r.upperBound)
        }
        var resume: (CheckedContinuation<String?, Error>, String)?
        if let w = waiter, !lines.isEmpty {
            resume = (w.continuation, lines.removeFirst())
            waiter = nil
        }
        lock.unlock()
        if let (continuation, line) = resume { continuation.resume(returning: line) }
    }

    /// The connection died — every current and future wait throws.
    func finish(_ error: Error) {
        lock.lock()
        if terminal == nil { terminal = error }
        let final = terminal!
        let w = waiter
        waiter = nil
        lock.unlock()
        w?.continuation.resume(throwing: final)
    }

    /// The next complete line, or nil if `timeout` elapses first. At most one
    /// caller waits at a time (the session's protocol loop is sequential).
    /// The expiry task is harmless when the line wins: `expire` no-ops unless
    /// this exact wait is still parked.
    func next(timeout: TimeInterval) async throws -> String? {
        try await withCheckedThrowingContinuation { continuation in
            lock.lock()
            if !lines.isEmpty {
                let line = lines.removeFirst()
                lock.unlock()
                continuation.resume(returning: line)
                return
            }
            if let terminal {
                lock.unlock()
                continuation.resume(throwing: terminal)
                return
            }
            let id = UUID()
            waiter = (id, continuation)
            lock.unlock()
            Task { [weak self] in
                try? await Task.sleep(for: .seconds(timeout))
                self?.expire(id)
            }
        }
    }

    private func expire(_ id: UUID) {
        lock.lock()
        guard let w = waiter, w.id == id else { lock.unlock(); return }
        waiter = nil
        lock.unlock()
        w.continuation.resume(returning: nil)
    }
}
