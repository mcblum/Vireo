import XCTest
@testable import Vireo

/// Query composition rules — especially the "*" hazard: notmuch honors "*" as
/// match-all only as the ENTIRE query; embedded in an expression it degrades to
/// a term wildcard and silently corrupts results (verified against a live
/// index: "(*) AND (from:/a/ or from:/b/)" returned a wrong subset). This bug
/// made a freshly-saved nest show wrong/empty results, since an active nest's
/// scope is all-mail.
final class NotmuchQueryTests: XCTestCase {

    func test_andWithAllMailScope_dropsTheStar() {
        let nest = NotmuchQuery.freeText("(from:/a/ or from:/b/)")
        XCTAssertEqual(NotmuchQuery.freeText("*").and(nest).string, nest.string)
        XCTAssertEqual(nest.and(.freeText("*")).string, nest.string)
    }

    func test_andOfRealQueries_stillParenthesizes() {
        let q = NotmuchQuery.inbox.and(.freeText("from:medium.com"))
        XCTAssertEqual(q.string, "(tag:inbox) AND (from:medium.com)")
    }

    func test_markAllReadOnAllMail_composesToPlainTagQuery() {
        // The pre-existing sibling bug: "Mark All as Read" on All Mail built
        // "(*) AND (tag:unread)" — 1592 messages on the live index vs the true
        // unread count. Now it must compose to the tag query alone.
        XCTAssertEqual(NotmuchQuery.freeText("*").and(.tag("unread")).string, "tag:unread")
    }

    // MARK: - Standard exclusions (excluding)

    func test_excluding_hidesSnoozedByDefault() {
        let q = NotmuchClient.excluding(.inbox)
        XCTAssertTrue(q.contains("not tag:snoozed"))
        XCTAssertTrue(q.contains("not tag:deleted"))
        XCTAssertTrue(q.contains("not tag:spam"))
    }

    func test_excluding_explicitSearchLiftsSnoozedOnly() {
        // The Gmail model: a deliberate search finds snoozed mail — but trash
        // and spam stay hidden (they have their own explicit views).
        let q = NotmuchClient.excluding(.freeText("from:acme"), includeSnoozed: true)
        XCTAssertFalse(q.contains("not tag:snoozed"))
        XCTAssertTrue(q.contains("not tag:deleted"))
        XCTAssertTrue(q.contains("not tag:spam"))
    }

    func test_excluding_snoozedViewOptsInByNamingTheTag() {
        let q = NotmuchClient.excluding(.tag("snoozed"))
        XCTAssertFalse(q.contains("not tag:snoozed"))
    }

    func test_excluding_spamCheckedTagDoesNotOptIntoSpam() {
        let q = NotmuchClient.excluding(.freeText("tag:spam-checked"))
        XCTAssertTrue(q.contains("not tag:spam"))
    }

    func test_excluding_suspectedSpamTagDoesNotOptIntoSpam() {
        // The 0.0.63 heuristic marker: querying it (search suggestions, a future
        // filter) must NOT lift the spam exclusion — suspected mail is inbox
        // mail, and real tag:spam messages stay out of its results.
        let q = NotmuchClient.excluding(.freeText("tag:suspected-spam"))
        XCTAssertTrue(q.contains("not tag:spam"))
    }

    func test_excluding_namingDeletedLiftsTheTrashStrip() {
        // Same contract as spam: a view that names tag:deleted (the Trash
        // folder's contents) must not have its own mail stripped back out.
        let q = NotmuchClient.excluding(.freeText("tag:deleted"))
        XCTAssertFalse(q.contains("not tag:deleted"))
    }

    func test_excluding_deletedPrefixedTagDoesNotOptIn() {
        let q = NotmuchClient.excluding(.freeText("tag:deleted-later"))
        XCTAssertTrue(q.contains("not tag:deleted"))
    }

    // MARK: - in:/with: reveal terms survive the client's exclusion wrap

