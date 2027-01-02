import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// Pure, view-free geometry for the non-destructive photo editor's crop and
/// rotate transform. Kept separate from any NSImage/SwiftUI code so the math
/// (output pixel dimensions for a rotation, a normalized crop resolved to an
/// integer pixel rect, and the two composed) is exhaustively unit-testable
/// without a real image on disk or a running app.
///
/// Conventions: rotation is measured in 90-degree CLOCKWISE quarter-turns; a
/// flip swaps left and right of the picture that is ALREADY turned; a
/// crop rectangle is NORMALIZED (each axis in 0...1) with a TOP-LEFT origin,
/// expressed in the ROTATED and flipped image's coordinate space (the space the editor's
/// crop overlay sits in). The full unit square means "no crop".
enum CropRotateMath {
    /// The whole image (no crop): the full unit square, top-left origin.
    static let fullCrop = CGRect(x: 0, y: 0, width: 1, height: 1)

    /// Reduce an arbitrary (possibly negative or large) count of 90-degree
    /// steps to the canonical 0...3.
    static func normalizedSteps(_ steps: Int) -> Int {
        ((steps % 4) + 4) % 4
    }

    /// The PIXEL size of an image of `size` after `steps` quarter-turns. An odd
    /// number of turns swaps width and height; an even number leaves them.
    static func rotatedPixelSize(_ size: CGSize, steps: Int) -> CGSize {
        normalizedSteps(steps) % 2 == 0
            ? size
            : CGSize(width: size.height, height: size.width)
    }

    /// Resolve a normalized crop rectangle against a pixel `size` into an
    /// INTEGER pixel rect, clamped fully inside the image and never smaller
    /// than 1x1, so a degenerate or out-of-range crop can never produce an
    /// empty or out-of-bounds render rect. The returned origin is top-left,
    /// matching how the crop overlay is expressed in the UI.
    static func pixelCropRect(normalized rect: CGRect, in size: CGSize) -> CGRect {
        let w = max(size.width, 1)
        let h = max(size.height, 1)
        // Clamp the normalized edges into the unit square first.
        let nMinX = min(max(rect.minX, 0), 1)
        let nMinY = min(max(rect.minY, 0), 1)
        let nMaxX = min(max(rect.maxX, 0), 1)
        let nMaxY = min(max(rect.maxY, 0), 1)

        var px = (nMinX * w).rounded(.down)
        var py = (nMinY * h).rounded(.down)
        // The fractions have tiny errors. Without the nudge a square of exactly
        // half a pixel could round up on one side and down on the other.
        var pw = ((nMaxX - nMinX) * w + 1e-4).rounded()
        var ph = ((nMaxY - nMinY) * h + 1e-4).rounded()
        pw = max(pw, 1)
        ph = max(ph, 1)
        // Keep the rect inside the image after rounding.
        px = max(min(px, w - pw), 0)
        py = max(min(py, h - ph), 0)
        return CGRect(x: px, y: py, width: pw, height: ph)
    }

    /// The part of the crop frame that a drag or an arrow key moves. All four
    /// edges move the frame as a whole.
    struct Edges: OptionSet {
        let rawValue: Int
        static let left = Edges(rawValue: 1)
        static let top = Edges(rawValue: 2)
        static let right = Edges(rawValue: 4)
        static let bottom = Edges(rawValue: 8)
        static let all: Edges = [.left, .top, .right, .bottom]
    }

    /// The smallest crop, as a fraction of each side.
    static let minimumCrop: CGFloat = 0.06

