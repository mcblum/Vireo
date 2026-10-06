import XCTest
@testable import Vireo

/// The abuse-report orchestrator (0.0.57). Every submission is captured by an
/// injected hook — nothing in this file opens a socket.
///
/// The rules being defended: the sheet pre-selects only verified contacts, a
/// partial failure never reads as success, and preparing a report never sends
/// anything.
@MainActor
final class AbuseReportEngineTests: XCTestCase {

    private var tempSupport: URL!
    private var tempMail: URL!

    /// Every submission the engine attempted, in order.
    private final class Submissions {
        struct Sent { var raw: String; var from: String; var recipients: [String] }
        var sent: [Sent] = []
        var failOn: (([String]) -> Bool)?
    }
    private var submissions: Submissions!

    override func setUp() {
        super.setUp()
        let id = UUID().uuidString
        let resolvedTmp: String = {
            guard let real = realpath(NSTemporaryDirectory(), nil) else { return NSTemporaryDirectory() }
            defer { free(real) }
            return String(cString: real)
        }()
        tempSupport = URL(fileURLWithPath: resolvedTmp, isDirectory: true)
            .appendingPathComponent("vireo-abuse-\(id)", isDirectory: true)
        tempMail = tempSupport.appendingPathComponent("Mail", isDirectory: true)
        try? FileManager.default.createDirectory(at: tempMail, withIntermediateDirectories: true)
        BundledTools.supportDirectoryOverride = tempSupport
        MbsyncConfig.maildirRootOverride = tempMail.path
        submissions = Submissions()
    }

    override func tearDown() {
        BundledTools.supportDirectoryOverride = nil
        MbsyncConfig.maildirRootOverride = nil
        if let tempSupport { try? FileManager.default.removeItem(at: tempSupport) }
        super.tearDown()
    }

    // MARK: - Fixtures

    private var account: Account {
        Account(displayName: "Matt", address: "matt@mattblum.com", username: "matt",
                server: "S", maildir: "acct", keychainService: "T", authMethod: .password)
    }

    private static let gutterSpam = """
    Authentication-Results: mx.mattblum.com; dkim=pass header.d=sendgrid.net
    DKIM-Signature: v=1; d=sendgrid.net; s=s1
    Return-Path: <bounce-9@em1.gutterbros.example>
    Received: from x.example; Sat, 2 Aug 2026 10:00:00 -0500
    From: Gutter Bros <sales@gutterbros.example>
    Subject: Your gutters need us
    Message-ID: <gutters-1@gutterbros.example>

    Buy gutters.
    """

