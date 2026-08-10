import XCTest
@testable import Vireo

/// The 2026-08-03 contact-scan poisoning, pinned shut. A launch-time contact
/// scan raced account loading: with no accounts, `sentQuery` compiled empty
/// and `NotmuchClient.recipients(of:)` widened it to `"*"` — every To/Cc
/// address in the store (~20k) became "someone you've emailed", poisoning
/// derived trust, the spam filter, and `is:human` screening in one stroke
/// (19,944 of 29,121 cached contacts stamped seenCount 100). Three layers
/// closed here: the empty-query widening, and the screener's blindness to
/// trash-LOCATED (externally-trashed, tag-less) mail that let the poisoned
/// `known` set float dead spam into the Human nest.
@MainActor
final class ContactScanPoisoningTests: XCTestCase {

    private var tempSupport: URL!
    private var tempMail: URL!

    override func setUpWithError() throws {
        let id = UUID().uuidString
        // realpath(3)'d, not `.resolvingSymlinksInPath()` — see VaultKeeperTests.setUp.
        let resolvedTmp: String = {
            guard let real = realpath(NSTemporaryDirectory(), nil) else { return NSTemporaryDirectory() }
            defer { free(real) }
            return String(cString: real)
        }()
        tempSupport = URL(fileURLWithPath: resolvedTmp, isDirectory: true)
            .appendingPathComponent("vireo-scanfix-\(id)", isDirectory: true)
        tempMail = tempSupport.appendingPathComponent("Mail", isDirectory: true)
        try FileManager.default.createDirectory(at: tempMail, withIntermediateDirectories: true)
        BundledTools.supportDirectoryOverride = tempSupport
        MbsyncConfig.maildirRootOverride = tempMail.path
    }

    override func tearDownWithError() throws {
        BundledTools.supportDirectoryOverride = nil
        MbsyncConfig.maildirRootOverride = nil
        if let tempSupport { try? FileManager.default.removeItem(at: tempSupport) }
    }

    private func seedMessage() async throws {
        let dir = tempMail.appendingPathComponent("acct/INBOX/cur", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let eml = """
        From: Me <me@mine.example>
        To: Them <them@theirs.example>
        Subject: hello
        Message-ID: <scanfix-1@mine.example>
        Date: Mon, 1 Jan 2026 00:00:00 +0000

        Body.
        """
        try eml.write(toFile: dir.appendingPathComponent(MaildirMessage.uniqueFilename()).path,
                      atomically: true, encoding: .utf8)
        BundledTools.ensureNotmuchConfig()
        _ = try await Subprocess.run(BundledTools.path(for: "notmuch"), ["new"],
                                     env: BundledTools.childEnvironment)
    }

    // MARK: - The root: an empty recipients query must return NOTHING

    func test_recipients_emptyQuery_returnsNothing_neverWidensToStar() async throws {
        try await seedMessage()
        let notmuch = NotmuchClient()
        // The store HAS a recipient — the old "*" fallback would return it.
        let empty = try await notmuch.recipients(of: .anyOf([]), lane: .background)
        XCTAssertTrue(empty.isEmpty,
                      "an unprimed sentQuery must harvest NO ONE — '*' here is the poisoning")
        // Positive control: a real sent-shaped query still works.
        let real = try await notmuch.recipients(of: .from("me@mine.example"), lane: .background)
        XCTAssertEqual(real.map { $0.address.lowercased() }, ["them@theirs.example"],
                       "the guard must not break the legitimate harvest")
    }

    // MARK: - The screener stops looking at trash/junk-located mail

    func test_screenCandidateSelector_excludesTrashAndJunkFolders() {
        let sel = SpamPipeline.screenCandidateSelector(
            trashPaths: ["acct/Trash", "acct/[Gmail]/Trash"], junkPaths: ["acct/Junk"])
        XCTAssertTrue(sel.hasPrefix("not tag:screened and not ("))
        XCTAssertTrue(sel.contains("folder:\"acct/Trash\""))
        XCTAssertTrue(sel.contains("folder:\"acct/[Gmail]/Trash\""))
        XCTAssertTrue(sel.contains("folder:\"acct/Junk\""))
    }

    func test_screenCandidateSelector_noPaths_isPlainWatermark() {
        XCTAssertEqual(SpamPipeline.screenCandidateSelector(trashPaths: [], junkPaths: []),
                       "not tag:screened",
                       "an unprimed folder store must not exclude anything — just screen")
    }

    // MARK: - The heal is armed

    func test_rulesVersion_isBumpedForTheHeal() {
        XCTAssertGreaterThanOrEqual(SenderScreener.rulesVersion, 4,
            "v4 IS the heal: the stranger re-screen never revisits wrongly-`known` mail, " +
            "so only a rules-version re-screen removes the poisoned tags — never roll this back")
    }
}
