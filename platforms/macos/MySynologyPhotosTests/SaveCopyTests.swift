import Foundation
import Testing
import PhotosCore
@testable import MySynologyPhotos

/// Files only in a temporary folder of its own.
@MainActor
final class SaveCopyTests {
    private let root = FileManager.default.temporaryDirectory.appendingPathComponent("savecopy-\(UUID().uuidString)")
    private var folder: URL { root.appendingPathComponent("target") }
    private var cache: URL { root.appendingPathComponent("cache") }

    init() throws {
        try FileManager.default.createDirectory(at: root.appendingPathComponent("target"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: root.appendingPathComponent("cache"), withIntermediateDirectories: true)
    }
    deinit { try? FileManager.default.removeItem(at: root) }

    private func files(_ url: URL) -> [String] { ((try? FileManager.default.contentsOfDirectory(atPath: url.path)) ?? []).sorted() }
    private func text(_ name: String) -> String? { try? String(contentsOf: folder.appendingPathComponent(name), encoding: .utf8) }
    private func downloaded(_ asset: Asset) throws -> String { try downloaded(unitId: asset.unitId) }
    /// As the core does it: always the same file for the same photo.
    private func downloaded(unitId: Int64) throws -> String {
        let digits = String(unitId, radix: 16)
        let file = cache.appendingPathComponent("syno-orig-" + String(repeating: "0", count: 16 - digits.count) + digits)
        try "photo \(unitId - 10_000)".write(to: file, atomically: true, encoding: .utf8)
        return file.path
    }

    // MARK: - Names

    @Test(arguments: [
        ("IMG_1.JPG", "IMG_1.jpg"),
        ("../../Library/evil.jpg", "evil.jpg"),
        ("..\\..\\evil.png", "evil.png"),
        ("..", "photo.jpg"),
        ("", "photo.jpg"),
        (".hidden.jpg", "hidden.jpg"),
        ("run.command", "run.jpg"),
        ("a:b?\n.heic", "a_b__.heic"),
        ("no extension", "no extension.jpg"),
        ("layers.PSD", "layers.psd"),
        ("new.jxl", "new.jxl"),
        ("leica.rwl", "leica.rwl"),
    ])
    func aNameFromTheNasIsOnlyAFileNameOfAPhoto(raw: String, expected: String) {
        #expect(CopyFile.name(for: testPhoto(1, raw)) == expected)
    }

    @Test func theVideoOfALivePhotoDoesNotGetTheExtensionOfItsStill() {
        #expect(CopyFile.name(for: testPhoto(1, "IMG_1.HEIC", kind: .video)) == "IMG_1.mov")
        #expect(CopyFile.name(for: testPhoto(1, "IMG_1.HIF", kind: .video)) == "IMG_1.mov")
        #expect(CopyFile.name(for: testPhoto(1, "clip.mp4", kind: .video)) == "clip.mp4")
    }

    @Test func aVeryLongNameStillFits() throws {
        let name = CopyFile.name(for: testPhoto(1, String(repeating: "\u{e5}", count: 300) + ".jpg"))
        #expect(name.utf8.count <= 215)
        #expect(name.hasSuffix(".jpg"))
    }

    // MARK: - Writing

    @Test func anExistingFileIsNeverReplaced() throws {
        try "mine".write(to: folder.appendingPathComponent("a.jpg"), atomically: true, encoding: .utf8)
        let source = URL(fileURLWithPath: try downloaded(testPhoto(1)))
        #expect(try CopyFile.write(source, to: folder, as: "a.jpg").lastPathComponent == "a (2).jpg")
        #expect(try CopyFile.write(source, to: folder, as: "a.jpg").lastPathComponent == "a (3).jpg")
        #expect(text("a.jpg") == "mine")
        #expect(text("a (2).jpg") == "photo 1")
        #expect(files(folder) == ["a (2).jpg", "a (3).jpg", "a.jpg"])
    }

    @Test func aCancelledCopyLeavesNothing() throws {
        let source = URL(fileURLWithPath: try downloaded(testPhoto(1)))
        #expect(throws: CancellationError.self) {
            try CopyFile.write(source, to: folder, as: "a.jpg", isCancelled: { true })
        }
        #expect(files(folder).isEmpty)
    }

    // MARK: - The action