    /// Moves `edges` of `crop` by (`dx`, `dy`), inside the photo and never
    /// smaller than `minimumCrop`. With an `aspect` (see `CropAspect.fraction`)
    /// a corner keeps the shape of the frame.
    static func moved(
        _ crop: CGRect, edges: Edges, dx: CGFloat, dy: CGFloat, aspect: CGFloat? = nil
    ) -> CGRect {
        if edges == .all {
            return fromEdges(
                left: min(max(crop.minX + dx, 0), 1 - crop.width), top: min(max(crop.minY + dy, 0), 1 - crop.height),
                size: crop.size)
        }
        if let aspect { return resized(crop, corner: edges, dx: dx, dy: dy, aspect: aspect) }
        var (left, top, right, bottom) = (crop.minX, crop.minY, crop.maxX, crop.maxY)
        if edges.contains(.left) { left = max(min(left + dx, right - minimumCrop), 0) }
        if edges.contains(.right) { right = min(max(right + dx, left + minimumCrop), 1) }
        if edges.contains(.top) { top = max(min(top + dy, bottom - minimumCrop), 0) }
        if edges.contains(.bottom) { bottom = min(max(bottom + dy, top + minimumCrop), 1) }
        return fromEdges(left: left, top: top, size: CGSize(width: right - left, height: bottom - top))
    }

    /// Moves one corner and keeps both the opposite one and the shape.
    private static func resized(
        _ crop: CGRect, corner: Edges, dx: CGFloat, dy: CGFloat, aspect: CGFloat
    ) -> CGRect {
        let (isLeft, isTop) = (corner.contains(.left), corner.contains(.top))
        let most = min(isLeft ? crop.maxX : 1 - crop.minX, (isTop ? crop.maxY : 1 - crop.minY) * aspect)
        let least = max(minimumCrop, minimumCrop * aspect)
        // Halfway between what each direction asks for, so that the corner
        // follows the pointer without a jump.
        let wanted = (crop.width + (isLeft ? -dx : dx) + (crop.height + (isTop ? -dy : dy)) * aspect) / 2
        // `most` last: a very long frame has no room for the minimum on both sides.
        let width = min(max(wanted, least), most)
        let size = CGSize(width: width, height: width / aspect)
        return fromEdges(
            left: isLeft ? crop.maxX - size.width : crop.minX, top: isTop ? crop.maxY - size.height : crop.minY,
            size: size)
    }

    /// The largest frame of the shape `aspect`, as near as it can be to where
    /// `crop` is.
    static func largest(aspect: CGFloat, near crop: CGRect) -> CGRect {
        let size = CGSize(width: min(aspect, 1), height: min(1 / aspect, 1))
        return fromEdges(
            left: min(max(crop.midX - size.width / 2, 0), 1 - size.width),
            top: min(max(crop.midY - size.height / 2, 0), 1 - size.height), size: size)
    }

    /// The same part of the photo after one more quarter-turn.
    static func turned(_ crop: CGRect, clockwise: Bool) -> CGRect {
        fromEdges(
            left: clockwise ? 1 - crop.maxY : crop.minY, top: clockwise ? crop.minX : 1 - crop.maxX,
            size: CGSize(width: crop.height, height: crop.width))
    }

    /// The same part of the photo after left and right swapped.
    static func flipped(_ crop: CGRect) -> CGRect {
        fromEdges(left: 1 - crop.maxX, top: crop.minY, size: crop.size)
    }

    /// Rounding errors would make a frame that is back at the edges of the
    /// photo count as an edit.
    private static func fromEdges(left: CGFloat, top: CGFloat, size: CGSize) -> CGRect {
        func tidy(_ value: CGFloat) -> CGFloat { (value * 1e9).rounded() / 1e9 }
        return CGRect(x: tidy(left), y: tidy(top), width: tidy(size.width), height: tidy(size.height))
    }

    /// The final OUTPUT pixel size of a rotate-then-crop compose: rotate the
    /// input by `steps`, then apply `normalizedCrop` (in the rotated image's
    /// space). Equal to the pixel crop rect's size.
    static func outputPixelSize(inputSize: CGSize, steps: Int, normalizedCrop: CGRect) -> CGSize {
        let rotated = rotatedPixelSize(inputSize, steps: steps)
        return pixelCropRect(normalized: normalizedCrop, in: rotated).size
    }
}

/// The shape the crop frame is held to.
enum CropAspect: Hashable {
    case free, original
    /// Width to height, in pixels.
    case ratio(Int, Int)

