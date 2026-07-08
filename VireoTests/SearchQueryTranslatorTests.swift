import XCTest
@testable import Vireo

/// Tests for the friendly-search → notmuch translation. Every rule here was
/// motivated by a real miss (bare `sunfly` finding nothing) or verified against a
/// live notmuch 0.40 index (regex field list, case-sensitivity, no-anchor rule).
final class SearchQueryTranslatorTests: XCTestCase {

    private func t(_ s: String) -> String { SearchQueryTranslator.translate(s) }

    // MARK: bare words

    func test_bareWord_getsPrefixWildcard() {
        XCTAssertEqual(t("sunfly"), "sunfly*")
    }

    func test_multipleBareWords_eachWildcarded() {
        XCTAssertEqual(t("sunfly cargo"), "sunfly* cargo*")
    }

    func test_singleCharacter_leftAlone() {
        XCTAssertEqual(t("a"), "a")
    }

    func test_existingWildcard_untouched() {
        XCTAssertEqual(t("sunfly*"), "sunfly*")
    }

    func test_emailAddressBareToken_wildcarded() {
        // AppState's search-by-sender drops a raw address into the box.
        XCTAssertEqual(t("sales3@sunflycargo.cn"), "sales3@sunflycargo.cn*")
    }

    func test_quotedPhrase_untouched() {
        XCTAssertEqual(t("\"exact phrase here\""), "\"exact phrase here\"")
    }

    func test_operators_passThroughWithoutWildcard() {
        XCTAssertEqual(t("rates or invoices"), "rates* or invoices*")
        XCTAssertEqual(t("foo AND bar"), "foo* AND bar*")
    }

    func test_parenGrouping_handsOff() {
        XCTAssertEqual(t("(from:a or from:b) rates"), "(from:a or from:b) rates*")
    }

    // MARK: field queries

    func test_plainFieldQuery_untouched() {
        XCTAssertEqual(t("from:matt@mattblum.com"), "from:matt@mattblum.com")
    }

    func test_trailingStarOnField_staysNativeWildcard() {
        // Cheaper than regex and case-folded by Xapian — verified working live.
        XCTAssertEqual(t("from:sunfly*"), "from:sunfly*")
    }

    func test_leadingStarOnFrom_becomesCaseInsensitiveRegex() {
        XCTAssertEqual(t("from:*sunflycargo.cn"),
                       "from:/.*[sS][uU][nN][fF][lL][yY][cC][aA][rR][gG][oO]\\.[cC][nN]/")
    }

    func test_innerStarOnSubject_becomesRegex() {
        XCTAssertEqual(t("subject:r*tes"), "subject:/[rR].*[tT][eE][sS]/")
    }

    func test_starOnToField_degradesToPhrase() {
        // notmuch has no to-regex (verified: to:/x/ parses as a term) → phrase contains.
        XCTAssertEqual(t("to:*nationalmachine.co"), "to:\"nationalmachine.co\"")
    }

    func test_explicitRegexValue_untouched() {
        XCTAssertEqual(t("from:/sunfly/"), "from:/sunfly/")
    }

    func test_quotedFieldValue_untouched() {
        XCTAssertEqual(t("subject:\"weekly digest\""), "subject:\"weekly digest\"")
    }

    func test_unknownField_treatedAsPhrase() {
        // "re:hello" isn't a notmuch field — searching it literally beats a Xapian error.
        XCTAssertEqual(t("re:hello"), "\"re:hello\"")
    }

    // MARK: negation

    func test_negatedBareWord() {
        XCTAssertEqual(t("-newsletter"), "not newsletter*")
    }

    func test_negatedField() {
        XCTAssertEqual(t("-from:sunflycargo.cn"), "not from:sunflycargo.cn")
    }

    func test_negatedWildcardField() {
        XCTAssertEqual(t("-from:*cargo.cn"), "not from:/.*[cC][aA][rR][gG][oO]\\.[cC][nN]/")
    }

    // MARK: sugar

    func test_isUnread() { XCTAssertEqual(t("is:unread"), "tag:unread") }
    func test_isStarred() { XCTAssertEqual(t("is:starred"), "tag:flagged") }
    func test_hasAttachment() { XCTAssertEqual(t("has:attachment"), "tag:attachment") }
    func test_inSpam() { XCTAssertEqual(t("in:spam"), "tag:spam") }

    func test_isRead_isAbsenceOfUnreadTag() {
        XCTAssertEqual(t("is:read"), "not tag:unread")
    }

