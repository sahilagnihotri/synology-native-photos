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

    // MARK: - Moving and turning the crop

    private func close(_ a: CGRect, _ b: CGRect) -> Bool {
        abs(a.minX - b.minX) + abs(a.minY - b.minY) + abs(a.width - b.width) + abs(a.height - b.height) < 1e-6
    }

    @Test func theCropTurnsWithThePhoto() {
        // The upper left corner of the photo goes to the upper right on a
        // clockwise turn and to the lower left on the other.
        let corner = CGRect(x: 0, y: 0, width: 0.25, height: 0.5)
        #expect(close(CropRotateMath.turned(corner, clockwise: true), CGRect(x: 0.5, y: 0, width: 0.5, height: 0.25)))
        #expect(close(CropRotateMath.turned(corner, clockwise: false), CGRect(x: 0, y: 0.75, width: 0.5, height: 0.25)))
        #expect(CropRotateMath.turned(CropRotateMath.fullCrop, clockwise: true) == CropRotateMath.fullCrop)
    }

    /// The same pixels are kept whichever comes first, the crop or the turn.
    @Test(arguments: [true, false]) func aTurnedCropKeepsTheSamePixels(clockwise: Bool) {
        let size = CGSize(width: 100, height: 60)
        let crop = CGRect(x: 0.1, y: 0.2, width: 0.3, height: 0.5)
        let before = CropRotateMath.pixelCropRect(normalized: crop, in: size)
        let after = CropRotateMath.pixelCropRect(
            normalized: CropRotateMath.turned(crop, clockwise: clockwise), in: CGSize(width: 60, height: 100))
        let expected = clockwise
            ? CGRect(x: 60 - before.maxY, y: before.minX, width: before.height, height: before.width)
            : CGRect(x: before.minY, y: 100 - before.maxX, width: before.height, height: before.width)
        #expect(after == expected)
    }

    @Test func movingTheFrameKeepsItsSizeAndStaysInside() {
        let crop = CGRect(x: 0.2, y: 0.2, width: 0.5, height: 0.4)
        #expect(close(CropRotateMath.moved(crop, edges: .all, dx: 0.1, dy: -0.1),
                      CGRect(x: 0.3, y: 0.1, width: 0.5, height: 0.4)))
        #expect(close(CropRotateMath.moved(crop, edges: .all, dx: 5, dy: 5),
                      CGRect(x: 0.5, y: 0.6, width: 0.5, height: 0.4)))
        #expect(close(CropRotateMath.moved(crop, edges: .all, dx: -5, dy: -5),
                      CGRect(x: 0, y: 0, width: 0.5, height: 0.4)))
    }

    @Test func aCornerMovesOnlyItsOwnEdges() {
        let crop = CGRect(x: 0.2, y: 0.2, width: 0.5, height: 0.5)
        #expect(close(CropRotateMath.moved(crop, edges: [.left, .top], dx: 0.1, dy: 0.2),
                      CGRect(x: 0.3, y: 0.4, width: 0.4, height: 0.3)))
        #expect(close(CropRotateMath.moved(crop, edges: [.right, .bottom], dx: 0.1, dy: -0.2),
                      CGRect(x: 0.2, y: 0.2, width: 0.6, height: 0.3)))
        // Never past the photo, and never past the opposite corner.
        #expect(close(CropRotateMath.moved(crop, edges: [.right, .bottom], dx: 9, dy: 9),
                      CGRect(x: 0.2, y: 0.2, width: 0.8, height: 0.8)))
        let small = CropRotateMath.minimumCrop
        #expect(close(CropRotateMath.moved(crop, edges: [.left, .top], dx: 9, dy: 9),
                      CGRect(x: 0.7 - small, y: 0.7 - small, width: small, height: small)))
        #expect(close(CropRotateMath.moved(crop, edges: [.right, .bottom], dx: -9, dy: -9),
                      CGRect(x: 0.2, y: 0.2, width: small, height: small)))
    }

    /// A corner pulled in and, after half a turn, pushed out again leaves no
    /// edit, whatever the rounding.
    @Test func aFrameMovedBackToTheEdgesIsFullAgain() {
        var crop = CropRotateMath.moved(CropRotateMath.fullCrop, edges: [.right, .bottom], dx: -0.01, dy: -0.01)
        for _ in 0..<2 { crop = CropRotateMath.turned(crop, clockwise: true) }
        crop = CropRotateMath.moved(crop, edges: [.left, .top], dx: -0.01, dy: -0.01)
        #expect(crop == CropRotateMath.fullCrop)
    }

    // MARK: - Crop shapes

    private static let sizes = [
        CGSize(width: 4032, height: 3024), CGSize(width: 3024, height: 4032), CGSize(width: 3001, height: 1999),
        CGSize(width: 1000, height: 1000), CGSize(width: 8192, height: 611), CGSize(width: 611, height: 8192),
    ]

    private func expectShape(
        _ pixels: CGRect, _ aspect: CropAspect, _ size: CGSize, _ comment: Comment
    ) {
        guard case .ratio(let w, let h) = aspect else { return }
        // Each side is a whole number of pixels, at most half a pixel off.
        let error = abs(pixels.width * CGFloat(h) - pixels.height * CGFloat(w))
        #expect(error <= CGFloat(w + h) / 2 + 0.01, comment)
        if w == h { #expect(pixels.width == pixels.height, comment) }
        #expect(CGRect(origin: .zero, size: size).contains(pixels), comment)
    }

    @Test func everyShapeIsRightInPixelsForEverySizeAndTouchesTwoSides() throws {
        for size in Self.sizes {
            for aspect in CropAspect.all where aspect != .free {
                let fraction = try #require(aspect.fraction(of: size))
                let crop = CropRotateMath.largest(aspect: fraction, near: CropRotateMath.fullCrop)
                let pixels = CropRotateMath.pixelCropRect(normalized: crop, in: size)
                expectShape(pixels, aspect, size, "\(aspect) of \(size): \(pixels)")
                #expect(pixels.width == size.width || pixels.height == size.height)
                #expect(abs(crop.midX - 0.5) < 1e-6 && abs(crop.midY - 0.5) < 1e-6)
            }
            #expect(CropRotateMath.largest(
                aspect: try #require(CropAspect.original.fraction(of: size)), near: CropRotateMath.fullCrop)
                == CropRotateMath.fullCrop, "the shape of the original is no edit")
        }
        #expect(CropAspect.free.fraction(of: Self.sizes[0]) == nil)
    }

    @Test func aNewShapeStaysNearTheOldFrameAndInside() {
        let corner = CGRect(x: 0.8, y: 0.1, width: 0.2, height: 0.2)
        #expect(close(CropRotateMath.largest(aspect: 0.5, near: corner), CGRect(x: 0.5, y: 0, width: 0.5, height: 1)))
        let middle = CGRect(x: 0.3, y: 0.5, width: 0.2, height: 0.2)
        #expect(close(CropRotateMath.largest(aspect: 2, near: middle), CGRect(x: 0, y: 0.35, width: 1, height: 0.5)))
    }

    /// Any drag of any corner, also far outside and across the other corner.
    @Test func aCornerKeepsTheShapeAndTheOppositeCorner() throws {
        let corners: [CropRotateMath.Edges] = [[.left, .top], [.right, .top], [.left, .bottom], [.right, .bottom]]
        for size in Self.sizes {
            for aspect in CropAspect.all where aspect != .free {
                let fraction = try #require(aspect.fraction(of: size))
                let whole = CropRotateMath.largest(aspect: fraction, near: CropRotateMath.fullCrop)
                let start = CropRotateMath.moved(whole, edges: [.right, .bottom], dx: -0.3, dy: -0.3, aspect: fraction)
                for corner in corners {
                    for (dx, dy) in [(0.07, 0.02), (-0.05, 0.03), (0.013, 0), (0, -0.017), (9, 9), (-9, -9), (9, -9)] {
                        let crop = CropRotateMath.moved(start, edges: corner, dx: dx, dy: dy, aspect: fraction)
                        let pixels = CropRotateMath.pixelCropRect(normalized: crop, in: size)
                        expectShape(pixels, aspect, size, "\(aspect) of \(size), \(corner) by \(dx) \(dy): \(pixels)")
                        #expect(crop.width > 0 && crop.height > 0)
                        #expect(abs((corner.contains(.left) ? crop.maxX - start.maxX : crop.minX - start.minX)) < 1e-6)
                        #expect(abs((corner.contains(.top) ? crop.maxY - start.maxY : crop.minY - start.minY)) < 1e-6)
                    }
                }
            }
        }
    }

    @Test func aCornerWithAShapeFollowsThePointerAndStopsAtTheMinimum() {
        let crop = CGRect(x: 0.2, y: 0.2, width: 0.4, height: 0.2)
        #expect(close(CropRotateMath.moved(crop, edges: [.right, .bottom], dx: 0.2, dy: 0.1, aspect: 2),
                      CGRect(x: 0.2, y: 0.2, width: 0.6, height: 0.3)))
        let small = CropRotateMath.minimumCrop
        #expect(close(CropRotateMath.moved(crop, edges: [.left, .top], dx: 9, dy: 9, aspect: 2),
                      CGRect(x: 0.6 - 2 * small, y: 0.4 - small, width: 2 * small, height: small)))
        #expect(close(CropRotateMath.moved(crop, edges: .all, dx: 9, dy: 0, aspect: 2),
                      CGRect(x: 0.6, y: 0.2, width: 0.4, height: 0.2)))
    }

    /// 2344.5 pixels on both sides, with the error that fractions have.
    @Test func aSquareOfHalfAPixelIsStillSquare() {
        let size = CGSize(width: 3000, height: 4000)
        let pixels = CropRotateMath.pixelCropRect(
            normalized: CGRect(x: 0, y: 0, width: 2344.5 / 3000 - 1e-9, height: 2344.5 / 4000 + 1e-9), in: size)
        #expect(pixels.size == CGSize(width: 2345, height: 2345))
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
        let data = PhotoTransformRenderer.jpegData(
            from: PhotoTransformRenderer.rotate(makeImage(width: 100, height: 60), steps: 1)!, details: .none)!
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

    private func save(_ image: CGImage, steps: Int, crop: CGRect = CropRotateMath.fullCrop)
        throws -> (data: Data, source: CGImageSource, props: [CFString: Any]) {
        let part = try #require(PhotoTransformRenderer.rotatedAndCropped(image, steps: steps, normalizedCrop: crop))
        return try read(try #require(PhotoTransformRenderer.jpegData(from: part, details: .none)))
    }

    private func read(_ data: Data) throws -> (data: Data, source: CGImageSource, props: [CFString: Any]) {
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
        px.withUnsafeMutableBytes { buffer in
            let ctx = CGContext(
                data: buffer.baseAddress, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
                space: CGColorSpace(name: CGColorSpace.sRGB)!,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: 1, height: 1))
        }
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

        let out = try read(PhotoTransformRenderer.renderJPEG(
            fileURL: url, steps: 0, normalizedCrop: CGRect(x: 0, y: 0, width: 1, height: 0.5)))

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

    // MARK: - Full size rendering

    /// Every pixel has its own value, so a shift of one pixel or a wrong turn
    /// shows. Compared with the definition of a clockwise turn, pixel by pixel.
    @Test(arguments: [0, 1, 2, 3], [false, true])
    func theKeptPartIsExactlyWhatTheFrameShowed(steps: Int, flipped: Bool) throws {
        let w = 7, h = 5
        var rows = (0..<h).map { y in (0..<w).map { x in UInt8(y * w + x) * 7 } }
        let image = try pixelImage(rows)
        for _ in 0..<steps {
            let old = rows
            rows = (0..<old[0].count).map { x in old.reversed().map { $0[x] } }
        }
        if flipped { rows = rows.map { $0.reversed() } }
        let crop = CGRect(x: 0.2, y: 0.4, width: 0.6, height: 0.3)
        let px = CropRotateMath.pixelCropRect(
            normalized: crop, in: CGSize(width: rows[0].count, height: rows.count))
        let expected = rows[Int(px.minY)..<Int(px.maxY)].map { Array($0[Int(px.minX)..<Int(px.maxX)]) }

        let out = try #require(PhotoTransformRenderer.rotatedAndCropped(
            image, steps: steps, flipped: flipped, normalizedCrop: crop))
        // The picture on screen is the same one before the crop.
        let preview = try #require(PhotoTransformRenderer.rotate(image, steps: steps, flipped: flipped))
        #expect(try pixelRows(preview) == rows)
        #expect(try pixelRows(out) == expected)
    }

    /// A file with each of the eight EXIF orientations, through the whole export
    /// with every turn, flipped or not, and a crop. Twelve blocks of their own
    /// gray, compared at their centres, because JPEG blurs the edges.
    @Test(arguments: 1...8) func theExportedFileIsRightForEveryOrientation(orientation: Int) throws {
        let block = 16, columns = 4, lines = 3
        let stored = (0..<lines).map { y in (0..<columns).map { x in UInt8(20 * (y * columns + x) + 10) } }
        let image = try pixelImage((0..<lines * block).map { y in
            (0..<columns * block).map { x in stored[y / block][x / block] }
        })
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("orientation-\(UUID()).jpg")
        defer { try? FileManager.default.removeItem(at: url) }
        let dest = try #require(CGImageDestinationCreateWithURL(
            url as CFURL, UTType.jpeg.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(dest, image, [
            kCGImagePropertyOrientation: orientation, kCGImageDestinationLossyCompressionQuality: 1,
        ] as CFDictionary)
        #expect(CGImageDestinationFinalize(dest))

        typealias Blocks = [[UInt8]]
        func turn(_ b: Blocks) -> Blocks { (0..<b[0].count).map { x in b.reversed().map { $0[x] } } }
        func mirror(_ b: Blocks) -> Blocks { b.map { $0.reversed() } }
        // What the EXIF standard says each value needs to be upright.
        let upright: Blocks = switch orientation {
        case 2: mirror(stored)
        case 3: turn(turn(stored))
        case 4: stored.reversed()
        case 5: (0..<columns).map { x in stored.map { $0[x] } }
        case 6: turn(stored)
        case 7: turn(turn((0..<columns).map { x in stored.map { $0[x] } }))
        case 8: turn(turn(turn(stored)))
        default: stored
        }
        for steps in 0..<4 {
            for flipped in [false, true] {
                var shown = upright
                for _ in 0..<steps { shown = turn(shown) }
                if flipped { shown = mirror(shown) }
                // Without the left column and the lowest row.
                let (w, h) = (CGFloat(shown[0].count), CGFloat(shown.count))
                let expected = shown.dropLast().map { Array($0.dropFirst()) }
                let out = try read(PhotoTransformRenderer.renderJPEG(
                    fileURL: url, steps: steps, flipped: flipped,
                    normalizedCrop: CGRect(x: 1 / w, y: 0, width: (w - 1) / w, height: (h - 1) / h)))
                #expect((out.props[kCGImagePropertyOrientation] as? Int ?? 1) == 1)
                let pixels = try pixelRows(try #require(CGImageSourceCreateImageAtIndex(out.source, 0, nil)))
                try #require(pixels.count == expected.count * block && pixels[0].count == expected[0].count * block)
                for (y, row) in expected.enumerated() {
                    for (x, value) in row.enumerated() {
                        let actual = pixels[y * block + block / 2][x * block + block / 2]
                        #expect(abs(Int(actual) - Int(value)) <= 6,
                                "block \(x),\(y), \(steps) turns, flipped \(flipped): \(actual), not \(value)")
                    }
                }
            }
        }
    }

    /// A photo that does not fit in memory is refused, never made smaller.
    @Test func aPhotoOverTheMemoryLimitIsRefused() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("large-\(UUID()).png")
        defer { try? FileManager.default.removeItem(at: url) }
        let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil)!
        CGImageDestinationAddImage(dest, makeImage(width: 100, height: 60), nil)
        #expect(CGImageDestinationFinalize(dest))
        func render(limit: Int) throws -> Data {
            try PhotoTransformRenderer.renderJPEG(
                fileURL: url, steps: 1, normalizedCrop: CropRotateMath.fullCrop, pixelLimit: limit)
        }
        #expect(try !render(limit: 6000).isEmpty)
        #expect(throws: PhotoTransformRenderer.RenderError.tooLarge) { try render(limit: 5999) }
    }
}

/// An image with these gray levels, row by row from the top. In RGB, because
/// Core Graphics draws the last three pixels of a turned 8 bit gray image wrong.
func pixelImage(_ rows: [[UInt8]]) throws -> CGImage {
    let bytes: [UInt8] = rows.joined().flatMap { level in [level, level, level, 255] }
    let provider = try #require(CGDataProvider(data: Data(bytes) as CFData))
    return try #require(CGImage(
        width: rows[0].count, height: rows.count, bitsPerComponent: 8, bitsPerPixel: 32,
        bytesPerRow: rows[0].count * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
        bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue), provider: provider,
        decode: nil, shouldInterpolate: false, intent: .defaultIntent))
}

/// The other way round.
func pixelRows(_ image: CGImage) throws -> [[UInt8]] {
    let context = try #require(CGContext(
        data: nil, width: image.width, height: image.height, bitsPerComponent: 8, bytesPerRow: image.width * 4,
        space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
    context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
    let bytes = try #require(context.data).assumingMemoryBound(to: UInt8.self)
    return (0..<image.height).map { y in (0..<image.width).map { x in bytes[(y * image.width + x) * 4] } }
}
