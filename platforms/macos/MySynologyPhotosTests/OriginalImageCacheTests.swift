import Testing
import Foundation
import AppKit
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers
import PhotosCore
@testable import MySynologyPhotos

/// Counts how many times the injected "download" closure ran, so a test can
/// assert the network was (or was not) hit. A reference type shared with the
/// closure; only ever mutated on the cache actor's executor while the test
/// awaits, then read after, so there is no concurrent access.
private final class CallCounter: @unchecked Sendable {
    var count = 0
}

struct OriginalImageCacheTests {
    // MARK: - Helpers

    private func freshCacheDir() -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("orig-cache-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    /// Writes a solid-color PNG of the given pixel size and returns its path.
    private func writePNG(width: Int, height: Int) -> String {
        let cs = CGColorSpaceCreateDeviceRGB()
        let ctx = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                            bytesPerRow: 0, space: cs,
                            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        ctx.setFillColor(CGColor(red: 0, green: 0, blue: 1, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        let cg = ctx.makeImage()!
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("orig-\(UUID()).png")
        let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil)!
        CGImageDestinationAddImage(dest, cg, nil)
        CGImageDestinationFinalize(dest)
        return url.path
    }

    /// Writes a raw file of exactly `bytes` bytes and returns its path.
    private func writeBytes(_ bytes: Int) -> String {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("raw-\(UUID()).bin")
        try? Data(count: bytes).write(to: url)
        return url.path
    }

    // MARK: - Disk store / get by cacheKey

    @Test func ingestStoresAndGetsByCacheKey() async throws {
        let dir = freshCacheDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let cache = OriginalImageCache(cacheDir: dir, ramLimitBytes: 1_000_000, diskLimitBytes: 10_000_000)

        let src = writeBytes(1234)
        defer { try? FileManager.default.removeItem(atPath: src) }
        let stored = try await cache.ingest(cacheKey: "ck-1", preferredFilename: "IMG.jpg", sourcePath: src)

        #expect(FileManager.default.fileExists(atPath: stored.path))
        // Source file is untouched by the copy.
        #expect(FileManager.default.fileExists(atPath: src))
        let hit = await cache.cachedFileURL(cacheKey: "ck-1", preferredFilename: "IMG.jpg")
        #expect(hit?.path == stored.path)
        // A different cacheKey does not resolve to this file.
        let miss = await cache.cachedFileURL(cacheKey: "ck-other", preferredFilename: "IMG.jpg")
        #expect(miss == nil)
    }

    @Test func cachedFileURLMissesBeforeAnyIngest() async {
        let dir = freshCacheDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let cache = OriginalImageCache(cacheDir: dir, ramLimitBytes: 1_000, diskLimitBytes: 1_000_000)
        let hit = await cache.cachedFileURL(cacheKey: "nope", preferredFilename: "x.jpg")
        #expect(hit == nil)
    }

    // MARK: - Size-based eviction

    @Test func sizeBasedEvictionRemovesOldestFirst() async throws {
        let dir = freshCacheDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        // Budget fits one 1000-byte file but not two.
        let cache = OriginalImageCache(cacheDir: dir, ramLimitBytes: 1_000, diskLimitBytes: 1_500)

        let a = writeBytes(1000)
        let b = writeBytes(1000)
        defer { try? FileManager.default.removeItem(atPath: a); try? FileManager.default.removeItem(atPath: b) }

        _ = try await cache.ingest(cacheKey: "ck-a", preferredFilename: "a.jpg", sourcePath: a)
        _ = try await cache.ingest(cacheKey: "ck-b", preferredFilename: "b.jpg", sourcePath: b)

        // The older entry was evicted to stay under the byte budget.
        let hitA = await cache.cachedFileURL(cacheKey: "ck-a", preferredFilename: "a.jpg")
        let hitB = await cache.cachedFileURL(cacheKey: "ck-b", preferredFilename: "b.jpg")
        #expect(hitA == nil)
        #expect(hitB != nil)
        let usage = await cache.currentDiskUsage()
        #expect(usage == 1000)
        let count = await cache.diskFileCount()
        #expect(count == 1)
    }

    // MARK: - Downsampled decode

    @Test func displayImageDecodesDownsampledSmallerThanOriginal() async throws {
        let dir = freshCacheDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let cache = OriginalImageCache(cacheDir: dir, ramLimitBytes: 100_000_000, diskLimitBytes: 100_000_000)

        let bigPath = writePNG(width: 2000, height: 1500)
        defer { try? FileManager.default.removeItem(atPath: bigPath) }

        let image = try await cache.displayImage(
            cacheKey: "ck-big", maxPixel: 240, preferredFilename: "big.png",
            download: { bigPath })
        let img = try #require(image)
        // The decoded image is downsampled to the requested max pixel, far
        // smaller than the 2000x1500 original.
        #expect(max(img.size.width, img.size.height) <= 240)
        #expect(max(img.size.width, img.size.height) < 2000)
    }

    // MARK: - Second open served from cache (no re-download)

    @Test func secondDisplayServedFromRamWithoutDownloading() async throws {
        let dir = freshCacheDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let cache = OriginalImageCache(cacheDir: dir, ramLimitBytes: 100_000_000, diskLimitBytes: 100_000_000)

        let path = writePNG(width: 800, height: 600)
        defer { try? FileManager.default.removeItem(atPath: path) }
        let counter = CallCounter()

        let first = try await cache.displayImage(
            cacheKey: "ck-r", maxPixel: 256, preferredFilename: "r.png",
            download: { counter.count += 1; return path })
        #expect(first != nil)
        #expect(counter.count == 1)

        // Remove the on-disk copy so the second open can ONLY be served from
        // the RAM tier: it must still return an image and must not download.
        let name = OriginalDiskName.name(cacheKey: "ck-r", preferredFilename: "r.png")
        try? FileManager.default.removeItem(at: dir.appendingPathComponent(name))

        let second = try await cache.displayImage(
            cacheKey: "ck-r", maxPixel: 256, preferredFilename: "r.png",
            download: { counter.count += 1; return path })
        #expect(second != nil)
        #expect(counter.count == 1)
    }

    @Test func diskHitAcrossInstancesServesWithoutDownloading() async throws {
        let dir = freshCacheDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let path = writePNG(width: 800, height: 600)
        defer { try? FileManager.default.removeItem(atPath: path) }
        let counter = CallCounter()

        // First instance downloads once and writes the original to disk.
        let first = OriginalImageCache(cacheDir: dir, ramLimitBytes: 100_000_000, diskLimitBytes: 100_000_000)
        _ = try await first.displayImage(
            cacheKey: "ck-d", maxPixel: 256, preferredFilename: "d.png",
            download: { counter.count += 1; return path })
        #expect(counter.count == 1)

        // A fresh instance over the same directory (RAM empty, simulating a
        // relaunch) serves the same asset straight off disk, no download.
        let second = OriginalImageCache(cacheDir: dir, ramLimitBytes: 100_000_000, diskLimitBytes: 100_000_000)
        let image = try await second.displayImage(
            cacheKey: "ck-d", maxPixel: 256, preferredFilename: "d.png",
            download: { counter.count += 1; return path })
        #expect(image != nil)
        #expect(counter.count == 1)
    }

    // MARK: - RAM cost bounding

    @Test func ramLimitIsConfigurableAndStillAdmits() async throws {
        let dir = freshCacheDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        // A tiny RAM budget (smaller than a single decoded image) still admits
        // the decode; the cost limit governs eviction, not admission, mirroring
        // ThumbnailCache's own byte-budget behavior.
        let cache = OriginalImageCache(cacheDir: dir, ramLimitBytes: 1024, diskLimitBytes: 100_000_000)
        let path = writePNG(width: 800, height: 600)
        defer { try? FileManager.default.removeItem(atPath: path) }
        let image = try await cache.displayImage(
            cacheKey: "ck-tiny", maxPixel: 256, preferredFilename: "t.png",
            download: { path })
        #expect(image != nil)
    }

    // MARK: - Clear

    @Test func clearDropsDiskAndForcesReDownload() async throws {
        let dir = freshCacheDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let cache = OriginalImageCache(cacheDir: dir, ramLimitBytes: 100_000_000, diskLimitBytes: 100_000_000)

        let path = writePNG(width: 800, height: 600)
        defer { try? FileManager.default.removeItem(atPath: path) }
        let counter = CallCounter()

        _ = try await cache.displayImage(
            cacheKey: "ck-c", maxPixel: 256, preferredFilename: "c.png",
            download: { counter.count += 1; return path })
        #expect(counter.count == 1)
        #expect(await cache.currentDiskUsage() > 0)

        await cache.clear()
        #expect(await cache.currentDiskUsage() == 0)
        #expect(await cache.diskFileCount() == 0)

        // After a clear, both tiers miss, so the next open downloads again.
        _ = try await cache.displayImage(
            cacheKey: "ck-c", maxPixel: 256, preferredFilename: "c.png",
            download: { counter.count += 1; return path })
        #expect(counter.count == 2)
    }

    // MARK: - Memory limit

    /// Opens A, then B, then A again with the files gone from disk, and returns
    /// the number of downloads: 2 when memory still held A, 3 when it did not.
    private func downloadsForABA(ramLimitBytes: Int) async throws -> Int {
        let dir = freshCacheDir()
        let path = writePNG(width: 500, height: 500) // 1 MB decoded
        defer {
            try? FileManager.default.removeItem(at: dir)
            try? FileManager.default.removeItem(atPath: path)
        }
        let cache = OriginalImageCache(cacheDir: dir, ramLimitBytes: ramLimitBytes, diskLimitBytes: 100_000_000)
        let counter = CallCounter()
        for key in ["A", "B", "A"] {
            _ = try await cache.displayImage(
                cacheKey: key, maxPixel: 500, preferredFilename: "x.png",
                download: { counter.count += 1; return path })
            try? FileManager.default.removeItem(
                at: dir.appendingPathComponent(OriginalDiskName.name(cacheKey: key, preferredFilename: "x.png")))
        }
        return counter.count
    }

    @Test func theMemoryLimitIsInForce() async throws {
        #expect(try await downloadsForABA(ramLimitBytes: 1_500_000) == 3, "B pushed A out")
        #expect(try await downloadsForABA(ramLimitBytes: 50_000_000) == 2, "both fit")
    }

    // MARK: - Files in use, shared downloads, sign out

    /// Opens once, for all who wait or will wait.
    private actor Gate {
        private var isOpen = false
        private var waiting: [CheckedContinuation<Void, Never>] = []
        func pass() async {
            if isOpen { return }
            await withCheckedContinuation { waiting.append($0) }
        }
        func open() {
            isOpen = true
            waiting.forEach { $0.resume() }
            waiting = []
        }
    }

    /// R4-13: neither another photo nor a lower limit may take a file from
    /// under the task that reads it. It goes as soon as that task is done.
    @Test func aFileInUseIsNotEvictedUntilItsReaderIsDone() async throws {
        let dir = freshCacheDir()
        let a = writeBytes(1000), b = writeBytes(1000), c = writeBytes(1000)
        defer {
            try? FileManager.default.removeItem(at: dir)
            for p in [a, b, c] { try? FileManager.default.removeItem(atPath: p) }
        }
        let cache = OriginalImageCache(cacheDir: dir, ramLimitBytes: 1_000, diskLimitBytes: 1_500)
        try await cache.withOriginal(cacheKey: "a", preferredFilename: "a.jpg", download: { a }) { url in
            try await cache.ingest(cacheKey: "b", preferredFilename: "b.jpg", sourcePath: b)
            try await cache.ingest(cacheKey: "c", preferredFilename: "c.jpg", sourcePath: c)
            await cache.setDiskLimit(1)
            #expect(try Data(contentsOf: url).count == 1000)
            #expect(await cache.diskFileCount() == 2, "only the one in use and the newest stay")
        }
        #expect(await cache.cachedFileURL(cacheKey: "a", preferredFilename: "a.jpg") == nil)
        #expect(await cache.diskFileCount() == 1)
    }

    @Test func parallelRequestsForOneOriginalShareOneDownload() async throws {
        let dir = freshCacheDir()
        let path = writePNG(width: 80, height: 60)
        defer {
            try? FileManager.default.removeItem(at: dir)
            try? FileManager.default.removeItem(atPath: path)
        }
        let cache = OriginalImageCache(cacheDir: dir, ramLimitBytes: 100_000_000, diskLimitBytes: 100_000_000)
        let counter = CallCounter(), gate = Gate(), begun = Gate()
        @Sendable func open(_ maxPixel: Int) async throws -> NSImage? {
            try await cache.displayImage(
                cacheKey: "one", maxPixel: maxPixel, preferredFilename: "x.png",
                download: {
                    counter.count += 1
                    await begun.open()
                    await gate.pass()
                    return path
                })
        }
        // Two sizes, as the viewer and the editor ask for.
        async let small = open(20)
        await begun.pass()
        async let large = open(40)
        try await Task.sleep(for: .milliseconds(100))
        await gate.open()
        #expect(try await small?.size.width == 20)
        #expect(try await large?.size.width == 40)
        #expect(counter.count == 1)
    }

    /// A failed download is not remembered: the next request tries again.
    @Test func aFailedDownloadCanBeRetried() async throws {
        let dir = freshCacheDir()
        let path = writePNG(width: 80, height: 60)
        defer {
            try? FileManager.default.removeItem(at: dir)
            try? FileManager.default.removeItem(atPath: path)
        }
        let cache = OriginalImageCache(cacheDir: dir, ramLimitBytes: 100_000_000, diskLimitBytes: 100_000_000)
        await #expect(throws: CoreError.self) {
            try await cache.fullImage(
                cacheKey: "k", preferredFilename: "x.png", download: { throw CoreError.Network(message: "offline") })
        }
        #expect(try await cache.fullImage(cacheKey: "k", preferredFilename: "x.png", download: { path }) != nil)
    }

    /// A download that ends after sign out belongs to the previous user. Also,
    /// the next user must not join it.
    @Test func aDownloadThatEndsAfterClearLeavesNothing() async throws {
        let dir = freshCacheDir()
        let old = writePNG(width: 80, height: 60), new = writePNG(width: 40, height: 30)
        defer {
            try? FileManager.default.removeItem(at: dir)
            for p in [old, new] { try? FileManager.default.removeItem(atPath: p) }
        }
        let cache = OriginalImageCache(cacheDir: dir, ramLimitBytes: 100_000_000, diskLimitBytes: 100_000_000)
        let gate = Gate(), begun = Gate()
        let late = Task {
            try await cache.fullImage(
                cacheKey: "k", preferredFilename: "x.png",
                download: { await begun.open(); await gate.pass(); return old })
        }
        await begun.pass()
        await cache.clear()

        let next = Task { try await cache.fullImage(cacheKey: "k", preferredFilename: "x.png", download: { new }) }
        try await Task.sleep(for: .milliseconds(100))
        await gate.open()
        await #expect(throws: CancellationError.self) { try await late.value }
        #expect(try await next.value?.size.width == 40)
        #expect(!FileManager.default.fileExists(atPath: old), "the late download is removed")
        await cache.clear()
        let left = try FileManager.default.contentsOfDirectory(atPath: dir.path)
        #expect(left.isEmpty)
    }

    /// MAC-20: the Clear Cache button, pressed while a photo downloads, neither
    /// ends that load nor starts a second download.
    @MainActor
    @Test func clearCacheLetsADownloadFinish() async throws {
        let dir = freshCacheDir()
        let path = writePNG(width: 80, height: 60), shown = writeBytes(1000)
        let suite = "clear-cache-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer {
            try? FileManager.default.removeItem(at: dir)
            for p in [path, shown] { try? FileManager.default.removeItem(atPath: p) }
            defaults.removePersistentDomain(forName: suite)
        }
        let cache = OriginalImageCache(cacheDir: dir, ramLimitBytes: 100_000_000, diskLimitBytes: 100_000_000)
        try await cache.ingest(cacheKey: "before", preferredFilename: "b.jpg", sourcePath: shown)
        let counter = CallCounter(), gate = Gate(), begun = Gate()
        let load = Task {
            try await cache.fullImage(
                cacheKey: "k", preferredFilename: "x.png",
                download: { counter.count += 1; await begun.open(); await gate.pass(); return path })
        }
        await begun.pass()
        let settings = CacheSettingsModel(store: CacheSettingsStore(defaults: defaults), cache: cache)
        await settings.clearCache()
        #expect(settings.diskFileCount == 0, "what was there before is gone")
        await gate.open()
        #expect(try await load.value?.size.width == 80)
        #expect(counter.count == 1)
    }

