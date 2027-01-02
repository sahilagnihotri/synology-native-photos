import Testing
import Foundation
import AppKit
import UniformTypeIdentifiers
import PhotosCore
@testable import MySynologyPhotos

/// Exercises the pure filename/type derivation and the promise fulfillment
/// behind dragging a photo or video out to Finder.
@MainActor
struct PhotoDragExportTests {
    private func asset(filename: String, mediaKind: MediaKind = .photo) -> Asset {
        Asset(id: 1, unitId: 42, cacheKey: "v1", filename: filename, mediaKind: mediaKind,
              takenAt: nil, addedAt: nil, width: nil, height: nil,
              fileSize: nil, space: .personal, serverVersion: 1)
    }

    // MARK: PhotoDragExport.fileType

    @Test func fileTypeDerivesFromARecognizedExtension() {
        let type = PhotoDragExport.fileType(for: asset(filename: "vacation.jpg"))
        #expect(type == UTType.jpeg.identifier)
    }

    @Test func fileTypeRecognizesHeicAndMov() {
        #expect(PhotoDragExport.fileType(for: asset(filename: "a.heic")) == UTType.heic.identifier)
        #expect(PhotoDragExport.fileType(for: asset(filename: "clip.mov", mediaKind: .video)) == UTType.quickTimeMovie.identifier)
    }

    /// macOS picks a program by the extension, and the name comes from the NAS.
    @Test(arguments: [
        ("x.command", MediaKind.photo, "x.jpg", UTType.jpeg),
        ("x.app", .photo, "x.jpg", .jpeg),
        ("weird.xyzabc", .photo, "weird.jpg", .jpeg),
        ("x.command", .video, "x.mov", .quickTimeMovie),
        ("x.terminal", .unknown, "x.jpg", .jpeg),
    ])
    func aNameThatMacOSWouldRunIsNotDraggedOut(raw: String, kind: MediaKind, name: String, type: UTType) {
        let asset = asset(filename: raw, mediaKind: kind)
        let provider = PhotoExportPromiseDelegate.provider(
            for: asset, space: .personal, client: PhotosCoreClient(core: FakePhotosCore()), originalCache: nil)
        #expect(provider.fileType == type.identifier, "the type belongs to the same name")
        #expect(provider.delegate?.filePromiseProvider(provider, fileNameForType: provider.fileType) == name)
    }

    @Test func fileTypeFallsBackWhenTheAssetsOwnFilenameHasNoExtensionAtAll() {
        // No extension at all: CopyFile.name supplies a
        // mediaKind-based fallback extension (jpg for photo), which IS
        // recognized, so this should resolve to jpeg, not the generic
        // data fallback.
        let type = PhotoDragExport.fileType(for: asset(filename: "noextension"))
        #expect(type == UTType.jpeg.identifier)
    }

    // MARK: PhotoExportPromiseDelegate.filePromiseProvider(fileNameForType:)

    @Test func delegateReportsTheDerivedFilename() {
        let fake = FakePhotosCore()
        let client = PhotosCoreClient(core: fake)
        let a = asset(filename: "sunset.jpg")
        let delegate = PhotoExportPromiseDelegate(asset: a, space: .personal, client: client)
        let provider = NSFilePromiseProvider(fileType: UTType.jpeg.identifier, delegate: delegate)
        let name = delegate.filePromiseProvider(provider, fileNameForType: UTType.jpeg.identifier)
        #expect(name == "sunset.jpg")
    }

    // MARK: PhotoExportPromiseDelegate.writePromiseTo (the actual export)

