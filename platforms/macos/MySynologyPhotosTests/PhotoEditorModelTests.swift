import Testing
import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers
import PhotosCore
@testable import MySynologyPhotos

/// Exercises the editor view-model's two safety-critical contracts against
/// `FakePhotosCore`: Save renders the edit and calls `saveEditedPhoto` with the
/// rendered bytes under a NEW `<base>-edited-<HHmmss>.jpg` filename, and Cancel
/// (and plain editing) never calls the core at all. The renderer is injected so
/// these assert on exact bytes without depending on real JPEG encoding.
@MainActor
struct PhotoEditorModelTests {
    private func makeImage(width: Int = 8, height: Int = 8) -> CGImage {
        let ctx = CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        return ctx.makeImage()!
    }

    private func makeAsset(filename: String) -> Asset {
        Asset(
            id: 1, unitId: 10, cacheKey: "CK", filename: filename, mediaKind: .photo,
            takenAt: nil, addedAt: nil, width: 100, height: 60, fileSize: nil,
            space: .personal, serverVersion: nil)
    }

    private func makeModel(
        filename: String = "sunset.HEIC",
        render: @escaping (PhotoEditSource, Int, CGRect) -> Data? = { _, _, _ in Data([0x01, 0x02, 0x03]) }
    ) -> (PhotoEditorModel, FakePhotosCore) {
        let fake = FakePhotosCore()
        let model = PhotoEditorModel(
            asset: makeAsset(filename: filename),
            space: .personal,
            client: PhotosCoreClient(core: fake),
            render: render,
            now: { Date(timeIntervalSince1970: 0) })
        return (model, fake)
    }

    @Test func saveUploadsRenderedBytesUnderANewEditedFilename() async {
        let rendered = Data([0xAA, 0xBB, 0xCC, 0xDD])
        let (model, fake) = makeModel(render: { _, _, _ in rendered })
        model.setSource(PhotoEditSource(image: makeImage(), details: .none))
        model.rotateRight()

        var refreshed = false
        await model.save { refreshed = true }

        #expect(fake.saveEditedPhotoCallCount == 1)
        #expect(fake.lastSaveEditedPhotoJpeg == rendered)
        // A NEW filename derived from the original, never the original itself.
        let name = fake.lastSaveEditedPhotoFilename
        #expect(name?.hasPrefix("sunset-edited-") == true)
        #expect(name?.hasSuffix(".jpg") == true)
        #expect(name != "sunset.HEIC")
        #expect(refreshed)
        #expect(model.state == .saved)
    }

    @Test func cancelMakesZeroCoreCalls() {
        let (model, fake) = makeModel()
        model.setSource(PhotoEditSource(image: makeImage(), details: .none))
        model.rotateRight()
        model.rotateLeft()
        model.cancel()
        #expect(fake.saveEditedPhotoCallCount == 0)
    }

    @Test func editingWithoutSavingMakesZeroCoreCalls() {
        // Loading the original and adjusting crop/rotation must never reach the
        // core: only an explicit Save uploads anything.
        let (model, fake) = makeModel()
        model.setSource(PhotoEditSource(image: makeImage(), details: .none))
        model.normalizedCrop = CGRect(x: 0.1, y: 0.1, width: 0.8, height: 0.8)
        model.rotateRight()
        #expect(fake.saveEditedPhotoCallCount == 0)
    }

    @Test func saveWithoutALoadedImageMakesNoCoreCall() async {
        let (model, fake) = makeModel()
        // No setSource → still loading.
        await model.save { }
        #expect(fake.saveEditedPhotoCallCount == 0)
    }

    @Test func saveSurfacesCoreErrorAndDoesNotRefresh() async {
        let (model, fake) = makeModel()
        fake.saveEditedPhotoResult = .failure(.Network(message: "dropped"))
        model.setSource(PhotoEditSource(image: makeImage(), details: .none))
        model.rotateRight()

        var refreshed = false
        await model.save { refreshed = true }

        #expect(fake.saveEditedPhotoCallCount == 1)
        #expect(!refreshed)
        if case .failed = model.state {} else {
            Issue.record("expected .failed state, got \(model.state)")
        }
    }

