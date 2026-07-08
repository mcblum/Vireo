import XCTest
import AppKit
@testable import Vireo

/// The Nest icon vocabulary. An invalid SF Symbol name renders as a silent
/// blank cell in the picker, so every entry must resolve on this OS.
final class NestStyleTests: XCTestCase {

    func test_everySymbol_resolvesToARealSFSymbol() {
        let invalid = NestStyle.symbols.filter {
            NSImage(systemSymbolName: $0, accessibilityDescription: nil) == nil
        }
        XCTAssertEqual(invalid, [], "Unresolvable SF Symbols: \(invalid)")
    }

    func test_noDuplicateSymbolsAcrossCategories() {
        let all = NestStyle.symbols
        let dupes = Dictionary(grouping: all, by: { $0 }).filter { $1.count > 1 }.keys.sorted()
        XCTAssertEqual(dupes, [], "Symbols listed in more than one category: \(dupes)")
    }

    func test_defaultIcon_isInTheSet() {
        XCTAssertTrue(NestStyle.symbols.contains(NestStyle.defaultIcon))
    }

    func test_everyKeywordSymbol_isInTheCuratedSet() {
        let all = Set(NestStyle.symbols)
        let strays = NestStyle.keywords.values.flatMap { $0 }.filter { !all.contains($0) }
        XCTAssertEqual(strays, [], "Keyword aliases point at symbols not in the set: \(strays)")
    }

    func test_search_matchesAliases_namesAndCategories() {
        XCTAssertTrue(NestStyle.search("puppy").contains("dog"))
        XCTAssertTrue(NestStyle.search("money").contains("banknote"))
        XCTAssertTrue(NestStyle.search("env").contains("envelope"))       // name substring
        XCTAssertTrue(NestStyle.search("animals").contains("pawprint"))   // category name
        // Keyword prefix works too — "birth" should already surface the cake.
        XCTAssertTrue(NestStyle.search("birth").contains("birthday.cake"))
        XCTAssertTrue(NestStyle.search("personal").contains("person.crop.circle"))
        XCTAssertTrue(NestStyle.search("user").contains("person"))
        XCTAssertTrue(NestStyle.search("human").contains("person.2"))
        XCTAssertTrue(NestStyle.search("group").contains("person.3"))
        XCTAssertTrue(NestStyle.search("people").contains("person"))      // category name
        XCTAssertTrue(NestStyle.search("pets").contains("pawprint"))
        XCTAssertTrue(NestStyle.search("letter").contains("a.circle"))    // category name
        XCTAssertTrue(NestStyle.search("number").contains("1.circle"))    // category name
        XCTAssertTrue(NestStyle.search("check").contains("checkmark.seal"))
        XCTAssertEqual(NestStyle.search("   "), [])
        XCTAssertEqual(NestStyle.search("zzzznothing"), [])
    }

    func test_search_neverReturnsDuplicates() {
        // "bird" matches the symbol name AND the animal keyword set.
        let hits = NestStyle.search("bird")
        XCTAssertEqual(hits.count, Set(hits).count)
    }

    func test_paletteKeys_areUniqueAndResolve() {
        let keys = NestStyle.palette.map(\.key)
        XCTAssertEqual(Set(keys).count, keys.count)
        for key in keys { XCTAssertNotNil(NestStyle.color(forKey: key)) }
        XCTAssertNil(NestStyle.color(forKey: nil))
        XCTAssertNil(NestStyle.color(forKey: "not-a-color"))
    }
}
