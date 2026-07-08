import XCTest
@testable import Vireo

/// The dormancy gate (BETA.md Gate B): AI surfaces and model calls key off
/// `isConfigured` — the assistant must be BOTH switched on AND pointed at an
/// endpoint. Enabled-but-URL-less (or the reverse) stays dormant.
final class LLMConfigTests: XCTestCase {

    private func config(enabled: Bool, baseURL: String) -> LLMConfig {
        var c = LLMConfig()
        c.enabled = enabled
        c.baseURL = baseURL
        return c
    }

    func testEnabledWithURLIsConfigured() {
        XCTAssertTrue(config(enabled: true, baseURL: "http://ollama.local:11434").isConfigured)
    }

    func testEnabledWithEmptyURLIsDormant() {
        XCTAssertFalse(config(enabled: true, baseURL: "").isConfigured)
    }

    func testEnabledWithWhitespaceURLIsDormant() {
        XCTAssertFalse(config(enabled: true, baseURL: "   ").isConfigured)
    }

    func testDisabledWithURLIsDormant() {
        XCTAssertFalse(config(enabled: false, baseURL: "http://ollama.local:11434").isConfigured)
    }

    func testDefaultConfigIsDormant() {
        XCTAssertFalse(LLMConfig.default.isConfigured)
    }
}
