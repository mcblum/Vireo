import XCTest
@testable import Vireo

/// Tests for `LLMClassifier.parse` / `coerceBool` — the lenient parsing of a local
/// model's output. Small models emit prose-wrapped JSON, string booleans, and
/// sibling keys; these directly govern whether a verdict is trusted, so the leniency
/// must be exact (and must still reject genuine garbage rather than guessing spam).
final class LLMParseTests: XCTestCase {

    // MARK: coerceBool

    func test_coerceBool_acceptsRealBools() {
        XCTAssertEqual(LLMClassifier.coerceBool(true), true)
        XCTAssertEqual(LLMClassifier.coerceBool(false), false)
    }

    func test_coerceBool_acceptsNumbers() {
        XCTAssertEqual(LLMClassifier.coerceBool(NSNumber(value: 1)), true)
        XCTAssertEqual(LLMClassifier.coerceBool(NSNumber(value: 0)), false)
    }

    func test_coerceBool_acceptsCommonStringSpellings() {
        for s in ["true", "yes", "y", "spam", "1", "TRUE", " Yes "] {
            XCTAssertEqual(LLMClassifier.coerceBool(s), true, "expected \(s) → true")
        }
        for s in ["false", "no", "n", "ham", "not spam", "0"] {
            XCTAssertEqual(LLMClassifier.coerceBool(s), false, "expected \(s) → false")
        }
    }

    func test_coerceBool_returnsNilForUnknown() {
        XCTAssertNil(LLMClassifier.coerceBool("maybe"))
        XCTAssertNil(LLMClassifier.coerceBool(nil))
    }

    // MARK: parse

