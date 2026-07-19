import XCTest
import Network
@testable import Vireo

/// The OAuth loopback redirect's security posture (2026-07 security review,
/// M1): the redirect listener must bind 127.0.0.1 only — an all-interfaces
/// listener let anything on the LAN inject an authorization code — and the
/// redirect must echo the per-sign-in `state` nonce or its code is refused
/// (login CSRF: an attacker plants THEIR code so mail syncs into an account
/// they can read).
final class OAuthServiceTests: XCTestCase {

    // MARK: - Loopback pinning

    func testListenerParametersPinLoopbackWithEphemeralPort() {
        let params = OAuthService.loopbackListenerParameters()
        XCTAssertEqual(params.requiredLocalEndpoint,
                       NWEndpoint.hostPort(host: .ipv4(.loopback), port: .any),
                       "the redirect listener must never bind a routable interface")
    }

    func testPinnedListenerStillGetsAnOSAssignedPort() throws {
        // The regression that would silently break sign-in: pinning the local
        // endpoint must still yield a real ephemeral port via listener.port —
        // startLoopback polls for it and throws .listener("no port assigned")
        // if the pin ever stops the OS from reporting one.
        let listener = try NWListener(using: OAuthService.loopbackListenerParameters())
        defer { listener.cancel() }
        listener.newConnectionHandler = { $0.cancel() }
        listener.start(queue: .global())
        var port: UInt16 = 0
        for _ in 0..<100 {
            if let assigned = listener.port?.rawValue, assigned != 0 { port = assigned; break }
            usleep(20_000)
        }
        XCTAssertNotEqual(port, 0, "no OS-assigned port — sign-in would fail at startLoopback")
    }

    // MARK: - state nonce (login-CSRF defense)

    private func redirectRequest(query: String) -> String {
        "GET /?\(query) HTTP/1.1\r\nHost: 127.0.0.1:53682\r\nConnection: close\r\n\r\n"
    }

    func testMatchingStateYieldsTheCode() {
        let request = redirectRequest(query: "state=nonce-42&code=4%2FauthCode")
        XCTAssertEqual(OAuthService.code(fromRedirect: request, expectedState: "nonce-42"),
                       "4/authCode")
    }

    func testWrongOrMissingStateRefusesTheCode() {
        XCTAssertNil(OAuthService.code(fromRedirect: redirectRequest(query: "state=forged&code=abc"),
                                       expectedState: "nonce-42"))
        XCTAssertNil(OAuthService.code(fromRedirect: redirectRequest(query: "code=abc"),
                                       expectedState: "nonce-42"),
                     "a redirect with no state at all must not be trusted")
    }

    func testMissingCodeIsNilEvenWithGoodState() {
        // Google's user-denied redirect: error=access_denied, no code.
        XCTAssertNil(OAuthService.code(fromRedirect: redirectRequest(query: "state=nonce-42&error=access_denied"),
                                       expectedState: "nonce-42"))
    }

    func testGarbageRequestIsNil() {
        XCTAssertNil(OAuthService.code(fromRedirect: "", expectedState: "n"))
        XCTAssertNil(OAuthService.code(fromRedirect: "GET /favicon.ico HTTP/1.1\r\n\r\n",
                                       expectedState: "n"))
    }

    // MARK: - authorization request shape

    func testAuthRequestURLCarriesStateAndPKCE() throws {
        let url = try XCTUnwrap(OAuthService.authRequestURL(
            clientID: "cid", redirect: "http://127.0.0.1:1234", challenge: "chal",
            email: "a@b.example", state: "nonce-42"))
        let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        func value(_ name: String) -> String? { items.first { $0.name == name }?.value }
        XCTAssertEqual(value("state"), "nonce-42")
        XCTAssertEqual(value("code_challenge"), "chal")
        XCTAssertEqual(value("code_challenge_method"), "S256")
        XCTAssertEqual(value("redirect_uri"), "http://127.0.0.1:1234")
        XCTAssertEqual(value("client_id"), "cid")
    }
}
