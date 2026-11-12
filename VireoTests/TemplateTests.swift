import XCTest
@testable import Vireo

/// Compose templates (0.0.55): the Signature persistence split with the nouns
/// changed — metadata in config.json, keyed-archive bodies via TemplateStore —
/// plus the slash-menu surface (keywords from the name, provider injection,
/// filtering).
final class TemplateTests: XCTestCase {

    private var tempDir: URL!

    override func setUpWithError() throws {
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("template-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: tempDir)
    }

    // MARK: - Store round-trip

    func testBodyRoundTripsWithCustomAttributes() throws {
        let store = TemplateStore(directory: tempDir)
        let id = UUID()
        let body = NSMutableAttributedString()
        body.append(NSAttributedString(string: "Thanks for reaching out!\n", attributes: [
            .pmBlock: BlockStyle.body.rawValue, .font: EditorFont.body,
        ]))
        body.append(NSAttributedString(string: "the fine print", attributes: [
            .pmBlock: BlockStyle.quote.rawValue,
            .paragraphStyle: BlockStyle.quote.paragraphStyle(),
            .font: EditorFont.body,
        ]))
        store.saveBody(body, for: id)
        let back = try XCTUnwrap(store.loadBody(for: id))
        XCTAssertEqual(back.string, body.string)
        let quoteLoc = ("Thanks for reaching out!\n" as NSString).length
        XCTAssertEqual(back.attribute(.pmBlock, at: quoteLoc, effectiveRange: nil) as? String,
                       BlockStyle.quote.rawValue)
    }

    func testMissingBodyFileLoadsAsNil() {
        XCTAssertNil(TemplateStore(directory: tempDir).loadBody(for: UUID()))
    }

    func testDeleteRemovesTheBodyFile() {
        let store = TemplateStore(directory: tempDir)
        let id = UUID()
        store.saveBody(NSAttributedString(string: "x"), for: id)
        XCTAssertNotNil(store.loadBody(for: id))
        store.deleteBody(for: id)
        XCTAssertNil(store.loadBody(for: id))
    }

    // MARK: - Metadata codec

    func testCodableFormIsMetadataOnly() throws {
        var tpl = Template(id: UUID(), name: "Intro")
        tpl.body = NSAttributedString(string: "should not serialize")
        let data = try JSONEncoder().encode(tpl)
        let json = try XCTUnwrap(String(data: data, encoding: .utf8))
        XCTAssertFalse(json.contains("should not serialize"))
        let back = try JSONDecoder().decode(Template.self, from: data)
        XCTAssertEqual(back.id, tpl.id)
        XCTAssertEqual(back.name, "Intro")
        XCTAssertEqual(back.body.length, 0)
    }

    func testOldConfigWithoutTemplatesKeyDecodes() throws {
        let old = #"{"servers":[],"accounts":[]}"#
        let cfg = try ConfigFile.parse(old)
        XCTAssertTrue(cfg.templates.isEmpty)
    }

    func testConfigCarriesTemplateMetadata() throws {
        let tpl = Template(id: UUID(), name: "Follow-up")
        let cfg = MailConfig(servers: [], accounts: [], templates: [tpl])
        let back = try ConfigFile.parse(ConfigFile.jsonString(cfg))
        XCTAssertEqual(back.templates.map(\.name), ["Follow-up"])
    }

    // MARK: - Slash keywords

    func testSlashKeywordsAreLowercasedNameWords() {
        let tpl = Template(id: UUID(), name: "Intro Call — v2!")
        XCTAssertEqual(tpl.slashKeywords, ["intro", "call", "v2"])
    }

    // MARK: - Drag-reorder arithmetic (pure, SidebarDnD slot semantics)

    private func tpl(_ name: String, folder: String? = nil) -> Template {
        var t = Template(id: UUID(), name: name)
        t.folder = folder
        return t
    }

    func testReorderWithinSectionDownwardAdjustsForRemoval() {
        let a = tpl("A"), b = tpl("B"), c = tpl("C")
        // Drag A to the slot AFTER C (pre-removal insertion index 3).
        let out = AppState.reorderedTemplates([a, b, c], moving: a.id,
                                              toFolder: nil, atIndex: 3)
        XCTAssertEqual(out?.map(\.name), ["B", "C", "A"])
        // Drag C to slot 0.
        let out2 = AppState.reorderedTemplates([a, b, c], moving: c.id,
                                               toFolder: nil, atIndex: 0)
        XCTAssertEqual(out2?.map(\.name), ["C", "A", "B"])
    }

    func testMoveIntoFolderAppendsAndAtSlotInserts() {
        let a = tpl("A"), x = tpl("X", folder: "Work"), y = tpl("Y", folder: "Work")
        // Drop onto the folder header → append (nil slot).
        let out = AppState.reorderedTemplates([a, x, y], moving: a.id,
                                              toFolder: "Work", atIndex: nil)
        XCTAssertEqual(out?.filter { $0.folder == "Work" }.map(\.name), ["X", "Y", "A"])
        // Drop into the expanded rows at slot 1 → between X and Y.
        let out2 = AppState.reorderedTemplates([a, x, y], moving: a.id,
                                               toFolder: "Work", atIndex: 1)
        XCTAssertEqual(out2?.filter { $0.folder == "Work" }.map(\.name), ["X", "A", "Y"])
        XCTAssertEqual(out2?.first { $0.name == "A" }?.folder, "Work")
    }

    func testMoveToTopLevelFromFolder() {
        let a = tpl("A"), x = tpl("X", folder: "Work")
        let out = AppState.reorderedTemplates([a, x], moving: x.id,
                                              toFolder: nil, atIndex: 0)
        XCTAssertEqual(out?.filter { $0.folder == nil }.map(\.name), ["X", "A"])
        XCTAssertNil(out?.first { $0.name == "X" }?.folder)
    }

    func testNoOpMoveReturnsNil() {
        let a = tpl("A")
        XCTAssertNil(AppState.reorderedTemplates([a], moving: a.id,
                                                 toFolder: nil, atIndex: nil))
        XCTAssertNil(AppState.reorderedTemplates([a], moving: UUID(),
                                                 toFolder: "Work", atIndex: nil))
    }

    func testFolderOrderRoundTripsThroughConfig() throws {
        let cfg = MailConfig(servers: [], accounts: [],
                             templates: [tpl("A", folder: "Zeta"), tpl("B", folder: "Alpha")],
                             templateFolderOrder: ["Zeta", "Alpha"])
        let back = try ConfigFile.parse(ConfigFile.jsonString(cfg))
        XCTAssertEqual(back.templateFolderOrder, ["Zeta", "Alpha"])
        // Old configs without the key decode to empty (alphabetical fallback).
        XCTAssertTrue(try ConfigFile.parse(#"{"servers":[],"accounts":[]}"#).templateFolderOrder.isEmpty)
    }

    func testUniqueNameSuffixing() {
        XCTAssertEqual(Signature.uniqueName("New Template", existing: []), "New Template")
        XCTAssertEqual(Signature.uniqueName("New Template",
                                            existing: ["New Template", "New Template 2"]),
                       "New Template 3")
    }
}

/// The slash-menu provider surface: template commands join the static block
/// commands and filter by the typed query. MainActor — the controller is.
@MainActor
final class TemplateSlashMenuTests: XCTestCase {

    private func controllerWithTemplates(_ names: [String]) -> RichTextController {
        let controller = RichTextController(draft: nil)
        let templates = names.map { Template(id: UUID(), name: $0) }
        controller.slashTemplateProvider = {
            templates.map { tpl in
                SlashCommand(id: "template-\(tpl.id.uuidString)", title: tpl.name,
                             subtitle: nil, icon: "doc.text", group: .templates,
                             keywords: tpl.slashKeywords, run: { _ in })
            }
        }
        return controller
    }

    func testTemplateCommandsJoinTheMenu() {
        let controller = controllerWithTemplates(["Intro Call"])
        XCTAssertTrue(controller.allSlashCommands.contains { $0.title == "Intro Call" })
        // The static block commands are still all there, first.
        XCTAssertEqual(controller.allSlashCommands.prefix(RichTextController.slashCommands.count).map(\.id),
                       RichTextController.slashCommands.map(\.id))
    }

    func testFilteringMatchesAnyNameWord() {
        let controller = controllerWithTemplates(["Intro Call", "Invoice Reminder"])
        controller.slashQuery = "call"
        XCTAssertEqual(controller.filteredSlashCommands.map(\.title), ["Intro Call"])
        controller.slashQuery = "in"
        // "in" prefixes "intro" and "invoice" — both templates match.
        let titles = controller.filteredSlashCommands.map(\.title)
        XCTAssertTrue(titles.contains("Intro Call"))
        XCTAssertTrue(titles.contains("Invoice Reminder"))
    }

    /// The Signature/Template editors leave the provider nil: the block
    /// commands and the emoji picker, never a template.
    func testNilProviderMeansNoTemplateCommands() {
        let controller = RichTextController(draft: nil)
        XCTAssertEqual(controller.allSlashCommands.map(\.id),
                       RichTextController.slashCommands.map(\.id) + [RichTextController.emojiSlashCommand.id])
        XCTAssertFalse(controller.allSlashCommands.contains { $0.group == .templates })
    }
}
