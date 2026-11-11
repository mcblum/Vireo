import XCTest
@testable import Vireo

/// "Junk it on the phone and it stays junked" (field report 2026-11-11: mail
/// marked as junk in another client kept coming back to Vireo's inbox, usually
/// still wearing the "Spam?" chip).
///
/// Every classified inbox message carries `spam-checked`. The server-spam
/// mirror skipped anything `spam-checked`, and the not-spam reconcile read
/// "in a junk folder, checked, not spam" as a Vireo rescue whose move was
/// still owed — so it moved the message straight back to INBOX on the server.
/// A rescue Vireo owes now carries its own `rescue-routing` marker; without it
/// a junk-folder message is the server's (or another client's) decision.
///
/// Drives the real post-index pass against a scratch maildir + the REAL bundled
/// notmuch (the ReplyRescueTests fixture). No real config, maildir or network.
@MainActor
final class ExternalJunkTests: XCTestCase {

    private var tempSupport: URL!
    private var tempMail: URL!

    override func setUp() {
        super.setUp()
        let resolvedTmp: String = {
            guard let real = realpath(NSTemporaryDirectory(), nil) else { return NSTemporaryDirectory() }
            defer { free(real) }
            return String(cString: real)
        }()
        tempSupport = URL(fileURLWithPath: resolvedTmp, isDirectory: true)
            .appendingPathComponent("vireo-extjunk-\(UUID().uuidString)", isDirectory: true)
        tempMail = tempSupport.appendingPathComponent("Mail", isDirectory: true)
        try? FileManager.default.createDirectory(at: tempMail, withIntermediateDirectories: true)
        BundledTools.supportDirectoryOverride = tempSupport
        MbsyncConfig.maildirRootOverride = tempMail.path
    }

    override func tearDown() {
        BundledTools.supportDirectoryOverride = nil
        MbsyncConfig.maildirRootOverride = nil
        if let tempSupport { try? FileManager.default.removeItem(at: tempSupport) }
        super.tearDown()
    }

    private let account = Account(displayName: "T", address: "t@x.example", username: "t",
                                  server: "S", maildir: "acct", keychainService: "T", authMethod: .password)

    private func folderURL(_ folder: String) -> URL {
        tempMail.appendingPathComponent("acct/\(folder)/cur", isDirectory: true)
    }

    @discardableResult
    private func write(_ folder: String, id: String) throws -> String {
        for box in ["cur", "new", "tmp"] {
            try FileManager.default.createDirectory(
                at: tempMail.appendingPathComponent("acct/\(folder)/\(box)", isDirectory: true),
                withIntermediateDirectories: true)
        }
        let path = folderURL(folder).appendingPathComponent(MaildirMessage.uniqueFilename() + ":2,").path
        let eml = """
        From: Someone <someone@other.example>
        To: Matt <t@x.example>
        Subject: Hello
        Message-ID: <\(id)>
        Date: Wed, 11 Nov 2026 06:00:00 +0000

        Body.
        """
        try eml.write(toFile: path, atomically: true, encoding: .utf8)
        return path
    }

    /// What mbsync leaves behind when another client moves a message: the file
    /// is gone from the source folder and present in the destination.
    private func serverMove(_ path: String, to folder: String) throws -> String {
        let dest = folderURL(folder).appendingPathComponent((path as NSString).lastPathComponent).path
        try FileManager.default.moveItem(atPath: path, toPath: dest)
        return dest
    }

    private func notmuchNew() async throws {
        BundledTools.ensureNotmuchConfig()
        _ = try await Subprocess.run(BundledTools.path(for: "notmuch"), ["new"], env: BundledTools.childEnvironment)
    }

    private func tags(_ id: String) async throws -> Set<String> {
        let sel = "\(NotmuchClient.idTerm(id)) and (tag:spam or not tag:spam)"
        let out = try await Subprocess.run(BundledTools.path(for: "notmuch"),
                                           ["search", "--output=tags", sel], env: BundledTools.childEnvironment)
        return Set(String(decoding: out.stdout, as: UTF8.self).split(separator: "\n").map(String.init))
    }

    private func makePipeline(_ notmuch: NotmuchClient) async -> (SpamPipeline, FolderStore) {
        let accounts = [account]
        let folders = FolderStore(notmuch: notmuch, hooks: .init(
            accounts: { accounts }, mailServer: { _ in nil },
            smtpAuth: { _, _ in .login(password: "x") }, reindex: {}, bumpInboxVersion: {},
            refreshMail: {}, refreshUnreadCounts: {}, remapSelection: { _, _ in },
            publishPurge: { _, _ in }, rekeyExternalPaths: { _, _, _, _ in }))
        await folders.warmFolderCache(for: account)
        let pipeline = SpamPipeline(
            notmuch: notmuch, senderRules: SenderRuleStore(), senderOverrides: SenderOverrideStore(),
            folders: folders,
            hooks: .init(accounts: { accounts }, spamFilteringEnabled: { false },
                         backgroundWork: { _ in }, bumpInboxVersion: {}, refreshUnreadCounts: {},
                         refreshMail: {}, enqueueIntents: { _ in }))
        return (pipeline, folders)
    }

