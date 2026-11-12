import XCTest
@testable import Vireo

/// The `/emoji` picker's pure pieces: the catalog, search ranking, the
/// most-used store, grid movement, the browse/search content, the mid-line
/// trigger and horizontal placement. The defaults store is the per-test
/// isolated one (TestBundleObserver).
final class EmojiPickerTests: XCTestCase {

    private let catalog = EmojiCatalog.all

    // MARK: Catalog

    func test_catalog_holdsCommonEmoji_flagsIncluded_andNoDuplicates() {
        let emoji = catalog.map(\.emoji)
        for expected in ["😀", "😂", "👍", "🎉", "🔥", "❤\u{FE0F}", "✅", "🇫🇷", "🇺🇸"] {
            XCTAssertTrue(emoji.contains(expected), "missing \(expected)")
        }
        XCTAssertEqual(Set(emoji).count, emoji.count)
        XCTAssertGreaterThan(emoji.count, 1000)
        XCTAssertEqual(catalog.first?.emoji, "😀", "faces lead the browse view")
    }

    func test_catalog_leavesOutSkinToneModifiersAndBareLetters() {
        let emoji = Set(catalog.map(\.emoji))
        XCTAssertFalse(emoji.contains("\u{1F3FD}"), "a skin-tone swatch is not pickable")
        XCTAssertFalse(emoji.contains("\u{1F1EB}"), "a lone regional indicator is not a flag")
        XCTAssertFalse(emoji.contains { $0 == "#" || $0 == "1" })
    }

    func test_catalog_namesAreLowercaseAndFlagsAreNamedByCountry() {
        XCTAssertEqual(catalog.first { $0.emoji == "😂" }?.name, "face with tears of joy")
        XCTAssertEqual(catalog.first { $0.emoji == "🇫🇷" }?.name, "flag france")
    }

    // MARK: Search

    func test_search_emptyQueryReturnsNothing() {
        XCTAssertEqual(EmojiSearch.results(for: "  ", in: catalog), [])
    }

    func test_search_findsByUnicodeNameAndByAlias() {
        XCTAssertEqual(EmojiSearch.results(for: "thumbs up", in: catalog).first?.emoji, "👍")
        XCTAssertEqual(EmojiSearch.results(for: "tada", in: catalog).first?.emoji, "🎉")
        XCTAssertTrue(EmojiSearch.results(for: "lol", in: catalog).prefix(2).map(\.emoji).contains("😂"))
        XCTAssertTrue(EmojiSearch.results(for: "FRANCE", in: catalog).map(\.emoji).contains("🇫🇷"))
    }

    func test_search_everyWordMustMatchAWordPrefix() {
        let hits = EmojiSearch.results(for: "fac joy", in: catalog).map(\.emoji)
        XCTAssertTrue(hits.contains("😂"))
        XCTAssertFalse(hits.contains("😀"), "\"joy\" is not in grinning face")
        XCTAssertEqual(EmojiSearch.results(for: "zzzqqq", in: catalog), [])
    }

    func test_search_anExactAliasBeatsALooserMatch_andUsageBreaksTies() {
        let small = [
            EmojiEntry(emoji: "A", name: "heart with arrow", keywords: []),
            EmojiEntry(emoji: "B", name: "red thing", keywords: ["heart"]),
            EmojiEntry(emoji: "C", name: "heart decoration", keywords: []),
        ]
        XCTAssertEqual(EmojiSearch.results(for: "heart", in: small).map(\.emoji), ["B", "A", "C"])
        XCTAssertEqual(EmojiSearch.results(for: "heart", in: small, usage: ["C": 3]).map(\.emoji),
                       ["B", "C", "A"], "among equal matches the one you use comes first")
    }

    func test_search_isCapped() {
        XCTAssertLessThanOrEqual(EmojiSearch.results(for: "f", in: catalog).count, EmojiSearch.maxResults)
    }

    // MARK: Most used

