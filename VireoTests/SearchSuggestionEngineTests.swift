import XCTest
@testable import Vireo

/// Tests for the search autocomplete engine — pure text → suggestions. The engine
/// only ever looks at the trailing token, preserves `-` negation through both
/// accept paths, and hides pipeline bookkeeping tags.
final class SearchSuggestionEngineTests: XCTestCase {

    private let contacts: [Contact] = [
        Contact(address: "kess@example.com", name: "Kess", seenCount: 12, lastSeen: Date()),
        Contact(address: "ben@cedarvaleschool.org", name: "Ben Marsh", seenCount: 8, lastSeen: Date()),
        Contact(address: "katie@cedarvaleschool.org", name: "Katie", seenCount: 4, lastSeen: Date()),
        Contact(address: "sales3@sunflycargo.cn", name: nil, seenCount: 1, lastSeen: Date()),
    ]
    private let tags = ["inbox", "unread", "flagged", "spam", "llm-ham", "llm-reviewed", "spam-checked", "attachment"]

    private func suggest(_ text: String) -> [SearchSuggestion] {
        SearchSuggestionEngine.suggest(text: text, contacts: contacts, tags: tags)
    }

    // MARK: field menu

    func test_emptyText_staysQuiet() {
        // The field auto-focuses on launch — an unprompted menu reads as a stuck
        // popup (shipped that way for one build; Matt hit it immediately).
        XCTAssertTrue(suggest("").isEmpty)
    }

    func test_trailingSpace_offersFieldMenuForNextToken() {
        let labels = suggest("is:unread ").map(\.label)
        XCTAssertTrue(labels.contains("from:"))
        XCTAssertTrue(labels.contains("is:unread"))
        XCTAssertLessThanOrEqual(labels.count, SearchSuggestionEngine.maxSuggestions)
    }

    func test_barePrefix_filtersFieldMenu() {
        XCTAssertEqual(suggest("fr").map(\.label), ["from:"])
        XCTAssertEqual(suggest("su").map(\.label), ["subject:"])
    }

    func test_valuePartAlsoMatches() {
        // "unr" should surface is:unread even though the insert starts with "is:".
        XCTAssertEqual(suggest("unr").map(\.label), ["is:unread"])
    }

    func test_completedToken_showsFullMenuAgain() {
        // Trailing space → the user starts a new token; offer the menu.
        XCTAssertFalse(suggest("from:kess@example.com ").isEmpty)
    }

    func test_randomWord_suggestsNothing() {
        XCTAssertTrue(suggest("sunfly").isEmpty)   // just a text search — stay quiet
    }

    func test_quotedToken_suggestsNothing() {
        XCTAssertTrue(suggest("\"weekly dig").isEmpty)
    }

    func test_fieldSelection_isInsertText() throws {
        let s = try XCTUnwrap(suggest("fr").first)
        guard case .insertText(let t) = s.action else { return XCTFail("expected insertText") }
        XCTAssertEqual(t, "from:")
    }

    func test_completeFieldToken_isChip() throws {
        let s = try XCTUnwrap(suggest("unr").first)
        guard case .addChip(let chip) = s.action else { return XCTFail("expected addChip") }
        XCTAssertEqual(chip.field, "is")
        XCTAssertEqual(chip.value, "unread")
        XCTAssertFalse(chip.negated)
    }

    // MARK: negation

    func test_negatedFieldPrefix_keepsMinusInInsert() throws {
        let s = try XCTUnwrap(suggest("-fr").first)
        XCTAssertEqual(s.label, "-from:")
        guard case .insertText(let t) = s.action else { return XCTFail("expected insertText") }
        XCTAssertEqual(t, "-from:")
    }

    func test_negatedValue_makesNegatedChip() throws {
        // Row 0 is the domain rollup; row 1 the individual sender — both negated.
        let s = suggest("-from:sunfly")
        guard case .addChip(let chip) = try XCTUnwrap(s.dropFirst().first).action else {
            return XCTFail("expected addChip")
        }
        XCTAssertEqual(chip.field, "from")
        XCTAssertEqual(chip.value, "sales3@sunflycargo.cn")
        XCTAssertTrue(chip.negated)
    }

    // MARK: contact values

