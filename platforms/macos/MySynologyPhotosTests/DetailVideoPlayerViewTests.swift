import Testing
import Foundation
import AppKit
import AVFoundation
import PhotosCore
@testable import MySynologyPhotos

/// Exercises `VideoPlaybackAssetBuilder.resolve`'s pure URL/header
/// decision, kept free of a live `AVPlayer`/`NSView`/`AVURLAsset` (whose
/// options are write-only, not readable back out) so the auth-handling
/// logic is verifiable without spinning up playback.
struct VideoPlaybackAssetBuilderTests {
    @Test func localFileResolvesToAPlainFileURLWithNoHeaders() {
        let source = VideoPlaybackSource.localFile(path: "/tmp/syno-orig-abc123")
        let resolved = VideoPlaybackAssetBuilder.resolve(source: source, synoToken: "irrelevant-for-local-file")
        #expect(resolved?.url == URL(fileURLWithPath: "/tmp/syno-orig-abc123"))
        #expect(resolved?.url.isFileURL == true)
        #expect(resolved?.options.isEmpty == true)
    }

    @Test func urlSourceAttachesSynoTokenAsHttpHeaderWhenPresent() {
        let source = VideoPlaybackSource.url(url: "https://nas.example.com:5001/webapi/entry.cgi?stream=1")
        let resolved = VideoPlaybackAssetBuilder.resolve(source: source, synoToken: "TOKEN123")
        let headers = resolved?.options[VideoPlaybackAssetBuilder.httpHeaderFieldsOptionKey] as? [String: String]
        #expect(headers?["X-SYNO-TOKEN"] == "TOKEN123")
    }

    @Test func urlSourceOmitsHeaderWhenNoTokenPresent() {
        let source = VideoPlaybackSource.url(url: "https://nas.example.com:5001/webapi/entry.cgi?stream=1")
        let resolved = VideoPlaybackAssetBuilder.resolve(source: source, synoToken: nil)
        #expect(resolved?.options.isEmpty == true)
    }

    @Test func malformedUrlSourceResolvesToNilRatherThanCrashing() {
        let source = VideoPlaybackSource.url(url: "")
        let resolved = VideoPlaybackAssetBuilder.resolve(source: source, synoToken: "TOKEN")
        #expect(resolved == nil)
    }

    @Test func makeAssetFallsBackToADevNullFileURLForAMalformedUrlSource() {
        let source = VideoPlaybackSource.url(url: "")
        let asset = VideoPlaybackAssetBuilder.makeAsset(source: source, synoToken: "TOKEN")
        #expect(asset.url.isFileURL)
    }
}

/// Exercises the video temp-filename derivation, the guarantee that a
/// `.localFile` playback source reaches AVFoundation with an extension it can
/// dispatch a container decoder from, and the failure-message mapping. These
/// are the pure/testable parts of the fix that stops an extensionless
/// download from playing as a silent black frame.
struct VideoPlaybackPreparationTests {
    private func videoAsset(filename: String, containerType: String = "") -> Asset {
        Asset(id: 1, unitId: 1, cacheKey: "k", filename: filename, mediaKind: .video,
              takenAt: nil, addedAt: nil, width: nil, height: nil, fileSize: nil,
              space: .personal, serverVersion: nil,
              rating: 0, description: "", camera: "", aperture: "", exposureTime: "",
              focalLength: "", iso: "", lens: "", duration: "", framerate: "",
              videoCodec: "", containerType: containerType,
              latitude: nil, longitude: nil)
    }

    // MARK: VideoTempFilename recognition

    @Test func recognizesCommonVideoExtensionsCaseInsensitively() {
        #expect(VideoTempFilename.isRecognizedVideoExtension("mov"))
        #expect(VideoTempFilename.isRecognizedVideoExtension("MOV"))
        #expect(VideoTempFilename.isRecognizedVideoExtension("mp4"))
        #expect(!VideoTempFilename.isRecognizedVideoExtension("heic"))
        #expect(!VideoTempFilename.isRecognizedVideoExtension(""))
    }

