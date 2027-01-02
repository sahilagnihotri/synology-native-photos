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
/// crop rectangle is NORMALIZED (each axis in 0...1) with a TOP-LEFT origin,
/// expressed in the ROTATED image's coordinate space (the space the editor's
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
        var pw = ((nMaxX - nMinX) * w).rounded(.toNearestOrAwayFromZero)
        var ph = ((nMaxY - nMinY) * h).rounded(.toNearestOrAwayFromZero)
        pw = max(pw, 1)
        ph = max(ph, 1)
        // Keep the rect inside the image after rounding.
        px = max(min(px, w - pw), 0)
        py = max(min(py, h - ph), 0)
        return CGRect(x: px, y: py, width: pw, height: ph)
    }

    /// Where `rect`, a pixel rect of the image after `steps` quarter-turns, lies
    /// in the image before them. `size` is the size before. Top-left origins.
    static func beforeRotation(_ rect: CGRect, steps: Int, size: CGSize) -> CGRect {
        switch normalizedSteps(steps) {
        case 1: return CGRect(x: rect.minY, y: size.height - rect.maxX, width: rect.height, height: rect.width)
        case 2: return CGRect(
            x: size.width - rect.maxX, y: size.height - rect.maxY, width: rect.width, height: rect.height)
        case 3: return CGRect(x: size.width - rect.maxY, y: rect.minX, width: rect.height, height: rect.width)
        default: return rect
        }
    }

    /// The final OUTPUT pixel size of a rotate-then-crop compose: rotate the
    /// input by `steps`, then apply `normalizedCrop` (in the rotated image's
    /// space). Equal to the pixel crop rect's size.
    static func outputPixelSize(inputSize: CGSize, steps: Int, normalizedCrop: CGRect) -> CGSize {
        let rotated = rotatedPixelSize(inputSize, steps: steps)
        return pixelCropRect(normalized: normalizedCrop, in: rotated).size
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
/// whole quarter-turns, crops it to a normalized rect, and encodes JPEG bytes.
///
/// NON-DESTRUCTIVE: this only ever produces a NEW image/`Data`. It never writes
/// back to any file or mutates its input; the caller uploads the returned bytes
/// as a brand-new asset (see `PhotoEditorModel`/`PhotosCore.save_edited_photo`).
enum PhotoTransformRenderer {
    /// Rotate `image` by `steps` clockwise quarter-turns. A zero (mod 4) turn
    /// returns the input unchanged. The result keeps the input's colour space
    /// where a JPEG can hold it (see `outputColorSpace`).
    static func rotate(_ image: CGImage, steps: Int) -> CGImage? {
        let n = CropRotateMath.normalizedSteps(steps)
        if n == 0 { return image }
        return redraw(image, steps: n, in: outputColorSpace(for: image))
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

    /// Draws `image` turned by `n` (0...3) clockwise quarter-turns into a fresh
    /// 8 bit context in `space`.
    private static func redraw(_ image: CGImage, steps n: Int, in space: CGColorSpace) -> CGImage? {
        let w = image.width
        let h = image.height
        let outW = n % 2 == 0 ? w : h
        let outH = n % 2 == 0 ? h : w
        let alpha: CGImageAlphaInfo = space.model == .monochrome ? .none : .premultipliedLast
        guard let ctx = CGContext(
            data: nil,
            width: outW,
            height: outH,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: space,
            bitmapInfo: alpha.rawValue
        ) else { return nil }
        ctx.interpolationQuality = .high
        // Rotate about the output center, then draw the source centered. The
        // CGContext origin is bottom-left, so a clockwise on-screen turn is a
        // negative angle here.
        ctx.translateBy(x: CGFloat(outW) / 2, y: CGFloat(outH) / 2)
        ctx.rotate(by: -CGFloat(n) * (.pi / 2))
        ctx.draw(image, in: CGRect(x: -CGFloat(w) / 2, y: -CGFloat(h) / 2, width: CGFloat(w), height: CGFloat(h)))
        return ctx.makeImage()
    }

    /// Rotate `image` by `steps` quarter-turns, then crop to `normalizedCrop`
    /// (expressed in the rotated image's space). Cuts first, so that a turn
    /// needs memory only for the part that is kept.
    static func rotatedAndCropped(_ image: CGImage, steps: Int, normalizedCrop: CGRect) -> CGImage? {
        let size = CGSize(width: image.width, height: image.height)
        let cropRect = CropRotateMath.pixelCropRect(
            normalized: normalizedCrop, in: CropRotateMath.rotatedPixelSize(size, steps: steps))
        let part = CropRotateMath.beforeRotation(cropRect, steps: steps, size: size)
        guard let kept = image.cropping(to: part) else { return nil }
        return rotate(kept, steps: steps)
    }

    /// Encode `image` as JPEG bytes with its colour profile and `details`.
    /// Returns nil if the destination could not be created or finalized.
    static func jpegData(
        from image: CGImage, details: PhotoDetails, takenAt: Int64? = nil, quality: CGFloat = 0.9
    ) -> Data? {
        // A crop alone never went through `rotate`, so an unusual colour space
        // is converted here.
        let space = outputColorSpace(for: image)
        guard let image = image.colorSpace == space ? image : redraw(image, steps: 0, in: space) else { return nil }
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
        fileURL: URL, steps: Int, normalizedCrop: CGRect,
        takenAt: Int64? = nil, quality: CGFloat = 0.9, pixelLimit: Int = Self.pixelLimit
    ) throws -> Data {
        // Without the pool the decoded original stays until the thread is done.
        try autoreleasepool {
            guard let size = ImageDownsample.pixelSize(fileURL: fileURL),
                  let details = PhotoDetails(fileURL: fileURL) else { throw RenderError.unreadable }
            guard size.width * size.height <= pixelLimit else { throw RenderError.tooLarge }
            guard let image = ImageDownsample.downsample(fileURL: fileURL, maxPixel: max(size.width, size.height))
            else { throw RenderError.unreadable }
            guard let out = rotatedAndCropped(image, steps: steps, normalizedCrop: normalizedCrop),
                  let jpeg = jpegData(from: out, details: details, takenAt: takenAt, quality: quality)
            else { throw RenderError.notEncoded }
            return jpeg
        }
    }
}