    /// The core proof this feature exists for: fulfilling the promise
    /// downloads the ORIGINAL (via `downloadOriginal(unitId:)`, keyed on
    /// `unit_id` not `id`) and copies exactly those bytes to the
    /// destination URL Finder supplied, with no NAS mutation anywhere on
    /// the path.
    @Test func writePromiseCopiesTheDownloadedOriginalBytesToTheDestination() async throws {
        let fake = FakePhotosCore()
        let sourceDir = FileManager.default.temporaryDirectory.appendingPathComponent("export-src-\(UUID())")
        try FileManager.default.createDirectory(at: sourceDir, withIntermediateDirectories: true)
        let sourcePath = sourceDir.appendingPathComponent("syno-orig-abc").path
        let originalBytes = Data("this is the original file content".utf8)
        try originalBytes.write(to: URL(fileURLWithPath: sourcePath))
        defer { try? FileManager.default.removeItem(at: sourceDir) }

        fake.downloadResult = .success(sourcePath)
        let client = PhotosCoreClient(core: fake)
        let a = asset(filename: "sunset.jpg")
        let delegate = PhotoExportPromiseDelegate(asset: a, space: .personal, client: client)
        let provider = NSFilePromiseProvider(fileType: UTType.jpeg.identifier, delegate: delegate)

        let destination = FileManager.default.temporaryDirectory.appendingPathComponent("export-dest-\(UUID()).jpg")
        defer { try? FileManager.default.removeItem(at: destination) }

        let error: Error? = try await withCheckedThrowingContinuation { continuation in
            delegate.filePromiseProvider(provider, writePromiseTo: destination) { error in
                continuation.resume(returning: error)
            }
        }
        #expect(error == nil)
        let writtenBytes = try Data(contentsOf: destination)
        #expect(writtenBytes == originalBytes)

        // Confirms the download call itself was keyed correctly: unit_id
        // (42 in this fixture), never the asset's own id (1).
        #expect(fake.lastDownloadRequest?.unitId == 42)
        #expect(fake.downloadOriginalCallCount == 1)
    }

    @Test func writePromiseReportsAFailureWhenTheDownloadItselfFails() async throws {
        let fake = FakePhotosCore()
        fake.downloadResult = .failure(.Network(message: "offline"))
        let client = PhotosCoreClient(core: fake)
        let a = asset(filename: "sunset.jpg")
        var failures: [String] = []
        let delegate = PhotoExportPromiseDelegate(asset: a, space: .personal, client: client) { name, reason in
            failures.append("\(name): \(reason)")
        }
        let provider = NSFilePromiseProvider(fileType: UTType.jpeg.identifier, delegate: delegate)

        let destination = FileManager.default.temporaryDirectory.appendingPathComponent("export-fail-\(UUID()).jpg")
        defer { try? FileManager.default.removeItem(at: destination) }

        let error: Error? = try await withCheckedThrowingContinuation { continuation in
            delegate.filePromiseProvider(provider, writePromiseTo: destination) { error in
                continuation.resume(returning: error)
            }
        }
        #expect(error != nil)
        // Nothing must have been written to the destination on failure.
        #expect(!FileManager.default.fileExists(atPath: destination.path))
        for _ in 0..<200 where failures.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
        #expect(failures == ["\(destination.lastPathComponent): \(CoreError.Network(message: "offline").userMessage)"])
    }