    /// The same for a file that is being read, such as a video that opens.
    @Test func clearCacheLeavesAFileInUse() async throws {
        let dir = freshCacheDir()
        let path = writeBytes(1000), other = writeBytes(500)
        defer {
            try? FileManager.default.removeItem(at: dir)
            for p in [path, other] { try? FileManager.default.removeItem(atPath: p) }
        }
        let cache = OriginalImageCache(cacheDir: dir, ramLimitBytes: 1_000, diskLimitBytes: 1_000_000)
        try await cache.ingest(cacheKey: "o", preferredFilename: "o.mov", sourcePath: other)
        let size = try await cache.withOriginal(cacheKey: "k", preferredFilename: "x.mov", download: { path }) { url in
            await cache.clear(keepingWhatLoads: true)
            #expect(await cache.diskFileCount() == 1)
            return try Data(contentsOf: url).count
        }
        #expect(size == 1000)
        #expect(await cache.currentDiskUsage() == 1000)
        await cache.clear(keepingWhatLoads: true)
        #expect(await cache.diskFileCount() == 0, "nobody reads it any more")
        #expect(try FileManager.default.contentsOfDirectory(atPath: dir.path).isEmpty)
    }

    /// A decode that is still going at sign out keeps nothing either.
    @Test func aReaderThatEndsAfterClearPutsNothingInMemory() async throws {
        let dir = freshCacheDir()
        let path = writePNG(width: 3000, height: 3000)
        defer {
            try? FileManager.default.removeItem(at: dir)
            try? FileManager.default.removeItem(atPath: path)
        }
        let cache = OriginalImageCache(cacheDir: dir, ramLimitBytes: 100_000_000, diskLimitBytes: 100_000_000)
        let begun = Gate()
        let late = Task {
            try await cache.fullImage(
                cacheKey: "k", preferredFilename: "x.png", download: { await begun.open(); return path })
        }
        await begun.pass()
        // Long enough to reach the decode, which takes longer than this.
        try await Task.sleep(for: .milliseconds(5))
        await cache.clear()
        _ = try? await late.value
        // Memory would answer this without a download.
        let counter = CallCounter()
        _ = try? await cache.fullImage(
            cacheKey: "k", preferredFilename: "x.png",
            download: { counter.count += 1; throw CoreError.Network(message: "offline") })
        #expect(counter.count == 1)
    }