    func test_fromPartial_leadsWithDomainRollupThenMember() {
        // "sunfly" reads as a domain fragment → rollup first, member indented under it.
        let s = suggest("from:sunfly")
        XCTAssertEqual(s.map(\.label), ["sunflycargo.cn", "sales3@sunflycargo.cn"])
        XCTAssertEqual(s.map(\.indent), [false, true])
        guard case .addChip(let chip) = s[0].action else { return XCTFail("expected addChip") }
        XCTAssertEqual(chip.value, "*@sunflycargo.cn")
    }

    func test_fromEmpty_suggestsTopContactsNoRollup() {
        let s = suggest("from:")
        XCTAssertEqual(s.count, contacts.count)
        XCTAssertFalse(s.contains { $0.indent }, "no domain rollup without a needle")
    }

    func test_onlyTrailingTokenIsCompleted() {
        // Earlier tokens are settled query text; only "from:kess" is live.
        // (ContactMatcher is subsequence-fuzzy, so a needle like "k" would match
        // half the address book — same behavior as the compose To: field.)
        let s = suggest("is:unread from:kess")
        XCTAssertEqual(s.map(\.label), ["kess@example.com"])
    }

    // MARK: domain rollups (Matt's cedarvaleschool.org case)

    func test_domainFragment_rollsUpDomainWithMembers() {
        for typed in ["from:cedarvale", "from:cedarvaleschool.org", "from:*@cedarvaleschool.org"] {
            let s = suggest(typed)
            XCTAssertEqual(Array(s.map(\.label).prefix(3)),
                           ["cedarvaleschool.org", "ben@cedarvaleschool.org", "katie@cedarvaleschool.org"],
                           "for \(typed)")
            XCTAssertEqual(Array(s.map(\.indent).prefix(3)), [false, true, true], "for \(typed)")
        }
    }

    func test_rollupChip_isDomainWildcard() throws {
        let s = try XCTUnwrap(suggest("from:cedarvale").first)
        XCTAssertEqual(s.detail, "everyone at this domain")
        guard case .addChip(let chip) = s.action else { return XCTFail("expected addChip") }
        XCTAssertEqual(chip.field, "from")
        XCTAssertEqual(chip.value, "*@cedarvaleschool.org")
        // …which the translator turns into the contains-regex the counts price.
        XCTAssertTrue(SearchQueryTranslator.translate(chip.queryToken).hasPrefix("from:/"))
    }

    func test_typedAddress_domainPartStillRollsUp() {
        // "ben@lake…" — the part after @ names the domain; Ben shouldn't repeat below it.
        let s = suggest("from:ben@cedarvaleschool.org")
        XCTAssertEqual(s.filter { $0.label == "ben@cedarvaleschool.org" }.count, 1)
        XCTAssertEqual(s.first?.label, "cedarvaleschool.org")
    }

    func test_overflowMembers_dontLeakBelowTheirRollup() {
        // 7 senders at one domain: rollup + capped members, and the overflow must
        // NOT reappear as flat rows underneath (the regression in Matt's
        // screenshot — two member addresses floating ungrouped below the rollup).
        let staff = (1...7).map {
            Contact(address: "t\($0)@cedarvaleschool.org", name: "T\($0)",
                    seenCount: 100 - $0, lastSeen: Date())
        }
        let s = SearchSuggestionEngine.suggest(text: "from:cedarval",
                                               contacts: staff, tags: [])
        XCTAssertEqual(s.filter { !$0.indent }.map(\.label), ["cedarvaleschool.org"],
                       "only the rollup may be un-indented")
        XCTAssertTrue(s.dropFirst().allSatisfy(\.indent))
    }

    func test_negatedDomainRollup_excludesWholeDomain() throws {
        let s = try XCTUnwrap(suggest("-from:cedarvale").first)
        guard case .addChip(let chip) = s.action else { return XCTFail("expected addChip") }
        XCTAssertTrue(chip.negated)
        XCTAssertEqual(chip.value, "*@cedarvaleschool.org")
    }

    // MARK: tag values

    func test_tagPartial_filtersAndHidesMachineryTags() {
        let labels = suggest("tag:").map(\.label)
        XCTAssertTrue(labels.contains("tag:inbox"))
        XCTAssertTrue(labels.contains("tag:spam"))
        XCTAssertFalse(labels.contains("tag:llm-ham"), "llm-* is bookkeeping, not a search facet")
        XCTAssertFalse(labels.contains("tag:spam-checked"), "*-checked is bookkeeping")
    }

