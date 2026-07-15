import XCTest
@testable import Vireo

/// Where a spam filing goes (FolderStore.preferredSpamFolder). The junk-ROLE
/// folder must win — a Gmail account with a stray top-level "Spam" label used
/// to route filings into the label, which lands in neither Gmail's Spam nor
/// Vireo's Spam view (the 2026-07-14 "Vireo's Spam isn't my Gmail Spam" report).
final class SpamFolderResolutionTests: XCTestCase {

    private func folder(_ relativePath: String) -> MailFolder {
        MailFolder.classify(accountMaildir: "acct", relativePath: relativePath)
    }

    func test_gmailContainerBeatsStrayTopLevelSpamLabel() {
        let scanned = [folder("INBOX"), folder("Spam"), folder("[Gmail]/Spam")]
        XCTAssertEqual(FolderStore.preferredSpamFolder(from: scanned), "[Gmail]/Spam")
    }

    func test_googleMailContainerAlsoWins() {
        let scanned = [folder("Spam"), folder("[Google Mail]/Spam")]
        XCTAssertEqual(FolderStore.preferredSpamFolder(from: scanned), "[Google Mail]/Spam")
    }

    func test_plainJunkRoleFolderResolves() {
        // A non-Gmail server exposing "Junk" — the junk role, not the name, decides.
        let scanned = [folder("INBOX"), folder("Junk")]
        XCTAssertEqual(FolderStore.preferredSpamFolder(from: scanned), "Junk")
    }

    func test_topLevelSpamIsFineWhenItIsTheOnlyJunkFolder() {
        let scanned = [folder("INBOX"), folder("Spam")]
        XCTAssertEqual(FolderStore.preferredSpamFolder(from: scanned), "Spam")
    }

    func test_fallsBackToLiteralSpamWhenNothingScanned() {
        XCTAssertEqual(FolderStore.preferredSpamFolder(from: []), "Spam")
        XCTAssertEqual(FolderStore.preferredSpamFolder(from: [folder("INBOX")]), "Spam")
    }
}
