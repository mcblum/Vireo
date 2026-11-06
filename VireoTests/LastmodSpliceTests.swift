import XCTest
@testable import Vireo

/// Parsers behind the incremental new-mail splice (ThreadListModel.
/// spliceChangedThreads): the `notmuch count --lastmod` revision probe and the
/// `--output=threads` changed-thread listing.
final class LastmodSpliceTests: XCTestCase {

    func test_parseLastmod_readsCountUUIDRevision() {
        let rev = NotmuchClient.parseLastmod("71234\tb73b4c88-96f6-4bfa-9c44-5658c6c11cf9\t90210\n")
        XCTAssertEqual(rev, NotmuchClient.DatabaseRevision(
            uuid: "b73b4c88-96f6-4bfa-9c44-5658c6c11cf9", revision: 90210))
    }

    func test_parseLastmod_rejectsGarbage() {
        XCTAssertNil(NotmuchClient.parseLastmod(""))
        XCTAssertNil(NotmuchClient.parseLastmod("71234"))
        XCTAssertNil(NotmuchClient.parseLastmod("count uuid not-a-number"))
    }

    func test_parseThreadIDs_stripsPrefixAndSkipsNoise() {
        let out = "thread:0000000000019f42\nthread:0000000000021c11\nnot-a-thread-line\n"
        XCTAssertEqual(NotmuchClient.parseThreadIDs(out),
                       ["0000000000019f42", "0000000000021c11"])
        XCTAssertEqual(NotmuchClient.parseThreadIDs(""), [])
    }
}

/// A new arrival's row went missing until the NEXT arrival (field case 2026-11-06):
/// the screen pass retagged it between the splice's revision probe and its changed-
/// thread query, and a message's lastmod is its LATEST revision, so a window bounded
/// by the probe no longer matched it. Tier 2: scratch maildir + the real bundled
/// `notmuch`, because the behaviour under test is notmuch's. The retag is sequenced
/// between the two calls, so nothing here depends on timing.
final class LastmodSpliceRetagTests: XCTestCase {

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
            .appendingPathComponent("vireo-lastmod-\(UUID().uuidString)", isDirectory: true)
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

    private func deliver(id: String) async throws {
        let dir = tempMail.appendingPathComponent("acct/INBOX/cur", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try """
        From: Someone <someone@example.com>
        Subject: Test \(id)
        Message-ID: <\(id)>
        Date: Mon, 1 Jan 2026 00:00:00 +0000

        Body.
        """.write(to: dir.appendingPathComponent(MaildirMessage.uniqueFilename()), atomically: true, encoding: .utf8)
        _ = try await Subprocess.run(BundledTools.path(for: "notmuch"), ["new"], env: BundledTools.childEnvironment)
    }

    private func threadID(of id: String) async throws -> String {
        let data = try await Subprocess.run(BundledTools.path(for: "notmuch"),
                                            ["search", "--output=threads", "--format=text", NotmuchClient.idTerm(id)],
                                            env: BundledTools.childEnvironment)
        return try XCTUnwrap(NotmuchClient.parseThreadIDs(String(decoding: data.stdout, as: UTF8.self)).first)
    }

    func test_anArrivalRetaggedAfterTheProbeStaysInTheChangedThreads() async throws {
        BundledTools.ensureNotmuchConfig()
        try await deliver(id: "earlier@x")
        let notmuch = NotmuchClient()
        let probedLast = try await notmuch.databaseRevision()
        let last = try XCTUnwrap(probedLast)

        try await deliver(id: "arrival@x")
        let probedNow = try await notmuch.databaseRevision()   // the splice's probe
        let now = try XCTUnwrap(probedNow)
        XCTAssertGreaterThan(now.revision, last.revision)
        try await notmuch.tag(add: ["screened"], matching: NotmuchClient.idTerm("arrival@x"), lane: .background)

        let changed = try await notmuch.changedThreadIDs(from: last.revision + 1, limit: 51)

        let arrival = try await threadID(of: "arrival@x")
        XCTAssertEqual(changed, [arrival], "the retag must not hide the arrival from its own tick")
    }
}