    func test_inField_leadsWithThePlaces_thenTags() throws {
        // `in:` now means PLACES first (in:trash / in:spam scope to the
        // trash-/junk-role folders — SearchQueryTranslator), then the tags.
        let suggestions = suggest("in:sp")
        let s = try XCTUnwrap(suggestions.first)
        XCTAssertEqual(s.label, "in:spam")
        guard case .addChip(let chip) = s.action else { return XCTFail("expected addChip") }
        XCTAssertEqual(chip.field, "in")
        XCTAssertEqual(chip.value, "spam")
        XCTAssertTrue(suggestions.map(\.label).contains("tag:spam"),
                      "the tag rows still follow (a tag literally named spam exists)")
    }

    func test_inField_offersTrash() throws {
        let s = try XCTUnwrap(suggest("in:tr").first)
        XCTAssertEqual(s.label, "in:trash")
    }

    func test_tagField_doesNotOfferThePlaces() {
        XCTAssertFalse(suggest("tag:tr").map(\.label).contains("in:trash"),
                       "places are in:'s vocabulary, not tag:'s")
    }

    // MARK: is: values

    func test_isField_offersSugarValues() {
        let labels = suggest("is:").map(\.label)
        XCTAssertEqual(labels, ["is:unread", "is:read", "is:starred", "is:flagged",
                                "is:newsletter", "is:human", "is:stranger", "is:automated"])
    }

    func test_unknownField_suggestsNothing() {
        XCTAssertTrue(suggest("subject:rat").isEmpty)   // free text — no completion to offer
        XCTAssertTrue(suggest("re:hello").isEmpty)
    }

    // MARK: token → chip promotion (Enter / trailing space)

    func test_promote_typedFieldValue() throws {
        let chip = try XCTUnwrap(SearchSuggestionEngine.chip(fromToken: "from:matt@mattblum.com"))
        XCTAssertEqual(chip.field, "from")
        XCTAssertEqual(chip.value, "matt@mattblum.com")
        XCTAssertFalse(chip.negated)
    }

    func test_promote_negatedToken() throws {
        let chip = try XCTUnwrap(SearchSuggestionEngine.chip(fromToken: "-tag:spam"))
        XCTAssertEqual(chip.field, "tag")
        XCTAssertEqual(chip.value, "spam")
        XCTAssertTrue(chip.negated)
    }

    func test_promote_quotedValue_unwraps() throws {
        let chip = try XCTUnwrap(SearchSuggestionEngine.chip(fromToken: "subject:\"weekly digest\""))
        XCTAssertEqual(chip.value, "weekly digest")
        XCTAssertEqual(chip.queryToken, "subject:\"weekly digest\"")   // round-trips
    }

    func test_promote_rejectsIncompleteTokens() {
        XCTAssertNil(SearchSuggestionEngine.chip(fromToken: "sunfly"), "bare word")
        XCTAssertNil(SearchSuggestionEngine.chip(fromToken: "from:"), "empty value")
        XCTAssertNil(SearchSuggestionEngine.chip(fromToken: "re:hello"), "unknown field")
        XCTAssertNil(SearchSuggestionEngine.chip(fromToken: "subject:\"weekly"), "mid-quote — user still typing")
        XCTAssertNil(SearchSuggestionEngine.chip(fromToken: ""), "empty")
    }

    // MARK: query compilation (chips + text → notmuch terms)

    func test_compile_sameFieldIncludesOrTogether() {
        // from:a AND from:b is always empty — same identity field means "any of"
        // (three school domains → one OR group), Datadog/Notion semantics.
        let out = SearchSuggestionEngine.compile(
            chips: [SearchChip(field: "from", value: "*@cedarvaleschool.org"),
                    SearchChip(field: "from", value: "*@cedarvaleschoolnews.org"),
                    SearchChip(field: "has", value: "attachment")],
            typedText: "")
        XCTAssertTrue(out.hasPrefix("(from:/"), "same-field chips should group: \(out)")
        XCTAssertTrue(out.contains(" or from:/"))
        XCTAssertTrue(out.hasSuffix(") tag:attachment"))
    }

    func test_compile_differentFieldsStillAnd() {
        let out = SearchSuggestionEngine.compile(
            chips: [SearchChip(field: "is", value: "unread"),
                    SearchChip(field: "is", value: "flagged")],
            typedText: "")
        XCTAssertEqual(out, "tag:unread tag:flagged", "is: facets AND — unread AND flagged is meaningful")
    }

