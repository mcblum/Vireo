import XCTest
@testable import Vireo

/// Notification pipelines: config round-trip + tolerant decode (a pipelines-free
/// config.json and a minimal entry must both load).
final class NotificationPipelineTests: XCTestCase {

    func test_minimalJSON_decodesWithDefaults() throws {
        let json = #"{"name": "People", "query": "is:human is:unread"}"#
        let p = try JSONDecoder().decode(NotificationPipeline.self, from: Data(json.utf8))
        XCTAssertEqual(p.name, "People")
        XCTAssertTrue(p.enabled)
        XCTAssertEqual(p.priority, .standard)
        XCTAssertTrue(p.sound)
    }

    func test_roundTrip_keepsEverything() throws {
        let p = NotificationPipeline(name: "School", query: "from:*@school.edu",
                                     enabled: false, priority: .quiet, sound: false)
        let data = try JSONEncoder().encode(p)
        let back = try JSONDecoder().decode(NotificationPipeline.self, from: data)
        XCTAssertEqual(back, p)
    }

    func test_configWithoutPipelinesKey_stillLoads() throws {
        let json = #"{"servers": [], "accounts": []}"#
        let cfg = try JSONDecoder().decode(MailConfig.self, from: Data(json.utf8))
        XCTAssertTrue(cfg.pipelines.isEmpty)
    }

    func test_configRoundTrip_keepsPipelines() throws {
        var cfg = MailConfig(servers: [], accounts: [])
        cfg.pipelines = [.humansOnly]
        let data = try JSONEncoder().encode(cfg)
        let back = try JSONDecoder().decode(MailConfig.self, from: data)
        XCTAssertEqual(back.pipelines.count, 1)
        XCTAssertEqual(back.pipelines[0].query, "is:human is:unread")
        XCTAssertEqual(back.pipelines[0].priority, .timeSensitive)
    }

    func test_humansOnlyPreset_isTimeSensitive() {
        let p = NotificationPipeline.humansOnly
        XCTAssertEqual(p.priority, .timeSensitive)
        XCTAssertTrue(p.query.contains("is:human"))
    }

    func test_newMailPreset_isStandardInboxRule() {
        // The first-run seed: a normal banner (not time-sensitive, not quiet)
        // for unread INBOX arrivals only — server-filed mail stays quiet.
        let p = NotificationPipeline.newMail
        XCTAssertEqual(p.priority, .standard)
        XCTAssertTrue(p.enabled)
        XCTAssertTrue(p.sound)
        XCTAssertEqual(p.query, "is:inbox is:unread")
    }
}
