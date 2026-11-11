import XCTest
@testable import Vireo

/// "A reply into your own conversation is never hidden as spam" (owner ruling
/// 2026-10-02). Field case: a correspondent's reply to mail the maintainer had
/// just sent was filed into Spam by the server's SpamAssassin (SPF fail), and
/// the server-spam mirror hid it — invisible, and its thread never re-dated.
///
/// Drives the real post-index pass (`SpamPipeline.retagAfterIndex`) against a
/// scratch maildir + the REAL bundled notmuch (same tier-2 fixture as
/// InboxAdoptionTests) — no real config, maildir or network: the op queue is a
/// recording hook.
@MainActor
final class ReplyRescueTests: XCTestCase {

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
            .appendingPathComponent("vireo-rescue-\(UUID().uuidString)", isDirectory: true)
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

    @discardableResult
    private func write(_ folder: String, id: String, from: String = "Ethan <ethan@other.example>",
                       extraHeaders: String = "") throws -> String {
        let dir = tempMail.appendingPathComponent("acct/\(folder)/cur", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        for box in ["new", "tmp"] {
            try FileManager.default.createDirectory(
                at: tempMail.appendingPathComponent("acct/\(folder)/\(box)", isDirectory: true),
                withIntermediateDirectories: true)
        }
        let path = dir.appendingPathComponent(MaildirMessage.uniqueFilename() + ":2,").path
        let eml = """
        From: \(from)
        To: Matt <t@x.example>
        Subject: Hello and question
        Message-ID: <\(id)>
        \(extraHeaders)Date: Fri, 2 Oct 2026 14:29:00 +0000

        Body.
        """
        try eml.write(toFile: path, atomically: true, encoding: .utf8)
        return path
    }

    private func notmuchNew() async throws {
        BundledTools.ensureNotmuchConfig()
        _ = try await Subprocess.run(BundledTools.path(for: "notmuch"), ["new"], env: BundledTools.childEnvironment)
    }

    private func tags(_ notmuch: NotmuchClient, _ id: String) async throws -> Set<String> {
        let sel = "\(NotmuchClient.idTerm(id)) and (tag:spam or not tag:spam)"
        let out = try await Subprocess.run(BundledTools.path(for: "notmuch"),
                                           ["search", "--output=tags", sel], env: BundledTools.childEnvironment)
        return Set(String(decoding: out.stdout, as: UTF8.self).split(separator: "\n").map(String.init))
    }

    // MARK: - Pure pins

    func test_referencedIDs_parentFirst_dedupedAndNormalized() {
        let ids = ReplyRescue.referencedIDs(headers: [
            "in-reply-to": "<b@x>",
            "references": "<a@x> <b@x>\n <c @x>",
        ])
        XCTAssertEqual(ids, ["b@x", "a@x", "c@x"])
        XCTAssertEqual(ReplyRescue.referencedIDs(headers: [:]), [])
    }

    func test_tagPlan_marksNeverHams() {
        // Back in the inbox, VISIBLY flagged (the existing suspected marker +
        // server provenance), checked so the mirror skips it — and NOT ham.
        XCTAssertEqual(Set(ReplyRescue.tagPlan.add),
                       ["inbox", "suspected-spam", "spam-checked", ReplyRescue.serverSpamTag,
                        SpamPipeline.rescueRoutingTag])
        XCTAssertEqual(Set(ReplyRescue.tagPlan.remove), ["spam", "spam-routing"])
        XCTAssertFalse(ReplyRescue.tagPlan.add.contains("llm-ham"))
    }

    func test_wording_namesTheServer() {
        XCTAssertEqual(SuspectedSpamWording.chip(serverFlagged: false), "Spam?")
        XCTAssertTrue(SuspectedSpamWording.bannerTitle(serverFlagged: true).contains("server"))
        XCTAssertTrue(SuspectedSpamWording.chipHelp(serverFlagged: true).contains("replies to mail you sent"))
    }

    // MARK: - The pass (real notmuch)

    func test_serverFiledReplyToSentMail_isRescuedMarkedAndMovedBack() async throws {
        try write("Sent", id: "sent-1@x.example", from: "Matt <t@x.example>")
        try write("INBOX", id: "inbox-1@other.example")
        // The field case: a genuine reply to mail the user sent, filed by the server.
        let reply = try write("Spam", id: "reply-1@other.example",
                              extraHeaders: "In-Reply-To: <sent-1@x.example>\nReferences: <sent-1@x.example>\nX-Spam-Flag: YES\n")
        // Forged: references an id that does not exist in the store.
        try write("Spam", id: "forged@spam.example",
                  extraHeaders: "In-Reply-To: <never-sent@x.example>\n")
        // References a message that is only in the INBOX (not one the user sent).
        try write("Spam", id: "inboxref@spam.example",
                  extraHeaders: "References: <inbox-1@other.example>\n")
        try write("Spam", id: "plain@spam.example")
        try await notmuchNew()

        let notmuch = NotmuchClient()
        let accounts = [account]
        let folders = FolderStore(notmuch: notmuch, hooks: .init(
            accounts: { accounts }, mailServer: { _ in nil },
            smtpAuth: { _, _ in .login(password: "x") }, reindex: {}, bumpInboxVersion: {},
            refreshMail: {}, refreshUnreadCounts: {}, remapSelection: { _, _ in },
            publishPurge: { _, _ in }, rekeyExternalPaths: { _, _, _, _ in }))
        await folders.warmFolderCache(for: account)
        var enqueued: [MailIntent] = []
        let pipeline = SpamPipeline(
            notmuch: notmuch, senderRules: SenderRuleStore(), senderOverrides: SenderOverrideStore(),
            folders: folders,
            hooks: .init(accounts: { accounts }, spamFilteringEnabled: { false },
                         backgroundWork: { _ in }, bumpInboxVersion: {}, refreshUnreadCounts: {},
                         refreshMail: {}, enqueueIntents: { enqueued += $0 }))

        await pipeline.retagAfterIndex()

        let rescued = try await tags(notmuch, "reply-1@other.example")
        XCTAssertFalse(rescued.contains("spam"), "a reply to sent mail must not be hidden as spam: \(rescued)")
        XCTAssertTrue(rescued.isSuperset(of: ["inbox", "suspected-spam", ReplyRescue.serverSpamTag, "spam-checked"]),
                      "\(rescued)")
        // The physical move back to INBOX rides the op queue as a .rescueSpam intent.
        XCTAssertEqual(enqueued.count, 1)
        XCTAssertEqual(enqueued.first?.messageID, "reply-1@other.example")
        XCTAssertEqual(enqueued.first?.kind, .rescueSpam)
        XCTAssertEqual(enqueued.first?.sourceFolder, "Spam")
        XCTAssertEqual(enqueued.first?.accountMaildir, "acct")
        XCTAssertTrue(FileManager.default.fileExists(atPath: reply), "the rescue never touches files itself")

        for id in ["forged@spam.example", "inboxref@spam.example", "plain@spam.example"] {
            let t = try await tags(notmuch, id)
            XCTAssertTrue(t.contains("spam"), "\(id) must stay filed: \(t)")
            XCTAssertFalse(t.contains("inbox"), "\(id): \(t)")
        }

        // A second pass is a no-op: the rescue is decided once.
        enqueued = []
        await pipeline.retagAfterIndex()
        XCTAssertTrue(enqueued.isEmpty)
    }

    /// The same guard decides Vireo's OWN definitive verdicts (classifyNewInbox
    /// downgrades a sender-rule filing of a reply to sent mail to the marker).
    func test_repliesToSent_requiresAStoredSentParent() async throws {
        try write("Sent", id: "sent-2@x.example", from: "Matt <t@x.example>")
        let inboxReply = try write("INBOX", id: "r2@other.example",
                                   extraHeaders: "References: <older@x.example> <sent-2@x.example>\n")
        let forged = try write("INBOX", id: "f2@spam.example", extraHeaders: "In-Reply-To: <ghost@x.example>\n")
        let bare = try write("INBOX", id: "b2@spam.example")
        try await notmuchNew()
        let replies = await ReplyRescue(notmuch: NotmuchClient())
            .repliesToSent([inboxReply, forged, bare], sentPaths: ["acct/Sent"])
        XCTAssertEqual(replies, [inboxReply])
        let none = await ReplyRescue(notmuch: NotmuchClient())
            .repliesToSent([inboxReply], sentPaths: [])
        XCTAssertEqual(none, [], "no Sent folder known → nothing qualifies")
    }
}