    func test_compile_excludesAlwaysAnd() {
        // An exclude on an or-field must NOT join the include group.
        let out = SearchSuggestionEngine.compile(
            chips: [SearchChip(field: "from", value: "a@x.com"),
                    SearchChip(field: "from", value: "b@y.com", negated: true)],
            typedText: "")
        XCTAssertEqual(out, "from:a@x.com not from:b@y.com")
    }

    func test_compile_groupOperatorOverrides() {
        let tags = [SearchChip(field: "tag", value: "inbox"),
                    SearchChip(field: "tag", value: "flagged")]
        // tag defaults to AND…
        XCTAssertEqual(SearchSuggestionEngine.compile(chips: tags, typedText: ""),
                       "tag:inbox tag:flagged")
        // …the strip's toggle flips it to OR…
        XCTAssertEqual(SearchSuggestionEngine.compile(chips: tags, typedText: "",
                                                      groupOperators: ["tag": "or"]),
                       "(tag:inbox or tag:flagged)")
        // …and from can be forced to AND (rare, but the toggle is honest).
        let froms = [SearchChip(field: "from", value: "a@x.com"),
                     SearchChip(field: "from", value: "b@y.com")]
        XCTAssertEqual(SearchSuggestionEngine.compile(chips: froms, typedText: "",
                                                      groupOperators: ["from": "and"]),
                       "from:a@x.com from:b@y.com")
    }

    // MARK: friendly melt text (what lands in the field — never compiled regex)

    func test_friendlyText_orGroupUsesFriendlyGroupSyntax() {
        let chips = [SearchChip(field: "from", value: "*@cedarvaleschool.org"),
                     SearchChip(field: "from", value: "*@cedarvaleschoolorg.myenotice.com"),
                     SearchChip(field: "has", value: "attachment"),
                     SearchChip(field: "from", value: "noreply@x.com", negated: true)]
        XCTAssertEqual(
            SearchSuggestionEngine.friendlyText(chips: chips, typedText: "rates"),
            "from:(*@cedarvaleschool.org OR *@cedarvaleschoolorg.myenotice.com) has:attachment -from:noreply@x.com rates")
    }

    func test_friendlyText_compilesToTheSameQueryAsTheChips() {
        // The melt guarantee: editing view ≠ different query. Translating the
        // friendly text must yield exactly what the chips would have compiled to.
        let chips = [SearchChip(field: "from", value: "*@a.org"),
                     SearchChip(field: "from", value: "*@b.org"),
                     SearchChip(field: "is", value: "unread")]
        let friendly = SearchSuggestionEngine.friendlyText(chips: chips, typedText: "")
        XCTAssertEqual(SearchQueryTranslator.translate(friendly),
                       SearchSuggestionEngine.compile(chips: chips, typedText: ""))
    }

    func test_friendlyText_spaceyValueFallsOutOfGroupSyntax() {
        // A quoted-value member can't live inside field:(…) — tokens instead.
        let chips = [SearchChip(field: "subject", value: "weekly digest"),
                     SearchChip(field: "subject", value: "rates")]
        let out = SearchSuggestionEngine.friendlyText(chips: chips, typedText: "",
                                                      groupOperators: ["subject": "or"])
        XCTAssertEqual(out, "subject:\"weekly digest\" subject:rates")
    }

    func test_compiledQuery_survivesRetranslation() {
        // The melt-to-raw-query path: compiled output lands in the search field
        // and goes BACK through the translator — it must pass through unchanged.
        let compiled = SearchSuggestionEngine.compile(
            chips: [SearchChip(field: "from", value: "*@a.org"),
                    SearchChip(field: "from", value: "*@b.org"),
                    SearchChip(field: "has", value: "attachment"),
                    SearchChip(field: "from", value: "spam@c.com", negated: true)],
            typedText: "rates")
        XCTAssertEqual(SearchQueryTranslator.translate(compiled), compiled,
                       "melted query must be a fixed point of the translator")
    }

    // MARK: projected counts (what a suggestion's live count queries)