    private func controller(
        account: @escaping () -> Int = { 1 }, folder chosen: URL?? = nil,
        originals: OriginalImageCache? = nil,
        download: ((Space, Int64) async throws -> String)? = nil
    ) -> SaveCopyController {
        let target = chosen ?? folder
        let fake = FakePhotosCore()
        fake.onDownloadOriginal = download ?? { _, unitId in try self.downloaded(unitId: unitId) }
        return SaveCopyController(
            status: ActionStatus(account: account), chooseFolder: { _ in target },
            originals: originals ?? self.originals(), client: PhotosCoreClient(core: fake))
    }
    private func originals(limit: Int = 1_000_000) -> OriginalImageCache {
        OriginalImageCache(cacheDir: cache, ramLimitBytes: 1_000, diskLimitBytes: limit)
    }

    @Test func savesEveryPhotoAndDoesNotPileUpTheDownloads() async {
        var spaces: [Space] = []
        let save = controller(originals: originals(limit: 8)) { space, unitId in
            spaces.append(space)
            return try self.downloaded(unitId: unitId)
        }
        await save.save(in: .shared) { [testPhoto(1, space: .shared), testPhoto(2, space: .shared)] }
        #expect(text("a.jpg") == "photo 1")
        #expect(text("a (2).jpg") == "photo 2")
        #expect(spaces == [.shared, .shared])
        #expect(files(cache).count == 1, "the limit has room for one")
        #expect(save.status.notice == "2 items saved to \"target\"")
        #expect(!save.status.isBusy)
    }

    @Test func noFolderDownloadsNothing() async {
        var downloads = 0
        let save = controller(folder: .some(nil)) { _, unitId in downloads += 1; return try self.downloaded(unitId: unitId) }
        await save.save(in: .personal) { [testPhoto(1)] }
        #expect(downloads == 0)
        #expect(save.status.notice == nil && save.status.errorMessage == nil)
    }

    @Test func aFailureSaysHowManyWereSaved() async {
        let save = controller(download: { _, unitId in
            if unitId == testPhoto(2).unitId { throw CoreError.Network(message: "dropped") }
            return try self.downloaded(unitId: unitId)
        })
        await save.save(in: .personal) { [testPhoto(1), testPhoto(2), testPhoto(3)] }
        #expect(save.status.errorMessage == "1 of 3 items were saved to \"target\". Network problem. dropped")
        #expect(files(folder) == ["a.jpg"])
        #expect(save.status.notice == nil)
    }

    @Test func cancelStopsAtOnceAndTheLateDownloadIsNotSaved() async {
        let gate = Gate(), originals = originals()
        let save = controller(originals: originals) { _, unitId in
            await gate.pass()
            return try self.downloaded(unitId: unitId)
        }
        let run = Task { await save.save(in: .personal) { [testPhoto(1), testPhoto(2)] } }
        await waitUntil { gate.isWaiting && save.status.canCancel }
        #expect(save.status.working == "Saving 1 of 2...")
        save.status.cancel()
        await run.value
        #expect(save.status.notice == "Saving was cancelled.")
        #expect(save.status.finishing == 1)
        gate.open()
        // It went to the cache, under the name of the cache.
        await waitUntil { self.files(self.cache).count == 1 && !self.files(self.cache)[0].hasPrefix("syno") }
        await waitUntil { save.status.finishing == 0 }
        #expect(files(folder).isEmpty)
        #expect(save.status.notice == "Saving was cancelled.")
    }

    @Test func aSignOutEndsItWithoutAWord() async {
        var account = 1, downloads = 0
        let save = controller(account: { account }) { _, unitId in
            downloads += 1
            account = 2
            throw CoreError.Auth(message: "signed out \(unitId)")
        }
        await save.save(in: .personal) { [testPhoto(1), testPhoto(2)] }
        #expect(downloads == 1)
        #expect(save.status.notice == nil && save.status.errorMessage == nil)
    }

    // MARK: - Shared with the viewer

    /// MAC-12: the viewer or a drag to the Finder reads the same original.
    @Test func aCopyTakesNoFileAwayFromAnotherReader() async throws {
        let originals = originals(), photo = testPhoto(1)
        let save = controller(originals: originals)
        let read = try await originals.withOriginal(
            cacheKey: OriginalKey.of(photo, in: .personal), preferredFilename: "a.jpg",
            download: { try self.downloaded(photo) }
        ) { url in
            await save.save(in: .personal) { [photo] }
            return try String(contentsOf: url, encoding: .utf8)
        }
        #expect(read == "photo 1")
        #expect(text("a.jpg") == "photo 1")
    }