    @Test func detectsWhetherAPathAlreadyCarriesAVideoExtension() {
        // The core's download temp file is extensionless: needs a copy.
        #expect(!VideoTempFilename.pathHasRecognizedExtension("/tmp/syno-orig-abc123"))
        #expect(VideoTempFilename.pathHasRecognizedExtension("/tmp/clip.mov"))
    }

    // MARK: VideoTempFilename.derive

    @Test func deriveKeepsAVideoFilenamesOwnExtension() {
        #expect(VideoTempFilename.derive(for: videoAsset(filename: "IMG_1870.MOV")) == "IMG_1870.MOV")
    }

    @Test func deriveFallsBackToMovWhenTheFilenameHasNoExtension() {
        #expect(VideoTempFilename.derive(for: videoAsset(filename: "clip")) == "clip.mov")
    }

    @Test func deriveRepairsANonVideoFilenameExtensionUsingContainerType() {
        // A Live Photo whose asset filename is the still's .heic must not be
        // handed to AVURLAsset as ".heic"; the reported container wins.
        #expect(VideoTempFilename.derive(for: videoAsset(filename: "live.heic", containerType: "mp4")) == "live.mp4")
    }

    @Test func deriveFallsBackToMovWhenFilenameExtIsNonVideoAndNoContainerType() {
        #expect(VideoTempFilename.derive(for: videoAsset(filename: "live.heic")) == "live.mov")
    }

    // MARK: preparedSource

    @Test func preparedSourceReExtensionsAnExtensionlessLocalFile() async throws {
        // A real extensionless temp file, exactly the shape the core's
        // download returns; preparedSource must hand back a path AVFoundation
        // can recognize, with the bytes actually present.
        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("syno-orig-\(UUID().uuidString)")
        try Data([0x00, 0x01, 0x02]).write(to: tmp)
        defer { try? FileManager.default.removeItem(at: tmp) }

        let cache = TempFileCache()
        let source = VideoPlaybackSource.localFile(path: tmp.path)
        let prepared = await DetailVideoPlayerView.preparedSource(
            from: source, asset: videoAsset(filename: "IMG_1870.MOV"), cache: cache)

        guard case .localFile(let preparedPath) = prepared else {
            Issue.record("expected a .localFile source back")
            return
        }
        #expect(VideoTempFilename.pathHasRecognizedExtension(preparedPath))
        #expect(FileManager.default.fileExists(atPath: preparedPath))
        await cache.clearAll()
    }

    @Test func preparedSourceLeavesAnAlreadyExtensionedLocalFileUnchanged() async {
        let cache = TempFileCache()
        let source = VideoPlaybackSource.localFile(path: "/tmp/already.mov")
        let prepared = await DetailVideoPlayerView.preparedSource(
            from: source, asset: videoAsset(filename: "already.mov"), cache: cache)
        #expect(prepared == source)
    }

    @Test func preparedSourcePassesAUrlSourceThrough() async {
        let cache = TempFileCache()
        let source = VideoPlaybackSource.url(url: "https://nas.example.com/stream")
        let prepared = await DetailVideoPlayerView.preparedSource(
            from: source, asset: videoAsset(filename: "IMG.MOV"), cache: cache)
        #expect(prepared == source)
    }

    // MARK: failure message

    @Test func messageUsesTheCoreErrorUserMessage() {
        let message = DetailVideoPlayerView.message(for: CoreError.Network(message: "unreachable"))
        #expect(message.contains("Network problem"))
    }

    @Test func messageFallsBackForANonCoreError() {
        struct SomeOtherError: Error {}
        #expect(DetailVideoPlayerView.message(for: SomeOtherError()) == "This video could not be played.")
    }
}

