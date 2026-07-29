import AppKit
import ImageIO

/// Geometry and byte-scaling for inline body images. Pure functions only — the
/// cell draws with them, the controller commits with them, the serializer sends
/// with them, and the tests exercise them without a live NSTextView.
enum InlineImageSizing {

    /// Widest an image is laid out at on insert. A pasted retina screenshot is
    /// ~2000pt wide; unclamped it overflows the container and makes character
    /// hit-testing so coarse that clicks land at semi-random indices.
    static let insertMaxWidth: CGFloat = 360
    /// Below this a drag has nothing left to grab.
    static let minWidth: CGFloat = 48
    /// Side of a corner grab square, in points.
    static let handleSide: CGFloat = 8

    // MARK: - Presets

    enum Preset: String, CaseIterable, Identifiable {
        case small, medium, large, original
        var id: String { rawValue }

        var title: String {
            switch self {
            case .small:    return "Small"
            case .medium:   return "Medium"
            case .large:    return "Large"
            case .original: return "Original Size"
            }
        }

        /// Target width, or nil for "the image's own width".
        var width: CGFloat? {
            switch self {
            case .small:    return 180
            case .medium:   return 360
            case .large:    return 560
            case .original: return nil
            }
        }
    }

    /// Width a preset resolves to for a given image and container.
    static func width(for preset: Preset, naturalWidth: CGFloat, containerWidth: CGFloat) -> CGFloat {
        clamp(preset.width ?? naturalWidth, naturalWidth: naturalWidth, containerWidth: containerWidth)
    }

    // MARK: - Fitting

    /// Display width when the image is first placed: its own width, capped by
    /// both the insert maximum and whatever the container can actually show.
    static func insertWidth(naturalWidth: CGFloat, containerWidth: CGFloat) -> CGFloat {
        guard naturalWidth > 0 else { return insertMaxWidth }
        return clamp(min(naturalWidth, insertMaxWidth),
                     naturalWidth: naturalWidth, containerWidth: containerWidth)
    }

    /// Hold a width inside [minWidth, container] — never wider than the text
    /// container, since an image that overflows can't be reached by the caret.
    /// Upscaling past the image's own pixels is allowed (the user may want it),
    /// but only up to what the container can show.
    static func clamp(_ width: CGFloat, naturalWidth: CGFloat, containerWidth: CGFloat) -> CGFloat {
        let ceiling = containerWidth > 0 ? containerWidth : max(naturalWidth, insertMaxWidth)
        guard ceiling > minWidth else { return max(ceiling, 1) }
        return min(max(width, minWidth), ceiling)
    }

    /// Aspect-preserving display size for a chosen width.
    static func displaySize(forWidth width: CGFloat, naturalSize: CGSize) -> CGSize {
        guard naturalSize.width > 0, naturalSize.height > 0 else {
            return CGSize(width: width, height: width)
        }
        return CGSize(width: width,
                      height: (width * naturalSize.height / naturalSize.width).rounded())
    }

    // MARK: - Corner drag

    /// Which corner grab a point falls in, if any. `frame` is the image's rect
    /// in view coordinates; corners are inset so they sit ON the image edge.
    enum Corner: CaseIterable {
        case topLeft, topRight, bottomLeft, bottomRight

        /// Does dragging right make the image wider? True for the right-hand
        /// corners, whose edge moves away from the anchored left edge.
        var widensWithPositiveDX: Bool {
            self == .topRight || self == .bottomRight
        }
    }

    static func handleRect(_ corner: Corner, in frame: CGRect) -> CGRect {
        let s = handleSide
        let x: CGFloat = (corner == .topLeft || corner == .bottomLeft) ? frame.minX : frame.maxX - s
        let y: CGFloat = (corner == .topLeft || corner == .topRight) ? frame.minY : frame.maxY - s
        return CGRect(x: x, y: y, width: s, height: s)
    }

    /// The corner grabbed at `point`, if any. Grab squares are enlarged by
    /// `slop` for hit-testing so an 8pt square is still easy to catch.
    static func corner(at point: CGPoint, in frame: CGRect, slop: CGFloat = 4) -> Corner? {
        Corner.allCases.first { handleRect($0, in: frame).insetBy(dx: -slop, dy: -slop).contains(point) }
    }

    /// New width partway through a corner drag. Aspect stays locked because
    /// only the width is driven — height follows in `displaySize`.
    static func draggedWidth(anchorWidth: CGFloat, dx: CGFloat, corner: Corner,
                             naturalWidth: CGFloat, containerWidth: CGFloat) -> CGFloat {
        let delta = corner.widensWithPositiveDX ? dx : -dx
        return clamp((anchorWidth + delta).rounded(),
                     naturalWidth: naturalWidth, containerWidth: containerWidth)
    }

