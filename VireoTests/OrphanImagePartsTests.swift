import XCTest
@testable import Vireo

/// The 2026-08-03 invisible-image field bug, pinned shut. An iPhone photo
/// attachment (`Content-Disposition: inline`, filename, NO Content-ID —
/// usually on a plain-text message) satisfied neither visibility gate: not a
/// chip (disposition inline), not a body image (no cid) — no render, no
/// chip, no placeholder, and the forward went out without it. These pin the
/// new inventory (orphan parts), the render derivation, the forward carry,
/// and the byte-sniff/HEIC-transcode layer.
@MainActor
final class OrphanImagePartsTests: XCTestCase {

    // MARK: - Part inventory (notmuch show JSON shapes)

    private func imagePart(id: Int, disposition: String?, cid: String?,
                           filename: String?, ct: String = "image/jpeg") -> [String: Any] {
        var p: [String: Any] = ["id": id, "content-type": ct]
        if let disposition { p["content-disposition"] = disposition }
        if let cid { p["content-id"] = cid }
        if let filename { p["filename"] = filename }
        return p
    }

    func test_inlineDispositionPhoto_withoutCID_isAChip() {
        // THE field shape: iPhone photo on a plain-text message.
        let parts: [Any] = [imagePart(id: 2, disposition: "inline", cid: nil,
                                      filename: "IMG_4821.jpeg")]
        let chips = NotmuchClient.attachments(from: parts)
        XCTAssertEqual(chips.map(\.filename), ["IMG_4821.jpeg"],
                       "inline disposition without a Content-ID must not hide the file")
    }

    func test_cidImage_staysOutOfChips_asBefore() {
        let parts: [Any] = [imagePart(id: 2, disposition: "inline", cid: "<img1@x>",
                                      filename: "logo.png", ct: "image/png")]
        XCTAssertTrue(NotmuchClient.attachments(from: parts).isEmpty,
                      "a body-renderable cid image is not a chip")
    }

    func test_orphanImageParts_collectsOnlyCidlessImages_recursively() {
        let parts: [Any] = [[
            "content-type": "multipart/mixed",
            "content": [
                ["id": 1, "content-type": "text/plain", "content": "hi"],
                imagePart(id: 2, disposition: "inline", cid: nil, filename: "IMG.jpeg"),
                imagePart(id: 3, disposition: "inline", cid: "<ref@x>", filename: "cited.png",
                          ct: "image/png"),
                ["id": 4, "content-type": "application/pdf", "filename": "doc.pdf"],
            ] as [Any],
        ] as [String: Any]]
        let orphans = NotmuchClient.orphanImageParts(from: parts)
        XCTAssertEqual(orphans.map(\.partID), [2])
        XCTAssertEqual(orphans.first?.contentID, "vireo-orphan-2",
                       "the synthetic key the reader serves bytes under")
    }

    // MARK: - Render derivation

    private func message(body: String, isHTML: Bool,
                         inline: [ParsedMessage.InlinePart] = [],
                         orphans: [ParsedMessage.InlinePart] = []) -> ParsedMessage {
        var m = ParsedMessage(id: "m@x", from: EmailAddress(name: "A", address: "a@b.c"),
                              to: [], cc: [], subject: "s",
                              date: Date(timeIntervalSince1970: 0), tags: [],
                              body: body, isHTML: isHTML, attachments: [],
                              inlineParts: inline)
        m.orphanImageParts = orphans
        return m
    }

    func test_unrendered_plainTextBody_includesEveryImagePart() {
        let m = message(body: "What do you think of this?", isHTML: false,
                        inline: [.init(partID: 3, contentID: "ref@x", mimeType: "image/png")],
                        orphans: [.init(partID: 2, contentID: "vireo-orphan-2", mimeType: "image/jpeg")])
        XCTAssertEqual(m.unrenderedImageParts.map(\.partID), [2, 3],
                       "a plain-text body can reference nothing — every image must surface")
    }

    func test_unrendered_htmlBody_excludesOnlyCitedCids() {
        let cited = ParsedMessage.InlinePart(partID: 3, contentID: "ref@x", mimeType: "image/png")
        let uncited = ParsedMessage.InlinePart(partID: 4, contentID: "lost@x", mimeType: "image/png")
        let m = message(body: "<img src=\"cid:ref@x\">", isHTML: true,
                        inline: [cited, uncited])
        XCTAssertEqual(m.unrenderedImageParts.map(\.partID), [4],
                       "an uncited cid image surfaces below the body; a cited one renders in place")
    }

    // MARK: - Forward carry

