import XCTest
@testable import Vireo

/// Invariants on the static slash-command catalog itself (design review,
/// 0.0.76: display order — lists and block quote lead, Small moves last —
/// and subtitles that only restate the title are dropped).
final class SlashCommandsCatalogTests: XCTestCase {

    func test_displayOrder_listsAndBlockQuoteLeadSmallIsLast() {
        XCTAssertEqual(RichTextController.slashCommands.map(\.id),
                       ["bullet", "numbered", "quote", "h1", "h2", "code", "text", "small"])
    }

    func test_everyStaticCommandIsInTheFormattingGroup() {
        XCTAssertTrue(RichTextController.slashCommands.allSatisfy { $0.group == .formatting })
    }

    func test_quoteIsRenamedBlockQuote() {
        let quote = RichTextController.slashCommands.first { $0.id == "quote" }
        XCTAssertEqual(quote?.title, "Block quote")
    }

    // Subtitles that would only restate a now-self-explanatory title are nil.
    func test_redundantSubtitlesAreDropped() {
        let byID = Dictionary(uniqueKeysWithValues: RichTextController.slashCommands.map { ($0.id, $0) })
        XCTAssertNil(byID["bullet"]?.subtitle)
        XCTAssertNil(byID["numbered"]?.subtitle)
        XCTAssertNil(byID["quote"]?.subtitle)
        XCTAssertNil(byID["code"]?.subtitle)
    }

    func test_informativeSubtitlesAreKept() {
        let byID = Dictionary(uniqueKeysWithValues: RichTextController.slashCommands.map { ($0.id, $0) })
        XCTAssertNotNil(byID["h1"]?.subtitle)
        XCTAssertNotNil(byID["h2"]?.subtitle)
        XCTAssertNotNil(byID["small"]?.subtitle)
    }

    /// A shared keyword between two genuinely different commands is a real
    /// ambiguity (H2 and Small both claiming "small" — fixed 0.0.76, H2 uses
    /// "sub" instead). A shared keyword between naturally-related commands
    /// (bullet/numbered both answering to "list"; H1/H2 both answering to
    /// "heading") is fine — the query is inherently ambiguous and showing
    /// both is correct, so this only flags collisions OUTSIDE that allowlist.
    func test_noAccidentalCrossConcernKeywordCollision() {
        let relatedFamilies: [Set<String>] = [["bullet", "numbered"], ["h1", "h2"]]
        func related(_ a: String, _ b: String) -> Bool {
            relatedFamilies.contains { $0.contains(a) && $0.contains(b) }
        }
        var seen: [String: String] = [:]   // keyword -> owning command id
        for cmd in RichTextController.slashCommands {
            for kw in cmd.keywords {
                if let existing = seen[kw], existing != cmd.id, !related(existing, cmd.id) {
                    XCTFail("keyword '\(kw)' is claimed by both '\(existing)' and '\(cmd.id)'")
                }
                seen[kw] = cmd.id
            }
        }
    }

    func test_synonymsPresent_forTheKeywordsTheReviewCalledOut() {
        let byID = Dictionary(uniqueKeysWithValues: RichTextController.slashCommands.map { ($0.id, $0) })
        XCTAssertTrue(byID["bullet"]?.keywords.contains("bullets") ?? false)
        XCTAssertTrue(byID["numbered"]?.keywords.contains("steps") ?? false)
        XCTAssertTrue(byID["quote"]?.keywords.contains("cite") ?? false)
        XCTAssertTrue(byID["code"]?.keywords.contains("mono") ?? false)
        XCTAssertTrue(byID["code"]?.keywords.contains("pre") ?? false)
    }
}
