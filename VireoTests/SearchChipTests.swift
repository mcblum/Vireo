import XCTest
@testable import Vireo

/// Tests for `SearchChip` — the structured include/exclude search tokens. The
/// chip's `queryToken` must round-trip through `SearchQueryTranslator` to the
/// same notmuch syntax the user could have typed by hand.
final class SearchChipTests: XCTestCase {

    // MARK: token building

    func test_includeChip_buildsFieldToken() {
        let chip = SearchChip(field: "from", value: "sales3@sunflycargo.cn")
        XCTAssertEqual(chip.queryToken, "from:sales3@sunflycargo.cn")
    }

    func test_excludeChip_prependsMinus() {
        let chip = SearchChip(field: "from", value: "sales3@sunflycargo.cn", negated: true)
        XCTAssertEqual(chip.queryToken, "-from:sales3@sunflycargo.cn")
    }

    func test_valueWithSpaces_isQuoted() {
        let chip = SearchChip(field: "subject", value: "weekly digest")
        XCTAssertEqual(chip.queryToken, "subject:\"weekly digest\"")
    }

    func test_embeddedQuotes_areDropped() {
        // Quotes can't be escaped in notmuch query syntax — dropping beats breaking.
        let chip = SearchChip(field: "subject", value: "a \"quoted\" thing")
        XCTAssertEqual(chip.queryToken, "subject:\"a quoted thing\"")
    }

    // MARK: toggling

    func test_toggled_flipsPolarityKeepsIdentity() {
        let chip = SearchChip(field: "from", value: "x@y.com")
        let flipped = chip.toggled()
        XCTAssertTrue(flipped.negated)
        XCTAssertEqual(flipped.id, chip.id)          // stable SwiftUI identity
        XCTAssertFalse(flipped.toggled().negated)    // round-trips
    }

    // MARK: through the translator (what actually reaches notmuch)

    func test_domainChip_translatesToRegex() {
        let chip = SearchChip(field: "from", value: "*sunflycargo.cn")
        XCTAssertEqual(SearchQueryTranslator.translate(chip.queryToken),
                       "from:/.*[sS][uU][nN][fF][lL][yY][cC][aA][rR][gG][oO]\\.[cC][nN]/")
    }

    func test_excludedDomainChip_translatesToNotRegex() {
        let chip = SearchChip(field: "from", value: "*cargo.cn", negated: true)
        XCTAssertEqual(SearchQueryTranslator.translate(chip.queryToken),
                       "not from:/.*[cC][aA][rR][gG][oO]\\.[cC][nN]/")
    }

    func test_plainSenderChip_passesThroughUntouched() {
        let chip = SearchChip(field: "from", value: "matt@mattblum.com", negated: true)
        XCTAssertEqual(SearchQueryTranslator.translate(chip.queryToken),
                       "not from:matt@mattblum.com")
    }

    func test_quotedValueChip_survivesTranslation() {
        let chip = SearchChip(field: "subject", value: "weekly digest", negated: true)
        XCTAssertEqual(SearchQueryTranslator.translate(chip.queryToken),
                       "not subject:\"weekly digest\"")
    }
}
