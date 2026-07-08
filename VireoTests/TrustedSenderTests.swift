import XCTest
@testable import Vireo

/// Tests the trusted-sender allowlist — the deterministic "never spam this sender"
/// guarantee. Two halves: pulling the sender address off disk (`MailSender`), and
/// the pipeline short-circuit (a definitive ham beats a later spam vote).
final class TrustedSenderTests: XCTestCase {

    // MARK: MailSender.address

    func test_extractsAngleBracketAddress() {
        XCTAssertEqual(MailSender.extractAddress("Spouse Name <spouse@example.com>"), "spouse@example.com")
    }

    func test_extractsBareAddress() {
        XCTAssertEqual(MailSender.extractAddress("spouse@example.com"), "spouse@example.com")
    }

    func test_lowercasesAddress() {
        XCTAssertEqual(MailSender.extractAddress("ME <Spouse@Example.COM>"), "spouse@example.com")
    }

    func test_readsFromHeaderOffDisk() throws {
        let file = try writeMessage(from: "Spouse <spouse@example.com>", subject: "hi")
        defer { try? FileManager.default.removeItem(atPath: file) }
        XCTAssertEqual(MailSender.address(file: file), "spouse@example.com")
    }

    // MARK: pipeline short-circuit

    /// The core guarantee: a trusted sender's mail is ham even when a downstream
    /// classifier is screaming spam — the allowlist's definitive ham wins.
    func test_trustedSenderBeatsADownstreamSpamVote() async throws {
        let file = try writeMessage(from: "spouse@example.com", subject: "anything")
        defer { try? FileManager.default.removeItem(atPath: file) }

        let filter = SpamFilter(classifiers: [
            AllowlistClassifier(trusted: ["spouse@example.com"]),
            AlwaysSpam(),
        ])
        let verdict = await filter.classify(file: file)
        XCTAssertEqual(verdict?.label, .ham)
        XCTAssertEqual(verdict?.source, "allowlist")
    }

    /// An untrusted sender still gets the downstream spam verdict — the allowlist
    /// only protects the people on it.
    func test_untrustedSenderStillFlaggedSpam() async throws {
        let file = try writeMessage(from: "scammer@evil.example", subject: "you won")
        defer { try? FileManager.default.removeItem(atPath: file) }

        let filter = SpamFilter(classifiers: [
            AllowlistClassifier(trusted: ["spouse@example.com"]),
            AlwaysSpam(),
        ])
        let verdict = await filter.classify(file: file)
        XCTAssertEqual(verdict?.label, .spam)
    }

    // MARK: store add/remove

    @MainActor func test_storeTrustsAndUntrusts() {
        let store = TrustedSenderStore(url: tempStoreURL())
        store.trust("Spouse@Example.com")
        XCTAssertTrue(store.contains("spouse@example.com"))
        store.untrust("spouse@example.com")
        XCTAssertFalse(store.contains("spouse@example.com"))
    }

    @MainActor func test_blockOverridesDerivedTrust() {
        let store = TrustedSenderStore(url: tempStoreURL())
        store.setDerived(["contact@example.com"])
        XCTAssertTrue(store.contains("contact@example.com"))
        store.untrust("contact@example.com")   // a derived address → recorded as blocked
        XCTAssertFalse(store.contains("contact@example.com"))
    }

    // MARK: helpers

    /// A stub classifier that votes spam on everything — stands in for a drifted
    /// bogofilter / over-eager LLM.
    private struct AlwaysSpam: SpamClassifier {
        let name = "always-spam"
        func classify(file: String) async -> SpamVerdict? {
            SpamVerdict(label: .spam, score: 1.0, source: name, reason: "test")
        }
        func train(files: [String], asSpam: Bool) async {}
    }

    /// A throwaway store path so persistence tests don't touch the shared app file
    /// or each other.
    private func tempStoreURL() -> URL {
        URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("vireo-trusted-\(UUID().uuidString).json")
    }

    private func writeMessage(from: String, subject: String) throws -> String {
        let dir = NSTemporaryDirectory()
        let path = (dir as NSString).appendingPathComponent("vireo-test-\(UUID().uuidString).eml")
        let eml = "From: \(from)\nSubject: \(subject)\nDate: Mon, 1 Jan 2024 00:00:00 +0000\n\nBody text.\n"
        try eml.write(toFile: path, atomically: true, encoding: .utf8)
        return path
    }
}
