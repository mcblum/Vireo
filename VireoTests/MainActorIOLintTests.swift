import XCTest

/// GitLab #21 — no synchronous file I/O on the main actor without a stated
/// reason.
///
/// Scans the `Vireo/` source tree the way `DefaultsIsolationTests` and
/// `KeychainIsolationTests` scan for raw calls: every `Data(contentsOf:)`,
/// `String(contentsOf:)`, `.write(to…)`, `JSONEncoder().encode`,
/// `JSONDecoder().decode`, `FileManager.default.…`, `Process()` and blocking
/// `StoreWriter` read/drain inside a `@MainActor` scope (or a SwiftUI/AppKit
/// main-actor type) must either move off main — `StoreWriter`, a
/// `Task.detached`, a `nonisolated` helper — or carry a
/// `// main-actor I/O: <reason>` comment on the line, the line above it, or
/// directly above the enclosing `func`. `internal/MAIN-ACTOR-IO-AUDIT.md`
/// records the audit this enforces.
///
/// The scanner is lexical (see `MainActorIOScanner`): it sees the scope a
/// call is WRITTEN in, not where a nonisolated helper is CALLED from. The
/// audit doc lists the known helpers that still run on main.
final class MainActorIOLintTests: XCTestCase {

    /// Whole files exempt from the scan, each with its reason. Keep it short.
    private static let allowlist: [String: String] = [:]

    func test_noUnjustifiedSynchronousIOOnTheMainActor() {
        let offenders = MainActorIOScanner.scan(root: Self.repoRoot.appendingPathComponent("Vireo"))
            .filter { !$0.justified && Self.allowlist[$0.file] == nil }
        XCTAssertTrue(offenders.isEmpty, """
            Synchronous file I/O inside a @MainActor scope. Every such call is a main-thread \
            stall proportional to the file (GitLab #21). Move it off main — StoreWriter for a \
            store's save, Task.detached / a nonisolated helper for one-off file work — or, if it \
            is genuinely tiny or must finish before returning, say why with a \
            `// main-actor I/O: <reason>` comment on the line (or directly above it / its func).

            \(offenders.map(\.description).joined(separator: "\n"))
            """)
    }

    /// An allowlisted file that no longer has anything to excuse is stale.
    func test_allowlistHasNoStaleEntries() {
        let hits = MainActorIOScanner.scan(root: Self.repoRoot.appendingPathComponent("Vireo"))
        for file in Self.allowlist.keys {
            XCTAssertTrue(hits.contains { $0.file == file && !$0.justified },
                          "\(file) no longer needs its allowlist entry — remove it")
        }
    }

    // MARK: - The scanner itself (synthetic sources)

    private func hits(_ source: String) -> [MainActorIOScanner.Hit] {
        MainActorIOScanner.scan(file: "T.swift", source: source)
    }

    func test_flagsIOInAMainActorClass() {
        let found = hits("""
            @MainActor
            final class Store {
                func save() {
                    try? data.write(to: url)
                }
            }
            """)
        XCTAssertEqual(found.map(\.line), [4])
        XCTAssertFalse(found[0].justified)
    }

    func test_ignoresNonisolatedTypesAndMembers() {
        XCTAssertTrue(hits("""
            enum Plain {
                static func load() { _ = try? Data(contentsOf: url) }
            }
            @MainActor final class Store {
                nonisolated static func read() -> Data? { try? Data(contentsOf: url) }
            }
            actor Writer {
                func write() { try? data.write(to: url) }
            }
            """).isEmpty)
    }

    func test_detachedTaskAndStoreWriterBlocksAreOffMain() {
        XCTAssertTrue(hits("""
            @MainActor final class Store {
                func save() async {
                    await Task.detached(priority: .utility) {
                        try? data.write(to: url)
                    }.value
                    StoreWriter.shared.perform {
                        try? FileManager.default.removeItem(at: url)
                    }
                    DispatchQueue.global().async { _ = try? Data(contentsOf: url) }
                }
            }
            """).isEmpty)
    }

    func test_mainQueueHopIsMain() {
        let found = hits("""
            final class Thing {
                func go() {
                    DispatchQueue.main.async { try? data.write(to: url) }
                }
            }
            """)
        XCTAssertEqual(found.count, 1, "a hop onto the main queue runs on main, whatever the type")
        let annotated = hits("""
            @MainActor final class Thing {
                func go() {
                    DispatchQueue.main.async { try? data.write(to: url) }
                }
            }
            """)
        XCTAssertEqual(annotated.count, 1)
    }

    func test_nestedTypeDoesNotInheritIsolation() {
        XCTAssertTrue(hits("""
            @MainActor final class Store {
                struct Codec {
                    static func load() -> Data? { try? Data(contentsOf: url) }
                }
            }
            """).isEmpty)
    }

    func test_extensionOfAMainActorTypeIsMain() {
        let found = MainActorIOScanner.scan(file: "T.swift", source: """
            extension AppState {
                func export() { try? data.write(to: url) }
            }
            """, mainTypes: ["AppState"])
        XCTAssertEqual(found.count, 1)
    }

    func test_viewConformanceIsMain() {
        XCTAssertEqual(hits("""
            struct Pane: View {
                func clear() { try? "".write(toFile: path, atomically: true, encoding: .utf8) }
            }
            """).count, 1)
    }

    func test_justificationOnTheLineAboveOrTheFunc() {
        let found = hits("""
            @MainActor final class Store {
                func a() {
                    // main-actor I/O: tiny, must finish before quit
                    try? data.write(to: url)
                }
                func b() {
                    try? data.write(to: url)   // main-actor I/O: one byte
                }
                // main-actor I/O: launch-only read
                private func load(from url: URL,
                                  fallback: Data) {
                    _ = try? Data(contentsOf: url)
                    _ = try? JSONDecoder().decode(X.self, from: data)
                }
                func c() {
                    try? data.write(to: url)
                }
            }
            """)
        XCTAssertEqual(found.filter { !$0.justified }.map(\.line), [16])
        XCTAssertEqual(found.filter(\.justified).map(\.line), [4, 7, 12, 13])
    }

    func test_commentsAndStringsAreNotCode() {
        XCTAssertTrue(hits("""
            @MainActor final class Store {
                /// Calls `FileManager.default.removeItem` — documented, not executed.
                func note() -> String {
                    // try? data.write(to: url)
                    return "Data(contentsOf: url) { \\(value) }"
                }
                func after() {}
            }
            """).isEmpty)
    }

    func test_bracesInStringsDoNotUnbalanceScopes() {
        // The `{` in the string must not open a scope that swallows the
        // class's closing brace — the free function after it is nonisolated.
        XCTAssertTrue(hits("""
            @MainActor final class Store {
                let brace = "{"
                let multi = \"\"\"
                    { not code
                    \"\"\"
            }
            func free() { _ = try? Data(contentsOf: url) }
            """).isEmpty)
    }

    // MARK: - Helpers

    private static var repoRoot: URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
    }
}