/// Exercises the cache-first video source resolver: a first open downloads
/// once and caches the movie by `cacheKey`; a re-open plays the cached file
/// without touching `videoPlaybackSource` (and thus without re-downloading).
struct VideoCacheResolverTests {
    private func videoAsset() -> Asset {
        Asset(id: 1, unitId: 1, cacheKey: "vk-1", filename: "IMG_1870.MOV", mediaKind: .video,
              takenAt: nil, addedAt: nil, width: nil, height: nil, fileSize: nil,
              space: .personal, serverVersion: nil)
    }

    private func freshCache() -> OriginalImageCache {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("vid-cache-\(UUID().uuidString)", isDirectory: true)
        return OriginalImageCache(cacheDir: dir, ramLimitBytes: 1_000_000, diskLimitBytes: 100_000_000)
    }

    @Test func firstOpenDownloadsAndCachesSecondOpenServesFromDisk() async throws {
        // A real file standing in for the core's downloaded original.
        let src = FileManager.default.temporaryDirectory
            .appendingPathComponent("dl-\(UUID().uuidString)")
        try Data([0x00, 0x11, 0x22, 0x33]).write(to: src)
        defer { try? FileManager.default.removeItem(at: src) }

        let fake = FakePhotosCore()
        fake.videoPlaybackSourceResult = .success(.localFile(path: src.path))
        let client = PhotosCoreClient(core: fake)
        let originalCache = freshCache()
        let tempCache = TempFileCache()
        let asset = videoAsset()

        let first = try await DetailVideoPlayerView.resolvePlayableSource(
            asset: asset, space: .personal, client: client, originalCache: originalCache, cache: tempCache)
        guard case .localFile(let firstPath) = first else {
            Issue.record("expected a .localFile source"); return
        }
        // The played file is the cached copy (video-extensioned), not the raw
        // download temp, and it really exists.
        #expect(firstPath != src.path)
        #expect(VideoTempFilename.pathHasRecognizedExtension(firstPath))
        #expect(FileManager.default.fileExists(atPath: firstPath))
        #expect(fake.videoPlaybackSourceCallCount == 1)

        let second = try await DetailVideoPlayerView.resolvePlayableSource(
            asset: asset, space: .personal, client: client, originalCache: originalCache, cache: tempCache)
        guard case .localFile(let secondPath) = second else {
            Issue.record("expected a .localFile source"); return
        }
        // Re-open serves the same cached file and never re-downloads.
        #expect(secondPath == firstPath)
        #expect(fake.videoPlaybackSourceCallCount == 1)

        await originalCache.clear()
    }

    /// One temporary folder with a downloaded file in it, and a cache beside it.
    private func workspace() throws -> (root: URL, source: URL, cacheDir: URL, cache: OriginalImageCache) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("vid-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let source = root.appendingPathComponent("syno-orig-abc")
        try Data("movie".utf8).write(to: source)
        let cacheDir = root.appendingPathComponent("cache", isDirectory: true)
        return (root, source, cacheDir, OriginalImageCache(
            cacheDir: cacheDir, ramLimitBytes: 1_000_000, diskLimitBytes: 1_000_000))
    }

    @Test @MainActor func aVideoThatArrivesAfterASignOutLeavesNothingBehind() async throws {
        let (root, source, cacheDir, cache) = try workspace()
        defer { try? FileManager.default.removeItem(at: root) }
        let asset = videoAsset()
        let begun = Gate(), gate = Gate()
        let late = Task {
            try await DetailVideoPlayerView.resolvePlayableSource(
                asset: asset, space: .personal, originalCache: cache, cache: TempFileCache()
            ) { begun.open(); await gate.pass(); return .localFile(path: source.path) }
        }
        await begun.pass()
        await cache.clear()
        gate.open()
        await #expect(throws: CancellationError.self) { try await late.value }
        #expect(!FileManager.default.fileExists(atPath: source.path))
        #expect(try FileManager.default.contentsOfDirectory(atPath: cacheDir.path).isEmpty)
    }

