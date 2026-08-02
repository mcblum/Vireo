import XCTest
import Network
@testable import Vireo

/// The MCP server's pure pieces: HTTP request framing and the tool metadata.
/// End-to-end (listener + JSON-RPC round-trip) is verified live against
/// `claude mcp` — these pin the parsing rules that would fail silently.
final class MCPServerTests: XCTestCase {

    // MARK: HTTP framing

    private func request(_ body: String, extraHeaders: String = "") -> Data {
        Data(("POST /mcp HTTP/1.1\r\nHost: localhost\r\nContent-Type: application/json\r\n"
              + "Content-Length: \(body.utf8.count)\r\n\(extraHeaders)\r\n" + body).utf8)
    }

    func test_completeRequest_parses() {
        let parsed = HTTPRequest.parse(request(#"{"jsonrpc":"2.0"}"#))
        XCTAssertEqual(parsed?.method, "POST")
        XCTAssertEqual(parsed?.path, "/mcp")
        XCTAssertEqual(parsed?.headers["content-type"], "application/json")
        XCTAssertEqual(parsed.map { String(decoding: $0.body, as: UTF8.self) }, #"{"jsonrpc":"2.0"}"#)
    }

    func test_partialBody_returnsNilUntilComplete() {
        // Body still streaming in — the reader must keep buffering, not truncate.
        let full = request(#"{"jsonrpc":"2.0","method":"tools/list"}"#)
        let partial = full.prefix(full.count - 10)
        XCTAssertNil(HTTPRequest.parse(Data(partial)))
        XCTAssertNotNil(HTTPRequest.parse(full))
    }

    func test_headersOnly_notYetComplete() {
        XCTAssertNil(HTTPRequest.parse(Data("POST /mcp HTTP/1.1\r\nContent-Le".utf8)))
    }

    func test_bodyLongerThanContentLength_trimsToDeclared() {
        // Keep-alive clients may pipeline; only the declared body belongs to
        // this request.
        var data = request("12345")
        data.append(Data("EXTRA".utf8))
        let parsed = HTTPRequest.parse(data)
        XCTAssertEqual(parsed.map { String(decoding: $0.body, as: UTF8.self) }, "12345")
    }

    func test_headerNames_lowercased() {
        let parsed = HTTPRequest.parse(request("{}", extraHeaders: "X-Custom-THING: v\r\n"))
        XCTAssertEqual(parsed?.headers["x-custom-thing"], "v")
    }

    // MARK: bearer-token auth (Settings ▸ MCP ▸ Require authentication)

    func test_authorized_exactBearerToken_passes() {
        XCTAssertTrue(MCPServer.authorized(header: "Bearer abc123", token: "abc123"))
    }

    func test_authorized_schemeIsCaseInsensitive() {
        XCTAssertTrue(MCPServer.authorized(header: "bearer abc123", token: "abc123"))
        XCTAssertTrue(MCPServer.authorized(header: "BEARER abc123", token: "abc123"))
    }

    func test_authorized_wrongToken_missingHeader_wrongScheme_allRefused() {
        XCTAssertFalse(MCPServer.authorized(header: "Bearer nope", token: "abc123"))
        XCTAssertFalse(MCPServer.authorized(header: nil, token: "abc123"))
        XCTAssertFalse(MCPServer.authorized(header: "Basic abc123", token: "abc123"))
        XCTAssertFalse(MCPServer.authorized(header: "abc123", token: "abc123"))
        XCTAssertFalse(MCPServer.authorized(header: "Bearer", token: "abc123"))
        // Prefix of the real token must not pass.
        XCTAssertFalse(MCPServer.authorized(header: "Bearer abc", token: "abc123"))
    }

    func test_constantTimeEquals_matchesEqualityExactly() {
        XCTAssertTrue(MCPServer.constantTimeEquals("abc123", "abc123"))
        XCTAssertTrue(MCPServer.constantTimeEquals("", ""))
        XCTAssertFalse(MCPServer.constantTimeEquals("abc123", "abc124"))
        XCTAssertFalse(MCPServer.constantTimeEquals("abc", "abc123"), "prefix must not pass")
        XCTAssertFalse(MCPServer.constantTimeEquals("abc123", "abc"))
        XCTAssertFalse(MCPServer.constantTimeEquals("", "x"))
        // Full UTF-8, not just ASCII — tokens are opaque strings.
        XCTAssertTrue(MCPServer.constantTimeEquals("töken-🙂", "töken-🙂"))
        XCTAssertFalse(MCPServer.constantTimeEquals("töken", "token"))
    }

    // MARK: Origin rejection (the MCP spec's Origin check — DNS-rebinding
    // defense: browser-issued requests always carry Origin, native MCP
    // clients never do)

    func test_allowsOrigin_absentHeader_passes() {
        // The real clients (Claude Desktop / `claude mcp`) send no Origin.
        XCTAssertTrue(MCPServer.allowsOrigin(nil))
    }

    func test_allowsOrigin_anyOriginValue_refused() {
        XCTAssertFalse(MCPServer.allowsOrigin("http://evil.example"))
        XCTAssertFalse(MCPServer.allowsOrigin("https://localhost"))
        // Even a local-looking origin is a browser page — refuse it.
        XCTAssertFalse(MCPServer.allowsOrigin("http://127.0.0.1:8765"))
        // Opaque/sandboxed browser contexts send the literal string "null".
        XCTAssertFalse(MCPServer.allowsOrigin("null"))
        XCTAssertFalse(MCPServer.allowsOrigin(""))
    }

    func test_originHeader_survivesFramingLowercased() {
        // The gate reads headers["origin"] — framing must deliver it whatever
        // case the browser used on the wire.
        let parsed = HTTPRequest.parse(request("{}", extraHeaders: "Origin: http://evil.example\r\n"))
        XCTAssertEqual(parsed?.headers["origin"], "http://evil.example")
    }

    func test_mcpConfig_decodesPreAuthConfigs_requireAuthDefaultsOff() throws {
        // config.json written before the field existed must keep decoding —
        // a decode failure silently resets the user's MCP settings.
        let legacy = Data(#"{"enabled":true,"port":9001}"#.utf8)
        let cfg = try JSONDecoder().decode(MCPConfig.self, from: legacy)
        XCTAssertTrue(cfg.enabled)
        XCTAssertEqual(cfg.port, 9001)
        XCTAssertFalse(cfg.isAuthRequired)
    }

    // MARK: rebind-decision logic (Settings ▸ MCP ▸ Require authentication
    // toggle must NOT restart the listener — the "port already in use" bug)

    func test_needsRebind_authOnlyChange_whileRunning_isFalse() {
        let running = MCPConfig(enabled: true, port: 8765, requireAuth: false)
        let authOn = MCPConfig(enabled: true, port: 8765, requireAuth: true)
        XCTAssertFalse(authOn.needsRebind(from: running, isRunning: true),
                        "toggling auth must not rebind the socket — that's the race that caused the bug")
    }

    func test_needsRebind_regenerateToken_sameConfig_whileRunning_isFalse() {
        let config = MCPConfig(enabled: true, port: 8765, requireAuth: true)
        XCTAssertFalse(config.needsRebind(from: config, isRunning: true))
    }

    func test_needsRebind_portChange_whileRunning_isTrue() {
        let before = MCPConfig(enabled: true, port: 8765, requireAuth: false)
        let after = MCPConfig(enabled: true, port: 9001, requireAuth: false)
        XCTAssertTrue(after.needsRebind(from: before, isRunning: true))
    }

    func test_needsRebind_notRunning_isAlwaysTrue_evenWithIdenticalConfig() {
        // Covers first launch (nothing bound yet) and recovering from a prior
        // bind failure — always worth trying to bind, config diff or not.
        let config = MCPConfig(enabled: true, port: 8765, requireAuth: true)
        XCTAssertTrue(config.needsRebind(from: config, isRunning: false))
        XCTAssertTrue(config.needsRebind(from: nil, isRunning: false))
    }

    // MARK: bind-retry policy (EADDRINUSE close/TIME_WAIT race after our own
    // cancel — retry briefly instead of reporting a false failure)

    func test_bindRetryPolicy_isSaneAndBounded() {
        XCTAssertGreaterThan(MCPServer.bindRetryAttempts, 0)
        XCTAssertLessThanOrEqual(MCPServer.bindRetryAttempts, 10, "too many retries would hang the UI in \"Restarting…\"")
        XCTAssertGreaterThan(MCPServer.bindRetryDelay, 0)
        XCTAssertLessThan(MCPServer.bindRetryDelay, 2, "a multi-second per-retry delay would feel broken")
    }

    func test_isAddressInUse_detectsEADDRINUSE_notOtherPosixErrors() {
        XCTAssertTrue(MCPServer.isAddressInUse(.posix(.EADDRINUSE)))
        XCTAssertFalse(MCPServer.isAddressInUse(.posix(.EACCES)))
        XCTAssertFalse(MCPServer.isAddressInUse(.dns(0)))
    }

    // MARK: tool metadata

    @MainActor
    func test_toolDefinitions_areWellFormed() throws {
        XCTAssertFalse(MCPTools.definitions.isEmpty)
        var seen = Set<String>()
        for tool in MCPTools.definitions {
            let name = tool["name"] as? String
            XCTAssertNotNil(name, "every tool needs a name")
            XCTAssertTrue(seen.insert(name!).inserted, "duplicate tool name \(name!)")
            XCTAssertNotNil(tool["description"] as? String)
            let schema = tool["inputSchema"] as? [String: Any]
            XCTAssertEqual(schema?["type"] as? String, "object", "\(name!) schema must be an object")
            // The whole definition must survive JSON encoding (it goes on the wire).
            XCTAssertTrue(JSONSerialization.isValidJSONObject(tool), "\(name!) not JSON-encodable")
        }
        // The committed surface — renaming a tool is a breaking change for agents.
        XCTAssertEqual(seen, ["search_mail", "read_thread", "triage",
                              "list_mailboxes", "save_nest", "delete_nest", "compose_draft",
                              // 0.0.56 template surface:
                              "list_templates", "upsert_template", "delete_template",
                              "list_workflows", "upsert_workflow", "delete_workflow",
                              "test_workflow", "apply_workflow",
                              "enable_workflow", "disable_workflow",
                              // 0.0.39 surface completion:
                              "raw_message", "manage_folder",
                              "list_reminders", "set_reminder", "cancel_reminder",
                              "list_drafts", "open_draft", "discard_draft",
                              "run_workflow",
                              // 0.0.56 sync surface:
                              "sync_now"])
    }
}
