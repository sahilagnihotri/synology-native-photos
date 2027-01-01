import Testing
import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers
@testable import MySynologyPhotos

/// Exercises the pure crop/rotate geometry and the real-pixel renderer that
/// backs the non-destructive editor. The math tests need no image at all; the
/// renderer tests build a tiny synthetic `CGImage` and assert on output
/// dimensions (the one property that pins "rotate swaps W/H", "crop shrinks to
/// the selected fraction", and the two composed).
struct CropRotateTransformTests {

    // MARK: - Pure math

    @Test func normalizedStepsWrapInBothDirections() {
        #expect(CropRotateMath.normalizedSteps(0) == 0)
        #expect(CropRotateMath.normalizedSteps(4) == 0)
        #expect(CropRotateMath.normalizedSteps(5) == 1)
        #expect(CropRotateMath.normalizedSteps(-1) == 3)
        #expect(CropRotateMath.normalizedSteps(-4) == 0)
    }

    @Test func rotatedPixelSizeSwapsOnOddTurns() {
        let size = CGSize(width: 100, height: 60)
        #expect(CropRotateMath.rotatedPixelSize(size, steps: 0) == CGSize(width: 100, height: 60))
        #expect(CropRotateMath.rotatedPixelSize(size, steps: 1) == CGSize(width: 60, height: 100))
        #expect(CropRotateMath.rotatedPixelSize(size, steps: 2) == CGSize(width: 100, height: 60))
        #expect(CropRotateMath.rotatedPixelSize(size, steps: 3) == CGSize(width: 60, height: 100))
    }

    @Test func fullCropResolvesToTheWholeImage() {
        let rect = CropRotateMath.pixelCropRect(normalized: CropRotateMath.fullCrop, in: CGSize(width: 100, height: 60))
        #expect(rect == CGRect(x: 0, y: 0, width: 100, height: 60))
    }

    @Test func normalizedCropResolvesToPixelRect() {
        // Right half of a 100x60 image → x:50 w:50, full height.
        let rect = CropRotateMath.pixelCropRect(
            normalized: CGRect(x: 0.5, y: 0, width: 0.5, height: 1),
            in: CGSize(width: 100, height: 60))
        #expect(rect == CGRect(x: 50, y: 0, width: 50, height: 60))
    }

    @Test func cropRectClampsInBoundsAndNeverEmpty() {
        // A degenerate, out-of-range normalized rect must still resolve to a
        // >= 1px rect fully inside the image, never empty or out of bounds.
        let rect = CropRotateMath.pixelCropRect(
            normalized: CGRect(x: -1, y: -1, width: 0, height: 0),
            in: CGSize(width: 100, height: 60))
        #expect(rect.width >= 1)
        #expect(rect.height >= 1)
        #expect(rect.minX >= 0)
        #expect(rect.minY >= 0)
        #expect(rect.maxX <= 100)
        #expect(rect.maxY <= 60)
    }

    @Test func outputPixelSizeComposesRotateThenCrop() {
        // 100x60 rotated once → 60x100, cropped to the top half → 60x50.
        let out = CropRotateMath.outputPixelSize(
            inputSize: CGSize(width: 100, height: 60),
            steps: 1,
            normalizedCrop: CGRect(x: 0, y: 0, width: 1, height: 0.5))
        #expect(out == CGSize(width: 60, height: 50))
    }

    // MARK: - Real-pixel renderer