    @discardableResult
    private func writeSpam(_ raw: String = gutterSpam, folder: String = "INBOX") throws -> String {
        let dir = tempMail.appendingPathComponent("acct/\(folder)/cur", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let path = dir.appendingPathComponent(MaildirMessage.uniqueFilename()).path
        try raw.write(toFile: path, atomically: true, encoding: .utf8)
        return path
    }

    private func makeEngine(filePath: String?, spamCop: String = "",
                            store: AbuseReportStore? = nil) -> (AbuseReportEngine, AbuseReportStore) {
        let reportStore = store ?? AbuseReportStore()
        let captured = submissions!
        let engine = AbuseReportEngine(
            notmuch: FakeNotmuchIndex(),
            store: reportStore,
            hooks: .init(
                accounts: { [account] in [account] },
                mailServer: { _ in MailServer(name: "S", imapHost: "imap.example", imapPort: 993,
                                              smtpHost: "smtp.example", smtpPort: 587) },
                smtpAuth: { _, _ in .login(password: "x") },
                submit: { raw, from, recipients, _, _, _ in
                    if captured.failOn?(recipients) == true {
                        throw NSError(domain: "smtp", code: 550,
                                      userInfo: [NSLocalizedDescriptionKey: "550 rejected"])
                    }
                    captured.sent.append(.init(raw: raw, from: from, recipients: recipients))
                },
                spamCopAddress: { spamCop },
                userAgent: { "Vireo/0.0.57" },
                now: { Date(timeIntervalSince1970: 1_785_000_000) },
                uuid: { "SEED" },
                resolveFile: { _ in filePath }))
        return (engine, reportStore)
    }

    // MARK: - Prepare

    func test_prepare_resolvesContactsAndOpensTheSheet() async throws {
        let (engine, _) = makeEngine(filePath: try writeSpam())
        await engine.prepareReport(messageID: "gutters-1@gutterbros.example")

        let draft = try XCTUnwrap(engine.pendingReport)
        XCTAssertEqual(draft.from.address, "matt@mattblum.com")
        XCTAssertEqual(draft.evidence.espName, "SendGrid")
        XCTAssertEqual(draft.contacts.map(\.address), ["abuse@sendgrid.com"],
                       "the verified signer resolves to its provider's desk; the "
                       + "unverified Return-Path domain is not offered at all")
        XCTAssertNil(draft.spamCopAddress, "unset SpamCop hides the option")
        XCTAssertTrue(submissions.sent.isEmpty, "preparing must never send")
    }

    func test_prepare_preSelectsOnlyVerifiedContacts() async throws {
        let (engine, _) = makeEngine(filePath: try writeSpam())
        await engine.prepareReport(messageID: "gutters-1@gutterbros.example")
        let draft = try XCTUnwrap(engine.pendingReport)

        XCTAssertEqual(draft.defaultSelection, ["abuse@sendgrid.com"],
                       "an unverified contact rests on a header the SENDER wrote — "
                       + "pre-checking it would let a spammer aim our complaints")
    }

    func test_prepare_reportsWhyItCouldNotPrepare() async {
        let (noFile, _) = makeEngine(filePath: nil)
        await noFile.prepareReport(messageID: "x@y")
        XCTAssertEqual(noFile.prepareFailure, .noFile)
        XCTAssertNil(noFile.pendingReport)

        // Headers naming nobody: no DKIM, no Return-Path.
        let path = try? writeSpam("From: <a@b.example>\nSubject: Hi\n\nbody")
        let (noContacts, _) = makeEngine(filePath: path)
        await noContacts.prepareReport(messageID: "x@y")
        XCTAssertEqual(noContacts.prepareFailure, .noContacts,
                       "silence would leave the user wondering if it worked")
    }

    func test_reportability_isCachedByPrepare_forTheMenuGreyOut() async throws {
        // The list row's grey-out reads a cache; a click that finds no path
        // must TEACH that cache so the next menu open greys instead of
        // re-offering a dead end.
        let path = try writeSpam("From: <a@b.example>\nSubject: Hi\n\nbody")
        let (engine, _) = makeEngine(filePath: path)
        await engine.prepareReport(messageID: "x@y")
        XCTAssertEqual(engine.prepareFailure, .noContacts)
        XCTAssertEqual(engine.reportability(messageID: "x@y"), false,
                       "cache hit — no background resolve, no notmuch")

        // And the reachable fixture caches true.
        let (reachable, _) = makeEngine(filePath: try writeSpam())
        await reachable.prepareReport(messageID: "gutters-1@gutterbros.example")
        XCTAssertEqual(reachable.reportability(messageID: "gutters-1@gutterbros.example"), true)
    }

    func test_prepare_flagsAnOversizeOriginalForHeadersOnly() async throws {
        let big = Self.gutterSpam + "\n" + String(repeating: "x", count: AbuseReportEngine.originalSizeCap)
        let (engine, _) = makeEngine(filePath: try writeSpam(big))
        await engine.prepareReport(messageID: "gutters-1@gutterbros.example")

        let draft = try XCTUnwrap(engine.pendingReport)
        XCTAssertTrue(draft.headersOnly, "mailing a huge spam to abuse@ is antisocial")
        XCTAssertTrue(draft.spamCopOverBudget)
    }

    func test_prepare_surfacesPriorReportsForTheSender() async throws {
        let store = AbuseReportStore()
        store.record(AbuseReport(date: Date(), reportedSender: "sales@gutterbros.example",
                                 reportedSubject: "Earlier", recipients: ["abuse@sendgrid.com"]))
        let (engine, _) = makeEngine(filePath: try writeSpam(), store: store)
        await engine.prepareReport(messageID: "gutters-1@gutterbros.example")

        XCTAssertEqual(engine.pendingReport?.priorReports.count, 1)
    }

    // MARK: - Preview fidelity

    func test_previewIsWhatGetsSent() async throws {
        let (engine, _) = makeEngine(filePath: try writeSpam())
        await engine.prepareReport(messageID: "gutters-1@gutterbros.example")
        let draft = try XCTUnwrap(engine.pendingReport)
        let verified = draft.contacts.filter(\.isVerified)

        let preview = engine.reportPreview(draft, to: verified)
        await engine.send(draft, to: verified, alsoSpamCop: false)

        XCTAssertEqual(submissions.sent.first?.raw, preview,
                       "the sheet shows the bytes; the bytes are what leaves")
    }

    // MARK: - Send

    func test_send_submitsOnlyTheSelectedContacts() async throws {
        let (engine, store) = makeEngine(filePath: try writeSpam())
        await engine.prepareReport(messageID: "gutters-1@gutterbros.example")
        let draft = try XCTUnwrap(engine.pendingReport)

        let result = await engine.send(draft, to: draft.contacts.filter(\.isVerified),
                                       alsoSpamCop: false)

        XCTAssertTrue(result.succeeded)
        XCTAssertEqual(submissions.sent.count, 1)
        XCTAssertEqual(submissions.sent[0].recipients, ["abuse@sendgrid.com"])
        XCTAssertEqual(submissions.sent[0].from, "matt@mattblum.com")
        XCTAssertTrue(submissions.sent[0].raw.contains("Feedback-Type: abuse"))
        XCTAssertEqual(store.all.first?.recipients, ["abuse@sendgrid.com"])
        XCTAssertNotNil(engine.pendingReport,
                        "the sheet stays up to show the outcome — tearing it down here "
                        + "would hide a failure; the sheet's Done button dismisses")
    }

    func test_send_spamCopIsASeparateMessage() async throws {
        let (engine, store) = makeEngine(filePath: try writeSpam(),
                                         spamCop: "submit.abc@spam.spamcop.net")
        await engine.prepareReport(messageID: "gutters-1@gutterbros.example")
        let draft = try XCTUnwrap(engine.pendingReport)
        XCTAssertEqual(draft.spamCopAddress, "submit.abc@spam.spamcop.net")

        let result = await engine.send(draft, to: draft.contacts.filter(\.isVerified),
                                       alsoSpamCop: true)

        XCTAssertTrue(result.spamCopSent)
        XCTAssertEqual(submissions.sent.count, 2, "two envelopes, never a Cc")
        XCTAssertEqual(submissions.sent[1].recipients, ["submit.abc@spam.spamcop.net"])
        XCTAssertFalse(submissions.sent[0].recipients.contains("submit.abc@spam.spamcop.net"),
                       "SpamCop must not appear on the complaint's envelope")
        XCTAssertEqual(store.all.first?.spamCopAddress, "submit.abc@spam.spamcop.net")
    }

    func test_send_recordsFailureHonestly() async throws {
        submissions.failOn = { _ in true }
        let (engine, store) = makeEngine(filePath: try writeSpam())
        await engine.prepareReport(messageID: "gutters-1@gutterbros.example")
        let draft = try XCTUnwrap(engine.pendingReport)

        let result = await engine.send(draft, to: draft.contacts, alsoSpamCop: false)

        XCTAssertFalse(result.succeeded)
        XCTAssertTrue(result.recipients.isEmpty, "nothing was delivered, so nothing is claimed")
        let logged = try XCTUnwrap(store.all.first)
        XCTAssertFalse(logged.succeeded)
        XCTAssertTrue(logged.recipients.isEmpty)
        XCTAssertTrue(logged.error?.contains("550 rejected") == true, logged.error ?? "nil")
    }

    func test_send_partialFailureNeverReadsAsSuccess() async throws {
        // The abuse report lands; SpamCop rejects. A log saying "sent" would be
        // a lie by omission.
        submissions.failOn = { $0.contains("submit.abc@spam.spamcop.net") }
        let (engine, store) = makeEngine(filePath: try writeSpam(),
                                         spamCop: "submit.abc@spam.spamcop.net")
        await engine.prepareReport(messageID: "gutters-1@gutterbros.example")
        let draft = try XCTUnwrap(engine.pendingReport)

        let result = await engine.send(draft, to: draft.contacts.filter(\.isVerified),
                                       alsoSpamCop: true)

        XCTAssertFalse(result.succeeded, "a partial success is not a success")
        XCTAssertEqual(result.recipients, ["abuse@sendgrid.com"], "…but what DID land is recorded")
        XCTAssertFalse(result.spamCopSent)
        let logged = try XCTUnwrap(store.all.first)
        XCTAssertNil(logged.spamCopAddress)
        XCTAssertTrue(logged.error?.contains("SpamCop") == true, logged.error ?? "nil")
    }

    func test_send_withNothingSelectedIsRejected() async throws {
        let (engine, _) = makeEngine(filePath: try writeSpam())
        await engine.prepareReport(messageID: "gutters-1@gutterbros.example")
        let draft = try XCTUnwrap(engine.pendingReport)

        let result = await engine.send(draft, to: [], alsoSpamCop: false)

        XCTAssertFalse(result.succeeded)
        XCTAssertTrue(submissions.sent.isEmpty)
    }

    func test_dismiss_sendsNothing() async throws {
        let (engine, store) = makeEngine(filePath: try writeSpam())
        await engine.prepareReport(messageID: "gutters-1@gutterbros.example")
        engine.dismiss()

        XCTAssertNil(engine.pendingReport)
        XCTAssertTrue(submissions.sent.isEmpty)
        XCTAssertTrue(store.all.isEmpty, "a dismissed sheet leaves no record — nothing happened")
    }

    // MARK: - Store

    func test_store_capsAndOrders() {
        let store = AbuseReportStore()
        for i in 0..<(AbuseReportStore.cap + 10) {
            store.record(AbuseReport(date: Date(timeIntervalSince1970: Double(i)),
                                     reportedSender: "s\(i)@x.example", recipients: []))
        }
        XCTAssertEqual(store.reports.count, AbuseReportStore.cap)
        XCTAssertEqual(store.all.first?.reportedSender, "s\(AbuseReportStore.cap + 9)@x.example",
                       "most recent first")
    }

    func test_store_findsBySenderCaseInsensitively() {
        let store = AbuseReportStore()
        store.record(AbuseReport(date: Date(), reportedSender: "Sales@GutterBros.example",
                                 recipients: []))
        XCTAssertEqual(store.reports(forSender: "sales@gutterbros.example").count, 1)
    }
}