    @Test @MainActor func aVideoOpenedTwiceAtOnceIsDownloadedOnce() async throws {
        let (root, source, _, cache) = try workspace()
        defer { try? FileManager.default.removeItem(at: root) }
        let asset = videoAsset()
        let begun = Gate(), gate = Gate()
        var downloads = 0
        let open = {
            try await DetailVideoPlayerView.resolvePlayableSource(
                asset: asset, space: .personal, originalCache: cache, cache: TempFileCache()
            ) { downloads += 1; begun.open(); await gate.pass(); return .localFile(path: source.path) }
        }
        let first = Task { try await open() }
        await begun.pass()
        let second = Task { try await open() }
        // Time for the second to ask as well.
        try await Task.sleep(for: .milliseconds(100))
        gate.open()
        #expect(try await first.value == second.value)
        #expect(downloads == 1)
    }

    /// A file where the cache wants its folder stands in for a full disk.
    @Test @MainActor func aVideoTheCacheCannotStoreStillPlaysAndIsNotDownloadedAgain() async throws {
        let (root, source, cacheDir, _) = try workspace()
        defer { try? FileManager.default.removeItem(at: root) }
        try? FileManager.default.removeItem(at: cacheDir)
        try Data().write(to: cacheDir)
        let cache = OriginalImageCache(cacheDir: cacheDir, ramLimitBytes: 1_000_000, diskLimitBytes: 1_000_000)
        var downloads = 0
        let playable = try await DetailVideoPlayerView.resolvePlayableSource(
            asset: videoAsset(), space: .personal, originalCache: cache, cache: TempFileCache()
        ) { downloads += 1; return .localFile(path: source.path) }
        guard case .localFile(let path) = playable else { Issue.record("expected a file"); return }
        defer { if path != source.path { try? FileManager.default.removeItem(atPath: path) } }
        #expect(VideoTempFilename.pathHasRecognizedExtension(path))
        #expect(try Data(contentsOf: URL(fileURLWithPath: path)) == Data("movie".utf8))
        #expect(downloads == 1)
    }

    @Test @MainActor func aStreamPassesThroughAndAFailureKeepsItsReason() async throws {
        let (root, _, _, cache) = try workspace()
        defer { try? FileManager.default.removeItem(at: root) }
        let stream = VideoPlaybackSource.url(url: "https://nas.example.com/stream")
        #expect(try await DetailVideoPlayerView.resolvePlayableSource(
            asset: videoAsset(), space: .personal, originalCache: cache, cache: TempFileCache()) { stream } == stream)
        var downloads = 0
        await #expect(throws: CoreError.self) {
            try await DetailVideoPlayerView.resolvePlayableSource(
                asset: videoAsset(), space: .personal, originalCache: cache, cache: TempFileCache()
            ) { downloads += 1; throw CoreError.Network(message: "offline") }
        }
        #expect(downloads == 1, "a failed download is not tried twice")
    }
}

/// Exercises the detail image renderer's state machine (the photo branch),
/// independent of a real NAS download or a real image on disk: both the
/// download and the decode step are injected closures, so loading -> loaded
/// and loading -> failed are verifiable directly.
@MainActor
struct DetailImageLoaderTests {
    private func photo() -> Asset {
        Asset(id: 1, unitId: 1, cacheKey: "k", filename: "IMG_1.jpg", mediaKind: .photo,
              takenAt: nil, addedAt: nil, width: nil, height: nil, fileSize: nil,
              space: .personal, serverVersion: nil)
    }

    private struct DownloadFailed: Error {}

    @Test func startsInLoadingBeforeAnyLoad() {
        let loader = DetailImageLoader(
            loadDisplay: { _, _ in NSImage(size: NSSize(width: 1, height: 1)) })
        #expect(loader.state == .loading)
    }

    @Test func movesToLoadedOnAValidImage() async {
        let image = NSImage(size: NSSize(width: 2, height: 2))
        let loader = DetailImageLoader(loadDisplay: { _, _ in image })
        await loader.load(asset: photo(), space: .personal)
        #expect(loader.state == .loaded(image))
    }

