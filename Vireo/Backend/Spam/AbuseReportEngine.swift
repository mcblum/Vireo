import Foundation
import Combine

/// The abuse-report subsystem (0.0.57): the tier below unsubscribe.
///
/// When a sender's unsubscribe is dead — the signature of mail that was never a
/// real list — the remaining lever is the party that put it on the wire.
/// `SpamForensics` names them from headers; this engine builds the RFC 5965
/// report, shows it to the user, and submits it only on their explicit click.
///
/// An engine, not AppState (DESIGN.md "AppState stays spare"), owning the sheet
/// request as its own `@Published` so a report invalidates one sheet node rather
/// than every AppState observer — the shape `UnsubscribeEngine` established.
///
/// **Nothing here is automatic.** Preparing a report reads local files only; the
/// SMTP submission happens in `send`, which is reachable only from the sheet's
/// Send button. Reporting is an accusation sent from the user's own address —
/// see SECURITY.md egress row 13.
@MainActor
final class AbuseReportEngine: ObservableObject {

    /// Above this, the original goes as `text/rfc822-headers` instead of the
    /// whole message (RFC 5965 §3 permits both). Mailing a 25 MB spam to an
    /// abuse desk is antisocial, and the headers are what identifies the
    /// customer anyway.
    static let originalSizeCap = 1024 * 1024

    struct Hooks {
        var accounts: @MainActor () -> [Account]
        var mailServer: @MainActor (Account) -> MailServer?
        var smtpAuth: @MainActor (Account, MailServer) async throws -> SMTPClient.Auth
        /// The submission itself — injected so tests never open a socket.
        var submit: (_ raw: String, _ from: String, _ recipients: [String],
                     _ server: MailServer, _ username: String,
                     _ auth: SMTPClient.Auth) async throws -> Void = { raw, from, rcpt, server, user, auth in
            try await SMTPClient(server: server).submit(message: raw, from: from,
                                                        recipients: rcpt,
                                                        username: user, auth: auth)
        }
        /// Settings ▸ Subscriptions; empty = the user has no SpamCop account and
        /// the option is hidden entirely.
        var spamCopAddress: @MainActor () -> String = { "" }
        var userAgent: @MainActor () -> String = {
            let v = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0"
            return "Vireo/\(v)"
        }
        /// Deterministic seams for tests; production uses the real clock/UUID.
        var now: () -> Date = { Date() }
        var uuid: () -> String = { UUID().uuidString }
        /// Resolve a message id to its maildir file. Nil = ask the index, which
        /// is what production does; tests inject a path instead of standing up
        /// a notmuch database.
        var resolveFile: ((String) async -> String?)?
    }

    /// Everything the sheet needs. Built once by `prepareReport` so the preview
    /// the user reads is byte-identical to what `send` submits.
    struct Draft: Identifiable {
        let id = UUID()
        var messageID: String
        var account: Account
        var from: EmailAddress
        var evidence: SpamForensics.Evidence
        var contacts: [SpamForensics.Contact]
        var originalRaw: Data
        var headersOnly: Bool
        /// Nil = not configured, so the sheet hides the SpamCop row.
        var spamCopAddress: String?
        var spamCopOverBudget: Bool
        /// Earlier reports about this sender, so the sheet can say so.
        var priorReports: [AbuseReport]

        /// Contacts the sheet pre-selects: verified only. An unverified contact
        /// rests on a `DKIM-Signature` the SENDER wrote — pre-checking it would
        /// let a spammer aim Vireo's complaints at a third party.
        var defaultSelection: Set<String> {
            Set(contacts.filter { $0.trust.isPreselected }.map(\.address))
        }
        var senderAddress: String { evidence.fromAddress ?? "" }
    }

    /// The app went away mid-flight (the hook's `weak self` lapsed). Its own
    /// error so the failure reads honestly in the log instead of arriving as a
    /// generic auth failure.
    struct AppGoneError: LocalizedError {
        var errorDescription: String? { "Vireo shut down before the report could be sent." }
    }