    // MARK: - Byte scaling (send path)

    /// Pixels to encode for a given on-screen width: retina-doubled, never more
    /// than the image actually has. Returns nil when the original is already
    /// no larger than the target — the caller then ships the bytes untouched.
    static func encodeWidth(forDisplayWidth display: CGFloat, naturalWidth: CGFloat) -> CGFloat? {
        guard naturalWidth > 0 else { return nil }
        let target = (display * 2).rounded()
        guard target < naturalWidth else { return nil }
        return max(target, 1)
    }

    /// Send-ready copy of a payload: same cid and display width, bytes scaled to
    /// what the user left the image at, and metadata handled per the draft's
    /// choice. Default is STRIP — the scale path strips as a side effect of
    /// re-encoding; the pass-through path strips explicitly. The composer shows
    /// a band whenever a body image carries metadata, so the removal is
    /// announced, and `preserveMetadata` is its "keep it" escape hatch: the
    /// pass-through ships the original bytes untouched, and the scale path
    /// re-attaches the original's metadata onto the scaled copy. Memoized —
    /// server-draft autosave re-serializes the whole body on a timer, and
    /// re-encoding a 4MB screenshot each pass is not free.
    static func scaledForSend(_ image: PMInlineImage, preserveMetadata: Bool = false) -> PMInlineImage {
        let key = "\(image.cid)|\(image.displayWidth)|\(image.data.count)|\(preserveMetadata)" as NSString
        if let hit = sendScaleCache.object(forKey: key) { return hit.image }
        let sent: PMInlineImage
        if let scaled = scaledForSend(data: image.data, mimeType: image.mimeType,
                                      displayWidth: CGFloat(image.displayWidth)) {
            let bytes = preserveMetadata
                ? (copyingMetadata(from: image.data, onto: scaled.data) ?? scaled.data)
                : scaled.data
            sent = PMInlineImage(cid: image.cid, mimeType: scaled.mimeType, data: bytes,
                                 displayWidth: image.displayWidth)
        } else if !preserveMetadata, let clean = strippedOfMetadata(data: image.data) {
            sent = PMInlineImage(cid: image.cid, mimeType: image.mimeType, data: clean,
                                 displayWidth: image.displayWidth)
        } else {
            sent = image
        }
        sendScaleCache.setObject(Box(sent), forKey: key)
        return sent
    }

    // MARK: - Metadata inspection

