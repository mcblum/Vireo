import XCTest
@testable import Vireo

/// Draft persistence must round-trip the editor's FULL attribute set. The old
/// RTF path silently dropped custom keys (pmBlock/pmListLevel/pmCode/inline
/// images) — a reply drafted overnight lost its quote structure and went out
/// with the quoted history flattened into the sender's own words.
final class DraftFidelityTests: XCTestCase {

    private func quotedBody() -> NSAttributedString {
        let s = NSMutableAttributedString()
        s.append(NSAttributedString(string: "My reply\n", attributes: [
            .pmBlock: BlockStyle.body.rawValue, .font: EditorFont.body,
        ]))
        s.append(NSAttributedString(string: "quoted line one\nquoted line two", attributes: [
            .pmBlock: BlockStyle.quote.rawValue,
            .pmListLevel: 0,
            .paragraphStyle: BlockStyle.quote.paragraphStyle(),
            .font: EditorFont.body,
        ]))
        return s
    }

    func testArchiveRoundTripKeepsBlockAttributes() throws {
        let data = try XCTUnwrap(DraftStore.encodeBody(quotedBody()))
        let back = try XCTUnwrap(DraftStore.decodeBody(archive: data, rtf: nil))
        XCTAssertEqual(back.string, quotedBody().string)
        // The quote paragraph keeps its block identity — the exact thing RTF lost.
        let quoteLoc = ("My reply\n" as NSString).length
        XCTAssertEqual(back.attribute(.pmBlock, at: quoteLoc, effectiveRange: nil) as? String,
                       BlockStyle.quote.rawValue)
        XCTAssertEqual(back.attribute(.pmBlock, at: 0, effectiveRange: nil) as? String,
                       BlockStyle.body.rawValue)
    }

    func testArchiveRoundTripKeepsInlineImage() throws {
        let img = PMInlineImage(cid: "img-1@vireo", mimeType: "image/png",
                                data: Data([0x89, 0x50]), displayWidth: 120)
        let s = NSMutableAttributedString(string: "x")
        s.addAttribute(.pmInlineImage, value: img, range: NSRange(location: 0, length: 1))
        let data = try XCTUnwrap(DraftStore.encodeBody(s))
        let back = try XCTUnwrap(DraftStore.decodeBody(archive: data, rtf: nil))
        let decoded = try XCTUnwrap(back.attribute(.pmInlineImage, at: 0, effectiveRange: nil) as? PMInlineImage)
        XCTAssertEqual(decoded.cid, "img-1@vireo")
        XCTAssertEqual(decoded.mimeType, "image/png")
        XCTAssertEqual(decoded.data, Data([0x89, 0x50]))
        XCTAssertEqual(decoded.displayWidth, 120)
    }

    func testLegacyRTFFallbackStillLoads() throws {
        let body = quotedBody()
        let rtf = try body.data(from: NSRange(location: 0, length: body.length),
                                documentAttributes: [.documentType: NSAttributedString.DocumentType.rtf])
        let back = try XCTUnwrap(DraftStore.decodeBody(archive: nil, rtf: rtf))
        XCTAssertEqual(back.string, body.string)   // text survives even though attrs don't
    }

    // MARK: Serializer quote handling

    func testConsecutiveQuoteParagraphsShareOneBlockquote() {
        let html = RichTextSerializer.html(from: quotedBody())
        XCTAssertEqual(html,
            "<div>My reply</div><blockquote><div>quoted line one</div><div>quoted line two</div></blockquote>")
    }

    func testQuoteClosedByFollowingBody() {
        let s = NSMutableAttributedString()
        s.append(NSAttributedString(string: "q\n", attributes: [.pmBlock: BlockStyle.quote.rawValue, .font: EditorFont.body]))
        s.append(NSAttributedString(string: "after", attributes: [.pmBlock: BlockStyle.body.rawValue, .font: EditorFont.body]))
        XCTAssertEqual(RichTextSerializer.html(from: s),
                       "<blockquote><div>q</div></blockquote><div>after</div>")
    }
}

/// DraftStore record persistence: the send-as identity rides the saved draft,
/// and records written before the field existed still decode (tolerant, like
/// the pre-Bcc records).
final class DraftStorePersistenceTests: XCTestCase {

    private var tempSupport: URL!