    /// Why a report couldn't even be prepared — surfaced instead of silence.
    enum PrepareFailure: Equatable {
        case noFile, unreadable, noAccount, noContacts

        var message: String {
            switch self {
            case .noFile:
                // Distinct from `.unreadable` on purpose: sharing one string
                // meant a failure couldn't be diagnosed from what the user saw.
                return "Vireo couldn't find this message's file on disk. "
                     + "If it just arrived or just moved, try again after the next sync."
            case .unreadable:
                return "Vireo found this message's file but couldn't read it."
            case .noAccount:
                return "No account matched this message, so there's no address to report from."
            case .noContacts:
                return "Everything this message claims about itself appears to be spoofed "
                     + "or disposable — there's no one a report would actually reach."
            }
        }
    }

    @Published var pendingReport: Draft?
    @Published var prepareFailure: PrepareFailure?

    private let notmuch: any NotmuchIndexing
    private let store: AbuseReportStore
    private let hooks: Hooks

    init(notmuch: any NotmuchIndexing, store: AbuseReportStore, hooks: Hooks) {
        self.notmuch = notmuch
        self.store = store
        self.hooks = hooks
    }

    // MARK: - Reachability (the Report Spam… grey-out)

    /// Session cache: message id → "a report has somewhere real to go".
    /// Reachability is a pure function of the message's immutable bytes, so
    /// entries never invalidate within a run.
    private var reportabilityCache: [String: Bool] = [:]
    private var reportabilityInFlight: Set<String> = []

    private func ownDomains() -> Set<String> {
        Set(hooks.accounts().compactMap { SpamForensics.domain(ofAddress: $0.address) })
    }

    /// Nil = the file couldn't be read — stay optimistic rather than greying
    /// on a guess; `prepareReport` surfaces the real error if clicked.
    private func computeReportability(path: String) -> Bool? {
        guard let evidence = SpamForensics.evidence(headersAt: path) else { return nil }
        return !SpamForensics.abuseContacts(evidence, ownDomains: ownDomains()).isEmpty
    }

    /// The reader's variant — SYNCHRONOUS, because the message's file list is
    /// already in hand and a bounded header read is cheap enough for the
    /// eager-menu rebuild seam. Nil = unknown (verb stays enabled).
    func reportability(for message: ParsedMessage) -> Bool? {
        if let cached = reportabilityCache[message.id] { return cached }
        guard let path = MaildirMessage.locatableFile(message.filenames),
              let value = computeReportability(path: path) else { return nil }
        reportabilityCache[message.id] = value
        return value
    }

    /// The list row's variant — CACHE-ONLY, because a summary row has no file
    /// path in hand and notmuch is off-limits on the menu-open path (rule 2).
    /// A miss kicks a background resolve so the next open answers; meanwhile
    /// the verb stays enabled and a click on a no-path message gets
    /// `prepareReport`'s honest explanation. `prepareReport` also feeds this
    /// cache, so a click teaches the menu either way.
    func reportability(messageID: String) -> Bool? {
        if let cached = reportabilityCache[messageID] { return cached }
        guard !reportabilityInFlight.contains(messageID) else { return nil }
        reportabilityInFlight.insert(messageID)
        Task { [weak self] in
            guard let self else { return }
            if let path = await self.resolveFile(messageID: messageID, lane: .background),
               let value = self.computeReportability(path: path) {
                self.reportabilityCache[messageID] = value
            }
            self.reportabilityInFlight.remove(messageID)
        }
        return nil
    }

    // MARK: - Prepare

