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
        XCTAssertEqual(fields.map(\.name), ["Project", "Deadline"])
    }

    func testAutoVariablesAreNeverFillFields() {
        // No recipient yet → {{to.first}} can't resolve — but it must NOT
        // become a manual field (Matt's field find: the flow asked the user
        // to type the automatic thing). It stays a visible token and
        // resolves live when the recipient lands; only custom names form.
        let fields = TemplateVariables.customFields(
            subject: nil, body: "Hi {{to.first}}, re {{Topic}}", auto: [:])
        XCTAssertEqual(fields.map(\.name), ["Topic"])
    }

    // MARK: - Typed fields (the primitive set, ruled 2026-07-30)

    func testParseTokenKinds() {
        XCTAssertEqual(TemplateVariables.parseToken("Blank"),
                       .init(name: "Blank", kind: .text))
        XCTAssertEqual(TemplateVariables.parseToken("Notes:multiline"),
                       .init(name: "Notes", kind: .multiline))
        XCTAssertEqual(TemplateVariables.parseToken("When:date"),
                       .init(name: "When", kind: .date(.long)))
        XCTAssertEqual(TemplateVariables.parseToken("When:date:short-time"),
                       .init(name: "When", kind: .date(.shortTime)))
        XCTAssertEqual(TemplateVariables.parseToken("When:date:nonsense"),
                       .init(name: "When", kind: .date(.long)))   // unknown format → long
        XCTAssertEqual(TemplateVariables.parseToken("Mood:choice:Great| Fine |Bad"),
                       .init(name: "Mood", kind: .choice(["Great", "Fine", "Bad"])))
        XCTAssertEqual(TemplateVariables.parseToken("Size:CHOICE:S|M"),
                       .init(name: "Size", kind: .choice(["S", "M"])))   // keyword case-insensitive
    }

    func testUnknownTypeKeepsTheWholeInnerAsAPhraseName() {
        // A colon inside a phrase name is not a type — "{{Re: the thing}}"
        // stays one text field with that exact label.
        XCTAssertEqual(TemplateVariables.parseToken("Re: the thing"),
                       .init(name: "Re: the thing", kind: .text))
    }

    func testFieldsDedupeAcrossTypedDecorations() {
        let fields = TemplateVariables.fields(
            in: "{{Topic}} and again {{Topic:multiline}}")
        XCTAssertEqual(fields.count, 1)
        XCTAssertEqual(fields.first?.kind, .text)   // first decoration wins
    }

    func testTokenRangesMatchByParsedNameAcrossDecorations() {
        let s = "a {{Topic}} b {{Topic:choice:X|Y}} c {{Other}}"
        let ranges = TemplateVariables.tokenRanges(named: "topic", in: s)
        XCTAssertEqual(ranges.count, 2)
        let ns = s as NSString
        XCTAssertEqual(ns.substring(with: ranges[0]), "{{Topic}}")
        XCTAssertEqual(ns.substring(with: ranges[1]), "{{Topic:choice:X|Y}}")
    }

    func testDefaultsParseAndSerializeRoundTrip() {
        // The builder's contract: parseToken ∘ tokenString == identity.
        let cases: [TemplateVariables.Field] = [
            .init(name: "Blank", kind: .text),
            .init(name: "City", kind: .text, defaultValue: "Waukesha"),
            .init(name: "Notes", kind: .multiline),
            .init(name: "Notes", kind: .multiline, defaultValue: "Say more…"),
            .init(name: "Mood", kind: .choice(["Great", "Fine"])),
            .init(name: "When", kind: .date(.long)),
            .init(name: "When", kind: .date(.iso)),
            .init(name: "Call", kind: .date(.longTime)),
        ]
        for field in cases {
            let token = TemplateVariables.tokenString(for: field)
            XCTAssertEqual(TemplateVariables.parseTokenString(token), field, token)
        }
    }

    // MARK: - Wave 6 (rulings 2026-07-30)

    func testDateFormatsRenderExpectedShapes() {
        let anchor = Calendar(identifier: .gregorian)
            .date(from: DateComponents(year: 2026, month: 7, day: 31, hour: 14, minute: 30))!
        XCTAssertTrue(TemplateVariables.DateFormat.long.string(from: anchor).contains("July"))
        XCTAssertTrue(TemplateVariables.DateFormat.iso.string(from: anchor).hasPrefix("2026-07-31"))
        XCTAssertFalse(TemplateVariables.DateFormat.short.includesTime)
        XCTAssertTrue(TemplateVariables.DateFormat.longTime.includesTime)
        XCTAssertTrue(TemplateVariables.DateFormat.longTime.string(from: anchor).contains("July"))
    }

    func testMyFirstResolvesFromAccountName() {
        let values = TemplateVariables.autoValues(to: [], myName: "Matt Blum")
        XCTAssertEqual(values["my.first"], "Matt")
        XCTAssertEqual(values["my.name"], "Matt Blum")
    }

    func testTriggerAliasLeadsSlashKeywords() {
        var tpl = Template(id: UUID(), name: "Sales Intro")
        tpl.trigger = "Hello"
        XCTAssertEqual(tpl.slashKeywords, ["hello", "sales", "intro"])
        tpl.trigger = "  "
        XCTAssertEqual(tpl.slashKeywords, ["sales", "intro"])
    }

    func testTriggerToCcRoundTripThroughConfig() throws {
        var tpl = Template(id: UUID(), name: "Standup")
        tpl.trigger = "su"
        tpl.to = "team@example.com, boss@example.com"
        tpl.cc = "notes@example.com"
        let back = try ConfigFile.parse(ConfigFile.jsonString(
            MailConfig(servers: [], accounts: [], templates: [tpl]))).templates.first
        XCTAssertEqual(back?.trigger, "su")
        XCTAssertEqual(back?.to, "team@example.com, boss@example.com")
        XCTAssertEqual(back?.cc, "notes@example.com")
    }

    func testParsedRecipientListSplitsAndTrims() {
        let list = ComposeView.parsedRecipientList(" ada@example.com ,, Bob <bob@example.com> ")
        XCTAssertEqual(list.map(\.address), ["ada@example.com", "bob@example.com"])
    }

    func testTemplateShareRoundTripsMetadataAndBody() throws {
        var tpl = Template(id: UUID(), name: "Shared")
        tpl.subject = "{{Project}} update"
        tpl.trigger = "sh"
        tpl.to = "a@b.c"
        let body = NSMutableAttributedString(string: "rich {{Blank}}", attributes: [
            .pmBlock: BlockStyle.body.rawValue, .font: EditorFont.body,
        ])
        let data = try XCTUnwrap(TemplateShare.exportData(for: tpl, body: body))
        let back = try XCTUnwrap(TemplateShare.importTemplate(from: data))
        XCTAssertEqual(back.template.name, "Shared")
        XCTAssertEqual(back.template.subject, "{{Project}} update")
        XCTAssertEqual(back.template.trigger, "sh")
        XCTAssertEqual(back.template.to, "a@b.c")
        XCTAssertNotEqual(back.template.id, tpl.id)   // fresh id — never collides
        XCTAssertEqual(back.body.string, "rich {{Blank}}")
        XCTAssertEqual(back.body.attribute(.pmBlock, at: 0, effectiveRange: nil) as? String,
                       BlockStyle.body.rawValue)
        // Garbage and future versions refuse politely.
        XCTAssertNil(TemplateShare.importTemplate(from: Data("nope".utf8)))
    }

    // MARK: - Partials ({{embed:Name}}, ruled 2026-07-30)

    func testEmbedParsesAndSerializes() {
        XCTAssertEqual(TemplateVariables.parseToken("embed:Disclaimer"),
                       .init(name: "Disclaimer", kind: .embed("Disclaimer")))
        XCTAssertEqual(TemplateVariables.parseToken("embed:Re: Legal"),
                       .init(name: "Re: Legal", kind: .embed("Re: Legal")))   // colons in names ride
        let token = TemplateVariables.tokenString(for: .init(name: "Disclaimer",
                                                             kind: .embed("Disclaimer")))
        XCTAssertEqual(token, "{{embed:Disclaimer}}")
        XCTAssertEqual(TemplateVariables.parseTokenString(token)?.kind, .embed("Disclaimer"))
    }

    func testExpandingEmbedsSplicesRecursivelyWithAttributes() {
        let disclaimer = NSMutableAttributedString(string: "legal {{Company}}", attributes: [
            .pmBlock: BlockStyle.quote.rawValue, .font: EditorFont.body,
        ])
        let inner = NSAttributedString(string: "inner + {{embed:Disclaimer}}")
        let outer = NSAttributedString(string: "Hi. {{embed:Inner}} Bye.")
        let lookup: (String) -> NSAttributedString? = { name in
            switch name.lowercased() {
            case "disclaimer": return disclaimer
            case "inner":      return inner
            default:           return nil
            }
        }
        let out = TemplateVariables.expandingEmbeds(in: outer, lookup: lookup)
        XCTAssertEqual(out.string, "Hi. inner + legal {{Company}} Bye.")
        // The spliced content keeps ITS OWN attributes.
        let legalLoc = (out.string as NSString).range(of: "legal").location
        XCTAssertEqual(out.attribute(.pmBlock, at: legalLoc, effectiveRange: nil) as? String,
                       BlockStyle.quote.rawValue)
        // …and the embedded blank joins the fill flow.
        XCTAssertEqual(TemplateVariables.customFields(subject: nil, body: out.string,
                                                      auto: [:]).map(\.name),
                       ["Company"])
    }

    func testEmbedCycleAndMissingStayLiteral() {
        let a = NSAttributedString(string: "A {{embed:B}}")
        let b = NSAttributedString(string: "B {{embed:A}}")
        let lookup: (String) -> NSAttributedString? = { name in
            name == "A" ? a : (name == "B" ? b : nil)
        }
        // The CALLER seeds the root's own name (insertTemplate does the same).
        let out = TemplateVariables.expandingEmbeds(in: a, lookup: lookup, visited: ["a"])
        // B expands once; its back-reference to A stays literal (cycle guard).
        XCTAssertEqual(out.string, "A B {{embed:A}}")
        // Missing reference: untouched.
        let missing = TemplateVariables.expandingEmbeds(
            in: NSAttributedString(string: "x {{embed:Nope}}"), lookup: { _ in nil })
        XCTAssertEqual(missing.string, "x {{embed:Nope}}")
    }

    func testEmbedIsNeverAFillField() {
        let fields = TemplateVariables.customFields(
            subject: nil, body: "x {{embed:Nope}} {{Real}}", auto: [:])
        XCTAssertEqual(fields.map(\.name), ["Real"])
    }

    func testParseTokenStringRejectsNonTokens() {
        XCTAssertNil(TemplateVariables.parseTokenString("{{1st}}"))
        XCTAssertNil(TemplateVariables.parseTokenString("{single}"))
        XCTAssertNil(TemplateVariables.parseTokenString("plain"))
        XCTAssertEqual(TemplateVariables.parseTokenString("{{ Topic }}")?.name, "Topic")
    }

    func testAllTokenRangesFindsEveryToken() {
        let s = "x {{A}} y {{B:date}} z"
        let ranges = TemplateVariables.allTokenRanges(in: s)
        let ns = s as NSString
        XCTAssertEqual(ranges.map { ns.substring(with: $0) }, ["{{A}}", "{{B:date}}"])
    }

    func testRenderReplacesTypedDecorationsByName() {
        let out = TemplateVariables.renderString(
            "{{Mood:choice:Great|Bad}} today, {{mood}} indeed",
            values: ["Mood": "Great"])
        XCTAssertEqual(out, "Great today, Great indeed")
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

    // MARK: - Live auto-variable runs (0.0.55 ruling: re-resolve on recipient change)

    func testRenderTagsLiveNamesWithPayload() {
        let body = NSAttributedString(string: "Hi {{to.first}}, re {{Topic}}",
                                      attributes: [.font: EditorFont.body])
        let out = TemplateVariables.render(body, values: ["to.first": "Ada", "Topic": "Vireo"],
                                           liveNames: ["to.first"])
        let adaLoc = (out.string as NSString).range(of: "Ada").location
        let payload = out.attribute(.pmAutoVar, at: adaLoc, effectiveRange: nil) as? PMAutoVar
        XCTAssertEqual(payload?.name, "to.first")
        XCTAssertEqual(payload?.expected, "Ada")
        // The custom fill value is plain prose — no payload.
        let topicLoc = (out.string as NSString).range(of: "Vireo").location
        XCTAssertNil(out.attribute(.pmAutoVar, at: topicLoc, effectiveRange: nil))
    }

    func testRefreshReResolvesUntouchedRun() {
        let body = TemplateVariables.render(
            NSAttributedString(string: "Hi {{to.first}}!", attributes: [.font: EditorFont.body]),
            values: ["to.first": "Ada"], liveNames: ["to.first"])
        let out = TemplateVariables.refreshedAutoVars(in: body, values: ["to.first": "Bob"])
        XCTAssertEqual(out?.string, "Hi Bob!")
        let loc = (out!.string as NSString).range(of: "Bob").location
        XCTAssertEqual((out!.attribute(.pmAutoVar, at: loc, effectiveRange: nil) as? PMAutoVar)?.expected,
                       "Bob")
    }

    func testRefreshDemotesUserEditedRunToProse() {
        let body = TemplateVariables.render(
            NSAttributedString(string: "Hi {{to.first}}!", attributes: [.font: EditorFont.body]),
            values: ["to.first": "Ada"], liveNames: ["to.first"])
        // Simulate the user editing "Ada" → "Adam" (payload expected stays "Ada").
        let edited = NSMutableAttributedString(attributedString: body)
        let adaRange = (edited.string as NSString).range(of: "Ada")
        edited.replaceCharacters(in: NSRange(location: adaRange.location + 3, length: 0), with: "m")
        // Extending inherits the attribute — exactly the real editor's behavior.
        let out = TemplateVariables.refreshedAutoVars(in: edited, values: ["to.first": "Bob"])
        XCTAssertEqual(out?.string, "Hi Adam!")   // their words win, NOT rewritten to Bob
        let loc = (out!.string as NSString).range(of: "Adam").location
        XCTAssertNil(out!.attribute(.pmAutoVar, at: loc, effectiveRange: nil))   // demoted
    }

    func testRefreshKeepsPayloadWhenValueGoesMissing() {
        // Recipient removed → no fresh value → keep the text AND the payload
        // (it re-resolves when a recipient comes back). Nothing changed → nil.
        let body = TemplateVariables.render(
            NSAttributedString(string: "Hi {{to.first}}!", attributes: [.font: EditorFont.body]),
            values: ["to.first": "Ada"], liveNames: ["to.first"])
        XCTAssertNil(TemplateVariables.refreshedAutoVars(in: body, values: [:]))
    }

    func testAutoVarPayloadSurvivesTheDraftCodec() throws {
        // The 0.0.54 crash-loop class: every NSCoding type reachable from the
        // body archive must round-trip, or one saved draft = crash-on-launch.
        let body = TemplateVariables.render(
            NSAttributedString(string: "Hi {{to.first}}!", attributes: [.font: EditorFont.body]),
            values: ["to.first": "Ada"], liveNames: ["to.first"])
        let data = try XCTUnwrap(DraftStore.encodeBody(body))
        let back = try XCTUnwrap(DraftStore.decodeBody(archive: data, rtf: nil))
        let loc = (back.string as NSString).range(of: "Ada").location
        let payload = back.attribute(.pmAutoVar, at: loc, effectiveRange: nil) as? PMAutoVar
        XCTAssertEqual(payload?.name, "to.first")
        XCTAssertEqual(payload?.expected, "Ada")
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
