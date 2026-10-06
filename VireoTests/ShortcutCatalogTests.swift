import XCTest
@testable import Vireo

/// The Keyboard Shortcuts reference (Edit ▸ Keyboard Shortcuts…) renders straight
/// from `ShortcutCatalog`. These pin the catalog's shape and the entries whose
/// bindings are load-bearing elsewhere — if a pinned row changes here, the code
/// the catalog cites (and the reference sheet) must be changing with it.
final class ShortcutCatalogTests: XCTestCase {

    func testCatalogIsNonEmptyAndWellFormed() {
        XCTAssertFalse(ShortcutCatalog.sections.isEmpty)
        for section in ShortcutCatalog.sections {
            XCTAssertFalse(section.title.isEmpty)
            XCTAssertFalse(section.entries.isEmpty, "empty section: \(section.title)")
            for entry in section.entries {
                XCTAssertFalse(entry.action.isEmpty, "blank action in \(section.title)")
                XCTAssertFalse(entry.keys.isEmpty, "blank keys for \(entry.action)")
            }
        }
    }

    func testActionsAreUniqueWithinEachSection() {
        // `ShortcutEntry.id` is the action string — ForEach needs it unique per section.
        for section in ShortcutCatalog.sections {
            let ids = section.entries.map(\.id)
            XCTAssertEqual(ids.count, Set(ids).count,
                           "duplicate action in \(section.title): \(ids)")
        }
    }

    /// Single-key triage must mirror ThreadListActions.handleTriageChar exactly.
    func testTriageSectionMatchesTheHandlerKeys() {
        let triage = section("Triage")
        XCTAssertEqual(keys(for: "Archive", in: triage), "E")
        XCTAssertEqual(keys(for: "Trash", in: triage), "# / ⌫")
        XCTAssertEqual(keys(for: "Flag / unflag", in: triage), "S")
        XCTAssertEqual(keys(for: "Mark read / unread", in: triage), "U")
        XCTAssertEqual(keys(for: "Reply", in: triage), "R")
        XCTAssertEqual(keys(for: "Reply all", in: triage), "A")
        XCTAssertEqual(keys(for: "Forward", in: triage), "F")
    }

    func testPinnedEntriesAcrossSections() {
        XCTAssertEqual(keys(for: "Next / previous (vim style)", in: section("Navigation")), "J / K")
        XCTAssertEqual(keys(for: "Send", in: section("Compose")), "⌘↩")
        XCTAssertEqual(keys(for: "Add a link", in: section("Compose")), "⌘K")
        XCTAssertEqual(keys(for: "Settings", in: section("Everywhere")), "⌘,")
        // The window's own shortcut — keep in step with KeyboardShortcutsCommand.
        XCTAssertEqual(keys(for: "Keyboard shortcuts", in: section("Everywhere")), "⌘/")
    }

    // MARK: - Helpers

    private func section(_ title: String) -> ShortcutSection {
        guard let s = ShortcutCatalog.sections.first(where: { $0.title == title }) else {
            XCTFail("missing section: \(title)")
            return ShortcutSection(title: title, footnote: nil,
                                   entries: [ShortcutEntry(action: "missing", keys: "missing")])
        }
        return s
    }

    private func keys(for action: String, in section: ShortcutSection) -> String? {
        section.entries.first(where: { $0.action == action })?.keys
    }
}