    static let all: [CropAspect] = [
        .free, .original, .ratio(1, 1), .ratio(4, 3), .ratio(3, 2), .ratio(16, 9),
        .ratio(3, 4), .ratio(2, 3), .ratio(9, 16),
    ]

    var title: String {
        switch self {
        case .free: return "Free"
        case .original: return "Original"
        case .ratio(1, 1): return "Square"
        case .ratio(let width, let height): return "\(width):\(height)"
        }
    }

    /// The same shape on a photo that made a quarter-turn.
    var turned: CropAspect {
        if case .ratio(let width, let height) = self { return .ratio(height, width) }
        return self
    }

    /// Width to height of the frame as fractions of a photo of `size`, which
    /// is how the crop is kept. Nil when any shape goes.
    func fraction(of size: CGSize) -> CGFloat? {
        switch self {
        case .free: return nil
        case .original: return 1
        case .ratio(let width, let height):
            guard size.width > 0, size.height > 0 else { return nil }
            return CGFloat(width) * size.height / (CGFloat(height) * size.width)
        }
    }
}

/// The descriptive metadata of an original, ready to be written into its edited
/// JPEG copy. Only values that stay true after a crop or a rotation are kept.
/// Maker notes are left out: they can hold the Live Photo identifier, which
/// would tie the copy to the original's video.
///
/// `@unchecked` because ImageIO hands out immutable property list values.
struct PhotoDetails: @unchecked Sendable {
    private(set) var properties: [CFString: Any] = [:]

    /// For a source without any metadata.
    static let none = PhotoDetails()

    private init() {}

    /// Nil when the file is not a readable image, so the caller can tell
    /// "no metadata" from "could not read it".
    init?(fileURL: URL) {
        guard let source = CGImageSourceCreateWithURL(fileURL as CFURL, nil),
              let all = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
        else { return nil }
        for key in [
            kCGImagePropertyExifDictionary, kCGImagePropertyExifAuxDictionary,
            kCGImagePropertyTIFFDictionary, kCGImagePropertyGPSDictionary,
            kCGImagePropertyIPTCDictionary,
        ] {
            properties[key] = all[key]
        }
        for key in [kCGImagePropertyDPIWidth, kCGImagePropertyDPIHeight] {
            properties[key] = all[key]
        }
    }

    /// The properties for a JPEG of `width` x `height` upright pixels.
    /// `takenAt` is used only when the source has no capture date, because
    /// without one the copy would jump to today in the library.
    func jpegProperties(width: Int, height: Int, takenAt: Int64?) -> [CFString: Any] {
        var result = properties
        result[kCGImagePropertyOrientation] = 1

        var tiff = result[kCGImagePropertyTIFFDictionary] as? [CFString: Any] ?? [:]
        tiff[kCGImagePropertyTIFFOrientation] = 1
        // These describe how the source file stored its pixels.
        for key in [
            kCGImagePropertyTIFFCompression, kCGImagePropertyTIFFPhotometricInterpretation,
            kCGImagePropertyTIFFTileWidth, kCGImagePropertyTIFFTileLength,
            kCGImagePropertyTIFFTransferFunction, kCGImagePropertyTIFFWhitePoint,
            kCGImagePropertyTIFFPrimaryChromaticities,
        ] {
            tiff[key] = nil
        }
        result[kCGImagePropertyTIFFDictionary] = tiff

        var exif = result[kCGImagePropertyExifDictionary] as? [CFString: Any] ?? [:]
        exif[kCGImagePropertyExifPixelXDimension] = width
        exif[kCGImagePropertyExifPixelYDimension] = height
        for key in [
            // The subject's position is in the original's coordinates.
            kCGImagePropertyExifSubjectArea, kCGImagePropertyExifSubjectLocation,
            kCGImagePropertyExifColorSpace, kCGImagePropertyExifGamma,
            kCGImagePropertyExifComponentsConfiguration, kCGImagePropertyExifCompressedBitsPerPixel,
            kCGImagePropertyExifMakerNote,
        ] {
            exif[key] = nil
        }
        if exif[kCGImagePropertyExifDateTimeOriginal] == nil, let takenAt {
            exif[kCGImagePropertyExifDateTimeOriginal] = Self.exifDate(takenAt)
        }
        result[kCGImagePropertyExifDictionary] = exif
        return result
    }

