import XCTest
@testable import Vireo

/// `QueryBuilder.allMailScopeClause` — the scope every all-mail view (nests,
/// Flocks, nest groups) narrows to.
///
/// The regression this pins: the Vault (BACKUPS.md §2.1) hardlinks message files
/// into `Vault/<account-maildir>/…` inside the notmuch database root, so a
/// message whose live files were expunged survives in the index with its tags
/// intact. Folder-scoped views never saw those ghosts; tag-scoped views (Flocks)
/// did, badging unread over an empty inbox. The clause must therefore REQUIRE a
/// file under a live account maildir — and must never try to express that as a
/// `not path:"Vault/**"`, which would blank the mailbox the Vault mirrors.
final class AllMailScopeTests: XCTestCase {

    func test_requiresAFileUnderALiveAccountMaildir() {
        let clause = QueryBuilder.allMailScopeClause(maildirs: ["personal", "work"], excluding: [])
        XCTAssertEqual(clause, #"(path:"personal/**" or path:"work/**")"#)
    }

    func test_combinesLiveScopeWithTheTrashSpamSentExclusion() {
        let clause = QueryBuilder.allMailScopeClause(maildirs: ["personal"],
                                                     excluding: ["personal/Trash", "personal/Spam"])
        XCTAssertEqual(clause,
                       #"(path:"personal/**") and not (folder:"personal/Trash" or folder:"personal/Spam")"#)
    }

    /// The Vault is a SIBLING of the account maildirs, so the positive clause
    /// excludes it without ever naming it — the only formulation that works,
    /// since nearly every live message also has a Vault hardlink.
    func test_vaultIsNeverNamed_andNeverMatchesTheLiveClause() {
        let clause = QueryBuilder.allMailScopeClause(maildirs: ["personal"], excluding: [])
        XCTAssertNotNil(clause)
        XCTAssertFalse(clause!.contains("Vault"))
        // `path:"personal/**"` matches `personal` and below — never `Vault/personal`.
        XCTAssertFalse(clause!.contains(#"path:"Vault"#))
    }

    func test_maildirsAreSortedAndDeduplicated_soTheClauseIsStable() {
        // The clause lands in the list's reloadKey: a reordered query would churn
        // the list on every launch for no change in meaning.
        let a = QueryBuilder.allMailScopeClause(maildirs: ["work", "personal", "work"], excluding: [])
        let b = QueryBuilder.allMailScopeClause(maildirs: ["personal", "work"], excluding: [])
        XCTAssertEqual(a, b)
        XCTAssertEqual(a, #"(path:"personal/**" or path:"work/**")"#)
    }

    func test_emptyMaildirNamesAreDropped() {
        XCTAssertEqual(QueryBuilder.allMailScopeClause(maildirs: ["", "personal"], excluding: []),
                       #"(path:"personal/**")"#)
    }

    /// Fail-open, deliberately: a first run with no accounts configured must not
    /// synthesize a clause that matches nothing and hides every message.
    func test_noAccountsAndNothingToExclude_yieldsNoClause() {
        XCTAssertNil(QueryBuilder.allMailScopeClause(maildirs: [], excluding: []))
        XCTAssertNil(QueryBuilder.allMailScopeClause(maildirs: [""], excluding: []))
    }

    /// Folders can exist before the account list is readable (cold cache) — the
    /// exclusion half still applies on its own.
    func test_exclusionAloneSurvivesAnEmptyAccountList() {
        XCTAssertEqual(QueryBuilder.allMailScopeClause(maildirs: [], excluding: ["work/Trash"]),
                       #"not (folder:"work/Trash")"#)
    }

    func test_pathsWithSpacesStayQuoted() {
        let clause = QueryBuilder.allMailScopeClause(maildirs: ["my mail"],
                                                     excluding: ["my mail/[Gmail]/Sent Mail"])
        XCTAssertEqual(clause,
                       #"(path:"my mail/**") and not (folder:"my mail/[Gmail]/Sent Mail")"#)
    }
}
