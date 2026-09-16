import XCTest
@testable import Vireo

/// The slash menu's search-as-you-type rule (design review, 0.0.76: "make it
/// searchable immediately... ideally matching synonyms as well"). Pure string
/// matching, no controller/NSTextView involved.
final class SlashCommandFilterTests: XCTestCase {

    private func cmd(_ id: String, title: String, keywords: [String],
                     group: SlashCommandGroup = .formatting) -> SlashCommand {
        SlashCommand(id: id, title: title, subtitle: nil, icon: "circle",
                     group: group, keywords: keywords, run: { _ in })
    }

    func test_emptyQuery_returnsEverythingUnfiltered() {
        let all = [cmd("a", title: "Alpha", keywords: ["alpha"]), cmd("b", title: "Beta", keywords: ["beta"])]
        XCTAssertEqual(SlashCommandFilter.filter(all, query: "").map(\.id), ["a", "b"])
    }

    func test_prefixMatchOnAKeyword() {
        let all = [cmd("bullet", title: "Bulleted List", keywords: ["bullet", "bullets", "list", "ul"])]
        XCTAssertEqual(SlashCommandFilter.filter(all, query: "bul").map(\.id), ["bullet"])
    }

    func test_synonymKeywordMatches_notJustTheTitleWord() {
        // "/quote" should find the Block quote command via its "quote" keyword
        // even though the title itself no longer contains the word "Quote".
        let quote = cmd("quote", title: "Block quote", keywords: ["quote", "blockquote", "citation", "cite"])
        XCTAssertEqual(SlashCommandFilter.filter([quote], query: "quote").map(\.id), ["quote"])
        XCTAssertEqual(SlashCommandFilter.filter([quote], query: "cite").map(\.id), ["quote"])
    }

    func test_caseInsensitive() {
        let all = [cmd("bullet", title: "Bulleted List", keywords: ["bullet"])]
        XCTAssertEqual(SlashCommandFilter.filter(all, query: "BUL").map(\.id), ["bullet"])
    }

    func test_titleSubstringAlsoMatches_notJustKeywordPrefix() {
        let all = [cmd("h1", title: "Heading 1", keywords: ["h1", "heading 1", "heading", "title", "large"])]
        // "eading" is a substring of the title but not a prefix of any keyword.
        XCTAssertEqual(SlashCommandFilter.filter(all, query: "eading").map(\.id), ["h1"])
    }

    func test_noMatch_returnsEmpty() {
        let all = [cmd("bullet", title: "Bulleted List", keywords: ["bullet"])]
        XCTAssertTrue(SlashCommandFilter.filter(all, query: "zzz").isEmpty)
    }

    func test_matchesAcrossBothGroups() {
        let formatting = cmd("bullet", title: "Bulleted List", keywords: ["bullet", "sales"])
        let template = cmd("template-1", title: "Sales Follow-up", keywords: ["sales", "follow", "up"], group: .templates)
        let result = SlashCommandFilter.filter([formatting, template], query: "sales")
        XCTAssertEqual(Set(result.map(\.id)), Set(["bullet", "template-1"]))
    }

    func test_whitespaceOnlyQuery_treatedAsEmpty() {
        let all = [cmd("a", title: "Alpha", keywords: ["alpha"])]
        XCTAssertEqual(SlashCommandFilter.filter(all, query: "  ").map(\.id), ["a"])
    }
}
