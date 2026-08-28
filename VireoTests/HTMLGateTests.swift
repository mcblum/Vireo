import XCTest
@testable import Vireo

/// The SwiftSoup serialization gate (GlitchTip issue 40 — the random
/// EXC_BAD_ACCESS family on the macOS 15 machine). These are canaries, not
/// race provers: they hammer every gated entry point from many threads at
/// once (a data race would need TSan to detect deterministically) and pin
/// the properties the gate must keep — reentrancy and correct results under
/// concurrency.
final class HTMLGateTests: XCTestCase {
    private let html = """
    <html><head><style>.x{color:red}</style></head><body>
    <p>Hello <b>world</b> — visit https://example.com today.</p>
    <div><a href="https://lists.example.com/unsubscribe?u=1">Unsubscribe</a></div>
    <blockquote>quoted history</blockquote>
    </body></html>
    """

    func test_gate_isReentrant() {
        // A gated caller composing another gated helper must not deadlock.
        let result: String = HTMLGate.locked {
            HTMLGate.locked { HTMLSanitizer.plainText(from: "<p>nested</p>") }
        }
        XCTAssertEqual(result, "nested")
    }

    func test_concurrentParsers_produceCorrectResultsAndFinish() {
        // Every SwiftSoup surface at once, 40 iterations each, all threads.
        let group = DispatchGroup()
        let queue = DispatchQueue.global(qos: .userInitiated)
        let failuresLock = NSLock()
        var failureList: [String] = []
        func note(_ f: String) { failuresLock.lock(); failureList.append(f); failuresLock.unlock() }
        for i in 0..<40 {
            group.enter()
            queue.async {
                defer { group.leave() }
                let text = HTMLSanitizer.plainText(from: self.html)
                if !text.contains("Hello world") { note("plainText[\(i)]: \(text.prefix(60))") }
                // 0.0.70: quotes collapse behind the disclosure chip — the
                // history must survive INSIDE the wrapper, never be deleted.
                let clean = HTMLSanitizer.sanitize(self.html, stripQuotes: true).html
                if !clean.contains("world") || !clean.contains("vireo-quote")
                    || !clean.contains("quoted history") { note("sanitize[\(i)]") }
                let linked = Linkify.linkify(inSanitizedHTML: clean)
                if !linked.contains("<a href=\"https://example.com\"") { note("linkify[\(i)]") }
                if UnsubscribeLinkScanner.scan(html: self.html) != "https://lists.example.com/unsubscribe?u=1" {
                    note("scan[\(i)]")
                }
                let body = WorkflowTemplate.bodyText(body: self.html, isHTML: true)
                if !body.contains("Hello world") { note("bodyText[\(i)]") }
            }
        }
        XCTAssertEqual(group.wait(timeout: .now() + 30), .success, "gated parsers deadlocked")
        failuresLock.lock(); let failures = failureList; failuresLock.unlock()
        XCTAssertEqual(failures, [])
    }
}