    override func setUpWithError() throws {
        tempSupport = FileManager.default.temporaryDirectory
            .appendingPathComponent("draft-store-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempSupport, withIntermediateDirectories: true)
        BundledTools.supportDirectoryOverride = tempSupport
    }

    override func tearDownWithError() throws {
        BundledTools.supportDirectoryOverride = nil
        try? FileManager.default.removeItem(at: tempSupport)
    }

    func testFromIdentityRoundTrips() {
        let draft = ComposeDraft(to: [EmailAddress(name: nil, address: "jane@example.com")],
                                 subject: "Hi",
                                 fromAddress: "matt@mattblum.com",
                                 fromIdentity: "ops@mattblum.com")
        DraftStore().save(draft)
        let back = DraftStore().loadAll().first { $0.id == draft.id }
        XCTAssertEqual(back?.fromAddress, "matt@mattblum.com")
        XCTAssertEqual(back?.fromIdentity, "ops@mattblum.com")
    }

    func testPreIdentityRecord_decodesWithNilIdentity() throws {
        // A record as written before send-as identities (and before Bcc) —
        // both absent keys must decode tolerantly.
        let id = UUID()
        let old = """
        {"id":"\(id.uuidString)","to":[{"address":"jane@example.com"}],"cc":[],
         "subject":"Old draft","fromAddress":"matt@mattblum.com","references":[]}
        """
        let dir = tempSupport.appendingPathComponent("Drafts", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try Data(old.utf8).write(to: dir.appendingPathComponent("\(id.uuidString).json"))

        let back = try XCTUnwrap(DraftStore().loadAll().first { $0.id == id })
        XCTAssertEqual(back.fromAddress, "matt@mattblum.com")
        XCTAssertNil(back.fromIdentity)
        XCTAssertEqual(back.bcc, [])
        // Pre-0.0.55 record: no schedule, no attachments — tolerant nils.
        XCTAssertNil(back.scheduledAt)
        XCTAssertTrue(back.attachments.isEmpty)
    }

    // MARK: - 0.0.55: scheduledFor + the attachments sidecar

    func testScheduledAtRoundTrips() {
        let draft = ComposeDraft(subject: "Later")
        let fireDate = Date(timeIntervalSince1970: 2_000_000_000)
        draft.scheduledAt = fireDate
        DraftStore().save(draft)
        let back = DraftStore().loadAll().first { $0.id == draft.id }
        XCTAssertEqual(back?.scheduledAt, fireDate)
    }

    func testAttachmentsSurviveTheRoundTrip() throws {
        // THE 0.0.55 fix: before the sidecar, a relaunch-restored draft
        // silently lost its file attachments — fatal once a draft can wait
        // days for a scheduled fire.
        let draft = ComposeDraft(subject: "With files")
        draft.attachments = [
            ComposeAttachment(filename: "report.pdf", mimeType: "application/pdf",
                              data: Data([0x25, 0x50, 0x44, 0x46])),
            ComposeAttachment(filename: "notes.txt", mimeType: "text/plain",
                              data: Data("hello".utf8)),
        ]
        DraftStore().save(draft)
        let back = try XCTUnwrap(DraftStore().loadAll().first { $0.id == draft.id })
        XCTAssertEqual(back.attachments.map(\.filename), ["report.pdf", "notes.txt"])
        XCTAssertEqual(back.attachments.map(\.mimeType), ["application/pdf", "text/plain"])
        XCTAssertEqual(back.attachments.map(\.data),
                       [Data([0x25, 0x50, 0x44, 0x46]), Data("hello".utf8)])
    }

    func testRemovedAttachmentSidecarIsPruned() throws {
        let draft = ComposeDraft(subject: "Shrinking")
        draft.attachments = [
            ComposeAttachment(filename: "a.txt", mimeType: "text/plain", data: Data("a".utf8)),
            ComposeAttachment(filename: "b.txt", mimeType: "text/plain", data: Data("b".utf8)),
        ]
        DraftStore().save(draft)
        draft.attachments.removeLast()
        DraftStore().save(draft)
        let back = try XCTUnwrap(DraftStore().loadAll().first { $0.id == draft.id })
        XCTAssertEqual(back.attachments.map(\.filename), ["a.txt"])
        let sidecar = tempSupport.appendingPathComponent("Drafts/\(draft.id.uuidString)-attachments")
        let files = try FileManager.default.contentsOfDirectory(atPath: sidecar.path)
        XCTAssertEqual(files.count, 1)
    }

    func testParkedSendFailureSurvivesTheRoundTrip() {
        // The 3am-auto-resend fix: a parked scheduled-send failure must come
        // back PARKED — sendError persisted beside scheduledFor, so launch
        // catch-up skips it and Send Now stays the deliberate retry.
        let draft = ComposeDraft(subject: "Parked")
        draft.scheduledAt = Date(timeIntervalSince1970: 2_000_000_000)
        draft.sendError = "Send failed: SMTP said no"
        DraftStore().save(draft)
        let back = DraftStore().loadAll().first { $0.id == draft.id }
        XCTAssertEqual(back?.sendError, "Send failed: SMTP said no")
        XCTAssertNotNil(back?.scheduledAt)
    }

    func testSameSizeContentChangeRewritesTheSidecar() throws {
        // Content-addressed sidecars: replacing an attachment with same-name
        // same-SIZE different bytes must not serve the old bytes after a
        // relaunch (the review's contract-v1/contract-v2 scenario).
        let draft = ComposeDraft(subject: "Contract")
        draft.attachments = [ComposeAttachment(filename: "contract.pdf",
                                               mimeType: "application/pdf",
                                               data: Data("version-A".utf8))]
        DraftStore().save(draft)
        draft.attachments = [ComposeAttachment(filename: "contract.pdf",
                                               mimeType: "application/pdf",
                                               data: Data("version-B".utf8))]   // same byte count
        DraftStore().save(draft)
        let back = try XCTUnwrap(DraftStore().loadAll().first { $0.id == draft.id })
        XCTAssertEqual(back.attachments.first?.data, Data("version-B".utf8))
    }

    func testMissingSidecarParksAScheduledDraft() throws {
        // A scheduled send whose attachment bytes are gone must PARK (error
        // set → the engine never fires it), not silently send stripped.
        let draft = ComposeDraft(subject: "Later, with file")
        draft.scheduledAt = Date(timeIntervalSince1970: 2_000_000_000)
        draft.attachments = [ComposeAttachment(filename: "deck.key", mimeType: "application/octet-stream",
                                               data: Data("bytes".utf8))]
        DraftStore().save(draft)
        StoreWriter.shared.drainSynchronously()   // saves are queued (#21); the raw listing below is not
        let sidecar = tempSupport.appendingPathComponent("Drafts/\(draft.id.uuidString)-attachments")
        for f in try FileManager.default.contentsOfDirectory(atPath: sidecar.path) {
            try FileManager.default.removeItem(atPath: sidecar.appendingPathComponent(f).path)
        }
        let back = try XCTUnwrap(DraftStore().loadAll().first { $0.id == draft.id })
        XCTAssertTrue(back.attachments.isEmpty)
        XCTAssertNotNil(back.sendError)   // parked, not silently stripped
    }

    func testDeleteRemovesTheAttachmentsSidecar() {
        let draft = ComposeDraft(subject: "Doomed")
        draft.attachments = [ComposeAttachment(filename: "x.txt", mimeType: "text/plain",
                                               data: Data("x".utf8))]
        DraftStore().save(draft)
        DraftStore().delete(draft.id)
        StoreWriter.shared.drainSynchronously()   // deletes are queued (#21)
        let sidecar = tempSupport.appendingPathComponent("Drafts/\(draft.id.uuidString)-attachments")
        XCTAssertFalse(FileManager.default.fileExists(atPath: sidecar.path))
        XCTAssertTrue(DraftStore().loadAll().isEmpty)
    }
}

/// The write gate: notmuch writes must serialize FIFO instead of colliding on
/// the single-writer lock (where the loser fails instantly and a swallowed
/// error is a lost user action).
final class NotmuchWriteGateTests: XCTestCase {

    func testWritesSerializeAndAllComplete() async {
        let gate = NotmuchWriteGate()
        let log = Log()
        await withTaskGroup(of: Void.self) { group in
            for i in 0..<20 {
                group.addTask {
                    await gate.withLock {
                        await log.enter(i)
                        try? await Task.sleep(nanoseconds: 2_000_000)
                        await log.exit(i)
                    }
                }
            }
        }
        let overlapped = await log.overlapDetected
        let count = await log.completed
        XCTAssertFalse(overlapped, "two writers held the gate at once")
        XCTAssertEqual(count, 20, "every queued write must eventually run")
    }

    private actor Log {
        var inside = false
        var overlapDetected = false
        var completed = 0
        func enter(_ i: Int) {
            if inside { overlapDetected = true }
            inside = true
        }
        func exit(_ i: Int) {
            inside = false
            completed += 1
        }
    }
}