    // MARK: - Shared decodes

    /// Answers each decode when the test says so, and counts them.
    @MainActor private final class Decodes {
        private(set) var asked: [Int] = []
        private var gates: [Gate] = []
        private var images: [NSImage?] = []

        func decode(_ maxPixel: Int) async -> NSImage? {
            let number = asked.count
            asked.append(maxPixel)
            gates.append(Gate())
            images.append(nil)
            await gates[number].pass()
            return images[number]
        }
        func wait(for count: Int) async throws {
            for _ in 0..<1000 where asked.count < count { try await Task.sleep(for: .milliseconds(5)) }
            try #require(asked.count == count)
        }
        func answer(_ number: Int, _ image: NSImage?) async {
            images[number] = image
            await gates[number].open()
        }
    }

    /// A cache with one file in it, and a way to ask for it.
    @MainActor private func decodingCache() async throws -> (
        cache: OriginalImageCache, decodes: Decodes, dir: URL, open: @MainActor (Int) -> Task<NSImage?, Error>
    ) {
        let dir = freshCacheDir(), decodes = Decodes(), source = writeBytes(10)
        defer { try? FileManager.default.removeItem(atPath: source) }
        let cache = OriginalImageCache(
            cacheDir: dir, ramLimitBytes: 1_000, diskLimitBytes: 1_000,
            decoder: { _, maxPixel in await decodes.decode(maxPixel).map { ($0, 1) } })
        try await cache.ingest(cacheKey: "k", preferredFilename: "x.png", sourcePath: source)
        return (cache, decodes, dir, { maxPixel in
            Task {
                try await cache.displayImage(
                    cacheKey: "k", maxPixel: maxPixel, preferredFilename: "x.png",
                    download: { throw CoreError.Network(message: "offline") })
            }
        })
    }