    /// Resolve the message, run the forensics, and open the sheet. Local reads
    /// only — no SMTP, no IMAP. Gesture-driven, so the notmuch call rides the
    /// interactive lane like every other verb's capture.
    func prepareReport(messageID: String) async {
        guard let path = await resolveFile(messageID: messageID) else {
            DebugLog.warn("abuse: no maildir file resolved for \(messageID)")
            prepareFailure = .noFile
            return
        }
        // The whole message (attachments included) plus a header parse —
        // read off main (#21).
        let read = await Task.detached(priority: .userInitiated) {
            (raw: try? Data(contentsOf: URL(fileURLWithPath: path)),
             evidence: SpamForensics.evidence(headersAt: path))
        }.value
        guard let raw = read.raw else {
            DebugLog.warn("abuse: file unreadable at \(path)")
            prepareFailure = .unreadable
            return
        }
        guard let evidence = read.evidence else {
            prepareFailure = .unreadable
            return
        }
        guard let account = account(forFile: path) else {
            DebugLog.warn("abuse: no account matched \(path)")
            prepareFailure = .noAccount
            return
        }
        let contacts = SpamForensics.abuseContacts(evidence, ownDomains: ownDomains())
        reportabilityCache[messageID] = !contacts.isEmpty   // teach the menu's grey-out
        guard !contacts.isEmpty else {
            DebugLog.log("abuse: no reachable contact for \(messageID) — all evidence spoofed/unmapped")
            prepareFailure = .noContacts
            return
        }
        let spamCop = hooks.spamCopAddress().trimmingCharacters(in: .whitespaces)
        pendingReport = Draft(
            messageID: messageID,
            account: account,
            from: EmailAddress(name: account.displayName, address: account.address),
            evidence: evidence,
            contacts: contacts,
            originalRaw: raw,
            headersOnly: raw.count > Self.originalSizeCap,
            spamCopAddress: spamCop.isEmpty ? nil : spamCop,
            spamCopOverBudget: SpamCopSubmission.exceedsBudget(raw),
            priorReports: store.reports(forSender: evidence.fromAddress ?? ""))
        DebugLog.info("abuse: prepared report for \(messageID) — "
                      + "\(contacts.count) contact(s), \(raw.count) bytes"
                      + (spamCop.isEmpty ? "" : ", SpamCop configured"))
    }

    /// The exact bytes that would be submitted to the abuse desks — the sheet
    /// shows this, so what the user reads is what goes out.
    func reportPreview(_ draft: Draft, to contacts: [SpamForensics.Contact]) -> String {
        ARFReportBuilder.build(arfInput(draft, recipients: contacts.map(\.address)))
    }

    // MARK: - Send

    struct SendResult: Equatable {
        var recipients: [String]
        var spamCopSent: Bool
        var error: String?
        var succeeded: Bool { error == nil }
    }

    /// Submit the report. Reachable only from the sheet's Send button.
    ///
    /// The abuse report and the SpamCop submission are separate messages with
    /// separate envelopes: SpamCop must not appear as a Cc on a complaint, and a
    /// failure of one must not silently swallow the other.
    @discardableResult
    func send(_ draft: Draft, to contacts: [SpamForensics.Contact],
              alsoSpamCop: Bool) async -> SendResult {
        let recipients = contacts.map(\.address)
        guard !recipients.isEmpty || (alsoSpamCop && draft.spamCopAddress != nil) else {
            return SendResult(recipients: [], spamCopSent: false, error: "Nothing selected to report to.")
        }
        guard let server = hooks.mailServer(draft.account) else {
            return finish(draft, recipients: [], spamCopSent: false,
                          error: "No mail server is configured for \(draft.account.address).")
        }
        let auth: SMTPClient.Auth
        do {
            auth = try await hooks.smtpAuth(draft.account, server)
        } catch {
            return finish(draft, recipients: [], spamCopSent: false,
                          error: "Couldn't authenticate to send: \(error.localizedDescription)")
        }

        var firstError: String?
        var sentTo: [String] = []
        if !recipients.isEmpty {
            let raw = ARFReportBuilder.build(arfInput(draft, recipients: recipients))
            do {
                try await hooks.submit(raw, draft.from.address, recipients,
                                       server, draft.account.username, auth)
                sentTo = recipients
                DebugLog.info("abuse: report sent to \(recipients.joined(separator: ", "))")
            } catch {
                firstError = "Abuse report failed: \(error.localizedDescription)"
                DebugLog.warn("abuse: report FAILED to \(recipients.joined(separator: ", ")) — "
                              + error.localizedDescription)
            }
        }

        var spamCopSent = false
        if alsoSpamCop, let address = draft.spamCopAddress {
            let raw = SpamCopSubmission.build(.init(
                to: address, from: draft.from, originalRaw: draft.originalRaw,
                date: hooks.now(), boundarySeed: hooks.uuid(),
                messageID: "\(hooks.uuid())@\(ARFReportBuilder.reportingMTA(draft.from))"))
            do {
                try await hooks.submit(raw, draft.from.address, [address],
                                       server, draft.account.username, auth)
                spamCopSent = true
                DebugLog.info("abuse: SpamCop submission sent")
            } catch {
                // Recorded even when the abuse report succeeded — a partial
                // success must not read as a clean one.
                let message = "SpamCop submission failed: \(error.localizedDescription)"
                firstError = firstError.map { "\($0); \(message)" } ?? message
                DebugLog.warn("abuse: \(message)")
            }
        }
        return finish(draft, recipients: sentTo, spamCopSent: spamCopSent, error: firstError)
    }