    /// R4-11: a failed Save while an image is loaded must expose a message the
    /// view can show (the canvas only showed one for a failed LOAD), and
    /// dismissing it returns to the editable state.
    @Test func aFailedSaveExposesAUserVisibleMessageUntilDismissed() async {
        let (model, fake) = makeModel()
        fake.saveEditedPhotoResult = .failure(.Network(message: "dropped"))
        model.setSource(PhotoEditSource(image: makeImage(), details: .none))
        model.rotateRight()
        #expect(model.saveFailureMessage == nil)

        await model.save { }

        #expect(model.saveFailureMessage?.contains("dropped") == true)
        model.dismissSaveFailure()
        #expect(model.saveFailureMessage == nil)
        #expect(model.state == .ready, "the user can retry after dismissing")
    }

    /// 465d445: the alert binding is true exactly while a failed Save is
    /// showing, and writing false acknowledges it.
    @Test func theSaveFailureAlertBindingTracksTheFailureAndDismisses() async {
        let (model, fake) = makeModel()
        fake.saveEditedPhotoResult = .failure(.Network(message: "dropped"))
        model.setSource(PhotoEditSource(image: makeImage(), details: .none))
        model.rotateRight()
        #expect(model.isShowingSaveFailure == false)
        await model.save { }
        #expect(model.isShowingSaveFailure == true)
        model.isShowingSaveFailure = true
        #expect(model.isShowingSaveFailure == true, "writing true must not dismiss")
        model.isShowingSaveFailure = false
        #expect(model.isShowingSaveFailure == false)
        #expect(model.state == .ready)
    }

    /// R4-12: the edited name carries the date as well as the time, so two
    /// edits of the same photo on different days cannot collide.
    @Test func editedFilenameIncludesTheDate() {
        var parts = DateComponents()
        parts.year = 2026; parts.month = 11; parts.day = 26
        parts.hour = 10; parts.minute = 10; parts.second = 10
        let day1 = Calendar.current.date(from: parts)!
        parts.day = 27
        let day2 = Calendar.current.date(from: parts)!
        let a = PhotoEditorModel.editedFilename(originalFilename: "IMG_1.heic", date: day1)
        let b = PhotoEditorModel.editedFilename(originalFilename: "IMG_1.heic", date: day2)
        #expect(a == "IMG_1-edited-20261126-101010.jpg")
        #expect(a != b)
    }

    @Test func hasEditsIsFalseUntilRotatedOrCropped() {
        let (model, _) = makeModel()
        model.setSource(PhotoEditSource(image: makeImage(), details: .none))
        #expect(!model.hasEdits)
        model.rotateRight()
        #expect(model.hasEdits)
        model.resetEdits()
        #expect(!model.hasEdits)
        model.normalizedCrop = CGRect(x: 0, y: 0, width: 0.5, height: 1)
        #expect(model.hasEdits)
    }

    @Test func editedFilenameStructureAndSanitization() {
        let name = PhotoEditorModel.editedFilename(originalFilename: "IMG_1234.JPG", date: Date(timeIntervalSince1970: 0))
        #expect(name.hasPrefix("IMG_1234-edited-"))
        #expect(name.hasSuffix(".jpg"))
        // The stamp between the prefix and ".jpg" is yyyyMMdd-HHmmss: date and
        // time, fifteen characters, digits around one hyphen (R4-12 changed this
        // from a bare six digit time of day).
        let stamp = String(name.dropFirst("IMG_1234-edited-".count).dropLast(".jpg".count))
        #expect(stamp.count == 15)
        let digits = stamp.filter { $0 != "-" }
        #expect(digits.count == 14)
        let allDigits = digits.allSatisfy { $0.isNumber }
        #expect(allDigits)
        // An empty original name falls back to a safe placeholder base.
        let fallback = PhotoEditorModel.editedFilename(originalFilename: "", date: Date(timeIntervalSince1970: 0))
        #expect(fallback.hasPrefix("photo-edited-"))
    }
}

/// The editor must read its source through the shared `OriginalImageCache`, so a
/// second editor open for the same asset never downloads again, and it must
/// never alter the cached original (edits are non destructive).
struct PhotoEditorSourceLoadTests {
    private final class Counter: @unchecked Sendable { var count = 0 }