    private func strandedRescueFiles(_ notmuch: NotmuchClient, _ folders: FolderStore) async throws -> [String] {
        let selector = try XCTUnwrap(TriageEngine.strandedRescueSelector(junkPaths: folders.junkFolderPaths()))
        return try await notmuch.files(matching: selector, lane: .background)
    }

    // MARK: - Pure pins

    func test_notSpamPlans_carryTheRescueMarker_andSpamPlansClearIt() {
        XCTAssertTrue(ReplyRescue.tagPlan.add.contains(SpamPipeline.rescueRoutingTag))
        XCTAssertTrue(TriageEngine.userNotSpamTagPlan.add.contains(SpamPipeline.rescueRoutingTag))
        XCTAssertTrue(TriageEngine.userSpamTagPlan.remove.contains(SpamPipeline.rescueRoutingTag))
        XCTAssertTrue(SpamPipeline.externalJunkTagPlan.remove.contains("suspected-spam"))
    }

    // MARK: - The pass (real notmuch)

    func test_mailJunkedInAnotherClient_isFiledAsSpam_notMovedBack() async throws {
        let suspect = try write("INBOX", id: "suspect@other.example")
        let ham = try write("INBOX", id: "ham@other.example")
        try write("Spam", id: "seed@spam.example")   // the Spam folder exists before the move
        try await notmuchNew()
        let notmuch = NotmuchClient()
        // What Vireo's own classifier leaves on inbox mail: a suspect keeps the
        // chip, ham is just checked.
        try await notmuch.tag(add: ["suspected-spam", "spam-checked"], remove: [],
                              matching: NotmuchClient.idTerm("suspect@other.example"))
        try await notmuch.tag(add: ["spam-checked"], remove: [],
                              matching: NotmuchClient.idTerm("ham@other.example"))
        let (pipeline, folders) = await makePipeline(notmuch)

        // The phone marks both as junk; the next sync brings the move down.
        _ = try serverMove(suspect, to: "Spam")
        _ = try serverMove(ham, to: "Spam")
        try await notmuchNew()
        await pipeline.retagAfterIndex()

        for id in ["suspect@other.example", "ham@other.example"] {
            let t = try await tags(id)
            XCTAssertTrue(t.contains("spam"), "\(id) was junked elsewhere and must be filed here: \(t)")
            XCTAssertFalse(t.contains("inbox"), "\(id): \(t)")
            XCTAssertFalse(t.contains("suspected-spam"), "the question was answered on the phone: \(t)")
        }
        let owed = try await strandedRescueFiles(notmuch, folders)
        XCTAssertEqual(owed, [], "nothing may be queued to move back to INBOX")
    }

    func test_aRescueVireoStillOwes_isLeftAloneByTheMirror_andStaysOwed() async throws {
        let filed = try write("Spam", id: "rescued@other.example")
        try write("INBOX", id: "other@other.example")   // the pass needs an INBOX on disk
        try await notmuchNew()
        let notmuch = NotmuchClient()
        let (pipeline, folders) = await makePipeline(notmuch)
        await pipeline.retagAfterIndex()   // the server filing is mirrored: spam
        // The user clicks Not Spam; the move to INBOX has not landed yet.
        let plan = TriageEngine.userNotSpamTagPlan
        try await notmuch.tag(add: plan.add + ["inbox"], remove: plan.remove,
                              matching: "\(NotmuchClient.idTerm("rescued@other.example")) and tag:spam")

        await pipeline.retagAfterIndex()

        var t = try await tags("rescued@other.example")
        XCTAssertFalse(t.contains("spam"), "a rescue in flight must not be re-filed: \(t)")
        let owed = try await strandedRescueFiles(notmuch, folders)
        XCTAssertEqual(owed, [filed], "the unlanded move is still owed to the server")

        // The move lands: the marker is spent, so a later junking elsewhere counts.
        let home = try serverMove(filed, to: "INBOX")
        try await notmuchNew()
        await pipeline.retagAfterIndex()
        t = try await tags("rescued@other.example")
        XCTAssertFalse(t.contains(SpamPipeline.rescueRoutingTag), "\(t)")
        XCTAssertFalse(t.contains("spam"), "\(t)")

        _ = try serverMove(home, to: "Spam")
        try await notmuchNew()
        await pipeline.retagAfterIndex()
        t = try await tags("rescued@other.example")
        XCTAssertTrue(t.contains("spam"), "junked again on another device after the rescue: \(t)")
    }
}