    /// Record the outcome. Deliberately does NOT clear `pendingReport`: the sheet
    /// is bound to it, so clearing here would tear the sheet down before it could
    /// show whether the report actually went — and a failed submission that
    /// vanishes silently is exactly the dishonesty this log exists to prevent.
    /// The sheet's Done button calls `dismiss()`.
    private func finish(_ draft: Draft, recipients: [String], spamCopSent: Bool,
                        error: String?) -> SendResult {
        store.record(AbuseReport(
            date: hooks.now(),
            reportedSender: draft.senderAddress,
            reportedSubject: draft.evidence.subject,
            recipients: recipients,
            spamCopAddress: spamCopSent ? draft.spamCopAddress : nil,
            headersOnly: draft.headersOnly,
            error: error))
        return SendResult(recipients: recipients, spamCopSent: spamCopSent, error: error)
    }

    func dismiss() { pendingReport = nil }
    func clearFailure() { prepareFailure = nil }

    // MARK: - Helpers

    private func arfInput(_ draft: Draft, recipients: [String]) -> ARFReportBuilder.Input {
        ARFReportBuilder.Input(
            to: recipients, from: draft.from, evidence: draft.evidence,
            originalRaw: draft.originalRaw, headersOnly: draft.headersOnly,
            userAgent: hooks.userAgent(), date: hooks.now(),
            boundarySeed: hooks.uuid(),
            messageID: "\(hooks.uuid())@\(ARFReportBuilder.reportingMTA(draft.from))")
    }

    /// The message's maildir file — the one that resolves to a real mailbox, so a
    /// vault hardlink can't stand in for it (`MaildirMessage.locatableFile`).
    private func resolveFile(messageID: String,
                             lane: NotmuchClient.Lane = .interactive) async -> String? {
        if let injected = hooks.resolveFile { return await injected(messageID) }
        // MUST lift notmuch's default `spam`/`deleted` exclusion. A bare `id:`
        // term is filtered for anything carrying those tags — and this feature's
        // primary surface is the SPAM FOLDER, where every message has the `spam`
        // tag, so a plain selector resolved nothing and every report died as
        // "couldn't read this message's file" (field find 2026-08-02). Same
        // selector "View Raw Source" already needed for exactly this reason.
        let selector = NotmuchClient.unexcludedSelector(forMessageID: messageID)
        let files = (try? await notmuch.files(matching: selector, limit: nil, lane: lane)) ?? []
        return MaildirMessage.locatableFile(files)
    }

    /// Which account received this — the address the report is sent FROM, since
    /// an abuse desk needs a recipient that plausibly got the mail.
    private func account(forFile path: String) -> Account? {
        guard let (maildir, _) = MaildirMessage.folderLocation(path) else {
            return hooks.accounts().first
        }
        return hooks.accounts().first { $0.maildir == maildir } ?? hooks.accounts().first
    }
}
