import XCTest
@testable import Vireo

/// Forwarding carries the original message's file attachments onto the draft
/// (AppState.forwardedAttachments — the pure assembly forward() stages async).
/// Name, MIME type, and bytes must match the original parts; parts whose bytes
/// can't load are skipped rather than attached empty.
final class ForwardAttachmentsTests: XCTestCase {

    private struct PartUnavailable: Error {}

    private func fixtureMessage() -> ParsedMessage {
        ParsedMessage(
            id: "msg-1@example", from: EmailAddress(name: "A", address: "a@b.c"),
            to: [], cc: [], subject: "Fwd fixture", date: Date(timeIntervalSince1970: 0),
            tags: [], body: "hello", isHTML: false,
            attachments: [
                Attachment(partID: 2, filename: "report.pdf", mimeType: "application/pdf", byteSize: 3),
                Attachment(partID: 3, filename: "photo.jpg", mimeType: "image/jpeg", byteSize: 5),
            ])
    }

    func testForwardedAttachmentsMatchTheOriginal() async {
        let bytes: [Int: Data] = [2: Data([1, 2, 3]), 3: Data([9, 8, 7, 6, 5])]
        let atts = await AppState.forwardedAttachments(of: fixtureMessage().forwardableAttachments,
                                                   messageID: "msg-1@example") { id, part in
            XCTAssertEqual(id, "msg-1@example")   // bytes fetched from the original message
            guard let d = bytes[part] else { throw PartUnavailable() }
            return d
        }
        XCTAssertEqual(atts.map(\.filename), ["report.pdf", "photo.jpg"])
        XCTAssertEqual(atts.map(\.mimeType), ["application/pdf", "image/jpeg"])
        XCTAssertEqual(atts.map(\.data), [Data([1, 2, 3]), Data([9, 8, 7, 6, 5])])
    }

    func testUnloadablePartIsSkippedNotAttachedEmpty() async {
        let atts = await AppState.forwardedAttachments(of: fixtureMessage().forwardableAttachments,
                                                   messageID: "msg-1@example") { _, part in
            guard part == 3 else { throw PartUnavailable() }
            return Data([9, 8, 7, 6, 5])
        }
        XCTAssertEqual(atts.map(\.filename), ["photo.jpg"])
    }

    func testMessageWithoutAttachmentsStagesNone() async {
        var m = fixtureMessage()
        m.attachments = []
        let atts = await AppState.forwardedAttachments(of: m.forwardableAttachments,
                                                   messageID: m.id) { _, _ in Data([1]) }
        XCTAssertTrue(atts.isEmpty)
    }
}
