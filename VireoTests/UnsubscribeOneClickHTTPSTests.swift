import XCTest
@testable import Vireo

/// RFC 8058 §3.1 mandates https for the silent one-click POST (2026-07
/// security review, L1). An http:// header URL keeps the browser hand-off
/// path — where the user sees the page they landed on — but must never get
/// the silent POST, which would leak the click to a network observer and
/// can't authenticate the endpoint.
final class UnsubscribeOneClickHTTPSTests: XCTestCase {

    // MARK: - Header parsing

    func testHTTPSOneClickHeaderParsesAsOneClick() throws {
        let info = try XCTUnwrap(UnsubscribeInfo(listUnsubscribe: "<https://x.example/unsub?u=1>",
                                                 post: "List-Unsubscribe=One-Click"))
        XCTAssertTrue(info.oneClick)
        XCTAssertEqual(info.silentOneClickURL?.absoluteString, "https://x.example/unsub?u=1")
    }

    func testHTTPOneClickHeaderKeepsURLButRefusesSilentPOST() throws {
        let info = try XCTUnwrap(UnsubscribeInfo(listUnsubscribe: "<http://x.example/unsub?u=1>",
                                                 post: "List-Unsubscribe=One-Click"))
        XCTAssertFalse(info.oneClick, "an http target must not qualify as RFC 8058 one-click")
        XCTAssertEqual(info.httpURL, "http://x.example/unsub?u=1", "the browser hand-off keeps the URL")
        XCTAssertNil(info.silentOneClickURL)
    }

    func testSchemeCheckIsCaseInsensitive() throws {
        let info = try XCTUnwrap(UnsubscribeInfo(listUnsubscribe: "<HTTPS://x.example/unsub>",
                                                 post: "List-Unsubscribe=One-Click"))
        XCTAssertTrue(info.oneClick)
        XCTAssertNotNil(info.silentOneClickURL)
    }

    func testMailtoOnlyHeaderNeverOneClick() throws {
        let info = try XCTUnwrap(UnsubscribeInfo(listUnsubscribe: "<mailto:leave@x.example>",
                                                 post: "List-Unsubscribe=One-Click"))
        XCTAssertFalse(info.oneClick)
        XCTAssertNil(info.silentOneClickURL)
        XCTAssertEqual(info.mailto, "leave@x.example")
    }

    // MARK: - Decision-point re-check (legacy stores)

    func testLegacyPersistedHTTPOneClickIsNeutralizedAtTheDecisionPoint() throws {
        // A pre-0.0.49 subscriptions.json can carry oneClick:true alongside an
        // http URL (parsed before the https requirement existed). The decode
        // keeps the stored flag, but silentOneClickURL — what AppState's
        // unsubscribe() actually keys the silent POST on — must refuse it.
        let json = """
        {"id":"l@x.example","senderName":"L","senderEmail":"l@x.example",
         "info":{"httpURL":"http://x.example/u","oneClick":true},
         "lastSubject":"s","lastSeen":"2026-07-01T00:00:00Z","unsubscribed":false}
        """
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let sub = try decoder.decode(Subscription.self, from: Data(json.utf8))
        XCTAssertTrue(sub.info.oneClick, "decode keeps the stored flag untouched")
        XCTAssertNil(sub.info.silentOneClickURL, "…but the silent POST is refused")
    }

    // MARK: - Scheme classifier

    func testIsHTTPSClassifier() {
        XCTAssertTrue(UnsubscribeInfo.isHTTPS("https://x.example/u"))
        XCTAssertFalse(UnsubscribeInfo.isHTTPS("http://x.example/u"))
        XCTAssertFalse(UnsubscribeInfo.isHTTPS("ftp://x.example/u"))
        XCTAssertFalse(UnsubscribeInfo.isHTTPS(nil))
        XCTAssertFalse(UnsubscribeInfo.isHTTPS(""))
        XCTAssertFalse(UnsubscribeInfo.isHTTPS("no scheme at all"))
    }
}
