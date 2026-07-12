import XCTest
@testable import Vireo

/// Tests for `SearchEditing` — the pure keystroke decisions behind the shared
/// search editing core (SearchEditorCore): the two-step backspace chip walk
/// and Enter/space promotion of a trailing `field:value` token.
final class SearchEditingTests: XCTestCase {

    private let chips = [
        SearchChip(field: "from", value: "kess@example.com"),
        SearchChip(field: "tag", value: "spam", negated: true),
    ]

    // MARK: two-step backspace

    func test_backspace_unarmed_armsLastChip() {
        // Arrange / Act
        let step = SearchEditing.backspaceStep(chips: chips, armed: nil)

        // Assert — first press only arms; nothing is removed yet.
        XCTAssertNil(step.remove)
        XCTAssertEqual(step.arm, chips.last?.id)
    }

    func test_backspace_armed_removesTheArmedChip() {
        let step = SearchEditing.backspaceStep(chips: chips, armed: chips[0].id)

        XCTAssertEqual(step.remove?.id, chips[0].id)
    }

    func test_backspace_staleArmedID_reArmsInsteadOfRemoving() {
        // The armed chip can vanish underneath (⨯ click, clear) — a stale id
        // must fall back to arming, never remove some other chip.
        let step = SearchEditing.backspaceStep(chips: chips, armed: UUID())

        XCTAssertNil(step.remove)
        XCTAssertEqual(step.arm, chips.last?.id)
    }

    // MARK: Enter/space promotion

    func test_promotion_trailingToken_becomesChipAndLeavesHead() throws {
        let promotion = try XCTUnwrap(SearchEditing.promotion(of: "is:unread from:kess@example.com"))

        XCTAssertEqual(promotion.head, "is:unread")
        XCTAssertEqual(promotion.chip.field, "from")
        XCTAssertEqual(promotion.chip.value, "kess@example.com")
        XCTAssertFalse(promotion.chip.negated)
    }

    func test_promotion_onlyToken_leavesEmptyHead() throws {
        let promotion = try XCTUnwrap(SearchEditing.promotion(of: "from:kess@example.com"))

        XCTAssertEqual(promotion.head, "")
    }

    func test_promotion_preservesNegation() throws {
        let promotion = try XCTUnwrap(SearchEditing.promotion(of: "-tag:spam"))

        XCTAssertEqual(promotion.chip.field, "tag")
        XCTAssertTrue(promotion.chip.negated)
    }

    func test_promotion_bareWord_isNotPromotable() {
        // The key must fall through to its normal behavior (Return applies the
        // search, space keeps typing).
        XCTAssertNil(SearchEditing.promotion(of: "sunfly"))
        XCTAssertNil(SearchEditing.promotion(of: ""))
    }

    // MARK: live-count carry-over on a suggestion reshuffle

    func test_prunedCounts_keepsSurvivingIDs_dropsTheRest() {
        // Arrange — two priced rows; the reshuffle keeps one and adds a new one.
        let counts = ["from:|sender contains": 12, "to:|recipient contains": 3]

        // Act
        let pruned = SearchEditing.prunedCounts(counts,
                                                keeping: ["from:|sender contains", "is:unread|unread mail"])

        // Assert — the surviving row keeps its last-known count (renders while
        // the fresh pass runs); the departed row's count is gone; the new row
        // starts blank (no entry).
        XCTAssertEqual(pruned, ["from:|sender contains": 12])
    }

    func test_prunedCounts_emptySuggestionSet_clearsEverything() {
        let pruned = SearchEditing.prunedCounts(["a": 1, "b": 2], keeping: [])

        XCTAssertTrue(pruned.isEmpty)
    }

    // MARK: before:/after: calendar day → chip

    func test_dateChip_formatsDayAndCarriesField() {
        // A fixed calendar day (2026-01-04, UTC-noon so no zone flips it).
        var comps = DateComponents()
        comps.year = 2026; comps.month = 1; comps.day = 4; comps.hour = 12
        comps.timeZone = TimeZone.current
        let day = Calendar.current.date(from: comps)!

        let chip = SearchEditing.dateChip(day, for: (field: "before", negated: false))

        XCTAssertEqual(chip.field, "before")
        XCTAssertEqual(chip.value, "2026-01-04")
        XCTAssertFalse(chip.negated)
    }

    func test_dateChip_preservesNegation() {
        let chip = SearchEditing.dateChip(Date(), for: (field: "after", negated: true))

        XCTAssertEqual(chip.field, "after")
        XCTAssertTrue(chip.negated)
    }
}