    @Test func movesToFailedWhenTheLoadThrows() async {
        let loader = DetailImageLoader(loadDisplay: { _, _ in throw DownloadFailed() })
        await loader.load(asset: photo(), space: .personal)
        #expect(loader.state == .failed("Could not load this photo."))
    }

    @Test func movesToFailedWhenTheFileCannotBeDecoded() async {
        let loader = DetailImageLoader(loadDisplay: { _, _ in nil })
        await loader.load(asset: photo(), space: .personal)
        #expect(loader.state == .failed("This file could not be opened as an image."))
    }

    @Test func showsCachedThumbnailAsPlaceholderWhileLoading() async {
        let thumbnail = NSImage(size: NSSize(width: 8, height: 6))
        let loader = DetailImageLoader(
            loadDisplay: { _, _ in NSImage(size: NSSize(width: 2, height: 2)) },
            placeholderFor: { _ in thumbnail })
        await loader.load(asset: photo(), space: .personal)
        // The placeholder is captured up front so the loading frame can show it.
        #expect(loader.placeholder === thumbnail)
    }

    @Test func loadFullResolutionPopulatesFromCacheOnlyOnce() async {
        let full = NSImage(size: NSSize(width: 9, height: 9))
        var fullCalls = 0
        let loader = DetailImageLoader(
            loadDisplay: { _, _ in NSImage(size: NSSize(width: 2, height: 2)) },
            loadFull: { _, _ in fullCalls += 1; return full })
        await loader.load(asset: photo(), space: .personal)
        await loader.loadFullResolutionIfNeeded(asset: photo(), space: .personal)
        await loader.loadFullResolutionIfNeeded(asset: photo(), space: .personal)
        #expect(loader.fullResolution === full)
        #expect(loader.displayImage === full)
        #expect(fullCalls == 1)
    }

    private func photo(id: Int64) -> Asset {
        Asset(id: id, unitId: id, cacheKey: "k\(id)", filename: "IMG_\(id).jpg", mediaKind: .photo,
              takenAt: nil, addedAt: nil, width: nil, height: nil, fileSize: nil,
              space: .personal, serverVersion: nil)
    }

    /// A load the test can hold open and release by hand.
    @MainActor private final class Gate {
        var continuation: CheckedContinuation<NSImage?, Never>?
        func wait() async -> NSImage? {
            await withCheckedContinuation { continuation = $0 }
        }
        func waitUntilParked() async {
            while continuation == nil { await Task.yield() }
        }
        func release(_ image: NSImage?) {
            continuation?.resume(returning: image)
            continuation = nil
        }
    }

    /// R4-2: a slow load for photo A that lands after photo B has loaded must
    /// not replace B's image.
    @Test func aLateLoadForThePreviousPhotoDoesNotOverwriteTheCurrentOne() async {
        let imageA = NSImage(size: NSSize(width: 1, height: 1))
        let imageB = NSImage(size: NSSize(width: 2, height: 2))
        let gate = Gate()
        let loader = DetailImageLoader(loadDisplay: { asset, _ in
            asset.id == 1 ? await gate.wait() : imageB
        })

        let slowA = Task { await loader.load(asset: photo(id: 1), space: .personal) }
        await gate.waitUntilParked()
        await loader.load(asset: photo(id: 2), space: .personal)
        #expect(loader.state == .loaded(imageB))

        gate.release(imageA)
        await slowA.value
        #expect(loader.state == .loaded(imageB), "the late result for photo 1 must be discarded")
    }