    /// A source file, an empty drop folder and a cache, all in one temporary folder.
    private func workspace() throws -> (root: URL, source: URL, drop: URL, cache: OriginalImageCache) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("export-\(UUID())", isDirectory: true)
        let drop = root.appendingPathComponent("drop", isDirectory: true)
        try FileManager.default.createDirectory(at: drop, withIntermediateDirectories: true)
        let source = root.appendingPathComponent("syno-orig-abc")
        try Data("original".utf8).write(to: source)
        let cache = OriginalImageCache(
            cacheDir: root.appendingPathComponent("cache", isDirectory: true),
            ramLimitBytes: 1_000_000, diskLimitBytes: 1_000_000)
        return (root, source, drop, cache)
    }

    private func write(_ delegate: PhotoExportPromiseDelegate, to url: URL) async -> Error? {
        let provider = NSFilePromiseProvider(fileType: UTType.jpeg.identifier, delegate: delegate)
        return await withCheckedContinuation { continuation in
            delegate.filePromiseProvider(provider, writePromiseTo: url) { continuation.resume(returning: $0) }
        }
    }

    @Test func aFileAtTheDestinationIsNeverReplaced() async throws {
        let (root, source, drop, cache) = try workspace()
        defer { try? FileManager.default.removeItem(at: root) }
        let fake = FakePhotosCore()
        fake.downloadResult = .success(source.path)
        let theirs = drop.appendingPathComponent("sunset.jpg")
        try Data("a file of the user".utf8).write(to: theirs)
        let delegate = PhotoExportPromiseDelegate(
            asset: asset(filename: "sunset.jpg"), space: .personal, client: PhotosCoreClient(core: fake), originalCache: cache)

        #expect(await write(delegate, to: theirs) == nil)
        #expect(try Data(contentsOf: theirs) == Data("a file of the user".utf8))
        #expect(try Data(contentsOf: drop.appendingPathComponent("sunset (2).jpg")) == Data("original".utf8))
        // No partial file stays behind.
        #expect(try FileManager.default.contentsOfDirectory(atPath: drop.path).count == 2)
    }

    @Test func aCachedOriginalIsCopiedWithoutADownload() async throws {
        let (root, source, drop, cache) = try workspace()
        defer { try? FileManager.default.removeItem(at: root) }
        let fake = FakePhotosCore()
        fake.downloadResult = .failure(.Network(message: "offline"))
        let key = OriginalKey.of(asset(filename: "sunset.jpg"), in: .personal)
        try await cache.ingest(cacheKey: key, preferredFilename: "sunset.jpg", sourcePath: source.path)
        let delegate = PhotoExportPromiseDelegate(
            asset: asset(filename: "sunset.jpg"), space: .personal, client: PhotosCoreClient(core: fake), originalCache: cache)
        let url = drop.appendingPathComponent("sunset.jpg")

        #expect(await write(delegate, to: url) == nil)
        #expect(try Data(contentsOf: url) == Data("original".utf8))
        #expect(fake.downloadOriginalCallCount == 0)
        #expect(await cache.cachedFileURL(cacheKey: key, preferredFilename: "sunset.jpg") != nil, "copied, not moved")
    }

    /// The same number can be another photo in the other space.
    @Test func anOriginalOfTheOtherSpaceIsNotCopied() async throws {
        let (root, source, drop, cache) = try workspace()
        defer { try? FileManager.default.removeItem(at: root) }
        let fake = FakePhotosCore()
        fake.downloadResult = .failure(.Network(message: "offline"))
        let photo = asset(filename: "sunset.jpg")
        try await cache.ingest(
            cacheKey: OriginalKey.of(photo, in: .personal), preferredFilename: "sunset.jpg", sourcePath: source.path)
        let delegate = PhotoExportPromiseDelegate(
            asset: photo, space: .shared, client: PhotosCoreClient(core: fake), originalCache: cache,
            // The default shows a real alert, which stops all later tests.
            onFailure: { _, _ in })
        let url = drop.appendingPathComponent("sunset.jpg")

        #expect(await write(delegate, to: url) != nil)
        #expect(fake.downloadOriginalCallCount == 1)
        #expect(!FileManager.default.fileExists(atPath: url.path))
    }

    /// The grid lets go of its delegates when the drag ends, which can be
    /// before Finder asks for the file.
    @Test func theProviderKeepsItsDelegateAlive() {
        let provider = PhotoExportPromiseDelegate.provider(
            for: asset(filename: "sunset.jpg"), space: .personal, client: PhotosCoreClient(core: FakePhotosCore()),
            originalCache: nil)
        #expect(provider.delegate != nil)
        #expect(provider.fileType == UTType.jpeg.identifier)
    }

    @Test func manyFailuresAreOneAlertAndLaterOnesAnother() async throws {
        var shown: [String] = []
        let failures = DragExportFailures(delay: .milliseconds(20)) { title, text in shown.append("\(title) \(text)") }
        failures.add("a.jpg", "Offline.")
        failures.add("b.jpg", "Offline.")
        for _ in 0..<200 where shown.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
        #expect(shown == ["2 items could not be copied. Offline."])
        failures.add("c.jpg", "Disk full.")
        for _ in 0..<200 where shown.count < 2 { try await Task.sleep(for: .milliseconds(10)) }
        #expect(shown.last == "\"c.jpg\" could not be copied. Disk full.")
    }

    /// Clearing the cache or signing out during a drag is no failure to report.
    @Test func aDragTheUserCutOffIsNoFailure() {
        #expect(PhotoExportPromiseDelegate.reason(for: CancellationError()) == nil)
        #expect(PhotoExportPromiseDelegate.reason(for: CocoaError(.fileWriteOutOfSpace)) != nil)
    }
}
