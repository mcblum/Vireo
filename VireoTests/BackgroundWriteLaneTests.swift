import XCTest
@testable import Vireo

/// New mail reached the sidebar badges ~20s before the list (field log
/// 2026-10-05): a 22-second bulk stranger rescreen ran as ONE background tag
/// write, and a held background write ran on the INTERACTIVE lane — marking the
/// gate busy, so the new-mail splice's background row fetches parked behind it.
/// These pin both halves of the fix. The rescreen tests are tier-2: scratch
/// maildir + the real bundled `notmuch` (the FallenCondemnedTests fixture).
@MainActor
final class BackgroundWriteLaneTests: XCTestCase {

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
            .appendingPathComponent("vireo-bgwrite-\(UUID().uuidString)", isDirectory: true)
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

    // MARK: - The lane a held write runs in

    func test_heldBackgroundWrite_staysBackgroundAndNeverParks() {
        let held = NotmuchClient.heldWriteRun(for: .background)
        XCTAssertEqual(held.lane, .background,
                       "an interactive-marked background write parks every background read behind it")
        XCTAssertFalse(held.parks, "it holds the write gate — parking there would stall user writes")
    }

    func test_heldInteractiveWrite_staysInteractive() {
        let held = NotmuchClient.heldWriteRun(for: .interactive)
        XCTAssertEqual(held.lane, .interactive)
        XCTAssertFalse(held.parks)
    }

    // MARK: - The chunked bulk rescreen

    private func writeMessage(id: String) throws {
        let dir = tempMail.appendingPathComponent("acct/INBOX/cur", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try """
        From: Someone <someone@example.com>
        Subject: Test
        Message-ID: <\(id)>
        Date: Mon, 1 Jan 2026 00:00:00 +0000

        Body.
        """.write(to: dir.appendingPathComponent(MaildirMessage.uniqueFilename()), atomically: true, encoding: .utf8)
    }

    private func tags(of id: String, _ notmuch: NotmuchClient) async throws -> Set<String> {
        let data = try await Subprocess.run(BundledTools.path(for: "notmuch"),
                                            ["search", "--output=tags", "--exclude=false", NotmuchClient.idTerm(id)],
                                            env: BundledTools.childEnvironment)
        return Set(String(decoding: data.stdout, as: UTF8.self).split(whereSeparator: \.isNewline).map(String.init))
    }

    func test_clearStrangerScreening_pagesThroughEveryStrangerAndSparesTheRest() async throws {
        let strangers = (1...5).map { "stranger\($0)@x" }
        for id in strangers + ["known@x", "automated@x", "spam@x"] { try writeMessage(id: id) }
        BundledTools.ensureNotmuchConfig()
        _ = try await Subprocess.run(BundledTools.path(for: "notmuch"), ["new"], env: BundledTools.childEnvironment)
        let notmuch = NotmuchClient()
        try await notmuch.tag(add: ["screened"], matching: "*", lane: .background)
        try await notmuch.tag(add: ["known"], matching: NotmuchClient.idTerm("known@x"), lane: .background)
        try await notmuch.tag(add: ["automated"], matching: NotmuchClient.idTerm("automated@x"), lane: .background)
        try await notmuch.tag(add: ["spam"], matching: NotmuchClient.idTerm("spam@x"), lane: .background)

        await SpamPipeline.clearStrangerScreening(notmuch: notmuch, chunk: 2)   // 6 strangers → 3 pages

        for id in strangers + ["spam@x"] {
            let t = try await tags(of: id, notmuch)
            XCTAssertFalse(t.contains("screened"), "\(id) should be re-screened")
        }
        for id in ["known@x", "automated@x"] {
            let t = try await tags(of: id, notmuch)
            XCTAssertTrue(t.contains("screened"), "\(id) is not a stranger and keeps its screening")
        }
    }
}