    /// Every step of the zoom slider asks for the full size. One that is
    /// cancelled, also the first, takes nothing from the others.
    @MainActor
    @Test func requestsForOneSizeShareADecode() async throws {
        let (_, decodes, dir, open) = try await decodingCache()
        defer { try? FileManager.default.removeItem(at: dir) }
        let first = open(100)
        try await decodes.wait(for: 1)
        let others = (0..<5).map { _ in open(100) }
        first.cancel()
        let small = open(20)
        try await decodes.wait(for: 2)
        try await Task.sleep(for: .milliseconds(100))
        // Not #expect: more decodes would never be answered.
        try #require(decodes.asked == [100, 20], "another size is another decode")

        let image = NSImage(), smallImage = NSImage()
        await decodes.answer(0, image)
        await decodes.answer(1, smallImage)
        for other in others { #expect(try await other.value === image) }
        #expect(try await small.value === smallImage)
        #expect(try await open(100).value === image)
        #expect(decodes.asked.count == 2, "the last one came from memory")
    }

    @MainActor
    @Test func aFailedDecodeIsNotRemembered() async throws {
        let (_, decodes, dir, open) = try await decodingCache()
        defer { try? FileManager.default.removeItem(at: dir) }
        let first = open(100)
        try await decodes.wait(for: 1)
        await decodes.answer(0, nil)
        #expect(try await first.value == nil)

        let again = open(100), image = NSImage()
        try await decodes.wait(for: 2)
        await decodes.answer(1, image)
        #expect(try await again.value === image)
    }

    /// The photo on screen still gets its image, but after Clear Cache nobody
    /// else does, and it does not get in the way of the new decode.
    @MainActor
    @Test func aDecodeFromBeforeClearCacheIsNotUsedAgain() async throws {
        let (cache, decodes, dir, open) = try await decodingCache()
        defer { try? FileManager.default.removeItem(at: dir) }
        let old = NSImage(), new = NSImage()
        let before = open(100)
        try await decodes.wait(for: 1)
        await cache.clear(keepingWhatLoads: true)
        let after = open(100)
        try await decodes.wait(for: 2)

        await decodes.answer(0, old)
        #expect(try await before.value === old)
        let joined = open(100)
        try await Task.sleep(for: .milliseconds(100))
        try #require(decodes.asked.count == 2)
        await decodes.answer(1, new)
        #expect(try await after.value === new)
        #expect(try await joined.value === new)
        #expect(try await open(100).value === new)
    }

    // MARK: - Downloads of the core

    /// What the core does: it writes to a file of its own in the same folder.
    private func coreFile(in dir: URL, _ text: String, digit: Character = "a") throws -> String {
        let file = dir.appendingPathComponent("syno-orig-" + String(repeating: digit, count: 16))
        try text.write(to: file, atomically: true, encoding: .utf8)
        return file.path
    }

    @Test func aDownloadOfTheCoreIsMovedAndNotKeptTwice() async throws {
        let dir = freshCacheDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let cache = OriginalImageCache(cacheDir: dir, ramLimitBytes: 1_000, diskLimitBytes: 1_000_000)
        let read = try await cache.withOriginal(
            cacheKey: "k", preferredFilename: "x.jpg", download: { try self.coreFile(in: dir, "photo") }
        ) { try String(contentsOf: $0, encoding: .utf8) }
        #expect(read == "photo")
        #expect(try FileManager.default.contentsOfDirectory(atPath: dir.path)
            == [OriginalDiskName.name(cacheKey: "k", preferredFilename: "x.jpg")])
    }

