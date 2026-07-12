import XCTest
@testable import Vireo

/// Settings ▸ MCP ▸ Connect an agent — one snippet per harness, computed
/// purely from (port, token). Every harness × auth-on/off × a custom port is
/// pinned here, including token escaping in JSON/TOML/shell contexts — the
/// UI itself (MCPSettings) just wires `MCPHarness.snippet` to live state and
/// isn't independently tested (no view logic to pin beyond that wiring).
final class MCPConnectSnippetTests: XCTestCase {

    private let port: UInt16 = 8765
    private let customPort: UInt16 = 9001
    private let token = "vireo-abc123"

    // MARK: Claude Code

    func test_claudeCode_authOff_defaultPort() {
        XCTAssertEqual(MCPHarness.claudeCode.snippet(port: port, token: nil),
                        "claude mcp add --transport http vireo http://127.0.0.1:8765/mcp")
    }

    func test_claudeCode_authOn_includesHeaderFlag() {
        XCTAssertEqual(MCPHarness.claudeCode.snippet(port: port, token: token),
                        "claude mcp add --transport http vireo http://127.0.0.1:8765/mcp --header \"Authorization: Bearer vireo-abc123\"")
    }

    func test_claudeCode_customPort() {
        XCTAssertTrue(MCPHarness.claudeCode.snippet(port: customPort, token: nil)
            .contains("http://127.0.0.1:9001/mcp"))
    }

    func test_claudeCode_hasNoCaption_realCLIOneLiner() {
        XCTAssertNil(MCPHarness.claudeCode.caption)
    }

    // MARK: Claude Desktop (claude_desktop_config.json via mcp-remote —
    // the config file is stdio-only and cloud connectors can't reach
    // 127.0.0.1, so the snippet must bridge, not emit a bare url object)

    func test_claudeDesktop_authOff_bridgesThroughMcpRemote() {
        let snippet = MCPHarness.claudeDesktop.snippet(port: port, token: nil)
        XCTAssertTrue(isValidJSON(snippet), "malformed JSON:\n\(snippet)")
        XCTAssertTrue(snippet.contains("\"command\": \"npx\""))
        XCTAssertTrue(snippet.contains("\"mcp-remote\""))
        XCTAssertTrue(snippet.contains("\"http://127.0.0.1:8765/mcp\""))
        XCTAssertFalse(snippet.contains("--header"))
        // A bare url key would silently not work in Claude Desktop's config.
        XCTAssertFalse(snippet.contains("\"url\""))
    }

    func test_claudeDesktop_authOn_passesHeaderFlagArg() {
        let snippet = MCPHarness.claudeDesktop.snippet(port: port, token: token)
        XCTAssertTrue(isValidJSON(snippet), "malformed JSON:\n\(snippet)")
        XCTAssertTrue(snippet.contains("\"--header\""))
        XCTAssertTrue(snippet.contains("\"Authorization: Bearer vireo-abc123\""))
    }