    private func writePNG() throws -> String {
        let ctx = CGContext(
            data: nil, width: 16, height: 12, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        ctx.setFillColor(CGColor(red: 1, green: 0, blue: 0, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: 16, height: 12))
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("editor-src-\(UUID()).png")
        let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil)!
        CGImageDestinationAddImage(dest, ctx.makeImage()!, nil)
        CGImageDestinationFinalize(dest)
        return url.path
    }

    private func asset(filename: String = "sunset.png", takenAt: Int64? = nil) -> Asset {
        Asset(
            id: 1, unitId: 10, cacheKey: "CK-editor", filename: filename, mediaKind: .photo,
            takenAt: takenAt, addedAt: nil, width: 16, height: 12, fileSize: nil,
            space: .personal, serverVersion: nil)
    }

    @Test func secondEditorOpenForSameAssetDoesNotDownloadAgain() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("editor-cache-\(UUID().uuidString)", isDirectory: true)
        let src = try writePNG()
        defer {
            try? FileManager.default.removeItem(at: dir)
            try? FileManager.default.removeItem(atPath: src)
        }
        let cache = OriginalImageCache(cacheDir: dir, ramLimitBytes: 100_000_000, diskLimitBytes: 100_000_000)
        let downloads = Counter()
        let a = asset()
        let download: () async throws -> String = { downloads.count += 1; return src }

        let first = try await PhotoEditorView.loadSource(asset: a, originalCache: cache, download: download)
        let second = try await PhotoEditorView.loadSource(asset: a, originalCache: cache, download: download)
        // The second open is served from the cache: exactly one download total.
        #expect(downloads.count == 1)

