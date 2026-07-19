import XCTest
@testable import Vireo

/// The DNS-blocked unsubscribe flow (Pi-hole blackholes marketing domains):
/// preflight classification, and the honesty rule for the in-app DoH fetch —
/// a fetched page only counts as unsubscribed when it SAYS the unsubscribe
/// completed.
final class UnsubscribeBlockedTests: XCTestCase {

    // MARK: - Blackhole classification (pure)

    func test_blackholeAddresses() {
        XCTAssertTrue(UnsubscribePreflight.isBlackholeAddress("0.0.0.0"))    // Pi-hole default
        XCTAssertTrue(UnsubscribePreflight.isBlackholeAddress("::"))
        XCTAssertTrue(UnsubscribePreflight.isBlackholeAddress("::1"))
        XCTAssertTrue(UnsubscribePreflight.isBlackholeAddress("127.0.0.1"))
        XCTAssertTrue(UnsubscribePreflight.isBlackholeAddress("127.53.53.53"))
        XCTAssertFalse(UnsubscribePreflight.isBlackholeAddress("104.16.0.1"))
        XCTAssertFalse(UnsubscribePreflight.isBlackholeAddress("192.168.50.1"))
        XCTAssertFalse(UnsubscribePreflight.isBlackholeAddress("2606:4700::1111"))
    }

    func test_hostBlackholed_localhostIsBlackholed_realHostIsNot() async {
        // localhost deterministically resolves to loopback — the one safe
        // end-to-end exercise of the getaddrinfo path without network reliance.
        let loopback = await UnsubscribePreflight.hostBlackholed("localhost")
        XCTAssertTrue(loopback)
        // A numeric non-blackhole "host" resolves to itself.
        let real = await UnsubscribePreflight.hostBlackholed("192.0.2.1")
        XCTAssertFalse(real)
    }

    // MARK: - "Reads as unsubscribed" honesty rule

    private func data(_ s: String) -> Data { Data(s.utf8) }

    func test_confirmationPages_readAsUnsubscribed() {
        XCTAssertTrue(UnsubscribeEngine.readsAsUnsubscribed(html: data(
            "<html><body><h1>Unsubscribe Successful</h1></body></html>")))
        XCTAssertTrue(UnsubscribeEngine.readsAsUnsubscribed(html: data(
            "<html><body>You have been removed from our mailing list.</body></html>")))
        XCTAssertTrue(UnsubscribeEngine.readsAsUnsubscribed(html: data(
            "<p>You will no longer receive emails from Chewy.</p>")))
    }

    func test_formAndInstructionPages_doNotReadAsUnsubscribed() {
        // A confirm-form page: the verb appears, the completion doesn't.
        XCTAssertFalse(UnsubscribeEngine.readsAsUnsubscribed(html: data(
            "<html><body>Do you want to unsubscribe? <button>Confirm</button></body></html>")))
        // An instruction is not a completion.
        XCTAssertFalse(UnsubscribeEngine.readsAsUnsubscribed(html: data(
            "<p>Click here to be removed from this list.</p>")))
        XCTAssertFalse(UnsubscribeEngine.readsAsUnsubscribed(html: data("")))
        // Success words inside markup attributes don't count — only visible text.
        XCTAssertFalse(UnsubscribeEngine.readsAsUnsubscribed(html: data(
            "<a href=\"https://x.test/unsubscribed-page\">Manage preferences</a>")))
    }

    // MARK: - GET redirect handling reuses the POST's rules

    func test_getRedirects_followEveryRedirectClass() {
        // 301/302/303 and 307/308 all continue a GET (no method to downgrade).
        for status in [301, 302, 303, 307, 308] {
            XCTAssertNotNil(UnsubscribeHTTP.redirectAction(status: status, method: "GET"), "\(status)")
        }
        XCTAssertNil(UnsubscribeHTTP.redirectAction(status: 200, method: "GET"))
        XCTAssertNil(UnsubscribeHTTP.redirectAction(status: 404, method: "GET"))
    }
}
