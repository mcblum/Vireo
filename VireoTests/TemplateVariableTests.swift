import XCTest
@testable import Vireo

/// The compose variable dialect (0.0.55): double braces like WorkflowTemplate,
/// phrase names allowed, no chains. Auto tier resolves from the draft; custom
/// tier feeds the fill-in form; empty stays literal for the send-time warning.
final class TemplateVariableTests: XCTestCase {

    // MARK: - Tokenizing

    func testTokensAreOrderedAndDedupedCaseInsensitively() {
        let tokens = TemplateVariables.tokens(
            in: "Hi {{to.first}}, about {{Project Name}} — yes, {{project name}}, by {{Due-Date}}.")
        XCTAssertEqual(tokens, ["to.first", "Project Name", "Due-Date"])
    }

    func testPhraseNamesAndPunctuationBoundariesTokenize() {
        XCTAssertEqual(TemplateVariables.tokens(in: "{{ Meeting date }}!"), ["Meeting date"])
        XCTAssertEqual(TemplateVariables.tokens(in: "{{a_b-c.d}}"), ["a_b-c.d"])
        // Not tokens: empty, leading digit, unclosed.
        XCTAssertTrue(TemplateVariables.tokens(in: "{{}} {{1st}} {{open").isEmpty)
    }

    // MARK: - Auto values

    func testAutoValuesResolveFromRecipientAndAccount() {
        let values = TemplateVariables.autoValues(
            to: [EmailAddress(name: "Ada Lovelace", address: "ada@example.com")],
            myName: "Matt Blum",
            now: Date(timeIntervalSince1970: 86_400))
        XCTAssertEqual(values["to.first"], "Ada")
        XCTAssertEqual(values["to.name"], "Ada Lovelace")
        XCTAssertEqual(values["my.name"], "Matt Blum")
        XCTAssertNotNil(values["date"])
    }

    func testAddressOnlyRecipientYieldsNoNameValues() {
        // display == address → no usable name; to.first/to.name join the form.
        let values = TemplateVariables.autoValues(
            to: [EmailAddress(name: nil, address: "ops@example.com")], myName: nil)
        XCTAssertNil(values["to.first"])
        XCTAssertNil(values["to.name"])
        XCTAssertNil(values["my.name"])
    }

    // MARK: - Field derivation

    func testCustomFieldsExcludeResolvedAutoAndOrderSubjectFirst() {
        let auto = ["to.first": "Ada", "date": "July 30"]
        let fields = TemplateVariables.customFields(
            subject: "{{Project}} status — {{date}}",
            body: "Hi {{to.first}}, {{Project}} is due {{Deadline}}.",
            auto: auto)
        XCTAssertEqual(fields, ["Project", "Deadline"])
    }

    func testUnresolvableAutoVariableJoinsTheForm() {
        // No recipient yet → {{to.first}} can't resolve → it becomes a field.
        let fields = TemplateVariables.customFields(
            subject: nil, body: "Hi {{to.first}}!", auto: [:])
        XCTAssertEqual(fields, ["to.first"])
    }

    // MARK: - Rendering

    func testRenderReplacesKnownTokensAndKeepsUnfilledLiteral() {
        let out = TemplateVariables.renderString(
            "Hi {{to.first}}, re {{Project}} ($5 {{Fee}})",
            values: ["to.first": "Ada", "project": "Vireo"])
        XCTAssertEqual(out, "Hi Ada, re Vireo ($5 {{Fee}})")   // case-insensitive; $ safe; unfilled literal
    }

    func testAttributedRenderPreservesAttributesAtTheTokenSite() {
        let body = NSMutableAttributedString()
        body.append(NSAttributedString(string: "Dear {{to.first}},\n", attributes: [
            .pmBlock: BlockStyle.body.rawValue, .font: EditorFont.body,
        ]))
        body.append(NSAttributedString(string: "{{Closing line}}", attributes: [
            .pmBlock: BlockStyle.quote.rawValue, .font: EditorFont.body,
        ]))
        let out = TemplateVariables.render(body, values: [
            "to.first": "Ada", "Closing line": "With thanks",
        ])
        XCTAssertEqual(out.string, "Dear Ada,\nWith thanks")
        // Each replacement wears the block attribute of ITS OWN site.
        XCTAssertEqual(out.attribute(.pmBlock, at: 5, effectiveRange: nil) as? String,
                       BlockStyle.body.rawValue)
        let closingLoc = ("Dear Ada,\n" as NSString).length
        XCTAssertEqual(out.attribute(.pmBlock, at: closingLoc, effectiveRange: nil) as? String,
                       BlockStyle.quote.rawValue)
    }

    func testRenderWithEmptyValueKeepsTheTokenLiteral() {
        let out = TemplateVariables.renderString("Re: {{Topic}}", values: ["Topic": ""])
        XCTAssertEqual(out, "Re: {{Topic}}")
    }

    // MARK: - Send-time warning

    func testContainsUnfilledTokenDetection() {
        XCTAssertTrue(TemplateVariables.containsUnfilledToken("left {{Behind}} here"))
        XCTAssertFalse(TemplateVariables.containsUnfilledToken("all filled in"))
        XCTAssertFalse(TemplateVariables.containsUnfilledToken("code uses {braces} and {{ alone"))
    }

    // MARK: - Model round-trip (subject + folder, tolerant decode)

    func testSubjectAndFolderRoundTripThroughConfig() throws {
        var tpl = Template(id: UUID(), name: "Status")
        tpl.subject = "{{Project}} status — {{date}}"
        tpl.folder = "Work"
        let cfg = MailConfig(servers: [], accounts: [], templates: [tpl])
        let back = try ConfigFile.parse(ConfigFile.jsonString(cfg)).templates.first
        XCTAssertEqual(back?.subject, "{{Project}} status — {{date}}")
        XCTAssertEqual(back?.folder, "Work")
    }

    func testPreWave5TemplateMetadataDecodesWithNilSubjectAndFolder() throws {
        let old = #"{"id":"\#(UUID().uuidString)","name":"Old"}"#
        let back = try JSONDecoder().decode(Template.self, from: Data(old.utf8))
        XCTAssertNil(back.subject)
        XCTAssertNil(back.folder)
    }
}