    private func makeImage(width: Int, height: Int) -> CGImage {
        let ctx = CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        ctx.setFillColor(CGColor(red: 1, green: 0, blue: 0, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        return ctx.makeImage()!
    }

    @Test func rotateOnceSwapsRenderedDimensions() {
        let out = PhotoTransformRenderer.rotate(makeImage(width: 100, height: 60), steps: 1)!
        #expect(out.width == 60)
        #expect(out.height == 100)
    }

    @Test func cropLeftHalfWithoutRotation() {
        let out = PhotoTransformRenderer.rotatedAndCropped(
            makeImage(width: 100, height: 60), steps: 0,
            normalizedCrop: CGRect(x: 0, y: 0, width: 0.5, height: 1))!
        #expect(out.width == 50)
        #expect(out.height == 60)
    }

    @Test func rotateThenCropCompose() {
        // 100x60 rotated once → 60x100; crop top half of that → 60x50.
        let out = PhotoTransformRenderer.rotatedAndCropped(
            makeImage(width: 100, height: 60), steps: 1,
            normalizedCrop: CGRect(x: 0, y: 0, width: 1, height: 0.5))!
        #expect(out.width == 60)
        #expect(out.height == 50)
    }

    @Test func renderJPEGProducesDecodableBytesAtExpectedSize() {
        let data = PhotoTransformRenderer.renderJPEG(
            from: PhotoEditSource(image: makeImage(width: 100, height: 60), details: .none),
            steps: 1, normalizedCrop: CropRotateMath.fullCrop)!
        #expect(!data.isEmpty)
        let decoded = ImageDownsample.downsample(data: data, maxPixel: 4096)!
        #expect(decoded.width == 60)
        #expect(decoded.height == 100)
    }

    // MARK: - Colour and metadata of the saved copy (R4-9)

    /// A solid image in `space`, with its components given in that space.
    private func makeImage(
        in space: CGColorSpace, components: [CGFloat], alpha: CGImageAlphaInfo, bits: Int = 8,
        extra: UInt32 = 0
    ) -> CGImage {
        let ctx = CGContext(
            data: nil, width: 40, height: 20, bitsPerComponent: bits, bytesPerRow: 0,
            space: space, bitmapInfo: alpha.rawValue | extra)!
        ctx.setFillColor(CGColor(colorSpace: space, components: components)!)
        ctx.fill(CGRect(x: 0, y: 0, width: 40, height: 20))
        return ctx.makeImage()!
    }

    private func save(_ image: CGImage, details: PhotoDetails = .none, steps: Int, crop: CGRect = CropRotateMath.fullCrop)
        throws -> (data: Data, source: CGImageSource, props: [CFString: Any]) {
        let data = try #require(PhotoTransformRenderer.renderJPEG(
            from: PhotoEditSource(image: image, details: details), steps: steps, normalizedCrop: crop))
        let source = try #require(CGImageSourceCreateWithData(data as CFData, nil))
        return (data, source, try #require(CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]))
    }

    /// Counts JPEG start markers: an embedded thumbnail is a second JPEG inside
    /// the file. ImageIO cannot tell, it returns the full image as a thumbnail.
    private func jpegCount(_ data: Data) -> Int {
        var count = 0
        var from = data.startIndex
        while let hit = data.range(of: Data([0xFF, 0xD8, 0xFF]), in: from..<data.endIndex) {
            count += 1
            from = hit.upperBound
        }
        return count
    }

    /// The centre pixel of the first image of `source`, converted to sRGB.
    private func centre(_ source: CGImageSource) throws -> [UInt8] {
        let image = try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
        var px = [UInt8](repeating: 0, count: 4)
        let ctx = CGContext(
            data: &px, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
            space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: 1, height: 1))
        return Array(px.prefix(3))
    }

    @Test(arguments: [0, 1, 2, 3]) func displayP3StaysDisplayP3(steps: Int) throws {
        let p3 = makeImage(
            in: CGColorSpace(name: CGColorSpace.displayP3)!, components: [0.8, 0.3, 0.2, 1], alpha: .noneSkipLast)
        let out = try save(p3, steps: steps, crop: CGRect(x: 0, y: 0, width: 0.5, height: 1))
        #expect(out.props[kCGImagePropertyProfileName] as? String == "Display P3")
    }

    @Test(arguments: [0, 1]) func grayStaysGray(steps: Int) throws {
        let gray = makeImage(
            in: CGColorSpace(name: CGColorSpace.genericGrayGamma2_2)!, components: [0.5, 1], alpha: .none)
        let out = try save(gray, steps: steps)
        #expect(out.props[kCGImagePropertyColorModel] as? String == kCGImagePropertyColorModelGray as String)
        #expect(abs(Int(try centre(out.source)[0]) - 128) < 8)
    }

    /// A CMYK JPEG shows wrong in many viewers, so it becomes sRGB, also when
    /// the edit is only a crop.
    @Test(arguments: [0, 1]) func cmykIsConvertedToRGB(steps: Int) throws {
        let cmyk = makeImage(
            in: CGColorSpace(name: CGColorSpace.genericCMYK)!, components: [0, 1, 1, 0, 1], alpha: .none)
        let out = try save(cmyk, steps: steps)
        #expect(out.props[kCGImagePropertyColorModel] as? String == kCGImagePropertyColorModelRGB as String)
        let rgb = try centre(out.source)
        #expect(rgb[0] > 180 && rgb[1] < 90 && rgb[2] < 90, "still red, got \(rgb)")
    }