    func test_forwardableAttachments_synthesizesNamesAndDedupes() {
        var m = message(body: "x", isHTML: false,
                        orphans: [.init(partID: 2, contentID: "vireo-orphan-2", mimeType: "image/heic"),
                                  .init(partID: 5, contentID: "vireo-orphan-5", mimeType: "image/jpeg")])
        m.attachments = [Attachment(partID: 5, filename: "named.jpg",
                                    mimeType: "image/jpeg", byteSize: nil)]
        let carried = m.forwardableAttachments
        XCTAssertEqual(carried.map(\.partID), [5, 2], "chipped part 5 never doubles")
        XCTAssertEqual(carried.last?.filename, "image-2.heic",
                       "a filename-less orphan still travels, under a synthesized name")
    }

    // MARK: - Byte sniffing + transcode

    func test_sniffedMIME_identifiesTheContainers() {
        XCTAssertEqual(ImageBytes.sniffedMIME(Data([0xFF, 0xD8, 0xFF, 0xE0] + Array(repeating: 0, count: 8))), "image/jpeg")
        XCTAssertEqual(ImageBytes.sniffedMIME(Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A] + Array(repeating: 0, count: 4))), "image/png")
        var heic = Data([0, 0, 0, 0x18])
        heic += "ftypheic".data(using: .ascii)!
        XCTAssertEqual(ImageBytes.sniffedMIME(heic), "image/heic")
        XCTAssertNil(ImageBytes.sniffedMIME(Data("hello world!".utf8)),
                     "text must never be served as an image")
    }

    func test_heicIsNotWebKitRenderable_jpegIs() {
        XCTAssertFalse(ImageBytes.webKitRenderable("image/heic"))
        XCTAssertTrue(ImageBytes.webKitRenderable("image/jpeg"))
    }

    func test_transcode_producesDecodableJPEG() throws {
        // A real 1×1 PNG built by ImageIO — the same decode path a HEIC takes.
        let png = try XCTUnwrap(Self.tinyPNG())
        let jpeg = try XCTUnwrap(ImageBytes.transcodedToJPEG(png))
        XCTAssertEqual(ImageBytes.sniffedMIME(jpeg), "image/jpeg")
    }

    func test_servable_correctsALyingMIME() throws {
        let png = try XCTUnwrap(Self.tinyPNG())
        let served = ImageBytes.servable(.init(mimeType: "application/octet-stream", data: png))
        XCTAssertEqual(served.mimeType, "image/png",
                       "octet-stream parts get their real type from the bytes")
        XCTAssertEqual(served.data, png, "renderable bytes pass through untouched")
    }

    private static func tinyPNG() -> Data? {
        var pixel: UInt32 = 0xFF00_00FF
        let ctx = CGContext(data: &pixel, width: 1, height: 1, bitsPerComponent: 8,
                            bytesPerRow: 4, space: CGColorSpaceCreateDeviceRGB(),
                            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        guard let image = ctx?.makeImage() else { return nil }
        let out = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(out, "public.png" as CFString, 1, nil)
        else { return nil }
        CGImageDestinationAddImage(dest, image, nil)
        guard CGImageDestinationFinalize(dest) else { return nil }
        return out as Data
    }
}

/// The field shape end-to-end: the actual iPhone-photo MIME structure through
/// the REAL bundled notmuch (`show --format=json`) into the parser — proving
/// the whole inventory, not just the walkers (the InboxAdoptionTests fixture).
@MainActor
final class OrphanImageFieldShapeTests: XCTestCase {
    private var tempSupport: URL!
    private var tempMail: URL!

    override func setUpWithError() throws {
        let resolvedTmp: String = {
            guard let real = realpath(NSTemporaryDirectory(), nil) else { return NSTemporaryDirectory() }
            defer { free(real) }
            return String(cString: real)
        }()
        tempSupport = URL(fileURLWithPath: resolvedTmp, isDirectory: true)
            .appendingPathComponent("vireo-orphan-\(UUID().uuidString)", isDirectory: true)
        tempMail = tempSupport.appendingPathComponent("Mail", isDirectory: true)
        try FileManager.default.createDirectory(at: tempMail, withIntermediateDirectories: true)
        BundledTools.supportDirectoryOverride = tempSupport
        MbsyncConfig.maildirRootOverride = tempMail.path
    }

    override func tearDownWithError() throws {
        BundledTools.supportDirectoryOverride = nil
        MbsyncConfig.maildirRootOverride = nil
        if let tempSupport { try? FileManager.default.removeItem(at: tempSupport) }
    }

