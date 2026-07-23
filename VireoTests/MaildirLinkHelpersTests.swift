import XCTest
@testable import Vireo

/// The two Vault/Restore-shared helpers that didn't exist before Stage 1
/// (BACKUPS-IMPL.md Stage-0 recon): a maildir-unique filename generator and a
/// hardlink helper.
final class MaildirLinkHelpersTests: XCTestCase {

    private var tempDir: URL!

    override func setUp() {
        super.setUp()
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("vireo-maildir-link-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    override func tearDown() {
        if let tempDir { try? FileManager.default.removeItem(at: tempDir) }
        super.tearDown()
    }

    func test_uniqueFilename_hasNoFlagSuffix_andIsUniqueUnderTightLoop() {
        let names = (0..<50).map { _ in MaildirMessage.uniqueFilename() }
        XCTAssertEqual(Set(names).count, names.count, "every generated name must be distinct")
        for name in names {
            XCTAssertFalse(name.contains(":2,"), "vault filenames must carry no flag suffix")
        }
    }

    func test_hardlink_sharesInodeWithSource() throws {
        let source = tempDir.appendingPathComponent("source.eml").path
        try "hello".write(toFile: source, atomically: true, encoding: .utf8)
        let destDir = tempDir.appendingPathComponent("dest", isDirectory: true).path

        let linked = try MaildirMessage.hardlink(from: source, intoDir: destDir)

        var srcStat = stat(), dstStat = stat()
        XCTAssertEqual(stat(source, &srcStat), 0)
        XCTAssertEqual(stat(linked, &dstStat), 0)
        XCTAssertEqual(srcStat.st_ino, dstStat.st_ino, "hardlink must share the source's inode")

        // Deleting the source must not affect the link's readability.
        try FileManager.default.removeItem(atPath: source)
        XCTAssertEqual(try String(contentsOfFile: linked, encoding: .utf8), "hello")
    }

    func test_hardlink_createsDestinationDirectoryIfMissing() throws {
        let source = tempDir.appendingPathComponent("source2.eml").path
        try "x".write(toFile: source, atomically: true, encoding: .utf8)
        let destDir = tempDir.appendingPathComponent("a/b/c", isDirectory: true).path
        let linked = try MaildirMessage.hardlink(from: source, intoDir: destDir)
        XCTAssertTrue(FileManager.default.fileExists(atPath: linked))
    }
}
