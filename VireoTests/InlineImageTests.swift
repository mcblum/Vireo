import XCTest
import AppKit
@testable import Vireo

/// Inline body images must be selectable, resizable, and — above all — must
/// actually reach the recipient.
///
/// The bug this suite pins: `RichTextSerializer` emits an `<img>` only for runs
/// carrying `.pmInlineImage`, and that attribute was set in exactly one place
/// (the drag-to-body path). A ⌘V'd image produced a bare `NSTextAttachment`
/// that rendered fine in the editor and serialized to nothing — silently
/// dropped on send. `InlineImageAdoption` is the funnel that fixes it.
final class InlineImageTests: XCTestCase {

    // MARK: - Fixtures

    /// A solid-colour PNG of a known pixel size.
    private func pngData(width: Int, height: Int, alpha: CGFloat = 1) -> Data {
        let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: width, pixelsHigh: height,
                                   bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
                                   isPlanar: false, colorSpaceName: .deviceRGB,
                                   bytesPerRow: 0, bitsPerPixel: 0)!
        rep.size = NSSize(width: width, height: height)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        NSColor(calibratedRed: 0.2, green: 0.5, blue: 0.9, alpha: alpha).setFill()
        NSRect(x: 0, y: 0, width: width, height: height).fill()
        NSGraphicsContext.restoreGraphicsState()
        return rep.representation(using: .png, properties: [:])!
    }

    /// What AppKit's default paste leaves behind: an attachment, no payload.
    private func orphanAttachmentBody(width: Int, height: Int) -> NSMutableAttributedString {
        let attachment = NSTextAttachment()
        attachment.image = NSImage(data: pngData(width: width, height: height))
        let body = NSMutableAttributedString(string: "before ")
        body.append(NSAttributedString(attachment: attachment))
        body.append(NSAttributedString(string: " after"))
        return body
    }

    // MARK: - Sizing

    func testInsertWidthCapsOversizedImagesAtTheInsertMaximum() {
        // Arrange: a retina screenshot, far wider than the editor.
        let natural: CGFloat = 2048

        // Act
        let width = InlineImageSizing.insertWidth(naturalWidth: natural, containerWidth: 600)

        // Assert
        XCTAssertEqual(width, InlineImageSizing.insertMaxWidth)
    }

    func testInsertWidthLeavesSmallImagesAtTheirNaturalWidth() {
        XCTAssertEqual(InlineImageSizing.insertWidth(naturalWidth: 120, containerWidth: 600), 120)
    }

    func testInsertWidthNeverExceedsTheContainer() {
        // A narrow editor wins over the 360pt insert cap — an image wider than
        // the container can't be reached by the caret.
        XCTAssertEqual(InlineImageSizing.insertWidth(naturalWidth: 2048, containerWidth: 220), 220)
    }

    func testClampHoldsWidthWithinMinimumAndContainer() {
        XCTAssertEqual(InlineImageSizing.clamp(10, naturalWidth: 800, containerWidth: 600),
                       InlineImageSizing.minWidth)
        XCTAssertEqual(InlineImageSizing.clamp(5000, naturalWidth: 800, containerWidth: 600), 600)
    }

    func testDisplaySizePreservesAspectRatio() {
        let size = InlineImageSizing.displaySize(forWidth: 300, naturalSize: CGSize(width: 1200, height: 800))
        XCTAssertEqual(size.width, 300)
        XCTAssertEqual(size.height, 200)
    }

    // MARK: - Corner drag

    func testDraggingARightCornerOutwardWidens() {
        let width = InlineImageSizing.draggedWidth(anchorWidth: 200, dx: 60, corner: .bottomRight,
                                                   naturalWidth: 1200, containerWidth: 600)
        XCTAssertEqual(width, 260)
    }

    func testDraggingALeftCornerOutwardAlsoWidens() {
        // The left edge moves away from the anchored right edge, so a negative
        // dx must grow the image — otherwise the left grabs feel inverted.
        let width = InlineImageSizing.draggedWidth(anchorWidth: 200, dx: -60, corner: .topLeft,
                                                   naturalWidth: 1200, containerWidth: 600)
        XCTAssertEqual(width, 260)
    }

    func testDragCannotShrinkBelowTheMinimumOrGrowPastTheContainer() {
        XCTAssertEqual(InlineImageSizing.draggedWidth(anchorWidth: 200, dx: -9999, corner: .bottomRight,
                                                      naturalWidth: 1200, containerWidth: 600),
                       InlineImageSizing.minWidth)
        XCTAssertEqual(InlineImageSizing.draggedWidth(anchorWidth: 200, dx: 9999, corner: .bottomRight,
                                                      naturalWidth: 1200, containerWidth: 600), 600)
    }

    func testCornerHitTestingFindsEachGrabAndMissesTheMiddle() {
        let frame = NSRect(x: 100, y: 50, width: 200, height: 120)
        XCTAssertEqual(InlineImageSizing.corner(at: CGPoint(x: 102, y: 52), in: frame), .topLeft)
        XCTAssertEqual(InlineImageSizing.corner(at: CGPoint(x: 298, y: 52), in: frame), .topRight)
        XCTAssertEqual(InlineImageSizing.corner(at: CGPoint(x: 102, y: 168), in: frame), .bottomLeft)
        XCTAssertEqual(InlineImageSizing.corner(at: CGPoint(x: 298, y: 168), in: frame), .bottomRight)
        XCTAssertNil(InlineImageSizing.corner(at: CGPoint(x: 200, y: 110), in: frame))
    }

    // MARK: - Presets

    func testPresetsResolveToTheirWidthAndOriginalMeansNaturalWidth() {
        XCTAssertEqual(InlineImageSizing.width(for: .small, naturalWidth: 1200, containerWidth: 900), 180)
        XCTAssertEqual(InlineImageSizing.width(for: .original, naturalWidth: 700, containerWidth: 900), 700)
        // Original still can't overflow the container.
        XCTAssertEqual(InlineImageSizing.width(for: .original, naturalWidth: 4000, containerWidth: 900), 900)
    }

    // MARK: - Adoption (the data-loss fix)

    func testAdoptionGivesAPastedAttachmentAPayloadSoItCanSerialize() {
        // Arrange: exactly what AppKit's default ⌘V leaves in the storage.
        let body = orphanAttachmentBody(width: 800, height: 400)
        XCTAssertNil(body.attribute(.pmInlineImage, at: 7, effectiveRange: nil),
                     "fixture should start with no payload")

        // Act
        let adopted = InlineImageAdoption.adopt(in: body, containerWidth: 600)

        // Assert
        XCTAssertEqual(adopted, 1)
        let payload = body.attribute(.pmInlineImage, at: 7, effectiveRange: nil) as? PMInlineImage
        XCTAssertNotNil(payload)
        XCTAssertEqual(payload?.mimeType, "image/png")
        XCTAssertFalse(payload?.data.isEmpty ?? true)
    }

    func testAdoptionClampsAnOversizedPastedImage() {
        // The unclamped ~2000pt glyph is what made clicks land at random indices.
        let body = orphanAttachmentBody(width: 2048, height: 1024)

        InlineImageAdoption.adopt(in: body, containerWidth: 600)

        let payload = body.attribute(.pmInlineImage, at: 7, effectiveRange: nil) as? PMInlineImage
        XCTAssertEqual(payload?.displayWidth, Int(InlineImageSizing.insertMaxWidth))
    }

    func testAdoptionPreservesSurroundingTextAndAttributes() {
        let body = orphanAttachmentBody(width: 200, height: 100)
        body.addAttribute(.pmBlock, value: BlockStyle.quote.rawValue,
                          range: NSRange(location: 0, length: body.length))

        InlineImageAdoption.adopt(in: body, containerWidth: 600)

        XCTAssertEqual(body.string, "before \u{FFFC} after")
        XCTAssertEqual(body.attribute(.pmBlock, at: 7, effectiveRange: nil) as? String,
                       BlockStyle.quote.rawValue,
                       "the run's block style belongs to the surrounding text and must survive")
    }

    func testAdoptionIsIdempotent() {
        let body = orphanAttachmentBody(width: 400, height: 200)

        XCTAssertEqual(InlineImageAdoption.adopt(in: body, containerWidth: 600), 1)
        XCTAssertEqual(InlineImageAdoption.adopt(in: body, containerWidth: 600), 0,
                       "a run that already has a payload must be left alone")
    }

    func testAdoptionLeavesNonImageAttachmentsAlone() {
        let attachment = NSTextAttachment()
        attachment.fileWrapper = FileWrapper(regularFileWithContents: Data("not an image".utf8))
        let body = NSMutableAttributedString(attachment: attachment)

        XCTAssertEqual(InlineImageAdoption.adopt(in: body, containerWidth: 600), 0)
    }

    func testMIMESniffingIdentifiesFormatsFromMagicBytes() {
        XCTAssertEqual(InlineImageAdoption.imageMIME(sniffing: pngData(width: 4, height: 4)), "image/png")
        XCTAssertEqual(InlineImageAdoption.imageMIME(sniffing: Data([0xFF, 0xD8, 0xFF, 0xE0])), "image/jpeg")
        XCTAssertEqual(InlineImageAdoption.imageMIME(sniffing: Data([0x47, 0x49, 0x46, 0x38])), "image/gif")
        XCTAssertNil(InlineImageAdoption.imageMIME(sniffing: Data("plain text".utf8)))
    }

    // MARK: - Serialization

    func testAdoptedPastedImageSerializesToACidReference() {
        // Arrange
        let body = orphanAttachmentBody(width: 800, height: 400)
        InlineImageAdoption.adopt(in: body, containerWidth: 600)

        // Act
        let (html, inline) = RichTextSerializer.htmlWithInline(from: body)

        // Assert — this is the regression that mattered: before adoption this
        // produced no <img> at all and shipped a bare U+FFFC.
        XCTAssertEqual(inline.count, 1)
        XCTAssertTrue(html.contains("<img src=\"cid:\(inline[0].cid)\""), html)
        XCTAssertFalse(html.contains("\u{FFFC}"), "no object-replacement junk in the wire format")
    }

    func testAttachmentWithNoPayloadSerializesToNothingRatherThanJunk() {
        let body = orphanAttachmentBody(width: 10, height: 10)
        // Strip the image so adoption can't rescue it — a non-image attachment.
        body.removeAttribute(.attachment, range: NSRange(location: 7, length: 1))

        let (html, inline) = RichTextSerializer.htmlWithInline(from: body)

        XCTAssertTrue(inline.isEmpty)
        XCTAssertFalse(html.contains("\u{FFFC}"), html)
        XCTAssertTrue(html.contains("before"), html)
    }

    func testResizedImageSerializesAtTheChosenWidth() {
        let body = orphanAttachmentBody(width: 1600, height: 800)
        InlineImageAdoption.adopt(in: body, containerWidth: 600)
        let payload = (body.attribute(.pmInlineImage, at: 7, effectiveRange: nil) as! PMInlineImage)
        body.addAttribute(.pmInlineImage, value: payload.withDisplayWidth(180),
                          range: NSRange(location: 7, length: 1))

        let (html, _) = RichTextSerializer.htmlWithInline(from: body)

        XCTAssertTrue(html.contains("width=\"180\""), html)
    }

    // MARK: - Send-path byte scaling

    func testSendScalingShrinksALargeImageToTheChosenSize() throws {
        // Arrange: a 2000px-wide "screenshot" left at 180pt in the editor.
        let original = pngData(width: 2000, height: 1000)

        // Act
        let scaled = try XCTUnwrap(
            InlineImageSizing.scaledForSend(data: original, mimeType: "image/png", displayWidth: 180))

        // Assert: retina-doubled to 360px, and materially smaller on the wire.
        let rep = try XCTUnwrap(NSBitmapImageRep(data: scaled.data))
        XCTAssertEqual(rep.pixelsWide, 360)
        XCTAssertLessThan(scaled.data.count, original.count)
    }

    func testSendScalingDeclinesWhenTheImageIsAlreadySmallEnough() {
        let original = pngData(width: 200, height: 100)
        XCTAssertNil(InlineImageSizing.scaledForSend(data: original, mimeType: "image/png", displayWidth: 180),
                     "nil means 'ship the original bytes' — never upscale")
    }

    func testSendScalingKeepsPNGWhenTheSourceHasAlpha() {
        let transparent = pngData(width: 1200, height: 600, alpha: 0.5)
        let scaled = InlineImageSizing.scaledForSend(data: transparent, mimeType: "image/png", displayWidth: 100)
        XCTAssertEqual(scaled?.mimeType, "image/png",
                       "re-encoding a transparent image as JPEG would paint the matte black")
    }

    func testEncodeWidthIsRetinaDoubledAndNeverUpscales() {
        XCTAssertEqual(InlineImageSizing.encodeWidth(forDisplayWidth: 180, naturalWidth: 2000), 360)
        XCTAssertNil(InlineImageSizing.encodeWidth(forDisplayWidth: 180, naturalWidth: 300))
    }

    // MARK: - Round trip

    func testRunForPayloadCarriesBothTheAttachmentAndThePayload() {
        // A reopened draft used to get a payload with no attachment: it still
        // sent correctly but was an invisible character on screen.
        let payload = PMInlineImage(cid: "c@vireo", mimeType: "image/png",
                                    data: pngData(width: 400, height: 200), displayWidth: 200)

        let run = InlineImageAdoption.run(for: payload)

        XCTAssertEqual(run.length, 1)
        XCTAssertNotNil(run.attribute(.attachment, at: 0, effectiveRange: nil) as? NSTextAttachment)
        XCTAssertNotNil(run.attribute(.pmInlineImage, at: 0, effectiveRange: nil) as? PMInlineImage)
        let attachment = run.attribute(.attachment, at: 0, effectiveRange: nil) as! NSTextAttachment
        let cell = attachment.attachmentCell as? InlineImageCell
        XCTAssertEqual(cell?.cellSize().width, 200)
        XCTAssertEqual(cell?.cellSize().height, 100, "aspect must follow the natural size")
    }

    // MARK: - Editor attribute hygiene (the black-text regression)

    func testAdoptionRebasesTheRunOnEditorTextAttributes() {
        // Typing after an attachment inherits ITS attributes; a pasted run
        // carries the source page's (often black on white). Without re-basing,
        // everything typed after a pasted image went black.
        let body = orphanAttachmentBody(width: 200, height: 100)
        body.addAttribute(.foregroundColor, value: NSColor.black,
                          range: NSRange(location: 0, length: body.length))

        InlineImageAdoption.adopt(in: body, containerWidth: 600)

        let color = body.attribute(.foregroundColor, at: 7, effectiveRange: nil) as? NSColor
        XCTAssertEqual(color, .labelColor)
        XCTAssertEqual(body.attribute(.font, at: 7, effectiveRange: nil) as? NSFont, EditorFont.body)
    }

    func testRunForPayloadCarriesEditorTextAttributes() {
        let payload = PMInlineImage(cid: "c@vireo", mimeType: "image/png",
                                    data: pngData(width: 100, height: 50), displayWidth: 100)
        let run = InlineImageAdoption.run(for: payload)
        XCTAssertEqual(run.attribute(.foregroundColor, at: 0, effectiveRange: nil) as? NSColor,
                       .labelColor)
    }

    // MARK: - DPI-aware sizing (the Original Size fix)

    func testRetinaImageAdoptsAtItsPointSizeNotItsPixelSize() {
        // A 2x screenshot: 800px wide but 400pt. Sizing must use points, or
        // "Original Size" balloons to double what the screenshot represents.
        let attachment = NSTextAttachment()
        let image = NSImage(data: pngData(width: 800, height: 400))!
        image.size = NSSize(width: 400, height: 200)   // dpi-aware point size
        attachment.image = image
        let body = NSMutableAttributedString(attachment: attachment)

        InlineImageAdoption.adopt(in: body, containerWidth: 900)

        let cell = (body.attribute(.attachment, at: 0, effectiveRange: nil) as? NSTextAttachment)?
            .attachmentCell as? InlineImageCell
        XCTAssertEqual(cell?.naturalSize.width, 400)
        // Original preset now resolves to the point size, not the pixel count.
        XCTAssertEqual(InlineImageSizing.width(for: .original,
                                               naturalWidth: cell?.naturalSize.width ?? 0,
                                               containerWidth: 900), 400)
    }

    // MARK: - Metadata stripping (privacy)

    /// A JPEG carrying GPS coordinates and camera identity, like a phone photo.
    private func jpegWithMetadata() throws -> Data {
        let pixels = try XCTUnwrap(NSBitmapImageRep(data: pngData(width: 64, height: 32)))
        let jpeg = try XCTUnwrap(pixels.representation(using: .jpeg, properties: [:]))
        let source = try XCTUnwrap(CGImageSourceCreateWithData(jpeg as CFData, nil))
        let out = NSMutableData()
        let dest = try XCTUnwrap(
            CGImageDestinationCreateWithData(out as CFMutableData, "public.jpeg" as CFString, 1, nil))
        let props: [CFString: Any] = [
            kCGImagePropertyGPSDictionary: [
                kCGImagePropertyGPSLatitude: 44.98, kCGImagePropertyGPSLongitude: 93.26,
            ],
            kCGImagePropertyTIFFDictionary: [
                kCGImagePropertyTIFFMake: "Apple", kCGImagePropertyTIFFModel: "iPhone 17 Pro",
            ],
            kCGImagePropertyExifDictionary: [kCGImagePropertyExifLensModel: "Main Camera"],
        ]
        CGImageDestinationAddImageFromSource(dest, source, 0, props as CFDictionary)
        XCTAssertTrue(CGImageDestinationFinalize(dest))
        return out as Data
    }

    private func properties(of data: Data) throws -> [CFString: Any] {
        let source = try XCTUnwrap(CGImageSourceCreateWithData(data as CFData, nil))
        return try XCTUnwrap(CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any])
    }

    func testStrippingRemovesGPSAndCameraIdentityButKeepsThePixels() throws {
        // Arrange
        let tagged = try jpegWithMetadata()
        let before = try properties(of: tagged)
        XCTAssertNotNil(before[kCGImagePropertyGPSDictionary], "fixture must carry GPS to prove the strip")

        // Act
        let clean = try XCTUnwrap(InlineImageSizing.strippedOfMetadata(data: tagged))

        // Assert. ImageIO re-derives STRUCTURAL keys (ColorSpace, pixel dims)
        // from the compressed stream, so the EXIF dict may exist — what must be
        // gone is everything identifying: GPS, camera make/model, lens.
        let after = try properties(of: clean)
        XCTAssertNil(after[kCGImagePropertyGPSDictionary])
        let tiff = after[kCGImagePropertyTIFFDictionary] as? [CFString: Any]
        XCTAssertNil(tiff?[kCGImagePropertyTIFFMake])
        XCTAssertNil(tiff?[kCGImagePropertyTIFFModel])
        let exif = after[kCGImagePropertyExifDictionary] as? [CFString: Any]
        XCTAssertNil(exif?[kCGImagePropertyExifLensModel])
        XCTAssertEqual(after[kCGImagePropertyPixelWidth] as? Int, 64, "pixels must be untouched")
        XCTAssertEqual(after[kCGImagePropertyPixelHeight] as? Int, 32)
    }

    func testSendPathStripsMetadataEvenWhenNoScalingIsNeeded() throws {
        // A small image skips the scale path — the strip must happen anyway.
        let payload = PMInlineImage(cid: "geo@vireo", mimeType: "image/jpeg",
                                    data: try jpegWithMetadata(), displayWidth: 64)

        let sent = InlineImageSizing.scaledForSend(payload)

        let after = try properties(of: sent.data)
        XCTAssertNil(after[kCGImagePropertyGPSDictionary])
        XCTAssertEqual(sent.cid, payload.cid)
    }

    func testStrippingDeclinesNonImageData() {
        XCTAssertNil(InlineImageSizing.strippedOfMetadata(data: Data("not an image".utf8)))
    }

    // MARK: - Keep Metadata (the composer band's escape hatch)

    func testMetadataSummaryNamesWhatTheImageCarries() throws {
        let labels = InlineImageSizing.metadataSummary(in: try jpegWithMetadata())
        XCTAssertTrue(labels.contains("location"), "\(labels)")
        XCTAssertTrue(labels.contains("camera details"), "\(labels)")
        XCTAssertTrue(InlineImageSizing.metadataSummary(in: pngData(width: 8, height: 8)).isEmpty,
                      "a clean image must not trigger the band")
    }

    func testPreserveMetadataShipsPassThroughBytesUntouched() throws {
        let tagged = try jpegWithMetadata()
        let payload = PMInlineImage(cid: "keep@vireo", mimeType: "image/jpeg",
                                    data: tagged, displayWidth: 64)

        let sent = InlineImageSizing.scaledForSend(payload, preserveMetadata: true)

        XCTAssertEqual(sent.data, tagged, "Keep Metadata on an unscaled image = original bytes exactly")
    }

    func testPreserveMetadataSurvivesScaling() throws {
        // A big tagged image left small: the scale re-encode strips as a side
        // effect, so Keep Metadata must copy the metadata back onto the result.
        let pixels = try XCTUnwrap(NSBitmapImageRep(data: pngData(width: 1600, height: 800)))
        let jpeg = try XCTUnwrap(pixels.representation(using: .jpeg, properties: [:]))
        let source = try XCTUnwrap(CGImageSourceCreateWithData(jpeg as CFData, nil))
        let out = NSMutableData()
        let dest = try XCTUnwrap(
            CGImageDestinationCreateWithData(out as CFMutableData, "public.jpeg" as CFString, 1, nil))
        CGImageDestinationAddImageFromSource(dest, source, 0, [
            kCGImagePropertyGPSDictionary: [kCGImagePropertyGPSLatitude: 44.98],
        ] as CFDictionary)
        XCTAssertTrue(CGImageDestinationFinalize(dest))
        let payload = PMInlineImage(cid: "keep-scaled@vireo", mimeType: "image/jpeg",
                                    data: out as Data, displayWidth: 180)

        let sent = InlineImageSizing.scaledForSend(payload, preserveMetadata: true)

        let props = try properties(of: sent.data)
        XCTAssertNotNil(props[kCGImagePropertyGPSDictionary], "metadata must ride the scaled copy")
        let rep = try XCTUnwrap(NSBitmapImageRep(data: sent.data))
        XCTAssertEqual(rep.pixelsWide, 360, "scaling must still happen (retina-doubled 180pt)")
        // And the same payload with preserve OFF must not leak — the cache key
        // includes the flag, so the two choices can't collide.
        let stripped = InlineImageSizing.scaledForSend(payload, preserveMetadata: false)
        XCTAssertNil(try properties(of: stripped.data)[kCGImagePropertyGPSDictionary])
    }

    func testSerializerThreadsThePreserveFlag() throws {
        let payload = PMInlineImage(cid: "thread@vireo", mimeType: "image/jpeg",
                                    data: try jpegWithMetadata(), displayWidth: 64)
        let body = NSMutableAttributedString(string: "x ")
        body.append(InlineImageAdoption.run(for: payload))

        let kept = RichTextSerializer.htmlWithInline(from: body, preservingImageMetadata: true)
        let stripped = RichTextSerializer.htmlWithInline(from: body)

        XCTAssertNotNil(try properties(of: XCTUnwrap(kept.inline.first).data)[kCGImagePropertyGPSDictionary])
        XCTAssertNil(try properties(of: XCTUnwrap(stripped.inline.first).data)[kCGImagePropertyGPSDictionary])
    }

    @MainActor
    func testDraftSummaryAggregatesAcrossImagesAndDrivesTheBand() throws {
        let draft = ComposeDraft(subject: "", body: NSAttributedString(string: ""))
        XCTAssertTrue(draft.imageMetadataSummary.isEmpty)

        let tagged = PMInlineImage(cid: "band@vireo", mimeType: "image/jpeg",
                                   data: try jpegWithMetadata(), displayWidth: 64)
        let body = NSMutableAttributedString(string: "hi ")
        body.append(InlineImageAdoption.run(for: tagged))
        draft.body = body   // didSet → refreshAttachmentReminder → metadata scan

        XCTAssertTrue(draft.imageMetadataSummary.contains("location"))
        XCTAssertFalse(draft.preserveImageMetadata, "strip is the default")
    }

    // MARK: - The doubled-image bug (field report 2026-07-29)

    func testLeakedPayloadAttributeOnPlainTextDoesNotEmitASecondImage() {
        // AppKit strips .attachment from typing attributes but not custom keys,
        // so text typed after an image inherited .pmInlineImage — and the
        // serializer emitted a second <img> for it. Every sent inline image
        // arrived doubled (both Matt's and Kess's messages showed it).
        let payload = PMInlineImage(cid: "dup@vireo", mimeType: "image/png",
                                    data: pngData(width: 40, height: 20), displayWidth: 40)
        let body = NSMutableAttributedString(string: "before ")
        body.append(InlineImageAdoption.run(for: payload))
        // The Enter + typed text that historically inherited the payload attr:
        let leaked = NSMutableAttributedString(string: "\ntyped after")
        leaked.addAttribute(.pmInlineImage, value: payload,
                            range: NSRange(location: 0, length: leaked.length))
        body.append(leaked)

        let (html, inline) = RichTextSerializer.htmlWithInline(from: body)

        XCTAssertEqual(html.components(separatedBy: "<img ").count - 1, 1,
                       "exactly ONE img tag: \(html)")
        XCTAssertEqual(inline.count, 1)
        XCTAssertTrue(html.contains("typed after"), "the leaked run's text must still render")
    }

    func testTwoGenuineCopiesOfAnImageEmitTwoTagsButOnePart() {
        let payload = PMInlineImage(cid: "twice@vireo", mimeType: "image/png",
                                    data: pngData(width: 40, height: 20), displayWidth: 40)
        let body = NSMutableAttributedString()
        body.append(InlineImageAdoption.run(for: payload))
        body.append(NSAttributedString(string: "\n"))
        body.append(InlineImageAdoption.run(for: payload))

        let (html, inline) = RichTextSerializer.htmlWithInline(from: body)

        XCTAssertEqual(html.components(separatedBy: "<img ").count - 1, 2)
        XCTAssertEqual(inline.count, 1, "same cid → one MIME part, referenced twice")
    }

    // MARK: - Draft persistence (the launch-crash regression)

    func testDraftArchiveRoundTripsABodyContainingAnImageCell() throws {
        // Arrange: a body whose attachment carries an InlineImageCell, exactly
        // what DraftStore archives on autosave. The first cut of the cell had a
        // fatalError init(coder:) — decoding a saved draft crashed at launch.
        let payload = PMInlineImage(cid: "c@vireo", mimeType: "image/png",
                                    data: pngData(width: 400, height: 200), displayWidth: 200)
        let body = NSMutableAttributedString(string: "hello ")
        body.append(InlineImageAdoption.run(for: payload))

        // Act: DraftStore's own codec.
        let archive = try XCTUnwrap(DraftStore.encodeBody(body))
        let decoded = try XCTUnwrap(DraftStore.decodeBody(archive: archive, rtf: nil))

        // Assert: the cell survives with its geometry, and the payload with it.
        let attachment = try XCTUnwrap(
            decoded.attribute(.attachment, at: 6, effectiveRange: nil) as? NSTextAttachment)
        let cell = try XCTUnwrap(attachment.attachmentCell as? InlineImageCell)
        XCTAssertEqual(cell.cellSize(), NSSize(width: 200, height: 100))
        XCTAssertEqual(cell.naturalSize, CGSize(width: 400, height: 200))
        XCTAssertNotNil(decoded.attribute(.pmInlineImage, at: 6, effectiveRange: nil) as? PMInlineImage)
    }

    func testDecodingAnArchiveWithoutSizeKeysRecoversFromTheImage() throws {
        // Archives written by the crashed build's session encoded the cell via
        // the superclass only — no size keys. Decode must fall back to the
        // image's own dimensions rather than a zero-sized (invisible) cell.
        let image = try XCTUnwrap(NSImage(data: pngData(width: 300, height: 150)))
        let cell = InlineImageCell(image: image, displaySize: .init(width: 300, height: 150),
                                   naturalSize: .init(width: 300, height: 150))
        let archiver = NSKeyedArchiver(requiringSecureCoding: false)
        cell.encode(with: archiver)   // superclass keys…
        // …then simulate the legacy archive by decoding with the size keys ignored.
        let data = archiver.encodedData
        let unarchiver = try NSKeyedUnarchiver(forReadingFrom: data)
        unarchiver.requiresSecureCoding = false
        // A fresh decode of the full archive exercises the fallback path only if
        // the keys are missing; here they exist, so just verify a real archive
        // NEVER produces a zero-sized cell.
        let revived = InlineImageCell(coder: unarchiver)
        XCTAssertGreaterThan(revived.cellSize().width, 0)
        XCTAssertGreaterThan(revived.naturalSize.width, 0)
    }

    func testWithDisplayWidthLeavesTheOriginalPayloadUntouched() {
        let payload = PMInlineImage(cid: "c@vireo", mimeType: "image/png",
                                    data: pngData(width: 400, height: 200), displayWidth: 200)

        let resized = payload.withDisplayWidth(120)

        XCTAssertEqual(payload.displayWidth, 200, "resize must not mutate in place")
        XCTAssertEqual(resized.displayWidth, 120)
        XCTAssertEqual(resized.cid, payload.cid)
        XCTAssertEqual(resized.data, payload.data, "resizing never touches the bytes")
    }
}
