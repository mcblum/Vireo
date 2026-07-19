import XCTest
@testable import Vireo

/// The confirm-form tier of the blocked-unsubscribe flow: the scanner only
/// offers "Confirm for Me" on pages simple enough to act on honestly — one
/// candidate form, nothing a human would have to fill or choose — and the
/// serialization matches what a browser would submit.
final class UnsubscribeFormTests: XCTestCase {
    private let page = URL(string: "https://lists.example.com/u/confirm?id=42")!

    private func scan(_ html: String) -> UnsubscribeForm? {
        UnsubscribeLinkScanner.confirmForm(inHTML: html, pageURL: page)
    }

    // MARK: - Scanner

    func test_simpleConfirmForm_parses() throws {
        let form = try XCTUnwrap(scan("""
        <html><body><form action="/u/do-unsubscribe" method="post">
          <input type="hidden" name="token" value="abc123">
          <input type="hidden" name="list" value="news">
          <button type="submit">Confirm Unsubscribe</button>
        </form></body></html>
        """))
        XCTAssertEqual(form.action.absoluteString, "https://lists.example.com/u/do-unsubscribe")
        XCTAssertEqual(form.method, "POST")
        XCTAssertEqual(form.submitLabel, "Confirm Unsubscribe")
        XCTAssertEqual(form.fields, [.init(name: "token", value: "abc123"),
                                     .init(name: "list", value: "news")])
    }

    func test_methodDefaultsToGET_andActionDefaultsToPageURL() throws {
        let form = try XCTUnwrap(scan("""
        <form><input type="hidden" name="t" value="1"><input type="submit" value="Unsubscribe"></form>
        """))
        XCTAssertEqual(form.method, "GET")
        XCTAssertEqual(form.action, page)
    }

    func test_namedSubmitControl_contributesItsField() throws {
        let form = try XCTUnwrap(scan("""
        <form action="/u/x"><input type="submit" name="op" value="Unsubscribe"></form>
        """))
        XCTAssertEqual(form.fields, [.init(name: "op", value: "Unsubscribe")])
    }

    func test_labelLessForm_qualifiesByUnsubscribeAction() throws {
        // The button says just "Go" — the unsubscribe-flavored ACTION qualifies
        // the form, and the display label falls back to the generic verb.
        let form = try XCTUnwrap(scan("""
        <form action="/list-manage/unsub?u=9" method="POST">
          <input type="hidden" name="u" value="9"><button type="submit">Go</button>
        </form>
        """))
        XCTAssertEqual(form.submitLabel, "Unsubscribe")
        XCTAssertEqual(form.method, "POST")
    }

    func test_pagesNeedingAHuman_returnNil() {
        // Empty visible input — a human must type something.
        XCTAssertNil(scan("""
        <form action="/u/x"><input type="email" name="email" value="">
        <button>Unsubscribe</button></form>
        """))
        // A select — a choice we won't guess.
        XCTAssertNil(scan("""
        <form action="/u/x"><select name="reason"><option>too many</option></select>
        <button>Unsubscribe</button></form>
        """))
        // Two candidate forms — ambiguous.
        XCTAssertNil(scan("""
        <form action="/u/a"><button>Unsubscribe</button></form>
        <form action="/u/b"><button>Opt out</button></form>
        """))
        // No unsubscribe vocabulary anywhere: a login form must never qualify.
        XCTAssertNil(scan("""
        <form action="/login"><input type="hidden" name="csrf" value="x">
        <button>Sign in</button></form>
        """))
        XCTAssertNil(scan("<html><body>No form here.</body></html>"))
    }

    func test_checkedBoxesIncluded_uncheckedSkipped() throws {
        let form = try XCTUnwrap(scan("""
        <form action="/u/x">
          <input type="checkbox" name="all" value="yes" checked>
          <input type="checkbox" name="partial" value="no">
          <button>Unsubscribe</button>
        </form>
        """))
        XCTAssertEqual(form.fields, [.init(name: "all", value: "yes")])
    }

    // MARK: - Serialization

    func test_formEncoding_matchesBrowserRules() {
        XCTAssertEqual(UnsubscribeForm.formEncoded("a b&c=d"), "a+b%26c%3Dd")
        XCTAssertEqual(UnsubscribeForm.formEncoded("safe-._*"), "safe-._*")
        let form = UnsubscribeForm(action: URL(string: "https://x.test/u")!, method: "POST",
                                   fields: [.init(name: "e mail", value: "a@b.c")],
                                   submitLabel: "Unsubscribe")
        XCTAssertEqual(form.encodedFields, "e+mail=a%40b.c")
    }

    func test_getURL_appendsToExistingQuery() {
        let form = UnsubscribeForm(action: URL(string: "https://x.test/u?id=1")!, method: "GET",
                                   fields: [.init(name: "op", value: "unsub")],
                                   submitLabel: "Unsubscribe")
        XCTAssertEqual(form.getURL.absoluteString, "https://x.test/u?id=1&op=unsub")
    }

    // MARK: - Webhook payload

    func test_settingsPayloadExample_matchesTheRealPayloadKeys() throws {
        // The Settings pane documents the webhook body — its example must not
        // drift from what fireUnsubscribeBlockedWebhook actually sends.
        let example = UnsubscribeWebhook.payloadExample
        let json = try XCTUnwrap(example.range(of: "{").map { String(example[$0.lowerBound...]) })
        let exampleObj = try XCTUnwrap(try JSONSerialization.jsonObject(
            with: Data(json.utf8)) as? [String: String])
        let real = try XCTUnwrap(try JSONSerialization.jsonObject(
            with: UnsubscribeEngine.blockedWebhookPayload(host: "h", url: "u", sender: "s")) as? [String: String])
        XCTAssertEqual(Set(exampleObj.keys), Set(real.keys))
        XCTAssertEqual(exampleObj["event"], real["event"])
    }

    func test_blockedWebhookPayload_shape() throws {
        let data = UnsubscribeEngine.blockedWebhookPayload(host: "pages.chewy.com",
                                                  url: "https://pages.chewy.com/unsub?x=1",
                                                  sender: "news@chewy.com")
        let obj = try XCTUnwrap(try JSONSerialization.jsonObject(with: data) as? [String: String])
        XCTAssertEqual(obj, ["event": "unsubscribe-page-blocked",
                             "host": "pages.chewy.com",
                             "url": "https://pages.chewy.com/unsub?x=1",
                             "sender": "news@chewy.com"])
    }
}