    /// A file with such a name in another folder is not the core's.
    @Test func aFileElsewhereIsOnlyCopied() async throws {
        let dir = freshCacheDir(), other = freshCacheDir()
        defer { for d in [dir, other] { try? FileManager.default.removeItem(at: d) } }
        let cache = OriginalImageCache(cacheDir: dir, ramLimitBytes: 1_000, diskLimitBytes: 1_000_000)
        let source = try coreFile(in: other, "photo")
        try await cache.ingest(cacheKey: "k", preferredFilename: "x.jpg", sourcePath: source)
        #expect(FileManager.default.fileExists(atPath: source))
    }

    /// Saving many photos must not push out what the user looked at, not even
    /// while the copy is made.
    @Test func aPassingFileGoesBeforeTheOnesTheUserLookedAt() async throws {
        let dir = freshCacheDir()
        let a = writeBytes(1000), b = writeBytes(1000)
        defer {
            try? FileManager.default.removeItem(at: dir)
            for p in [a, b] { try? FileManager.default.removeItem(atPath: p) }
        }
        let cache = OriginalImageCache(cacheDir: dir, ramLimitBytes: 1_000, diskLimitBytes: 2_500)
        func has(_ key: String) async -> Bool {
            await cache.cachedFileURL(cacheKey: key, preferredFilename: "x.jpg") != nil
        }
        for key in ["seen 1", "seen 2"] { try await cache.ingest(cacheKey: key, preferredFilename: "x.jpg", sourcePath: a) }
        try await cache.withOriginal(cacheKey: "saved", preferredFilename: "x.jpg", isPassing: true, download: { b }) {
            #expect(FileManager.default.fileExists(atPath: $0.path))
        }
        #expect(await has("seen 1"))
        #expect(await has("seen 2"))
        #expect(await !has("saved"))

        // Once the user looks at it, it is like any other.
        await cache.setDiskLimit(3_000)
        try await cache.withOriginal(cacheKey: "saved", preferredFilename: "x.jpg", isPassing: true, download: { b }) { _ in }
        try await cache.withOriginal(cacheKey: "saved", preferredFilename: "x.jpg", download: { b }) { _ in }
        await cache.setDiskLimit(1_000)
        #expect(await has("saved"))
    }