        #expect(first?.image.width == 16 && first?.image.height == 12)
        #expect(second?.image.width == 16)
        // Loading never rewrites or alters the cached original.
        let cachedURL = try #require(await cache.cachedFileURL(cacheKey: a.cacheKey, preferredFilename: "sunset.png"))
        #expect(try Data(contentsOf: cachedURL) == Data(contentsOf: URL(fileURLWithPath: src)))
    }

    /// A 40x20 Display P3 JPEG as a phone writes it: orientation 6, a capture
    /// date, a location and an embedded thumbnail.
    private func writePhoneJPEG() throws -> String {
        let ctx = CGContext(
            data: nil, width: 40, height: 20, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpace(name: CGColorSpace.displayP3)!,
            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
        ctx.setFillColor(CGColor(red: 1, green: 0, blue: 0, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: 40, height: 20))
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("editor-phone-\(UUID()).jpg")
        let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.jpeg.identifier as CFString, 1, nil)!
        CGImageDestinationAddImage(dest, ctx.makeImage()!, [
            kCGImagePropertyOrientation: 6,
            kCGImagePropertyExifDictionary: [kCGImagePropertyExifDateTimeOriginal: "2019:07:08 09:10:11"],
            kCGImagePropertyGPSDictionary: [
                kCGImagePropertyGPSLatitude: 59.5, kCGImagePropertyGPSLatitudeRef: "N",
            ],
            kCGImageDestinationEmbedThumbnail: true,
        ] as CFDictionary)
        #expect(CGImageDestinationFinalize(dest))
        return url.path
    }

    /// R4-9, the whole path: cache, decode, rotate, save. The upload must carry
    /// the original's profile, date and place, at the original's pixel count.
    @MainActor
    @Test func savedCopyKeepsProfileDateAndPlaceOfTheOriginal() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("editor-cache-\(UUID().uuidString)", isDirectory: true)
        let src = try writePhoneJPEG()
        defer {
            try? FileManager.default.removeItem(at: dir)
            try? FileManager.default.removeItem(atPath: src)
        }
        let before = try Data(contentsOf: URL(fileURLWithPath: src))
        let cache = OriginalImageCache(cacheDir: dir, ramLimitBytes: 100_000_000, diskLimitBytes: 100_000_000)
        let a = asset(filename: "phone.jpg")
        let source = try await PhotoEditorView.loadSource(asset: a, originalCache: cache, download: { src })
        // Orientation 6 makes the 40x20 file a 20x40 picture, and it is not upscaled.
        #expect(source?.image.width == 20 && source?.image.height == 40)

        let fake = FakePhotosCore()
        let model = PhotoEditorModel(asset: a, space: .personal, client: PhotosCoreClient(core: fake))
        model.setSource(source)
        model.rotateRight()
        await model.save { }

        let jpeg = try #require(fake.lastSaveEditedPhotoJpeg)
        let out = try #require(CGImageSourceCreateWithData(jpeg as CFData, nil))
        let props = try #require(CGImageSourceCopyPropertiesAtIndex(out, 0, nil) as? [CFString: Any])
        #expect(props[kCGImagePropertyProfileName] as? String == "Display P3")
        #expect(props[kCGImagePropertyPixelWidth] as? Int == 40)
        #expect(props[kCGImagePropertyPixelHeight] as? Int == 20)
        #expect((props[kCGImagePropertyOrientation] as? Int ?? 1) == 1)
        let exif = props[kCGImagePropertyExifDictionary] as? [CFString: Any]
        #expect(exif?[kCGImagePropertyExifDateTimeOriginal] as? String == "2019:07:08 09:10:11")
        let gps = props[kCGImagePropertyGPSDictionary] as? [CFString: Any]
        #expect(gps?[kCGImagePropertyGPSLatitude] as? Double == 59.5)
        #expect(try Data(contentsOf: URL(fileURLWithPath: src)) == before, "the original is only read")
    }

    /// The RAM tier can outlive the file on disk. The metadata must then come
    /// from a fresh download, not go missing.
    @Test func metadataSurvivesWhenOnlyThePixelsAreStillCached() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("editor-cache-\(UUID().uuidString)", isDirectory: true)
        let src = try writePhoneJPEG()
        defer {
            try? FileManager.default.removeItem(at: dir)
            try? FileManager.default.removeItem(atPath: src)
        }
        // One byte of disk budget: the next ingest pushes the first file out.
        let cache = OriginalImageCache(cacheDir: dir, ramLimitBytes: 100_000_000, diskLimitBytes: 1)
        let a = asset(filename: "phone.jpg")
        _ = try await PhotoEditorView.loadSource(asset: a, originalCache: cache, download: { src })
        try await cache.ingest(cacheKey: "other", preferredFilename: "o.jpg", sourcePath: src)
        #expect(await cache.cachedFileURL(cacheKey: a.cacheKey, preferredFilename: "phone.jpg") == nil)

        let again = try await PhotoEditorView.loadSource(asset: a, originalCache: cache, download: { src })
        let exif = again?.details.properties[kCGImagePropertyExifDictionary] as? [CFString: Any]
        #expect(exif?[kCGImagePropertyExifDateTimeOriginal] as? String == "2019:07:08 09:10:11")
    }

    /// A source without a capture date gets the library's date, or the copy
    /// would jump to today.
    @MainActor
    @Test func aSourceWithoutADateGetsTheLibraryDate() async throws {
        let src = try writePNG()
        defer { try? FileManager.default.removeItem(atPath: src) }
        let details = try #require(PhotoDetails(fileURL: URL(fileURLWithPath: src)))
        let image = try #require(ImageDownsample.downsample(fileURL: URL(fileURLWithPath: src), maxPixel: 64))
        let fake = FakePhotosCore()
        let model = PhotoEditorModel(
            asset: asset(takenAt: 1_577_934_245), space: .personal, client: PhotosCoreClient(core: fake))
        model.setSource(PhotoEditSource(image: image, details: details))
        model.rotateRight()
        await model.save { }

        let jpeg = try #require(fake.lastSaveEditedPhotoJpeg)
        let out = try #require(CGImageSourceCreateWithData(jpeg as CFData, nil))
        let props = CGImageSourceCopyPropertiesAtIndex(out, 0, nil) as? [CFString: Any]
        let exif = props?[kCGImagePropertyExifDictionary] as? [CFString: Any]
        #expect(exif?[kCGImagePropertyExifDateTimeOriginal] as? String == "2020:01:02 03:04:05")
    }
}