    /// The same when both begin at once, and under another name, as the viewer
    /// does for the video of a Live Photo. The core has one file for both.
    @Test func aCopyAndAnotherDownloadOfTheSameFileTakeTurns() async throws {
        let originals = originals(), photo = testPhoto(1), gate = Gate()
        var running = 0, most = 0
        @MainActor func download() async throws -> String {
            running += 1
            most = max(most, running)
            defer { running -= 1 }
            let path = try self.downloaded(photo)
            await gate.pass()
            return path
        }
        let save = controller(originals: originals) { _, _ in try await download() }
        let other = Task {
            try await originals.withOriginal(
                cacheKey: OriginalKey.of(photo, in: .shared), preferredFilename: "a.mov", download: { try await download() }
            ) { try String(contentsOf: $0, encoding: .utf8) }
        }
        await waitUntil { gate.isWaiting }
        let run = Task { await save.save(in: .personal) { [photo] } }
        try await Task.sleep(for: .milliseconds(50))
        gate.open()
        #expect(try await other.value == "photo 1")
        await run.value
        #expect(save.status.errorMessage == nil)
        #expect(text("a.jpg") == "photo 1")
        #expect(most == 1)
    }

    // MARK: - What the viewer has already

    /// Puts an original in the cache as the viewer does, saves the photo, and
    /// returns the number of downloads for that.
    private func downloadsToSave(
        _ photo: Asset, in space: Space = .personal, cached: String, as name: String, cachedFrom: Space = .personal
    ) async throws -> Int {
        let originals = originals(), source = root.appendingPathComponent("source")
        try cached.write(to: source, atomically: true, encoding: .utf8)
        try await originals.ingest(
            cacheKey: OriginalKey.of(photo, in: cachedFrom), preferredFilename: name, sourcePath: source.path)
        var downloads = 0
        let save = controller(originals: originals) { _, unitId in
            downloads += 1
            return try self.downloaded(unitId: unitId)
        }
        await save.save(in: space) { [photo] }
        #expect(save.status.errorMessage == nil)
        #expect(await originals.cachedFileURL(cacheKey: OriginalKey.of(photo, in: cachedFrom), preferredFilename: name) != nil,
                "copied, not moved")
        return downloads
    }

    /// MAC-11.
    @Test func whatTheViewerHasIsNotDownloadedAgain() async throws {
        var photo = testPhoto(1)
        photo.fileSize = 6
        #expect(try await downloadsToSave(photo, cached: "viewed", as: QuickLookFilename.derive(for: photo)) == 0)
        #expect(text("a.jpg") == "viewed")
        // The viewer names the video of a Live Photo otherwise than its still.
        let video = testPhoto(2, "b.heic", kind: .video)
        #expect(try await downloadsToSave(video, cached: "played", as: VideoTempFilename.derive(for: video)) == 0)
        #expect(text("b.mov") == "played")
    }

    @Test func aCachedFileOfTheOtherSpaceIsNotSaved() async throws {
        #expect(try await downloadsToSave(testPhoto(1), cached: "shared", as: "a.jpg", cachedFrom: .shared) == 1)
        #expect(text("a.jpg") == "photo 1")
    }

    @Test func aCutOffCachedFileIsNotSaved() async throws {
        var photo = testPhoto(1)
        photo.fileSize = 7
        #expect(try await downloadsToSave(photo, cached: "pho", as: "a.jpg") == 1)
        #expect(text("a.jpg") == "photo 1")
    }

    @Test func theKeyTellsSpacePhotoAndVersionApart() {
        var other = testPhoto(1)
        other.cacheKey = "v2"
        let keys = [
            OriginalKey.of(testPhoto(1), in: .personal), OriginalKey.of(testPhoto(1), in: .shared),
            OriginalKey.of(testPhoto(2), in: .personal), OriginalKey.of(other, in: .personal),
        ]
        #expect(Set(keys).count == 4)
        #expect(OriginalKey.withoutSpace(keys[0]) == OriginalKey.withoutSpace(keys[1]))
        #expect(OriginalKey.withoutSpace("v1") == "v1")
    }
}