    func test_usage_ordersByCountThenByRecency() {
        let t0 = Date(timeIntervalSince1970: 1_000)
        EmojiUsageStore.record("👍", now: t0)
        EmojiUsageStore.record("🎉", now: t0.addingTimeInterval(10))
        EmojiUsageStore.record("🔥", now: t0.addingTimeInterval(20))
        EmojiUsageStore.record("👍", now: t0.addingTimeInterval(30))

        XCTAssertEqual(EmojiUsageStore.frequent(), ["👍", "🔥", "🎉"])
        XCTAssertEqual(EmojiUsageStore.counts()["👍"], 2)
        XCTAssertEqual(EmojiUsageStore.frequent(limit: 1), ["👍"])
    }

    func test_usage_startsEmpty() {
        XCTAssertEqual(EmojiUsageStore.frequent(), [])
    }

    // MARK: Content

    func test_content_browseLeadsWithFrequentlyUsed_thenEverything() {
        let content = EmojiPickerContent.make(query: "", catalog: catalog,
                                              frequent: ["🎉", "not-an-emoji", "👍"], usage: [:])
        XCTAssertEqual(content.sections.map(\.title), ["Frequently used", "All emoji"])
        XCTAssertEqual(content.sections[0].entries.map(\.emoji), ["🎉", "👍"])
        XCTAssertEqual(content.sections[1].entries.count, catalog.count)
        XCTAssertEqual(content.flat.first?.emoji, "🎉")
    }

    func test_content_browseWithNoHistoryIsOneUntitledSection() {
        let content = EmojiPickerContent.make(query: "", catalog: catalog, frequent: [], usage: [:])
        XCTAssertEqual(content.sections.map(\.title), [nil])
    }

    func test_content_aQueryShowsOnlyResults() {
        let content = EmojiPickerContent.make(query: "tada", catalog: catalog, frequent: ["👍"], usage: [:])
        XCTAssertEqual(content.sections.count, 1)
        XCTAssertEqual(content.flat.first?.emoji, "🎉")
    }

    // MARK: Grid movement

    func test_grid_sidewaysStepsThroughTheListAndStopsAtTheEnds() {
        XCTAssertEqual(EmojiGrid.move(from: 0, dx: 1, dy: 0, sections: [3, 20], columns: 8), 1)
        XCTAssertEqual(EmojiGrid.move(from: 2, dx: 1, dy: 0, sections: [3, 20], columns: 8), 3,
                       "right from a section's last cell enters the next section")
        XCTAssertEqual(EmojiGrid.move(from: 0, dx: -1, dy: 0, sections: [3, 20], columns: 8), 0)
        XCTAssertEqual(EmojiGrid.move(from: 22, dx: 1, dy: 0, sections: [3, 20], columns: 8), 22)
    }

    func test_grid_downKeepsTheColumnAcrossAShortSectionRow() {
        // Section 0: indices 0-2 (one short row). Section 1: 3-10, 11-18, 19-22.
        XCTAssertEqual(EmojiGrid.move(from: 1, dx: 0, dy: 1, sections: [3, 20], columns: 8), 4)
        XCTAssertEqual(EmojiGrid.move(from: 4, dx: 0, dy: 1, sections: [3, 20], columns: 8), 12)
        XCTAssertEqual(EmojiGrid.move(from: 9, dx: 0, dy: -1, sections: [3, 20], columns: 8), 2,
                       "up into a short row lands on its last cell")
        XCTAssertEqual(EmojiGrid.move(from: 18, dx: 0, dy: 1, sections: [3, 20], columns: 8), 22)
    }

    func test_grid_upFromTheFirstRowAndDownFromTheLastStayPut() {
        XCTAssertEqual(EmojiGrid.move(from: 1, dx: 0, dy: -1, sections: [3, 20], columns: 8), 1)
        XCTAssertEqual(EmojiGrid.move(from: 20, dx: 0, dy: 1, sections: [3, 20], columns: 8), 20)
        XCTAssertEqual(EmojiGrid.move(from: 5, dx: 0, dy: 1, sections: [], columns: 8), 0)
    }

