import XCTest
@testable import Vireo

/// One send, ONE server Sent copy (OutboxEngine.sentCopyPlan).
///
/// Since 0.0.74 the mbsync channel pushes new near-side mail, so the
/// optimistic local Sent file Vireo writes after SMTP is itself carried to
/// the server on the next sync. Vireo ALSO appended the message over IMAP, so
/// every send from a non-Gmail account landed in the server's Sent folder
/// twice — one copy with mbsync's X-TUID, one without (field bug 2026-10-04,
/// 46 doubled messages on one account). The plan names exactly one carrier.
final class SentCopyPlanTests: XCTestCase {

    private var tempSupport: URL!
    private var tempMail: URL!
    private var indexPasses = 0

    override func setUp() {
        super.setUp()
        let resolvedTmp: String = {
            guard let real = realpath(NSTemporaryDirectory(), nil) else { return NSTemporaryDirectory() }
            defer { free(real) }
            return String(cString: real)
        }()
        tempSupport = URL(fileURLWithPath: resolvedTmp, isDirectory: true)
            .appendingPathComponent("vireo-sentcopy-\(UUID().uuidString)", isDirectory: true)
        tempMail = tempSupport.appendingPathComponent("Mail", isDirectory: true)
        try? FileManager.default.createDirectory(at: tempMail, withIntermediateDirectories: true)
        BundledTools.supportDirectoryOverride = tempSupport
        MbsyncConfig.maildirRootOverride = tempMail.path
        indexPasses = 0
    }

    override func tearDown() {
        BundledTools.supportDirectoryOverride = nil
        MbsyncConfig.maildirRootOverride = nil
        if let tempSupport { try? FileManager.default.removeItem(at: tempSupport) }
        super.tearDown()
    }

    // MARK: - Fixtures

    private var account: Account {
        Account(displayName: "Matt", address: "matt@example.com", username: "matt",
                server: "S", maildir: "acct", keychainService: "T", authMethod: .password)
    }

    @MainActor
    private func engine() -> OutboxEngine {
        OutboxEngine(mailer: Mailer(), oauth: OAuthService(), tombstones: DraftTombstones(),
                     hooks: .init(accounts: { [] },
                                  sendingAccount: { nil },
                                  mailServer: { _ in nil },
                                  indexNewMail: { [weak self] in self?.indexPasses += 1 },
                                  purgeLocalDraftFiles: { _, _ in },
                                  localDraftFiles: { _ in [] }))
    }

    private func makeFolder(_ name: String) {
        try? FileManager.default.createDirectory(
            at: tempMail.appendingPathComponent("acct/\(name)/cur", isDirectory: true),
            withIntermediateDirectories: true)
    }

    private var sentFiles: [String] {
        (try? FileManager.default.contentsOfDirectory(
            atPath: tempMail.appendingPathComponent("acct/Sent/cur").path)) ?? []
    }

    // MARK: - The plan

    // Gmail stores sent mail on SMTP submit — nothing for Vireo to carry.
    func testAutoSavingServerKeepsItsOwnCopy() {
        XCTAssertEqual(OutboxEngine.sentCopyPlan(serverAutoSavesSent: true, wroteLocalCopy: true), .serverKeepsIt)
        XCTAssertEqual(OutboxEngine.sentCopyPlan(serverAutoSavesSent: true, wroteLocalCopy: false), .serverKeepsIt)
    }

    // The reported bug: the local file is pushed by the next sync, so an IMAP
    // APPEND on top of it is the second copy.
    func testLocalCopyRidesTheNextSyncInsteadOfASecondAppend() {
        XCTAssertEqual(OutboxEngine.sentCopyPlan(serverAutoSavesSent: false, wroteLocalCopy: true),
                       .syncPushesLocalCopy)
    }

    // No local Sent folder yet (fresh account) or the write failed: nothing
    // for sync to push, so the APPEND is the only way the copy gets saved.
    func testWithoutALocalCopyTheAppendStillSavesIt() {
        XCTAssertEqual(OutboxEngine.sentCopyPlan(serverAutoSavesSent: false, wroteLocalCopy: false),
                       .appendOverIMAP)
    }

    // MARK: - The local copy reports whether it exists

    @MainActor
    func testLocalAppendWritesOneReadFileAndSaysSo() async {
        makeFolder("INBOX"); makeFolder("Sent")
        let wrote = await engine().appendToLocalSent(raw: "Subject: hi\r\n\r\nbody\r\n", account: account)
        XCTAssertTrue(wrote)
        XCTAssertEqual(sentFiles.count, 1)
        XCTAssertTrue(sentFiles.first?.hasSuffix(":2,S") ?? false)
        XCTAssertEqual(indexPasses, 1)
    }

    @MainActor
    func testLocalAppendReportsNothingWrittenWithoutASentFolder() async {
        makeFolder("INBOX")
        let wrote = await engine().appendToLocalSent(raw: "Subject: hi\r\n\r\nbody\r\n", account: account)
        XCTAssertFalse(wrote)
        XCTAssertEqual(indexPasses, 0)
    }
}