    @Test(arguments: [0, 1]) func extendedRangeBecomesDisplayP3(steps: Int) throws {
        let hdr = makeImage(
            in: CGColorSpace(name: CGColorSpace.extendedLinearDisplayP3)!, components: [0.5, 0.1, 0.1, 1],
            alpha: .premultipliedLast, bits: 16,
            extra: CGBitmapInfo.floatComponents.rawValue | CGBitmapInfo.byteOrder16Little.rawValue)
        let out = try save(hdr, steps: steps)
        #expect(out.props[kCGImagePropertyProfileName] as? String == "Display P3")
    }

    @Test func metadataIsKeptAndCorrectedForTheNewPixels() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("details-\(UUID()).jpg")
        defer { try? FileManager.default.removeItem(at: url) }
        let image = makeImage(
            in: CGColorSpace(name: CGColorSpace.sRGB)!, components: [1, 0, 0, 1], alpha: .noneSkipLast)
        let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.jpeg.identifier as CFString, 1, nil)!
        CGImageDestinationAddImage(dest, image, [
            kCGImagePropertyOrientation: 6,
            kCGImagePropertyExifDictionary: [
                kCGImagePropertyExifDateTimeOriginal: "2019:07:08 09:10:11",
                kCGImagePropertyExifOffsetTimeOriginal: "+02:00",
                kCGImagePropertyExifSubjectArea: [30, 10, 4, 4],
            ] as [CFString: Any],
            kCGImagePropertyTIFFDictionary: [kCGImagePropertyTIFFMake: "Maker", kCGImagePropertyTIFFModel: "Model 1"],
            kCGImagePropertyGPSDictionary: [
                kCGImagePropertyGPSLatitude: 33.5, kCGImagePropertyGPSLatitudeRef: "S",
                kCGImagePropertyGPSLongitude: 10.25, kCGImagePropertyGPSLongitudeRef: "W",
            ] as [CFString: Any],
            kCGImagePropertyIPTCDictionary: [kCGImagePropertyIPTCCaptionAbstract: "A caption"],
            kCGImageDestinationEmbedThumbnail: true,
        ] as CFDictionary)
        #expect(CGImageDestinationFinalize(dest))
        #expect(jpegCount(try Data(contentsOf: url)) == 2, "the fixture has an embedded thumbnail")

        let upright = try #require(ImageDownsample.downsample(fileURL: url, maxPixel: 8192))
        let out = try save(
            upright, details: try #require(PhotoDetails(fileURL: url)), steps: 0,
            crop: CGRect(x: 0, y: 0, width: 1, height: 0.5))

        let exif = out.props[kCGImagePropertyExifDictionary] as? [CFString: Any]
        let tiff = out.props[kCGImagePropertyTIFFDictionary] as? [CFString: Any]
        let gps = out.props[kCGImagePropertyGPSDictionary] as? [CFString: Any]
        let iptc = out.props[kCGImagePropertyIPTCDictionary] as? [CFString: Any]
        #expect(exif?[kCGImagePropertyExifDateTimeOriginal] as? String == "2019:07:08 09:10:11")
        #expect(exif?[kCGImagePropertyExifOffsetTimeOriginal] as? String == "+02:00")
        #expect(tiff?[kCGImagePropertyTIFFMake] as? String == "Maker")
        #expect(tiff?[kCGImagePropertyTIFFModel] as? String == "Model 1")
        #expect(gps?[kCGImagePropertyGPSLatitude] as? Double == 33.5)
        #expect(gps?[kCGImagePropertyGPSLatitudeRef] as? String == "S")
        #expect(gps?[kCGImagePropertyGPSLongitudeRef] as? String == "W")
        #expect(iptc?[kCGImagePropertyIPTCCaptionAbstract] as? String == "A caption")

        #expect(out.props[kCGImagePropertyOrientation] as? Int == 1)
        #expect(tiff?[kCGImagePropertyTIFFOrientation] as? Int == 1)
        #expect(exif?[kCGImagePropertyExifPixelXDimension] as? Int == 20)
        #expect(exif?[kCGImagePropertyExifPixelYDimension] as? Int == 20)
        #expect(exif?[kCGImagePropertyExifSubjectArea] == nil)
        #expect(jpegCount(out.data) == 1, "no embedded thumbnail")
    }
}
