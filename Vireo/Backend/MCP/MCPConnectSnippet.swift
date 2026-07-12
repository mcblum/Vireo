import Foundation

/// One entry per agent harness Settings ▸ MCP can hand a copy-paste connect
/// snippet to. `snippet(port:token:)` is a pure function of the live server
/// state — no view or AppState dependency — so every harness × auth-on/off ×
/// port combination is directly unit-tested (MCPConnectSnippetTests) without
/// touching SwiftUI.
///
/// Only harnesses whose remote/HTTP-with-headers support was verified
/// against their OWN current official docs (checked July 2026, not recalled
/// from training data) are listed here:
///   • Claude Code    — `claude mcp add --transport http` (docs.claude.com)
///   • Claude Desktop — NOT covered by the generic JSON: its
///                      claude_desktop_config.json is stdio-only (no url/
///                      headers keys), and its cloud-side custom connectors
///                      dial out from Anthropic's infrastructure so they can
///                      never reach 127.0.0.1. The snippet bridges via
///                      `npx mcp-remote` — the route modelcontextprotocol.io
///                      itself recommends; flags verified against
///                      github.com/geelen/mcp-remote (README + source:
///                      `--header "Authorization: Bearer …"`, and localhost
///                      http:// URLs are whitelisted without --allow-http)
///   • Codex CLI      — config.toml `[mcp_servers.<name>]` + `http_headers`
///                      (learn.chatgpt.com/docs/extend/mcp)
///   • OpenCode       — opencode.json `"mcp"` object, `type: "remote"`
///                      (opencode.ai/docs/mcp-servers, opencode.ai/docs/config)
///   • Cursor         — mcp.json `"mcpServers"` object, `url` + `headers`
///                      (cursor.com/docs/mcp)
///   • Gemini CLI     — settings.json `"mcpServers"` object, `httpUrl` + `headers`
///                      (github.com/google-gemini/gemini-cli docs/tools/mcp-server.md)
/// Plus a generic `mcpServers`-shaped JSON block for any other client that
/// follows the same de-facto url+headers convention.
enum MCPHarness: String, CaseIterable, Identifiable {
    case claudeCode, claudeDesktop, codexCLI, openCode, cursor, geminiCLI, generic

    /// Persisted as `@AppStorage(MCPHarness.storageKey)` on Settings ▸ MCP —
    /// same pattern as AppearanceMode / TextSize (a UI pref, not app state).
    static let storageKey = "mcpConnectHarness"

    var id: String { rawValue }

    var label: String {
        switch self {
        case .claudeCode:    return "Claude Code"
        case .claudeDesktop: return "Claude Desktop"
        case .codexCLI:      return "Codex CLI"
        case .openCode:      return "OpenCode"
        case .cursor:        return "Cursor"
        case .geminiCLI:     return "Gemini CLI"
        case .generic:       return "Other (generic JSON)"
        }
    }

    /// "Paste this into ___" caption shown under the snippet — nil for
    /// harnesses with a real CLI one-liner, where there's nothing to paste.
    var caption: String? {
        switch self {
        case .claudeCode:
            return nil
        case .claudeDesktop:
            return "Claude Desktop can't reach a local HTTP server directly (its config file is stdio-only, and cloud-side custom connectors can't see 127.0.0.1) — this bridges through mcp-remote, which needs Node (npx). Merge into the \"mcpServers\" object in ~/Library/Application Support/Claude/claude_desktop_config.json, then restart Claude Desktop."
        case .codexCLI:
            return "No CLI flag for HTTP headers yet — paste into ~/.codex/config.toml."
        case .openCode:
            return "Merge into the \"mcp\" object in ~/.config/opencode/opencode.json (global) or opencode.json in your project root."
        case .cursor:
            return "Merge into the \"mcpServers\" object in ~/.cursor/mcp.json (global) or .cursor/mcp.json in your project."
        case .geminiCLI:
            return "Merge into the \"mcpServers\" object in ~/.gemini/settings.json (global) or .gemini/settings.json in your project."
        case .generic:
            return "The de-facto \"mcpServers\" shape most other MCP-capable tools read — merge into your tool's config under mcpServers."
        }
    }