    func test_iphonePhotoOnPlainText_isFullyVisible() async throws {
        let dir = tempMail.appendingPathComponent("acct/INBOX/cur", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        // A real (tiny) JPEG so notmuch reports honest sizes.
        let jpeg = Data([0xFF, 0xD8, 0xFF, 0xE0, 0x00, 0x10]) + Data("JFIF".utf8) + Data(count: 32)
        let eml = """
        From: BMNA Coordinator <coord@example.org>\r
        To: Katy <k@example.com>\r
        Subject: feather flag\r
        Message-ID: <feather-1@example.org>\r
        Date: Mon, 3 Aug 2026 18:10:00 +0000\r
        MIME-Version: 1.0\r
        Content-Type: multipart/mixed; boundary="B1"\r
        \r
        --B1\r
        Content-Type: text/plain; charset=utf-8\r
        \r
        What do you think of this? It will be 10 feet.\r
        --B1\r
        Content-Type: image/jpeg; name="IMG_4821.jpeg"\r
        Content-Disposition: inline; filename="IMG_4821.jpeg"\r
        Content-Transfer-Encoding: base64\r
        \r
        \(jpeg.base64EncodedString())\r
        --B1--\r
        """
        try eml.write(toFile: dir.appendingPathComponent(MaildirMessage.uniqueFilename()).path,
                      atomically: true, encoding: .utf8)
        BundledTools.ensureNotmuchConfig()
        _ = try await Subprocess.run(BundledTools.path(for: "notmuch"), ["new"],
                                     env: BundledTools.childEnvironment)

        let thread = try await NotmuchClient().showThread(messageID: "feather-1@example.org")
        let m = try XCTUnwrap(thread.first)
        XCTAssertFalse(m.isHTML)
        XCTAssertEqual(m.orphanImageParts.count, 1,
                       "the photo is an orphan: inline disposition, no Content-ID")
        XCTAssertEqual(m.unrenderedImageParts.count, 1,
                       "the reader must append it below the body")
        XCTAssertEqual(m.attachments.map(\.filename), ["IMG_4821.jpeg"],
                       "and it is a chip — which is also what the forward carries")
        XCTAssertEqual(m.forwardableAttachments.count, 1, "no double-carry")
    }
}

/// The rest of the 2026-08-03 image audit, pinned: sanitizer survival of
/// legal-but-unusual sources, blocked-remote honesty, cruft passes that can
/// no longer eat images, tolerant cid matching, and the pill gate.
@MainActor
final class ImageCoverageTests: XCTestCase {

    // MARK: - Sanitizer (cases #4/#5/#6 of the audit)

    func test_protocolRelativeSrc_survivesAndUpgradesToHTTPS() {
        let out = HTMLSanitizer.sanitize(#"<img src="//cdn.example.com/hero.png">"#,
                                         allowRemoteImages: true).html
        XCTAssertTrue(out.contains("https://cdn.example.com/hero.png"),
                      "protocol-relative srcs used to be STRIPPED (no base URI) — invisible img")
    }

    func test_srcsetAndPicture_surviveSanitizing() {
        let html = """
        <picture><source srcset="https://x.example/a-2x.png 2x" type="image/png">\
        <img src="https://x.example/a.png" srcset="https://x.example/a-2x.png 2x"></picture>
        """
        let out = HTMLSanitizer.sanitize(html, allowRemoteImages: true).html
        XCTAssertTrue(out.contains("srcset"), "responsive images render, not vanish")
        XCTAssertTrue(out.contains("<picture>"))
    }

    func test_blockedRemoteImage_leavesAVisiblePlaceholder() {
        let out = HTMLSanitizer.sanitize(#"<p>hi</p><img src="https://x.example/a.png">"#,
                                         allowRemoteImages: false)
        XCTAssertTrue(out.html.contains("vireo-blocked-img"),
                      "a hard-blocked img rendered as a ZERO-SIZE box — the user saw nothing")
        XCTAssertEqual(out.blockedRemoteImageCount, 1)
        XCTAssertFalse(out.html.contains("x.example"), "the blocked URL is fully replaced")
    }

    func test_allowedRemoteImage_isNotReplacedByPlaceholder() {
        let out = HTMLSanitizer.sanitize(#"<img src="https://x.example/a.png">"#,
                                         allowRemoteImages: true)
        XCTAssertTrue(out.html.contains("x.example/a.png"))
        XCTAssertFalse(out.html.contains("vireo-blocked-img"))
    }