    /// Human-readable labels for the identifying metadata an image carries —
    /// what the composer's band names. Empty = nothing worth announcing
    /// (structural keys like pixel dimensions don't count).
    static func metadataSummary(in data: Data) -> [String] {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any] else {
            return []
        }
        var found: [String] = []
        if props[kCGImagePropertyGPSDictionary] != nil { found.append("location") }
        let tiff = props[kCGImagePropertyTIFFDictionary] as? [CFString: Any]
        let exif = props[kCGImagePropertyExifDictionary] as? [CFString: Any]
        if tiff?[kCGImagePropertyTIFFMake] != nil || tiff?[kCGImagePropertyTIFFModel] != nil
            || exif?[kCGImagePropertyExifLensModel] != nil
            || props[kCGImagePropertyMakerAppleDictionary] != nil {
            found.append("camera details")
        }
        if exif?[kCGImagePropertyExifDateTimeOriginal] != nil { found.append("capture date") }
        return found
    }

    /// Re-attach `original`'s identifying metadata onto re-encoded bytes (the
    /// "Keep Metadata" path for an image that was also resized). Orientation is
    /// deliberately NOT copied: the scale pass drew the pixels upright, and a
    /// stale rotation flag would display the photo sideways.
    static func copyingMetadata(from original: Data, onto encoded: Data) -> Data? {
        guard let originalSource = CGImageSourceCreateWithData(original as CFData, nil),
              let props = CGImageSourceCopyPropertiesAtIndex(originalSource, 0, nil) as? [CFString: Any],
              let source = CGImageSourceCreateWithData(encoded as CFData, nil),
              let type = CGImageSourceGetType(source) else { return nil }
        var carried: [CFString: Any] = [:]
        for key in [kCGImagePropertyGPSDictionary, kCGImagePropertyExifDictionary,
                    kCGImagePropertyIPTCDictionary, kCGImagePropertyMakerAppleDictionary] {
            if let dict = props[key] { carried[key] = dict }
        }
        if var tiff = props[kCGImagePropertyTIFFDictionary] as? [CFString: Any] {
            tiff[kCGImagePropertyTIFFOrientation] = nil   // pixels are upright now
            carried[kCGImagePropertyTIFFDictionary] = tiff
        }
        guard !carried.isEmpty else { return encoded }
        let out = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(out as CFMutableData, type, 1, nil) else {
            return nil
        }
        CGImageDestinationAddImageFromSource(dest, source, 0, carried as CFDictionary)
        guard CGImageDestinationFinalize(dest) else { return nil }
        return out as Data
    }

    /// Copy `data` with identifying metadata removed: EXIF (capture details,
    /// serial numbers), GPS, TIFF (camera make/model, software), IPTC, and
    /// Apple maker notes. Container-level copy, not a pixel re-encode — JPEG
    /// bytes pass through untouched, so there is no generation loss. The EXIF
    /// orientation flag is re-applied top-level or a rotated phone photo would
    /// display sideways. Returns nil when the data isn't an ImageIO-readable
    /// image — the caller ships the original.
    static func strippedOfMetadata(data: Data) -> Data? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let type = CGImageSourceGetType(source) else { return nil }
        let count = CGImageSourceGetCount(source)
        guard count > 0 else { return nil }
        let out = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(out as CFMutableData, type, count, nil) else {
            return nil
        }
        for index in 0..<count {
            let props = CGImageSourceCopyPropertiesAtIndex(source, index, nil) as? [CFString: Any]
            var overrides: [CFString: Any] = [
                kCGImagePropertyExifDictionary: kCFNull,
                kCGImagePropertyGPSDictionary: kCFNull,
                kCGImagePropertyTIFFDictionary: kCFNull,
                kCGImagePropertyIPTCDictionary: kCFNull,
                kCGImagePropertyExifAuxDictionary: kCFNull,
                kCGImagePropertyMakerAppleDictionary: kCFNull,
            ]
            if let orientation = props?[kCGImagePropertyOrientation] {
                overrides[kCGImagePropertyOrientation] = orientation
            }
            CGImageDestinationAddImageFromSource(dest, source, index, overrides as CFDictionary)
        }
        guard CGImageDestinationFinalize(dest) else { return nil }
        return out as Data
    }

    private final class Box: NSObject {
        let image: PMInlineImage
        init(_ image: PMInlineImage) { self.image = image }
    }

    private static let sendScaleCache: NSCache<NSString, Box> = {
        let cache = NSCache<NSString, Box>()
        cache.countLimit = 32
        return cache
    }()

    /// Re-encode `data` down to `displayWidth` (retina-doubled) for sending.
    /// Returns nil — meaning "send the original" — when the image can't be
    /// decoded, is already small enough, or re-encodes no smaller.
    static func scaledForSend(data: Data, mimeType: String, displayWidth: CGFloat) -> (data: Data, mimeType: String)? {
        guard let rep = NSBitmapImageRep(data: data) else { return nil }
        let naturalWidth = CGFloat(rep.pixelsWide)
        guard let targetWidth = encodeWidth(forDisplayWidth: displayWidth, naturalWidth: naturalWidth),
              rep.pixelsHigh > 0 else { return nil }

        let scale = targetWidth / naturalWidth
        let targetHeight = max((CGFloat(rep.pixelsHigh) * scale).rounded(), 1)
        let size = NSSize(width: targetWidth, height: targetHeight)

        guard let out = NSBitmapImageRep(bitmapDataPlanes: nil,
                                         pixelsWide: Int(size.width), pixelsHigh: Int(size.height),
                                         bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
                                         isPlanar: false, colorSpaceName: .deviceRGB,
                                         bytesPerRow: 0, bitsPerPixel: 0) else { return nil }
        out.size = size

        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }
        guard let ctx = NSGraphicsContext(bitmapImageRep: out) else { return nil }
        NSGraphicsContext.current = ctx
        ctx.imageInterpolation = .high
        rep.draw(in: NSRect(origin: .zero, size: size))
        ctx.flushGraphics()

        // JPEG for opaque photos, PNG when the source had alpha to protect —
        // re-encoding a transparent logo as JPEG would paint the matte black.
        let keepsAlpha = mimeType == "image/png" || mimeType == "image/gif" || rep.hasAlpha
        let (encoded, mime): (Data?, String) = keepsAlpha
            ? (out.representation(using: .png, properties: [:]), "image/png")
            : (out.representation(using: .jpeg, properties: [.compressionFactor: 0.82]), "image/jpeg")

        guard let encoded, encoded.count < data.count else { return nil }
        return (encoded, mime)
    }
}