    /// The NAS stores the camera's clock as if it were UTC, and EXIF holds that
    /// clock without a time zone.
    private static func exifDate(_ seconds: Int64) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "yyyy:MM:dd HH:mm:ss"
        return formatter.string(from: Date(timeIntervalSince1970: TimeInterval(seconds)))
    }
}

/// Applies a `CropRotateMath` transform to real pixels: rotates a `CGImage` by
/// whole quarter-turns, flips it left to right, crops it to a normalized rect, and encodes JPEG bytes.
///
/// NON-DESTRUCTIVE: this only ever produces a NEW image/`Data`. It never writes
/// back to any file or mutates its input; the caller uploads the returned bytes
/// as a brand-new asset (see `PhotoEditorModel`/`PhotosCore.save_edited_photo`).
enum PhotoTransformRenderer {
    /// Rotate `image` by `steps` clockwise quarter-turns, then swap left and
    /// right if `flipped`. Without either the input comes back unchanged. The result keeps the input's colour space
    /// where a JPEG can hold it (see `outputColorSpace`).
    static func rotate(_ image: CGImage, steps: Int, flipped: Bool = false) -> CGImage? {
        let n = CropRotateMath.normalizedSteps(steps)
        if n == 0, !flipped { return image }
        let size = CropRotateMath.rotatedPixelSize(CGSize(width: image.width, height: image.height), steps: n)
        return redraw(
            image, steps: n, flipped: flipped, keeping: CGRect(origin: .zero, size: size),
            in: outputColorSpace(for: image))
    }

    /// The colour space to draw and save `image` in: its own when it is a plain
    /// RGB or gray one, so the profile survives. CMYK, indexed, Lab and extended
    /// range pixels are converted, to Display P3 when sRGB would cut colours off.
    static func outputColorSpace(for image: CGImage) -> CGColorSpace {
        let srgb = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        guard let space = image.colorSpace else { return srgb }
        let extended = CGColorSpaceUsesExtendedRange(space)
        if space.model == .rgb, space.supportsOutput, !extended { return space }
        // A gray context cannot hold alpha.
        if space.model == .monochrome, space.supportsOutput, !extended, !hasAlpha(image) { return space }
        if space.isWideGamutRGB { return CGColorSpace(name: CGColorSpace.displayP3) ?? srgb }
        return srgb
    }

    private static func hasAlpha(_ image: CGImage) -> Bool {
        switch image.alphaInfo {
        case .none, .noneSkipFirst, .noneSkipLast: return false
        default: return true
        }
    }

    /// Draws `image` turned by `n` (0...3) clockwise quarter-turns, and then
    /// swapped left to right if `flipped`, into a fresh
    /// 8 bit context in `space` that holds only `part`, a pixel rect of the
    /// result with a top-left origin.
    private static func redraw(
        _ image: CGImage, steps n: Int, flipped: Bool = false, keeping part: CGRect, in space: CGColorSpace
    ) -> CGImage? {
        let w = CGFloat(image.width)
        let h = CGFloat(image.height)
        let turned = CropRotateMath.rotatedPixelSize(CGSize(width: w, height: h), steps: n)
        let alpha: CGImageAlphaInfo = space.model == .monochrome ? .none : .premultipliedLast
        guard let ctx = CGContext(
            data: nil,
            width: Int(part.width),
            height: Int(part.height),
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: space,
            bitmapInfo: alpha.rawValue
        ) else { return nil }
        ctx.interpolationQuality = .high
        // Rotate about the center of the turned image, then draw the source
        // centered. The CGContext origin is bottom-left, so a clockwise
        // on-screen turn is a negative angle here.
        ctx.translateBy(x: turned.width / 2 - part.minX, y: turned.height / 2 - (turned.height - part.maxY))
        // What is set last happens to the picture first: the turn, then this.
        if flipped { ctx.scaleBy(x: -1, y: 1) }
        ctx.rotate(by: -CGFloat(n) * (.pi / 2))
        ctx.draw(image, in: CGRect(x: -w / 2, y: -h / 2, width: w, height: h))
        return ctx.makeImage()
    }