    func test_negatedIsRead_foldsDoubleNegation() {
        XCTAssertEqual(t("-is:read"), "tag:unread")
    }

    func test_relativeDates() {
        XCTAssertEqual(t("newer:7d"), "date:7d..")
        XCTAssertEqual(t("older:1m"), "date:..1m")
    }

    func test_naturalAliases_withBeforeAfter() {
        // The spellings people actually type (Gmail muscle memory + plain English).
        XCTAssertEqual(t("with:attachment"), "tag:attachment")
        XCTAssertEqual(t("before:2026-01-04"), "date:..2026-01-04")
        XCTAssertEqual(t("after:2026-01-04"), "date:2026-01-04..")
    }

    // MARK: field groups — from:(a OR b)

    func test_fieldGroup_expandsToExplicitOr() {
        // notmuch does NOT distribute a field over a group (verified live: 0 hits) —
        // the translator expands it.
        XCTAssertEqual(t("from:(cedarvaleschool OR cedarvaleschoolnews)"),
                       "(from:cedarvaleschool or from:cedarvaleschoolnews)")
    }

    func test_fieldGroup_commaSeparatedAndLowercaseOr() {
        XCTAssertEqual(t("from:(a@x.com, b@y.com)"), "(from:a@x.com or from:b@y.com)")
        XCTAssertEqual(t("tag:(inbox or flagged)"), "(tag:inbox or tag:flagged)")
    }

    func test_fieldGroup_membersGetFullValueTreatment() {
        // Wildcard members become the same regex they'd get standalone.
        XCTAssertEqual(t("from:(*@a.org OR plain@b.com)"),
                       "(from:/.*@[aA]\\.[oO][rR][gG]/ or from:plain@b.com)")
    }

    func test_fieldGroup_negated() {
        XCTAssertEqual(t("-from:(a@x.com OR b@y.com)"),
                       "not (from:a@x.com or from:b@y.com)")
    }

    func test_fieldGroup_composesWithOtherTerms() {
        XCTAssertEqual(t("from:(a@x.com OR b@y.com) has:attachment"),
                       "(from:a@x.com or from:b@y.com) tag:attachment")
    }

    func test_rawParenGroup_stillHandsOff() {
        XCTAssertEqual(t("(from:a@x.com or subject:hi)"), "(from:a@x.com or subject:hi)")
    }

    // MARK: is:newsletter (subscription-store backed)

    func test_isNewsletter_expandsToSubscribedSenders() {
        let out = SearchQueryTranslator.translate(
            "is:newsletter", newsletterSenders: ["news@a.org", "digest@b.com"])
        XCTAssertEqual(out, "(from:news@a.org or from:digest@b.com)")
    }

    func test_isNewsletter_negated() {
        let out = SearchQueryTranslator.translate(
            "-is:newsletter", newsletterSenders: ["news@a.org"])
        XCTAssertEqual(out, "not from:news@a.org")
    }

    func test_isNewsletter_withNoData_matchesNothing() {
        // An empty subscription store must not silently match ALL mail.
        XCTAssertEqual(t("is:newsletter"), "tag:vireo-impossible")
    }

    // MARK: is:human / is:stranger / is:automated (SenderScreener verdict tags)

    func test_isHuman_requiresKnownCorrespondent() {
        // Headers can't tell a person from a scammer typing like one — human
        // means screened, no machinery, AND a sender you actually know.
        XCTAssertEqual(t("is:human"), "(tag:screened and not tag:automated and tag:known)")
    }

    func test_isHuman_negated_wrapsWholeExpression() {
        XCTAssertEqual(t("-is:human"), "not (tag:screened and not tag:automated and tag:known)")
    }

    func test_isStranger_isHumanShapedButUnknown() {
        XCTAssertEqual(t("is:stranger"), "(tag:screened and not tag:automated and not tag:known)")
    }

    func test_isAutomated() {
        XCTAssertEqual(t("is:automated"), "tag:automated")
    }

    // MARK: composition

    func test_realisticCombinedQuery() {
        XCTAssertEqual(
            t("from:*sunflycargo.cn -subject:\"weekly digest\" rates is:unread"),
            "from:/.*[sS][uU][nN][fF][lL][yY][cC][aA][rR][gG][oO]\\.[cC][nN]/ not subject:\"weekly digest\" rates* tag:unread")
    }

    func test_emptyInput() {
        XCTAssertEqual(t(""), "")
    }

    func test_whitespaceOnly() {
        XCTAssertEqual(t("   "), "")
    }
}