    func test_parse_wellFormedJSON() throws {
        let p = try XCTUnwrap(LLMClassifier.parse(#"{"spam": true, "confidence": 0.9, "category": "phish", "reason": "fake login"}"#))
        XCTAssertTrue(p.spam)
        XCTAssertEqual(p.confidence, 0.9, accuracy: 0.0001)
        XCTAssertEqual(p.category, "phish")
        XCTAssertEqual(p.reason, "fake login")
    }

    func test_parse_extractsJSONWrappedInProseAndFences() throws {
        let content = """
        Sure! Here is my answer:
        ```json
        {"spam": false, "confidence": 0.2, "category": "newsletter", "reason": "subscribed"}
        ```
        """
        let p = try XCTUnwrap(LLMClassifier.parse(content))
        XCTAssertFalse(p.spam)
        XCTAssertEqual(p.confidence, 0.2, accuracy: 0.0001)
    }

    func test_parse_acceptsSiblingSpamKeys() throws {
        XCTAssertEqual(try XCTUnwrap(LLMClassifier.parse(#"{"is_spam": true, "confidence": 0.8}"#)).spam, true)
        XCTAssertEqual(try XCTUnwrap(LLMClassifier.parse(#"{"isSpam": false, "confidence": 0.1}"#)).spam, false)
    }

    func test_parse_coercesStringSpamValue() throws {
        XCTAssertEqual(try XCTUnwrap(LLMClassifier.parse(#"{"spam": "yes", "confidence": 0.7}"#)).spam, true)
    }

    func test_parse_defaultsConfidenceFromVerdictWhenMissing() throws {
        XCTAssertEqual(try XCTUnwrap(LLMClassifier.parse(#"{"spam": true}"#)).confidence, 0.8, accuracy: 0.0001)
        XCTAssertEqual(try XCTUnwrap(LLMClassifier.parse(#"{"spam": false}"#)).confidence, 0.2, accuracy: 0.0001)
    }

    func test_parse_returnsNilForGarbage() {
        XCTAssertNil(LLMClassifier.parse("I'm sorry, I can't help with that."))
        XCTAssertNil(LLMClassifier.parse("{}"))                       // no spam key at all
        XCTAssertNil(LLMClassifier.parse(#"{"spam": "perhaps"}"#))    // unrecognized value
    }

    // MARK: summary

    func test_parse_extractsSummaryWhenPresent() throws {
        let p = try XCTUnwrap(LLMClassifier.parse(
            #"{"spam": false, "confidence": 0.1, "category": "personal", "reason": "from a friend", "summary": "Lunch plans for Saturday."}"#))
        XCTAssertEqual(p.summary, "Lunch plans for Saturday.")
    }

    func test_parse_summaryIsNilWhenAbsent() throws {
        XCTAssertNil(try XCTUnwrap(LLMClassifier.parse(#"{"spam": false, "confidence": 0.1}"#)).summary)
    }

    // MARK: kind (the Flock label the enum-constrained schema now returns)

    func test_parse_extractsKindWhenPresent() throws {
        let p = try XCTUnwrap(LLMClassifier.parse(
            #"{"spam": false, "confidence": 0.1, "reason": "order shipped", "kind": "receipt"}"#))
        XCTAssertEqual(p.kind, "receipt")
    }

    func test_parse_kindIsNilWhenAbsent() throws {
        XCTAssertNil(try XCTUnwrap(LLMClassifier.parse(#"{"spam": true, "confidence": 0.9}"#)).kind)
    }

    func test_cleanSummary_treatsBlankAsNil() {
        XCTAssertNil(LLMClassifier.cleanSummary("   \n  "))
        XCTAssertNil(LLMClassifier.cleanSummary(nil))
        XCTAssertEqual(LLMClassifier.cleanSummary("  Hi there  "), "Hi there")
    }

    // MARK: summary model selection

    func test_summaryModel_emptyFallsBackToDetectionModel() {
        var cfg = LLMConfig.default
        cfg.model = "smart-model"
        cfg.summaryModel = ""
        XCTAssertEqual(cfg.effectiveSummaryModel, "smart-model")
        XCTAssertFalse(cfg.summariesUseSeparateModel)   // empty → free combined call
    }

    func test_summaryModel_sameAsDetectionIsNotSeparate() {
        var cfg = LLMConfig.default
        cfg.model = "smart-model"
        cfg.summaryModel = "smart-model"
        XCTAssertFalse(cfg.summariesUseSeparateModel)   // same model → no second call
    }

    func test_summaryModel_distinctTriggersSeparateCall() {
        var cfg = LLMConfig.default
        cfg.model = "smart-model"
        cfg.summaryModel = "cheap-model"
        XCTAssertEqual(cfg.effectiveSummaryModel, "cheap-model")
        XCTAssertTrue(cfg.summariesUseSeparateModel)
    }

    // MARK: body cleaning (garbage-in was the cause of weak summaries)

    func test_cleanBody_decodesQuotedPrintable() {
        // "=C3=A9" is é; "=\n" is a soft line break that should vanish.
        XCTAssertEqual(LLMClassifier.decodeQuotedPrintable("Caf=C3=A9 du=\nmonde"), "Café dumonde")
    }

    func test_cleanBody_stripsStyleBlockContents() {
        let html = "<style>body { color: red; width: 100%; }</style><p>Hello there</p>"
        let out = LLMClassifier.cleanBody(html)
        XCTAssertFalse(out.contains("color"), "CSS leaked into the snippet: \(out)")
        XCTAssertTrue(out.contains("Hello there"))
    }

    func test_cleanBody_dropsInvisibleSpacerChars() {
        // Marketing preheader padding: zero-width spaces that used to eat the budget.
        let padded = "Real content\u{200B}\u{200C}\u{FEFF}\u{00AD} here"
        let out = LLMClassifier.cleanBody(padded)
        XCTAssertEqual(out, "Real content here")
    }

    func test_cleanBody_dropsMimePartHeaders() {
        let body = "--_=boundary123\nContent-Type: text/html; charset=utf-8\nContent-Transfer-Encoding: 7bit\n\nYour order shipped Tuesday"
        let out = LLMClassifier.cleanBody(body)
        XCTAssertFalse(out.lowercased().contains("content-type"))
        XCTAssertFalse(out.contains("boundary123"))
        XCTAssertTrue(out.contains("Your order shipped Tuesday"))
    }

    func test_cleanBody_dropsLongBase64Blobs() {
        let blob = String(repeating: "QUJDREVGR0g", count: 12)   // ~130 chars, no spaces
        let out = LLMClassifier.cleanBody("Before \(blob) after")
        XCTAssertFalse(out.contains(blob))
        XCTAssertTrue(out.contains("Before") && out.contains("after"))
    }

    func test_decodeEntities_commonOnes() {
        XCTAssertEqual(LLMClassifier.decodeEntities("Tom &amp; Jerry &lt;3 &nbsp;done"), "Tom & Jerry <3  done")
    }

    func test_decodeEntities_numeric() {
        XCTAssertEqual(LLMClassifier.decodeEntities("myVCA&#8482; bullet&#x2022;end"), "myVCA™ bullet•end")
    }

    /// The VCA failure: CSS dumped into the text/plain part, real content (the date) in
    /// the HTML part. Preferring the HTML part must surface the date so the model can't
    /// hallucinate one.
    func test_cleanBody_prefersHtmlPartWhenTextPlainIsJunk() {
        let raw = """
        --==boundary_abc123==
        Content-Type: text/plain; charset=utf-8
        Content-Transfer-Encoding: quoted-printable

        body {=0Aheight: 100% !important;=0A}=0Adiv { margin: 0; }

        --==boundary_abc123==
        Content-Type: text/html; charset=utf-8
        Content-Transfer-Encoding: quoted-printable

        <html><body><p>Your membership renews on 09/30/2026.</p></body></html>
        --==boundary_abc123==--
        """
        let out = LLMClassifier.cleanBody(raw)
        XCTAssertTrue(out.contains("09/30/2026"), "real date missing: \(out)")
        XCTAssertTrue(out.contains("membership renews"))
        XCTAssertFalse(out.contains("!important"), "CSS from text/plain leaked: \(out)")
    }

    func test_cleanBody_plainTextEmailStillWorks() {
        // No MIME parts → the whole body is the content.
        let out = LLMClassifier.cleanBody("Hi Matt, the meeting moved to 3pm on Friday.")
        XCTAssertEqual(out, "Hi Matt, the meeting moved to 3pm on Friday.")
    }

    // MARK: base64 parts (the Sunfly Cargo miss: truncated base64 fed to the model raw)

    func test_decodedBase64_toleratesMidStreamTruncation() {
        let full = Data("We have 100% available space with the good air freight.".utf8).base64EncodedString()
        let cut = String(full.prefix(full.count - 3))   // no longer a multiple of 4
        let out = try? XCTUnwrap(LLMClassifier.decodedBase64(cut))
        XCTAssertTrue(out?.hasPrefix("We have 100% available space") == true, "got: \(out ?? "nil")")
    }

    func test_decodedBase64_rejectsGarbage() {
        XCTAssertNil(LLMClassifier.decodedBase64("this is !!! not *** base64"))
        XCTAssertNil(LLMClassifier.decodedBase64("   \n  "))
    }

    /// An html part that won't decode must be SKIPPED so the readable text/plain part
    /// wins — undecoded base64 used to be kept and, being >20 chars, beat the decoded
    /// plain part; the model then saw only noise.
    func test_cleanBody_skipsUndecodableHtmlPartSoPlainWins() {
        let plainB64 = Data("Unsolicited freight rates from Shanghai to Mexico.".utf8).base64EncodedString()
        let raw = """
        --==boundary_abc123==
        Content-Type: text/plain; charset=utf-8
        Content-Transfer-Encoding: base64

        \(plainB64)

        --==boundary_abc123==
        Content-Type: text/html; charset=utf-8
        Content-Transfer-Encoding: base64

        %%% definitely @@@ not --- base64 &&& content ***

        --==boundary_abc123==--
        """
        let out = LLMClassifier.cleanBody(raw)
        XCTAssertTrue(out.contains("Unsolicited freight rates"), "plain part lost: \(out)")
        XCTAssertFalse(out.contains("%%%"), "undecodable html part leaked: \(out)")
    }

    /// Regression: the real spam email the assistant passed as ham (2026-07-02). 93KB,
    /// multipart/alternative, both parts base64; `extract()`'s 48KB cap truncated the
    /// html part mid-base64, strict decoding failed, and the model was fed 2000 chars
    /// of raw base64 — it then judged on From/Subject alone and called it transactional.
    /// The fixture replays the exact failure: same cap, real bytes.
    func test_cleanBody_sunflyFixture_truncatedAt48KB_yieldsReadableText() throws {
        let url = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "sunfly-spam", withExtension: "eml"))
        let head = try Data(contentsOf: url).prefix(48 * 1024)   // extract()'s read cap
        let text = try XCTUnwrap(String(data: head, encoding: .utf8))
        let split = try XCTUnwrap(text.range(of: "\n\n"))
        let out = LLMClassifier.cleanBody(String(text[split.upperBound...]))
        XCTAssertTrue(out.contains("available space"), "sales pitch missing — model got noise: \(out.prefix(200))")
        XCTAssertFalse(out.contains("PGRpdj4"), "raw base64 leaked into the snippet")
    }

    // MARK: - Quoted-history stripping (the misattributed-summary bug)

    func test_cleanBody_dropsPlainTextQuotedLines() {
        // The live failure: Corey's one new line + Kimberly's whole quoted
        // message — tag/whitespace flattening erased the quote markers and her
        // phone number surfaced in HIS summary.
        let body = """
        My cell is (303) 514-9982.

        On Jul 4, 2026, at 8:44 AM, Kimberly Lane wrote:
        > Cy will be away until July 11.
        > my phone number is (917) 863-8903
        """
        let out = LLMClassifier.cleanBody(body)
        XCTAssertTrue(out.contains("303"), "the sender's own content must survive")
        XCTAssertFalse(out.contains("917"), "quoted history leaked: \(out)")
        XCTAssertFalse(out.lowercased().contains("wrote:"), "attribution line leaked")
    }

    func test_cleanBody_dropsHtmlBlockquote() {
        let body = "<div>See you at 6pm!</div><blockquote>my phone number is (917) 863-8903</blockquote>"
        let out = LLMClassifier.cleanBody(body)
        XCTAssertTrue(out.contains("6pm"))
        XCTAssertFalse(out.contains("917"), "blockquoted history leaked: \(out)")
    }

    func test_cleanBody_pureForward_keepsQuotedContent() {
        // Nothing but quotes (a bare forward): summarizing the quoted content
        // beats summarizing nothing.
        let body = """
        > Dinner is at 7 on Saturday at Lucia\'s.
        > Bring wine if you can.
        """
        let out = LLMClassifier.cleanBody(body)
        XCTAssertTrue(out.contains("Lucia"), "pure-quote fallback lost the content: \(out)")
    }
}

/// The summary-shortening gate (LLMClassifier.summaryNeedsShortening): only a
/// genuine rambler — well past the prompt's 20-word hard limit — costs the
/// corrective second call; obedient output never re-asks.
extension LLMParseTests {
    func test_summaryNeedsShortening_passesObedientSummaries() {
        XCTAssertFalse(LLMClassifier.summaryNeedsShortening(
            "Invoice #482 due Friday; autopay off"))
        XCTAssertFalse(LLMClassifier.summaryNeedsShortening(
            "Class tonight at 8:30; arrive 10 minutes early; cancel at least 12 hours ahead to avoid a fee"))  // 19 words
    }

    func test_summaryNeedsShortening_flagsRamblers() {
        let rambler = Array(repeating: "word", count: 30).joined(separator: " ")
        XCTAssertTrue(LLMClassifier.summaryNeedsShortening(rambler))
    }
}

/// cleanSummary strips schema punctuation the model echoed INTO the string
/// (field report: a rendered summary ending in `}`), while leaving normal
/// text — including internal punctuation and typographic quotes — intact.
extension LLMParseTests {
    func test_cleanSummary_stripsEchoedSchemaPunctuation() {
        XCTAssertEqual(LLMClassifier.cleanSummary("Energy bill $142.60 due July 28}"),
                       "Energy bill $142.60 due July 28")
        XCTAssertEqual(LLMClassifier.cleanSummary("{\"Bill due Friday\"}"), "Bill due Friday")
        XCTAssertEqual(LLMClassifier.cleanSummary("`Order shipped`"), "Order shipped")
    }

    func test_storableSummary_droppedForSpamVerdicts() {
        // A spam vote's inline summary is the judging call's rationale in
        // disguise ("Payment due soon; transaction mismatch; sender domain does
        // not match company domain" on a doctor's real bill — owner report
        // 2026-08-07). It must never reach the summary surfaces; the analysis
        // lives in `reason`, and a rescue re-summarizes on the clean path.
        XCTAssertNil(LLMClassifier.storableSummary("Mismatch; payment due soon", isSpam: true))
        XCTAssertEqual(LLMClassifier.storableSummary("Energy bill $142.60 due July 28", isSpam: false),
                       "Energy bill $142.60 due July 28")
        XCTAssertNil(LLMClassifier.storableSummary(nil, isSpam: false))
    }

    func test_cleanSummary_leavesNormalTextAlone() {
        XCTAssertEqual(LLMClassifier.cleanSummary("Class tonight 8:30; arrive early"),
                       "Class tonight 8:30; arrive early")
        XCTAssertEqual(LLMClassifier.cleanSummary("Says \u{201C}see you soon\u{201D}"),
                       "Says \u{201C}see you soon\u{201D}")   // typographic quotes stay
        XCTAssertNil(LLMClassifier.cleanSummary("  {} "))
        XCTAssertNil(LLMClassifier.cleanSummary(nil))
    }
}