    // MARK: Slash menu entry + mid-line trigger

    func test_emojiCommand_answersToEmoji_andSitsInItsOwnGroup() {
        let cmd = RichTextController.emojiSlashCommand
        XCTAssertEqual(cmd.group, .insert)
        XCTAssertEqual(SlashCommandFilter.filter([cmd] + RichTextController.slashCommands, query: "emoji").map(\.id),
                       ["emoji"])
        XCTAssertEqual(SlashCommandGroup.allCases, [.formatting, .insert, .templates])
    }

    func test_inlineTrigger_opensForEmojiAfterASpace_andNothingElse() {
        XCTAssertTrue(SlashTrigger.shouldOpenInline(textBefore: "see you then ", query: "em"))
        XCTAssertTrue(SlashTrigger.shouldOpenInline(textBefore: "see you then ", query: "Emoji"))
        XCTAssertFalse(SlashTrigger.shouldOpenInline(textBefore: "see you then ", query: "e"),
                       "one letter is too eager: \"cd /etc\"")
        XCTAssertFalse(SlashTrigger.shouldOpenInline(textBefore: "cd ", query: "etc"))
        XCTAssertFalse(SlashTrigger.shouldOpenInline(textBefore: "see notes ", query: "bullet"))
        XCTAssertFalse(SlashTrigger.shouldOpenInline(textBefore: "word", query: "emoji"), "mid-word")
        XCTAssertFalse(SlashTrigger.shouldOpenInline(textBefore: "", query: "emoji"),
                       "line start is the ordinary rule's job")
        XCTAssertFalse(SlashTrigger.shouldOpenInline(textBefore: "a ", query: "emojis"))
    }

    // MARK: Search field keys

    func test_keys_arrowsWalkTheGrid_returnAndTabInsert_escapeCloses() {
        func action(_ s: Selector, empty: Bool = false) -> EmojiPickerKeyAction {
            EmojiPickerKeyAction.action(for: s, queryIsEmpty: empty)
        }
        XCTAssertEqual(action(#selector(NSResponder.moveDown(_:))), .move(dx: 0, dy: 1))
        XCTAssertEqual(action(#selector(NSResponder.moveLeft(_:))), .move(dx: -1, dy: 0))
        XCTAssertEqual(action(#selector(NSResponder.insertNewline(_:))), .commit)
        XCTAssertEqual(action(#selector(NSResponder.insertTab(_:))), .commit)
        XCTAssertEqual(action(#selector(NSResponder.cancelOperation(_:))), .close)
        XCTAssertEqual(action(#selector(NSResponder.cancelOperation(_:)), empty: true), .close)
    }

    func test_keys_deleteEditsTheSearch_andClosesOnlyWhenItIsEmpty() {
        let delete = #selector(NSResponder.deleteBackward(_:))
        XCTAssertEqual(EmojiPickerKeyAction.action(for: delete, queryIsEmpty: false), .passThrough)
        XCTAssertEqual(EmojiPickerKeyAction.action(for: delete, queryIsEmpty: true), .close)
        XCTAssertEqual(EmojiPickerKeyAction.action(for: #selector(NSResponder.selectAll(_:)), queryIsEmpty: false),
                       .passThrough, "select all belongs to the search field, never the message")
    }

    // MARK: Placement

    func test_originX_staysAtTheCaretUntilItWouldLeaveTheEditor() {
        XCTAssertEqual(EmojiPickerMenu.originX(caretMinX: 40, menuWidth: 272, available: 600), 40)
        XCTAssertEqual(EmojiPickerMenu.originX(caretMinX: 500, menuWidth: 272, available: 600), 320)
        XCTAssertEqual(EmojiPickerMenu.originX(caretMinX: 500, menuWidth: 272, available: 0), 500,
                       "unknown width: do not guess")
        XCTAssertEqual(EmojiPickerMenu.originX(caretMinX: 50, menuWidth: 272, available: 200), 0)
    }
}