    /// Rotate `image` by `steps` quarter-turns, swap left and right if
    /// `flipped`, then crop to `normalizedCrop` (expressed in the space of the
    /// result). A turn or a flip needs memory only for the part that is kept.
    static func rotatedAndCropped(
        _ image: CGImage, steps: Int, flipped: Bool = false, normalizedCrop: CGRect
    ) -> CGImage? {
        let n = CropRotateMath.normalizedSteps(steps)
        let size = CropRotateMath.rotatedPixelSize(CGSize(width: image.width, height: image.height), steps: n)
        let part = CropRotateMath.pixelCropRect(normalized: normalizedCrop, in: size)
        if n == 0, !flipped { return image.cropping(to: part) }
        // Not `cropping` and then a turn: Core Graphics draws the edge of a
        // turned part from the wrong pixels.
        return redraw(image, steps: n, flipped: flipped, keeping: part, in: outputColorSpace(for: image))
    }

    /// Encode `image` as JPEG bytes with its colour profile and `details`.
    /// Returns nil if the destination could not be created or finalized.
    static func jpegData(
        from image: CGImage, details: PhotoDetails, takenAt: Int64? = nil, quality: CGFloat = 0.9
    ) -> Data? {
        // A crop alone never went through `rotate`, so an unusual colour space
        // is converted here.
        let space = outputColorSpace(for: image)
        let whole = CGRect(x: 0, y: 0, width: image.width, height: image.height)
        guard let image = image.colorSpace == space ? image
                : redraw(image, steps: 0, keeping: whole, in: space) else { return nil }
        let data = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(
            data as CFMutableData, UTType.jpeg.identifier as CFString, 1, nil
        ) else { return nil }
        var props = details.jpegProperties(width: image.width, height: image.height, takenAt: takenAt)
        props[kCGImageDestinationLossyCompressionQuality] = quality
        CGImageDestinationAddImage(dest, image, props as CFDictionary)
        guard CGImageDestinationFinalize(dest) else { return nil }
        return data as Data
    }

    enum RenderError: LocalizedError {
        case unreadable, tooLarge, notEncoded

        var errorDescription: String? {
            switch self {
            case .unreadable: return "The original could not be read."
            case .tooLarge: return "This photo is too large to edit on this Mac."
            case .notEncoded: return "Could not render the edited photo."
            }
        }
    }

    /// An edit needs up to two bitmaps of 4 bytes a pixel. They may take half
    /// of the memory.
    static let pixelLimit = Int(ProcessInfo.processInfo.physicalMemory / 16)

    /// Renders the edit from the original file at its full size, as JPEG bytes
    /// with the original's metadata. Never scales down: a photo over
    /// `pixelLimit` is refused instead.
    static func renderJPEG(
        fileURL: URL, steps: Int, flipped: Bool = false, normalizedCrop: CGRect,
        takenAt: Int64? = nil, quality: CGFloat = 0.9, pixelLimit: Int = Self.pixelLimit
    ) throws -> Data {
        // Without the pool the decoded original stays until the thread is done.
        try autoreleasepool {
            guard let size = ImageDownsample.pixelSize(fileURL: fileURL),
                  let details = PhotoDetails(fileURL: fileURL) else { throw RenderError.unreadable }
            guard size.width * size.height <= pixelLimit else { throw RenderError.tooLarge }
            guard let image = ImageDownsample.downsample(fileURL: fileURL, maxPixel: max(size.width, size.height))
            else { throw RenderError.unreadable }
            guard let out = rotatedAndCropped(
                image, steps: steps, flipped: flipped, normalizedCrop: normalizedCrop),
                  let jpeg = jpegData(from: out, details: details, takenAt: takenAt, quality: quality)
            else { throw RenderError.notEncoded }
            return jpeg
        }
    }
}