    /// R4-2: same for the full resolution decode started for the previous photo.
    @Test func aLateFullResolutionForThePreviousPhotoIsDiscarded() async {
        let fullA = NSImage(size: NSSize(width: 9, height: 9))
        let gate = Gate()
        let loader = DetailImageLoader(
            loadDisplay: { _, _ in NSImage(size: NSSize(width: 2, height: 2)) },
            loadFull: { asset, _ in asset.id == 1 ? await gate.wait() : nil })

        await loader.load(asset: photo(id: 1), space: .personal)
        let slowFull = Task { await loader.loadFullResolutionIfNeeded(asset: photo(id: 1), space: .personal) }
        await gate.waitUntilParked()
        await loader.load(asset: photo(id: 2), space: .personal)

        gate.release(fullA)
        await slowFull.value
        #expect(loader.fullResolution == nil, "photo 1's full decode must not appear under photo 2")
    }

    @Test func displayMaxPixelIsBoundedAndScaledToTheScreen() {
        // A retina 1440-point screen -> 2880 native px, within bounds.
        #expect(DetailImageLoader.displayMaxPixel(screenMaxDimension: 1440, scale: 2) == 2880)
        // Below the floor clamps up; a huge external display clamps down.
        #expect(DetailImageLoader.displayMaxPixel(screenMaxDimension: 320, scale: 1) == 1024)
        #expect(DetailImageLoader.displayMaxPixel(screenMaxDimension: 6016, scale: 2) == 4096)
        // No screen falls back to a sane default rather than crashing.
        #expect(DetailImageLoader.displayMaxPixel(screenMaxDimension: nil, scale: nil) == 3200)
    }
}

/// R4-4: a video download that finishes after the viewer was closed must not
/// start playback into the dismantled view.
@MainActor
struct DetailVideoCoordinatorTests {
    @Test func aDismantledCoordinatorIgnoresALateCompletion() {
        let coordinator = DetailVideoPlayerView.Coordinator()
        coordinator.lastAssetId = 5
        #expect(coordinator.isShowing(5))
        coordinator.invalidate()
        #expect(!coordinator.isShowing(5), "a late download for asset 5 must no longer pass the guard")
        #expect(coordinator.loadTask == nil)
    }

    @Test func dismantlingTheViewCancelsThePendingLoadAndStopsShowing() {
        let coordinator = DetailVideoPlayerView.Coordinator()
        coordinator.lastAssetId = 5
        let pending = Task<Void, Never> { try? await Task.sleep(nanoseconds: 60_000_000_000) }
        coordinator.loadTask = pending
        let container = VideoPlayerContainerView(frame: .zero)

        DetailVideoPlayerView.dismantleNSView(container, coordinator: coordinator)

        #expect(coordinator.loadTask == nil)
        #expect(pending.isCancelled, "dismantle must cancel the in-flight download")
        #expect(!coordinator.isShowing(5))
    }
}

/// Ten seconds of silence in an MPEG-4 file, which AVFoundation plays like any
/// video when `url` ends in mp4.
func writeSilence(to url: URL, seconds: Double = 10) throws {
    let audio = url.deletingPathExtension().appendingPathExtension("m4a")
    do {
        let file = try AVAudioFile(forWriting: audio, settings: [
            AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: 44100, AVNumberOfChannelsKey: 1,
        ])
        let frames = AVAudioFrameCount(44100 * seconds)
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: frames))
        buffer.frameLength = frames
        try file.write(from: buffer)
    }
    try FileManager.default.moveItem(at: audio, to: url)
}

/// Retry and late results of the video loader.
@MainActor
@Suite(.serialized)
struct DetailVideoRetryTests {
    private struct Failed: Error {}

    private func eventually(_ condition: () -> Bool) async throws {
        for _ in 0..<500 where !condition() { try await Task.sleep(for: .milliseconds(10)) }
        try #require(condition())
    }

