import AppKit

/// Converts attachments that arrive by routes we don't control — ⌘V, Paste and
/// Match Style, Services, a text drag carrying RTF — into proper Vireo inline
/// images.
///
/// Why this exists: `RichTextSerializer` emits an `<img>` only for runs carrying
/// `.pmInlineImage`, and that attribute used to be set in exactly one place
/// (`RichTextController.insertImage`, reachable only from the drag-to-body
/// path). Every other route produced a bare `NSTextAttachment` that rendered
/// perfectly in the editor and then serialized to nothing — the image was
/// silently dropped on send. AppKit also applies no width clamp on those paths,
/// so a retina screenshot laid out ~2000pt wide and made character hit-testing
/// coarse enough that clicks landed at semi-random indices.
///
/// Rather than intercept each entry point, everything funnels here: after any
/// pasteboard read, orphan attachments are adopted in place. Idempotent — a run
/// that already has a payload is left alone.
enum InlineImageAdoption {

    /// Adopt every orphan image attachment in `text`. Returns how many were
    /// adopted. Attachments whose bytes aren't a decodable image are left
    /// untouched (the serializer skips them rather than emitting junk).
    @discardableResult
    static func adopt(in text: NSMutableAttributedString, containerWidth: CGFloat) -> Int {
        var adopted = 0
        let full = NSRange(location: 0, length: text.length)

        // Collect first, mutate after — enumerating while editing is undefined.
        var work: [(range: NSRange, attachment: NSTextAttachment)] = []
        text.enumerateAttribute(.attachment, in: full) { value, range, _ in
            guard let attachment = value as? NSTextAttachment else { return }
            guard text.attribute(.pmInlineImage, at: range.location, effectiveRange: nil) == nil else { return }
            work.append((range, attachment))
        }

        for (range, attachment) in work {
            guard let (data, mime) = imageBytes(from: attachment) else { continue }
            // Draw with the attachment's own NSImage when it has one: its
            // `size` is the dpi-aware POINT size AppKit derived at paste time.
            // Re-decoding our (possibly re-encoded) bytes can lose the dpi and
            // balloon a @2x screenshot to its pixel count.
            let attachmentImage = attachment.image
                ?? (attachment.attachmentCell as? NSTextAttachmentCell)?.image
            guard let image = attachmentImage ?? NSImage(data: data) else { continue }

            let natural = image.size
            let width = InlineImageSizing.insertWidth(naturalWidth: natural.width,
                                                     containerWidth: containerWidth)
            let payload = PMInlineImage(cid: newCID(), mimeType: mime, data: data,
                                        displayWidth: Int(width.rounded()))
            let display = InlineImageSizing.displaySize(forWidth: width, naturalSize: natural)

            let replacement = NSTextAttachment()
            replacement.attachmentCell = InlineImageCell(image: image, displaySize: display,
                                                         naturalSize: natural)
            // Replace attributes, not characters — the run's paragraph style and
            // pmBlock belong to the surrounding text and must survive.
            text.addAttribute(.attachment, value: replacement, range: range)
            text.addAttribute(.pmInlineImage, value: payload, range: range)
            // Pasted runs carry the SOURCE's text attributes (often a web page's
            // black), and typing after an attachment inherits its attributes —
            // re-base the run on the editor's own so following text stays themed.
            text.addAttribute(.foregroundColor, value: NSColor.labelColor, range: range)
            text.addAttribute(.font, value: EditorFont.body, range: range)
            adopted += 1
        }
        return adopted
    }

    static func newCID() -> String { "img-\(UUID().uuidString)@vireo" }

    /// Build an editable run for a payload: the U+FFFC character carrying both a
    /// real attachment (so it DRAWS and can be grabbed) and the payload (so it
    /// serializes). Pass `containerWidth: 0` when no text view exists yet — the
    /// stored display width is then trusted as-is.
    ///
    /// Without the attachment half, a reopened draft's image is an invisible
    /// object-replacement character: it still sends correctly, but there is
    /// nothing on screen to select, resize, or delete.
    static func run(for payload: PMInlineImage, containerWidth: CGFloat = 0) -> NSAttributedString {
        let run = NSMutableAttributedString(string: "\u{FFFC}")
        let full = NSRange(location: 0, length: run.length)
        // Editor text attributes so typing after the image stays themed (a run
        // with no foregroundColor makes the following text default to black).
        run.addAttribute(.foregroundColor, value: NSColor.labelColor, range: full)
        run.addAttribute(.font, value: EditorFont.body, range: full)
        if let image = NSImage(data: payload.data) {
            let natural = image.size   // dpi-aware points
            let width = InlineImageSizing.clamp(CGFloat(payload.displayWidth),
                                                naturalWidth: natural.width,
                                                containerWidth: containerWidth)
            let attachment = NSTextAttachment()
            attachment.attachmentCell = InlineImageCell(
                image: image,
                displaySize: InlineImageSizing.displaySize(forWidth: width, naturalSize: natural),
                naturalSize: natural)
            run.addAttribute(.attachment, value: attachment, range: full)
        }
        run.addAttribute(.pmInlineImage, value: payload, range: full)
        return run
    }

    // MARK: - Bytes

    /// Original bytes if the attachment carries a file wrapper (best — keeps the
    /// source encoding), otherwise a PNG re-encode of whatever image it holds.
    static func imageBytes(from attachment: NSTextAttachment) -> (Data, String)? {
        if let contents = attachment.fileWrapper?.regularFileContents,
           let mime = imageMIME(sniffing: contents) {
            return (contents, mime)
        }
        guard let image = attachment.image ?? (attachment.attachmentCell as? NSTextAttachmentCell)?.image,
              let tiff = image.tiffRepresentation,
              let rep = NSBitmapImageRep(data: tiff),
              let png = rep.representation(using: .png, properties: [:]) else { return nil }
        return (png, "image/png")
    }

    /// MIME from magic bytes. Filename extensions on pasteboard wrappers are
    /// routinely absent or wrong ("File.tiff" for a PNG), so sniff instead.
    static func imageMIME(sniffing data: Data) -> String? {
        let head = [UInt8](data.prefix(12))
        guard head.count >= 4 else { return nil }
        if head.starts(with: [0x89, 0x50, 0x4E, 0x47]) { return "image/png" }
        if head.starts(with: [0xFF, 0xD8, 0xFF])       { return "image/jpeg" }
        if head.starts(with: [0x47, 0x49, 0x46, 0x38]) { return "image/gif" }
        if head.count >= 12, head.starts(with: [0x52, 0x49, 0x46, 0x46]),
           Array(head[8..<12]) == [0x57, 0x45, 0x42, 0x50] { return "image/webp" }
        if head.starts(with: [0x49, 0x49, 0x2A, 0x00]) || head.starts(with: [0x4D, 0x4D, 0x00, 0x2A]) {
            return "image/tiff"
        }
        return nil
    }
}