    /// The copy-paste snippet for this harness. `token` is the bearer token
    /// to embed, or nil when Require authentication is off (or a token
    /// couldn't be minted) — omitting the header/line entirely rather than
    /// emitting an empty one.
    func snippet(port: UInt16, token: String?) -> String {
        let endpoint = "http://127.0.0.1:\(port)/mcp"
        switch self {
        case .claudeCode:
            var cmd = "claude mcp add --transport http vireo \(endpoint)"
            if let token { cmd += " --header \"Authorization: Bearer \(Self.shellEscape(token))\"" }
            return cmd

        case .claudeDesktop:
            // stdio bridge via mcp-remote (github.com/geelen/mcp-remote):
            // Claude Desktop launches `npx mcp-remote <url> [--header ...]`
            // and speaks stdio to it; mcp-remote speaks streamable HTTP to
            // Vireo. localhost http:// is allowed without --allow-http
            // (verified in mcp-remote's URL check). The documented
            // space-in-args mangling bug is Windows-only — Vireo is a macOS
            // app, so the plain `Authorization: Bearer …` arg is safe.
            guard let token else {
                return """
                {
                  "mcpServers": {
                    "vireo": {
                      "command": "npx",
                      "args": [
                        "mcp-remote",
                        "\(endpoint)"
                      ]
                    }
                  }
                }
                """
            }
            return """
            {
              "mcpServers": {
                "vireo": {
                  "command": "npx",
                  "args": [
                    "mcp-remote",
                    "\(endpoint)",
                    "--header",
                    "Authorization: Bearer \(Self.jsonEscape(token))"
                  ]
                }
              }
            }
            """

        case .codexCLI:
            var lines = ["[mcp_servers.vireo]", "url = \"\(endpoint)\""]
            if let token {
                lines.append("http_headers = { \"Authorization\" = \"Bearer \(Self.tomlEscape(token))\" }")
            }
            return lines.joined(separator: "\n")

        case .openCode:
            guard let token else {
                return """
                {
                  "$schema": "https://opencode.ai/config.json",
                  "mcp": {
                    "vireo": {
                      "type": "remote",
                      "url": "\(endpoint)",
                      "enabled": true
                    }
                  }
                }
                """
            }
            return """
            {
              "$schema": "https://opencode.ai/config.json",
              "mcp": {
                "vireo": {
                  "type": "remote",
                  "url": "\(endpoint)",
                  "enabled": true,
                  "headers": {
                    "Authorization": "Bearer \(Self.jsonEscape(token))"
                  }
                }
              }
            }
            """

        case .cursor:
            guard let token else {
                return """
                {
                  "mcpServers": {
                    "vireo": {
                      "url": "\(endpoint)"
                    }
                  }
                }
                """
            }
            return """
            {
              "mcpServers": {
                "vireo": {
                  "url": "\(endpoint)",
                  "headers": {
                    "Authorization": "Bearer \(Self.jsonEscape(token))"
                  }
                }
              }
            }
            """

        case .geminiCLI:
            guard let token else {
                return """
                {
                  "mcpServers": {
                    "vireo": {
                      "httpUrl": "\(endpoint)"
                    }
                  }
                }
                """
            }
            return """
            {
              "mcpServers": {
                "vireo": {
                  "httpUrl": "\(endpoint)",
                  "headers": {
                    "Authorization": "Bearer \(Self.jsonEscape(token))"
                  }
                }
              }
            }
            """

        case .generic:
            guard let token else {
                return """
                {
                  "mcpServers": {
                    "vireo": {
                      "url": "\(endpoint)"
                    }
                  }
                }
                """
            }
            return """
            {
              "mcpServers": {
                "vireo": {
                  "url": "\(endpoint)",
                  "headers": {
                    "Authorization": "Bearer \(Self.jsonEscape(token))"
                  }
                }
              }
            }
            """
        }
    }

    // MARK: - Escaping

    /// JSON string-literal escaping for a header value embedded in a JSON
    /// snippet (OpenCode / Cursor / Gemini CLI / generic). Pure — the token
    /// is always hex today, but a snippet generator shouldn't assume that.
    static func jsonEscape(_ s: String) -> String {
        var out = ""
        out.reserveCapacity(s.count)
        for ch in s {
            switch ch {
            case "\\": out += "\\\\"
            case "\"": out += "\\\""
            case "\n": out += "\\n"
            case "\r": out += "\\r"
            case "\t": out += "\\t"
            default: out.append(ch)
            }
        }
        return out
    }

    /// TOML basic-string escaping (config.toml, Codex CLI) — the same core
    /// backslash/quote/control-character rules as a JSON string.
    static func tomlEscape(_ s: String) -> String { jsonEscape(s) }

    /// Escaping for a value inside a double-quoted shell argument (Claude
    /// Code's `--header "..."` flag).
    static func shellEscape(_ s: String) -> String {
        var out = ""
        out.reserveCapacity(s.count)
        for ch in s {
            switch ch {
            case "\\", "\"", "$", "`": out.append("\\"); out.append(ch)
            default: out.append(ch)
            }
        }
        return out
    }
}
