import XCTest
@testable import Vireo

/// The resync-forensics seams (the 2026-07-10 tag-wipe instrumentation):
/// journal snapshot/compare heuristics, mbsync forensic-line matching, and
/// the rotating tag-backup bookkeeping. The dump itself is exercised by the
/// E2E suite against a real notmuch DB; here we pin the pure logic.
final class SyncForensicsTests: XCTestCase {

    private var tempSupport: URL!
    private var tempMail: URL!

    override func setUp() {
        super.setUp()
        tempSupport = FileManager.default.temporaryDirectory
            .appendingPathComponent("vireo-forensics-\(UUID().uuidString)", isDirectory: true)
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

    private var account: Account {
        Account(displayName: "T", address: "t@x.example", username: "t",
                server: "S", maildir: "acct", keychainService: "T", authMethod: .password)
    }

    private func writeJournal(box: String, bytes: Int) throws {
        let dir = tempMail.appendingPathComponent("acct/\(box)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try Data(repeating: 0x2e, count: bytes)
            .write(to: dir.appendingPathComponent(".mbsyncstate"))
    }

    // MARK: - Journal snapshot

    func test_journalSnapshot_capturesSizesPerBox() throws {
        try writeJournal(box: "INBOX", bytes: 9000)
        try writeJournal(box: "Archive", bytes: 5000)
        let snap = SyncForensics.journalSnapshot(accounts: [account])
        XCTAssertEqual(snap.count, 2)
        XCTAssertEqual(snap.values.sorted(), [5000, 9000])
        XCTAssertTrue(snap.keys.allSatisfy { $0.hasSuffix("/.mbsyncstate") })
    }

    func test_journalSnapshot_missingMaildirIsEmpty() {
        XCTAssertTrue(SyncForensics.journalSnapshot(accounts: [account]).isEmpty)
    }

    // MARK: - mbsync forensic lines

    func test_forensicLines_matchUIDValidityAndJournal() {
        XCTAssertTrue(MbsyncRunner.isForensicLine("Error: UIDVALIDITY of near side box INBOX changed"))
        XCTAssertTrue(MbsyncRunner.isForensicLine("Warning: cannot commit journal for Archive"))
        XCTAssertTrue(MbsyncRunner.isForensicLine("Notice: sync state was recreated"))
        XCTAssertFalse(MbsyncRunner.isForensicLine("C: 1/2  B: 3/4  N: +120/3450 *0/0 #0/0 -0/0"))
        XCTAssertFalse(MbsyncRunner.isForensicLine("Opening far side box INBOX..."))
    }

    // MARK: - Tag-backup rotation + throttle

    func test_backups_rotateOldestOut_andThrottle() async throws {
        // A real (empty) notmuch DB in the temp profile — a FAILED dump
        // deliberately doesn't rotate (keep old backups when a new one fails).
        BundledTools.ensureNotmuchConfig()
        _ = try await Subprocess.run(BundledTools.path(for: "notmuch"), ["new"],
                                     env: BundledTools.childEnvironment)
        let dir = SyncForensics.backupDirectory
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        // Pre-seed 3 "old" backups (the cap) with old modification dates.
        for i in 1...3 {
            let url = dir.appendingPathComponent("tags-\(1000 + i).gz")
            try Data("old".utf8).write(to: url)
            try FileManager.default.setAttributes(
                [.modificationDate: Date(timeIntervalSinceNow: -3600)], ofItemAtPath: url.path)
        }
        XCTAssertEqual(SyncForensics.backups().count, 3)

        // A new backup runs (newest is an hour old > interval), writes one, and
        // rotates the count back to the cap. notmuch is real here (temp DB from
        // the support override), so the dump itself succeeds against an empty DB.
        await SyncForensics.backUpTags()
        let afterNew = SyncForensics.backups()
        XCTAssertEqual(afterNew.count, SyncForensics.backupsToKeep)
        XCTAssertFalse(afterNew.contains { $0.lastPathComponent == "tags-1001.gz" },
                       "the oldest backup must rotate out")

        // Immediately backing up again is throttled — same set, no new file.
        await SyncForensics.backUpTags()
        XCTAssertEqual(SyncForensics.backups(), afterNew, "a fresh backup must throttle the next")
    }
}