    func test_claudeDesktop_authOn_headerIsOneArgsElement() throws {
        // The header must be a single element of the args array (mcp-remote
        // reads the value after --header), not split or inlined elsewhere.
        let snippet = MCPHarness.claudeDesktop.snippet(port: port, token: token)
        let root = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(snippet.utf8)) as? [String: Any])
        let servers = try XCTUnwrap(root["mcpServers"] as? [String: Any])
        let vireo = try XCTUnwrap(servers["vireo"] as? [String: Any])
        let args = try XCTUnwrap(vireo["args"] as? [String])
        XCTAssertEqual(args, ["mcp-remote", "http://127.0.0.1:8765/mcp",
                              "--header", "Authorization: Bearer vireo-abc123"])
        XCTAssertEqual(vireo["command"] as? String, "npx")
    }

    func test_claudeDesktop_customPort_flowsIntoBridgeURL() {
        let snippet = MCPHarness.claudeDesktop.snippet(port: customPort, token: token)
        XCTAssertTrue(snippet.contains("\"http://127.0.0.1:9001/mcp\""))
    }

    func test_claudeDesktop_tokenWithQuote_producesValidJSON() {
        let snippet = MCPHarness.claudeDesktop.snippet(port: port, token: #"weird"token"#)
        XCTAssertTrue(isValidJSON(snippet), "malformed JSON:\n\(snippet)")
        XCTAssertTrue(snippet.contains(#"Bearer weird\"token"#))
    }

    func test_claudeDesktop_captionNamesConfigPathAndBridge() {
        let caption = MCPHarness.claudeDesktop.caption
        XCTAssertTrue(caption?.contains("claude_desktop_config.json") == true)
        XCTAssertTrue(caption?.contains("mcp-remote") == true)
    }

    // MARK: Codex CLI (config.toml)

    func test_codexCLI_authOff_omitsHttpHeaders() {
        let snippet = MCPHarness.codexCLI.snippet(port: port, token: nil)
        XCTAssertEqual(snippet, "[mcp_servers.vireo]\nurl = \"http://127.0.0.1:8765/mcp\"")
        XCTAssertFalse(snippet.contains("http_headers"))
    }

    func test_codexCLI_authOn_includesHttpHeadersTable() {
        let snippet = MCPHarness.codexCLI.snippet(port: port, token: token)
        XCTAssertEqual(snippet,
                        "[mcp_servers.vireo]\nurl = \"http://127.0.0.1:8765/mcp\"\nhttp_headers = { \"Authorization\" = \"Bearer vireo-abc123\" }")
    }

    func test_codexCLI_captionPointsAtConfigToml() {
        XCTAssertEqual(MCPHarness.codexCLI.caption, "No CLI flag for HTTP headers yet — paste into ~/.codex/config.toml.")
    }

    // MARK: OpenCode (opencode.json)

    func test_openCode_authOff_omitsHeadersBlock() {
        let snippet = MCPHarness.openCode.snippet(port: port, token: nil)
        XCTAssertFalse(snippet.contains("headers"))
        XCTAssertTrue(snippet.contains("\"type\": \"remote\""))
        XCTAssertTrue(snippet.contains("\"url\": \"http://127.0.0.1:8765/mcp\""))
    }

    func test_openCode_authOn_includesBearerHeader() {
        let snippet = MCPHarness.openCode.snippet(port: port, token: token)
        XCTAssertTrue(snippet.contains("\"Authorization\": \"Bearer vireo-abc123\""))
        XCTAssertTrue(isValidJSON(snippet))
    }

    func test_openCode_captionNamesConfigPaths() {
        XCTAssertTrue(MCPHarness.openCode.caption?.contains("opencode.json") == true)
    }

    // MARK: Cursor (mcp.json)

    func test_cursor_authOff_noHeadersKey() {
        let snippet = MCPHarness.cursor.snippet(port: port, token: nil)
        XCTAssertFalse(snippet.contains("headers"))
        XCTAssertTrue(snippet.contains("\"mcpServers\""))
        XCTAssertTrue(isValidJSON(snippet))
    }

    func test_cursor_authOn_includesBearerHeader() {
        let snippet = MCPHarness.cursor.snippet(port: port, token: token)
        XCTAssertTrue(snippet.contains("\"url\": \"http://127.0.0.1:8765/mcp\""))
        XCTAssertTrue(snippet.contains("\"Authorization\": \"Bearer vireo-abc123\""))
        XCTAssertTrue(isValidJSON(snippet))
    }

    func test_cursor_captionMentionsMcpJson() {
        XCTAssertTrue(MCPHarness.cursor.caption?.contains("mcp.json") == true)
    }

    // MARK: Gemini CLI (settings.json)

    func test_geminiCLI_usesHttpUrlKey_notUrl() {
        let snippet = MCPHarness.geminiCLI.snippet(port: port, token: nil)
        XCTAssertTrue(snippet.contains("\"httpUrl\": \"http://127.0.0.1:8765/mcp\""))
        XCTAssertTrue(isValidJSON(snippet))
    }

    func test_geminiCLI_authOn_includesBearerHeader() {
        let snippet = MCPHarness.geminiCLI.snippet(port: port, token: token)
        XCTAssertTrue(snippet.contains("\"Authorization\": \"Bearer vireo-abc123\""))
        XCTAssertTrue(isValidJSON(snippet))
    }

    func test_geminiCLI_captionMentionsSettingsJson() {
        XCTAssertTrue(MCPHarness.geminiCLI.caption?.contains("settings.json") == true)
    }

    // MARK: Generic (de-facto mcpServers JSON)

    func test_generic_authOff_isValidJSON_noHeaders() {
        let snippet = MCPHarness.generic.snippet(port: port, token: nil)
        XCTAssertFalse(snippet.contains("headers"))
        XCTAssertTrue(isValidJSON(snippet))
    }

    func test_generic_authOn_includesBearerHeader() {
        let snippet = MCPHarness.generic.snippet(port: port, token: token)
        XCTAssertTrue(snippet.contains("\"Authorization\": \"Bearer vireo-abc123\""))
        XCTAssertTrue(isValidJSON(snippet))
    }

    // MARK: every harness × every port — the endpoint always appears

    func test_everyHarness_customPort_appearsInSnippet() {
        for harness in MCPHarness.allCases {
            let snippet = harness.snippet(port: customPort, token: nil)
            XCTAssertTrue(snippet.contains("127.0.0.1:9001/mcp"), "\(harness): missing custom port in \(snippet)")
        }
    }

    func test_everyHarness_authOff_neverMentionsAuthorization() {
        for harness in MCPHarness.allCases {
            let snippet = harness.snippet(port: port, token: nil)
            XCTAssertFalse(snippet.contains("Authorization"), "\(harness): should have no auth header when token is nil")
        }
    }

    // MARK: escaping — a token with quotes/backslashes must not break the
    // surrounding JSON/TOML/shell syntax (today's token is always hex, but
    // the generator itself must not assume that)

    func test_jsonEscape_quotesAndBackslashes() {
        XCTAssertEqual(MCPHarness.jsonEscape(#"a"b\c"#), #"a\"b\\c"#)
    }

    func test_tomlEscape_quotesAndBackslashes() {
        XCTAssertEqual(MCPHarness.tomlEscape(#"a"b\c"#), #"a\"b\\c"#)
    }

    func test_shellEscape_quotesDollarsBackticksBackslashes() {
        XCTAssertEqual(MCPHarness.shellEscape(#"a"b\c$d`e"#), #"a\"b\\c\$d\`e"#)
    }

    func test_openCode_tokenWithQuote_producesValidJSON() {
        let snippet = MCPHarness.openCode.snippet(port: port, token: #"weird"token"#)
        XCTAssertTrue(isValidJSON(snippet), "malformed JSON:\n\(snippet)")
        XCTAssertTrue(snippet.contains(#"Bearer weird\"token"#))
    }

    func test_claudeCode_tokenWithDoubleQuote_isShellEscaped() {
        let snippet = MCPHarness.claudeCode.snippet(port: port, token: #"weird"token"#)
        XCTAssertTrue(snippet.contains(#"Bearer weird\"token"#))
    }

    // MARK: harness picker persistence key is stable (renaming would silently
    // reset every user's choice back to the default)

    func test_storageKey_isStable() {
        XCTAssertEqual(MCPHarness.storageKey, "mcpConnectHarness")
    }

    func test_allCases_haveNonEmptyLabels() {
        for harness in MCPHarness.allCases {
            XCTAssertFalse(harness.label.isEmpty, "\(harness) missing a label")
        }
    }

    // MARK: helpers

    private func isValidJSON(_ s: String) -> Bool {
        (try? JSONSerialization.jsonObject(with: Data(s.utf8))) != nil
    }
}