    private func silence(seconds: Double = 10) throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("silence-\(UUID()).mp4")
        try writeSilence(to: url, seconds: seconds)
        return url
    }

    @Test func retryClearsTheErrorAndPlaysWhatTheSecondLoadBrings() async throws {
        let url = try silence()
        defer { try? FileManager.default.removeItem(at: url) }
        let view = VideoPlayerContainerView(frame: .zero)
        let coordinator = DetailVideoPlayerView.Coordinator()
        defer { DetailVideoPlayerView.dismantleNSView(view, coordinator: coordinator) }
        let gate = Gate()
        var loads = 0
        coordinator.load(5, in: view) {
            loads += 1
            if loads == 1 { throw Failed() }
            await gate.pass()
            return AVPlayerItem(url: url)
        }
        try await eventually { view.isShowingError }

        view.retryButton.performClick(nil)
        #expect(!view.isShowingError, "the old error goes at once")
        try await eventually { gate.isWaiting }
        #expect(view.playerView.player == nil)
        gate.open()
        try await eventually { view.playerView.player != nil }
        #expect(loads == 2)
        #expect(!view.isShowingError)
    }

    /// The file arrives, and only the player finds that it is not a video.
    @Test func retryWorksAfterAFileThatCannotBePlayed() async throws {
        let broken = FileManager.default.temporaryDirectory.appendingPathComponent("broken-\(UUID()).mov")
        try Data("not a movie".utf8).write(to: broken)
        let url = try silence()
        defer { [broken, url].forEach { try? FileManager.default.removeItem(at: $0) } }
        let view = VideoPlayerContainerView(frame: .zero)
        let coordinator = DetailVideoPlayerView.Coordinator()
        defer { DetailVideoPlayerView.dismantleNSView(view, coordinator: coordinator) }
        let playback = DetailVideoPlayback()
        playback.view = view
        var loads = 0
        coordinator.load(5, in: view) {
            loads += 1
            return AVPlayerItem(url: loads == 1 ? broken : url)
        }
        try await eventually { view.isShowingError }
        #expect(!playback.isReady, "Space closes the viewer then")
        view.retryButton.performClick(nil)
        try await eventually { view.playerView.player?.currentItem?.status == .readyToPlay }
        try await Task.sleep(for: .milliseconds(50))
        #expect(!view.isShowingError)
        #expect(playback.isReady)
    }

    /// Both loads are for the same video, so its id cannot tell them apart.
    @Test(arguments: [true, false]) func aLateResultOfAnOlderLoadChangesNothing(fails: Bool) async throws {
        let url = try silence()
        defer { try? FileManager.default.removeItem(at: url) }
        let view = VideoPlayerContainerView(frame: .zero)
        let coordinator = DetailVideoPlayerView.Coordinator()
        defer { DetailVideoPlayerView.dismantleNSView(view, coordinator: coordinator) }
        let gate = Gate()
        let old = AVPlayerItem(url: url), new = AVPlayerItem(url: url)
        coordinator.load(5, in: view) {
            await gate.pass()
            if fails { throw Failed() }
            return old
        }
        let slow = try #require(coordinator.loadTask)
        try await eventually { gate.isWaiting }
        coordinator.load(5, in: view) { new }
        try await eventually { view.playerView.player != nil }
        gate.open()
        await slow.value
        #expect(view.playerView.player?.currentItem === new)
        #expect(!view.isShowingError)
    }

    @Test func spaceStartsAVideoAgainThatIsAtItsEnd() async throws {
        let url = try silence(seconds: 0.3)
        defer { try? FileManager.default.removeItem(at: url) }
        let view = VideoPlayerContainerView(frame: .zero)
        let coordinator = DetailVideoPlayerView.Coordinator()
        defer { DetailVideoPlayerView.dismantleNSView(view, coordinator: coordinator) }
        let playback = DetailVideoPlayback()
        #expect(!playback.isReady)
        playback.view = view
        coordinator.load(5, in: view) { AVPlayerItem(url: url) }
        try await eventually { view.playerView.player != nil }
        let player = try #require(view.playerView.player)
        try await eventually { player.currentTime().seconds >= 0.3 && player.rate == 0 }
        playback.playOrPause()
        try await eventually { player.currentTime().seconds < 0.25 }
    }
}