    func test_cidImage_stillPassesTheSanitizer() {
        let out = HTMLSanitizer.sanitize(#"<img src="cid:img1@x">"#, allowRemoteImages: false).html
        XCTAssertTrue(out.contains("cid:img1@x"), "embedded images are never 'remote'")
    }

    func test_signatureDivCarryingAnImage_keepsTheImage() {
        let html = #"<div>Sent from my iPhone<img src="cid:photo@x"></div>"#
        let out = HTMLSanitizer.sanitize(html, allowRemoteImages: false, stripQuotes: true).html
        XCTAssertTrue(out.contains("cid:photo@x"),
                      "the cruft pass used to delete the div AND the photo inside it")
    }

    func test_bareSignatureDiv_stillStrips() {
        let html = #"<div>real content</div><div>Sent from my iPhone</div>"#
        let out = HTMLSanitizer.sanitize(html, allowRemoteImages: false, stripQuotes: true).html
        XCTAssertFalse(out.lowercased().contains("sent from my iphone"))
        XCTAssertTrue(out.contains("real content"))
    }

    func test_unmarkedAttributionTruncation_refusesToEatAnImage() {
        let html = #"<div>my reply</div><div>On Aug 1, 2026, Bob wrote:</div><div>quoted text<img src="cid:keeper@x"></div>"#
        let out = HTMLSanitizer.sanitize(html, allowRemoteImages: false, stripQuotes: true).html
        XCTAssertTrue(out.contains("cid:keeper@x"),
                      "a heuristic misfire that eats a photo is worse than a visible quote")
    }

    func test_sentVia_isCappedAtThreeWords() {
        let sig = HTMLSanitizer.sanitize(#"<div>a</div><div>Sent via Superhuman</div>"#,
                                         allowRemoteImages: false, stripQuotes: true).html
        XCTAssertFalse(sig.contains("Superhuman"), "the classic signature still strips")
        let sentence = HTMLSanitizer.sanitize(
            #"<div>a</div><div>Sent via the new portal we discussed last week for approvals</div>"#,
            allowRemoteImages: false, stripQuotes: true).html
        XCTAssertTrue(sentence.contains("portal"),
                      "a real sentence starting 'Sent via' is content, not cruft")
    }

    // MARK: - Body selection (case #7)

    func test_bestBody_neverDescendsIntoAttachedEml() {
        let parts: [Any] = [[
            "content-type": "multipart/mixed",
            "content": [
                ["id": 1, "content-type": "text/plain", "content": "the carrier's own text"],
                ["id": 2, "content-type": "message/rfc822",
                 "content": [["id": 3, "content-type": "text/html",
                              "content": "<p>the ATTACHED mail's body</p>"]] as [Any]],
            ] as [Any],
        ] as [String: Any]]
        let picked = NotmuchClient.bestBody(parts)
        XCTAssertEqual(picked?.0, "the carrier's own text",
                       "an attached .eml's HTML must never become the carrier's body")
        XCTAssertEqual(picked?.1, false)
    }

    // MARK: - Tolerant cid references (case #3)

    private func htmlMessage(body: String,
                             inline: [ParsedMessage.InlinePart]) -> ParsedMessage {
        ParsedMessage(id: "m@x", from: EmailAddress(name: "A", address: "a@b.c"),
                      to: [], cc: [], subject: "s",
                      date: Date(timeIntervalSince1970: 0), tags: [],
                      body: body, isHTML: true, attachments: [], inlineParts: inline)
    }

    func test_references_toleratesCaseAndBrackets() {
        let part = ParsedMessage.InlinePart(partID: 2, contentID: "Img01@Host", mimeType: "image/png")
        XCTAssertTrue(htmlMessage(body: #"<img src="CID:img01@host">"#, inline: [part]).references(part))
        XCTAssertTrue(htmlMessage(body: #"<img src="cid:<Img01@Host>">"#, inline: [part]).references(part))
        XCTAssertTrue(htmlMessage(body: #"<img src="cid:%3CImg01@Host%3E">"#, inline: [part]).references(part))
        XCTAssertFalse(htmlMessage(body: #"<img src="cid:other@host">"#, inline: [part]).references(part))
    }

    func test_cidHandler_normalizedLookup() {
        XCTAssertEqual(CIDSchemeHandler.normalized(" <Img01@Host> "), "img01@host")
        XCTAssertEqual(CIDSchemeHandler.normalized("img 01@host"), "img01@host",
                       "folded-header interior whitespace can't defeat the lookup")
    }

    // MARK: - The Load Images pill tells the truth (case #2)

    func test_loadImagesPill_gatesOnActualRemoteImages() {
        let remote = htmlMessage(body: #"<img src="https://x.example/a.png">"#, inline: [])
        let protocolRelative = htmlMessage(body: #"<img src="//x.example/a.png">"#, inline: [])
        let embedded = htmlMessage(body: #"<img src="cid:a@x">"#, inline: [])
        let plain = htmlMessage(body: "no pictures here", inline: [])
        XCTAssertTrue(ReaderView.hasRemoteImages(remote))
        XCTAssertTrue(ReaderView.hasRemoteImages(protocolRelative))
        XCTAssertFalse(ReaderView.hasRemoteImages(embedded),
                       "embedded images need no permission — no pill")
        XCTAssertFalse(ReaderView.hasRemoteImages(plain))
    }
}