    /// Without a sign out in between: another account can have another photo
    /// under the same key.
    @Test func nothingOfAnotherSignInIsUsed() async throws {
        final class Account: @unchecked Sendable { var number = 1 }
        let dir = freshCacheDir(), account = Account()
        let old = writePNG(width: 80, height: 60), new = writePNG(width: 40, height: 30)
        defer {
            try? FileManager.default.removeItem(at: dir)
            for p in [old, new] { try? FileManager.default.removeItem(atPath: p) }
        }
        let cache = OriginalImageCache(
            cacheDir: dir, ramLimitBytes: 100_000_000, diskLimitBytes: 100_000_000, account: { account.number })
        // One that lands after the other sign in.
        await #expect(throws: CancellationError.self) {
            try await cache.fullImage(cacheKey: "k", preferredFilename: "x.png", download: { account.number = 2; return old })
        }
        #expect(await cache.diskFileCount() == 0)
        // One in memory. The core empties the folder when the account changes.
        #expect(try await cache.fullImage(cacheKey: "k", preferredFilename: "x.png", download: { new })?.size.width == 40)
        account.number = 3
        try FileManager.default.removeItem(at: dir)
        let other = writePNG(width: 20, height: 10)
        defer { try? FileManager.default.removeItem(atPath: other) }
        #expect(try await cache.fullImage(cacheKey: "k", preferredFilename: "x.png", download: { other })?.size.width == 20)
    }

    // MARK: - What earlier launches left

    private func file(_ name: String, in dir: URL, bytes: Int = 100, hoursOld: Double = 2) throws {
        let url = dir.appendingPathComponent(name)
        try Data(count: bytes).write(to: url)
        try FileManager.default.setAttributes(
            [.modificationDate: Date(timeIntervalSinceNow: -hoursOld * 3600)], ofItemAtPath: url.path)
    }
    private func names(in dir: URL) -> Set<String> {
        Set((try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? [])
    }
    private static let partial = ".ingest-E621E1F8-C36C-495A-93FC-0C247A3E6E5F"

    /// R4-7: without a photo being opened, so already at launch.
    @Test func aLaunchBringsTheFolderWithinItsLimitOldestFirst() async throws {
        let dir = freshCacheDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        try file("a1.jpg", in: dir, hoursOld: 30)
        try file("b2.mov", in: dir, hoursOld: 10)
        try file("c3.heic", in: dir, hoursOld: 20)
        try file("syno-orig-0123456789abcdef", in: dir, bytes: 5000, hoursOld: 2)
        try file(Self.partial, in: dir, hoursOld: 2)
        // Perhaps still being written or read, by another copy of the app.
        try file("syno-orig-fedcba9876543210", in: dir, hoursOld: 0)
        let cache = OriginalImageCache(cacheDir: dir, ramLimitBytes: 1_000, diskLimitBytes: 250)
        let expected: Set = ["b2.mov", "c3.heic", "syno-orig-fedcba9876543210"]
        for _ in 0..<500 where names(in: dir) != expected { try await Task.sleep(for: .milliseconds(10)) }
        #expect(names(in: dir) == expected)
        #expect(await cache.currentDiskUsage() == 200)
    }

    /// Neither a launch nor Clear Cache nor a sign out touches anything else.
    @Test(arguments: [true, false])
    func onlyFilesOfTheAppAreRemoved(isClearCache: Bool) async throws {
        let dir = freshCacheDir(), outside = freshCacheDir()
        defer { for d in [dir, outside] { try? FileManager.default.removeItem(at: d) } }
        let own = ["a1.jpg", "syno-orig-0123456789abcdef", "syno-orig-fedcba9876543210", Self.partial]
        for name in own { try file(name, in: dir, hoursOld: name.contains("fed") ? 0 : 2) }
        let others = [
            "holiday.jpg", "a1", "a1.tar.gz", "0123456789abcdef0.jpg", "F1.jpg", "syno-orig-0123", "syno-orig-2222222222ABCDEF",
            "syno-orig-0123456789abcdef.jpg", ".tmp-12-0123456789abcdef-0", ".ingest-1", ".DS_Store",
        ]
        for name in others { try file(name, in: dir, hoursOld: 50) }
        // A folder and links under names of the app.
        try file("target.jpg", in: outside)
        let folder = dir.appendingPathComponent("d4.jpg")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try file("inside.jpg", in: folder)
        for name in ["e5.jpg", "syno-orig-1111111111111111"] {
            try FileManager.default.createSymbolicLink(
                at: dir.appendingPathComponent(name), withDestinationURL: outside.appendingPathComponent("target.jpg"))
        }
        let kept = Set(others + ["d4.jpg", "e5.jpg", "syno-orig-1111111111111111"])

        let cache = OriginalImageCache(cacheDir: dir, ramLimitBytes: 1_000, diskLimitBytes: 0)
        #expect(await cache.diskFileCount() == 1, "only a1.jpg is a photo of this cache")
        #expect(names(in: dir) == kept.union(["a1.jpg", "syno-orig-fedcba9876543210"]))
        await cache.clear(keepingWhatLoads: isClearCache)
        #expect(names(in: dir) == kept)
        #expect(names(in: folder) == ["inside.jpg"])
        #expect(names(in: outside) == ["target.jpg"])
    }

    /// Clear Cache covers the files of the core too, but not one that has just
    /// arrived and is about to be taken over.
    @Test func clearCacheRemovesLeftoversAfterARunningDownload() async throws {
        let dir = freshCacheDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let cache = OriginalImageCache(cacheDir: dir, ramLimitBytes: 1_000, diskLimitBytes: 1_000_000)
        #expect(await cache.diskFileCount() == 0)
        _ = try coreFile(in: dir, "left behind", digit: "b")
        let read = try await cache.withOriginal(
            cacheKey: "k", preferredFilename: "x.jpg",
            download: {
                let path = try self.coreFile(in: dir, "photo")
                await cache.clear(keepingWhatLoads: true)
                return path
            }
        ) { try String(contentsOf: $0, encoding: .utf8) }
        #expect(read == "photo")
        let expected: Set = [OriginalDiskName.name(cacheKey: "k", preferredFilename: "x.jpg")]
        for _ in 0..<500 where names(in: dir) != expected { try await Task.sleep(for: .milliseconds(10)) }
        #expect(names(in: dir) == expected)
    }

    /// macOS may empty the Caches folder while the app runs.
    @Test func aFileThatVanishedIsDownloadedAgain() async throws {
        let dir = freshCacheDir()
        let path = writePNG(width: 80, height: 60)
        defer {
            try? FileManager.default.removeItem(at: dir)
            try? FileManager.default.removeItem(atPath: path)
        }
        let cache = OriginalImageCache(cacheDir: dir, ramLimitBytes: 100_000_000, diskLimitBytes: 100_000_000)
        let stored = try await cache.ingest(cacheKey: "k", preferredFilename: "x.png", sourcePath: path)
        try FileManager.default.removeItem(at: stored)
        #expect(try await cache.fullImage(cacheKey: "k", preferredFilename: "x.png", download: { path }) != nil)
        #expect(await cache.diskFileCount() == 1)
    }

    // MARK: - Disk name hardening

    @Test func diskNameIsASingleSafeComponentEvenForHostileInput() {
        let name = OriginalDiskName.name(
            cacheKey: "../../etc/passwd", preferredFilename: "../../evil.j/pg")
        #expect(!name.contains("/"))
        #expect(!name.contains(".."))
        // Deterministic across calls (so a later launch resolves the same file).
        let again = OriginalDiskName.name(cacheKey: "../../etc/passwd", preferredFilename: "../../evil.j/pg")
        #expect(name == again)
    }
}
