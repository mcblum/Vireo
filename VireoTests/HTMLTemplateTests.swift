import XCTest
@testable import Vireo

/// HTML templates (0.0.81): the designed-email escape hatch, stored beside the
/// rich ones. A template is exactly ONE of the two, and the flag in config.json
/// must never disagree with the files on disk — a template that claims to be
/// markup and has only an archive (or both) would open blank or open the wrong
/// body.
final class HTMLTemplateTests: XCTestCase {

    private var tempDir: URL!

    override func setUpWithError() throws {
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("html-template-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: tempDir)
    }

    private let markup = """
    <!DOCTYPE html><html><head><style>.btn{background:#7C4585}</style></head>\
    <body><a class="btn" href="https://example.com">Go</a></body></html>
    """

    // MARK: - Store

    func testHTMLRoundTripsVerbatim() throws {
        let store = TemplateStore(directory: tempDir)
        let id = UUID()
        store.saveHTML(markup, for: id)
        XCTAssertEqual(store.loadHTML(for: id), markup, "markup must survive byte-for-byte")
    }

    func testSavingMarkupClearsAnyRichBodyLeftBehind() throws {
        let store = TemplateStore(directory: tempDir)
        let id = UUID()
        store.saveBody(NSAttributedString(string: "was rich"), for: id)
        XCTAssertNotNil(store.loadBody(for: id), "precondition")

        store.saveHTML(markup, for: id)
        XCTAssertNil(store.loadBody(for: id), "a converted template must not keep its old archive")
        XCTAssertEqual(store.loadHTML(for: id), markup)
    }

    func testSavingARichBodyClearsAnyMarkupLeftBehind() throws {
        let store = TemplateStore(directory: tempDir)
        let id = UUID()
        store.saveHTML(markup, for: id)
        XCTAssertNotNil(store.loadHTML(for: id), "precondition")

        store.saveBody(NSAttributedString(string: "now rich"), for: id)
        XCTAssertNil(store.loadHTML(for: id), "a converted template must not keep its old markup")
        XCTAssertEqual(store.loadBody(for: id)?.string, "now rich")
    }

    func testDeleteRemovesBothShapes() throws {
        let store = TemplateStore(directory: tempDir)
        let id = UUID()
        store.saveHTML(markup, for: id)
        store.deleteBody(for: id)
        XCTAssertNil(store.loadHTML(for: id))
        XCTAssertNil(store.loadBody(for: id))
    }

    func testMissingMarkupReadsAsNilRatherThanFailing() {
        XCTAssertNil(TemplateStore(directory: tempDir).loadHTML(for: UUID()))
    }

    // MARK: - Metadata

    func testIsHTMLRoundTripsThroughConfig() throws {
        var tpl = Template(id: UUID(), name: "Newsletter")
        tpl.isHTML = true
        tpl.htmlBody = markup

        let data = try JSONEncoder().encode(tpl)
        let back = try JSONDecoder().decode(Template.self, from: data)
        XCTAssertTrue(back.isHTML)
        XCTAssertEqual(back.name, "Newsletter")
        // The payload never rides config.json — it loads from the store, like
        // a rich body.
        XCTAssertNil(back.htmlBody)
    }

    func testTemplatesSavedBeforeTheFlagExistedLoadAsRich() throws {
        let legacy = #"{"id":"\#(UUID().uuidString)","name":"Intro"}"#
        let back = try JSONDecoder().decode(Template.self, from: Data(legacy.utf8))
        XCTAssertFalse(back.isHTML, "every template written before 0.0.81 is a rich one")
    }

    func testTheFlagIsOmittedForRichTemplates() throws {
        let tpl = Template(id: UUID(), name: "Intro")
        let json = String(decoding: try JSONEncoder().encode(tpl), as: UTF8.self)
        XCTAssertFalse(json.contains("isHTML"), "don't churn config.json for every existing template")
    }

    // MARK: - The starter document

    func testTheStarterIsACompleteDocumentSoItsStyleSurvivesSending() {
        let starter = AppState.starterHTMLTemplate
        XCTAssertTrue(OutgoingHTMLDocument.isCompleteDocument(starter),
                      "a starter that got re-wrapped would bury its own <style>")
        XCTAssertEqual(OutgoingHTMLDocument.document(for: starter), starter)
        XCTAssertTrue(starter.contains("<style>"), "the point of the starter is that it is styled")
    }
}