    func test_projectedTerms_dropTheTrailingPartial() {
        // Counting "from:sun" AND "from:sales3@…" would be zero — the partial the
        // chip is completing must not survive into the count query.
        let terms = SearchSuggestionEngine.projectedQueryTerms(
            accepting: SearchChip(field: "from", value: "sales3@sunflycargo.cn"),
            currentChips: [SearchChip(field: "is", value: "unread")],
            typedText: "rates from:sun")
        XCTAssertEqual(terms, "tag:unread from:sales3@sunflycargo.cn rates*")
    }

    func test_projectedTerms_secondDomainRollup_previewsTheUnion() {
        // Adding a second from-chip must count (a OR b), not the empty a AND b.
        let terms = SearchSuggestionEngine.projectedQueryTerms(
            accepting: SearchChip(field: "from", value: "*@b.org"),
            currentChips: [SearchChip(field: "from", value: "*@a.org")],
            typedText: "from:b")
        XCTAssertTrue(terms.hasPrefix("(from:/"), "expected an OR group: \(terms)")
        XCTAssertTrue(terms.contains(" or from:/"))
    }

    func test_projectedTerms_withNoTypedText() {
        let terms = SearchSuggestionEngine.projectedQueryTerms(
            accepting: SearchChip(field: "tag", value: "flagged"),
            currentChips: [], typedText: "tag:fl")
        XCTAssertEqual(terms, "tag:flagged")
    }

    // MARK: date fields (presets + the embedded calendar)

    func test_dateField_offersPresets() throws {
        let s = suggest("after:")
        XCTAssertEqual(s.map(\.label), ["after:today", "after:yesterday", "after:7d", "after:30d", "after:90d"])
        guard case .addChip(let chip) = try XCTUnwrap(s.first).action else { return XCTFail() }
        XCTAssertEqual(chip.field, "after")
        XCTAssertEqual(chip.value, "today")
    }

    func test_dateField_partialFiltersPresets() {
        XCTAssertEqual(suggest("before:7").map(\.label), ["before:7d"])
    }

    func test_dateField_detectionForCalendar() {
        XCTAssertEqual(SearchSuggestionEngine.dateField(of: "before:")?.field, "before")
        XCTAssertEqual(SearchSuggestionEngine.dateField(of: "is:unread after:20")?.field, "after")
        let negated = SearchSuggestionEngine.dateField(of: "-before:")
        XCTAssertEqual(negated?.negated, true)
        XCTAssertNil(SearchSuggestionEngine.dateField(of: "from:lake"))
        XCTAssertNil(SearchSuggestionEngine.dateField(of: "rates"))
    }

    // MARK: loading affordance

    func test_wantsContacts_onSenderTokens() {
        XCTAssertTrue(SearchSuggestionEngine.wantsContacts("from:lake"))
        XCTAssertTrue(SearchSuggestionEngine.wantsContacts("is:unread to:"))
        XCTAssertTrue(SearchSuggestionEngine.wantsContacts("-from:spam"))
        XCTAssertFalse(SearchSuggestionEngine.wantsContacts("tag:inbox"))
        XCTAssertFalse(SearchSuggestionEngine.wantsContacts("lake"))
    }

    // MARK: raw-query mode detection

    func test_rawSyntax_detected() {
        for raw in ["from:(a OR b)", "(from:a or from:b)", "\"weekly digest\"",
                    "from:/sunfly/", "rates or invoices", "not tag:spam",
                    "tag:inbox and tag:flagged"] {
            XCTAssertTrue(SearchSuggestionEngine.isRawQuerySyntax(raw), "should be raw: \(raw)")
        }
    }

    func test_plainTextAndTokens_areNotRaw() {
        for plain in ["sunfly", "from:matt@mattblum.com rates", "is:unread newer:7d", ""] {
            XCTAssertFalse(SearchSuggestionEngine.isRawQuerySyntax(plain), "not raw: \(plain)")
        }
    }

    // MARK: token helpers

    func test_headAndLastToken_splitConsistently() {
        XCTAssertEqual(SearchSuggestionEngine.head(of: "a b c"), "a b ")
        XCTAssertEqual(SearchSuggestionEngine.lastToken(of: "a b c"), "c")
        XCTAssertEqual(SearchSuggestionEngine.head(of: "solo"), "")
        XCTAssertEqual(SearchSuggestionEngine.lastToken(of: "solo"), "solo")
        XCTAssertEqual(SearchSuggestionEngine.lastToken(of: "ends "), "")
    }
}