    func test_excluding_translatedWithSpam_liftsOnlySpam() {
        // The whole point of `with:spam` (reveal-only): its tautology names
        // tag:spam, so the wrap must NOT re-strip spam — a spam-filed message
        // from the searched sender stays findable. Trash stays hidden.
        let q = NotmuchClient.excluding(
            .freeText(SearchQueryTranslator.translate("from:boss@x.com with:spam")))
        // The tautology itself contains "or not tag:spam" — what must be
        // absent is the wrap's APPENDED strip (" and not tag:spam").
        XCTAssertFalse(q.contains(" and not tag:spam"))
        XCTAssertTrue(q.contains(" and not tag:deleted"))
    }

    func test_excluding_plainFrom_keepsSpamAndTrashHidden() {
        // The control: without with:/in:, the same search stays excluded —
        // that pair (this test + the one above) is the findable/not-findable
        // contract at the string level.
        let q = NotmuchClient.excluding(
            .freeText(SearchQueryTranslator.translate("from:boss@x.com")))
        XCTAssertTrue(q.contains(" and not tag:spam"))
        XCTAssertTrue(q.contains(" and not tag:deleted"))
    }

    func test_excluding_translatedInTrash_liftsDeleted() {
        // `in:trash` scopes to the trash folders OR tag:deleted — the tag
        // mention must survive the wrap or the scope would strip its own mail.
        let q = NotmuchClient.excluding(
            .freeText(SearchQueryTranslator.translate("in:trash",
                                                      trashFolderPaths: ["acct/Trash"])))
        XCTAssertFalse(q.contains(" and not tag:deleted"))
        XCTAssertTrue(q.contains(" and not tag:spam"))
    }

    // MARK: - Fallen (BACKUPS.md §2.2 — vault-only mail hidden everywhere
    // except a query that names the tag explicitly)

    func test_excluding_hidesFallenByDefault() {
        let q = NotmuchClient.excluding(.inbox)
        XCTAssertTrue(q.contains("not tag:vireo::fallen"))
    }

    func test_excluding_fallenViewOptsInByNamingTheTag() {
        let q = NotmuchClient.excluding(.tag("vireo::fallen"))
        XCTAssertFalse(q.contains("not tag:vireo::fallen"))
    }

    // MARK: - folderContents (Spam/Trash folder views show their contents)

    func test_folderContents_namesBothExcludeTags() {
        // A junk/trash folder's mail is tagged spam/deleted — the query must
        // name both tags (lifting notmuch's exclude_tags) or the view shows
        // an empty pane over a full folder.
        let q = NotmuchQuery.folderContents("acct/[Gmail]/Spam")
        XCTAssertTrue(q.string.contains("folder:\"acct/[Gmail]/Spam\""))
        XCTAssertTrue(q.string.contains("tag:spam or not tag:spam"))
        XCTAssertTrue(q.string.contains("tag:deleted or not tag:deleted"))
    }

    func test_excluding_folderContents_stripsNeitherTag() {
        // End to end: the composed list selector for a Spam folder view keeps
        // its spam- and deleted-tagged contents visible. The strips excluding()
        // appends are "and not tag:…" — distinct from the query's own
        // "or not tag:…" tautology halves.
        let q = NotmuchClient.excluding(.folderContents("acct/Spam"))
        XCTAssertFalse(q.contains("and not tag:spam"))
        XCTAssertFalse(q.contains("and not tag:deleted"))
        XCTAssertTrue(q.contains("and not tag:snoozed"))   // snoozed still hides
    }

    // MARK: - unexcludedSelector (View Raw Source must reach spam/trash too)

    func test_unexcludedSelector_namesBothExcludeTags() {
        // notmuch lifts a tag's default exclusion only when the tag is named
        // literally in the query text — mentioning both here (in an always-true
        // clause) is what makes the id lookup reach a trashed or spam message.
        let q = NotmuchClient.unexcludedSelector(forMessageID: "abc@example.com")
        XCTAssertTrue(q.contains("tag:deleted"))
        XCTAssertTrue(q.contains("tag:spam"))
    }

    func test_unexcludedSelector_containsTheIdTerm() {
        let q = NotmuchClient.unexcludedSelector(forMessageID: "a.\"b\"@c")
        XCTAssertTrue(q.contains(NotmuchClient.idTerm("a.\"b\"@c")))
    }
}
