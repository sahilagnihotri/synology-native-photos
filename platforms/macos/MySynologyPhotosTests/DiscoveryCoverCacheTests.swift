import AppKit
import PhotosCore
import Testing
@testable import MySynologyPhotos

@MainActor
struct DiscoveryCoverCacheTests {
    private func makeCache() throws -> (DiscoveryCoverCache, FakePhotosCore) {
        let fake = FakePhotosCore()
        let image = NSImage(size: NSSize(width: 2, height: 2), flipped: false) { NSColor.red.setFill(); $0.fill(); return true }
        fake.thumbnailResult = .success(
            ThumbnailData(cachedPath: "", bytes: try #require(image.tiffRepresentation)))
        return (DiscoveryCoverCache(client: PhotosCoreClient(core: fake)), fake)
    }

    @Test func aCoverIsReadOnceForEachVersionOfIt() async throws {
        let (cache, fake) = try makeCache()
        #expect(await cache.cover(unitId: 1, cacheKey: "a") != nil)
        #expect(await cache.cover(unitId: 1, cacheKey: "a") != nil)
        #expect(fake.thumbnailCallCount == 1)
        #expect(await cache.cover(unitId: 1, cacheKey: "b") != nil)
        #expect(fake.thumbnailCallCount == 2)
    }

    @Test func forgetDropsTheCoversAlsoTheOnesOnTheirWay() async throws {
        let (cache, fake) = try makeCache()
        _ = await cache.cover(unitId: 1)
        await cache.forget()
        fake.thumbnailDelay = .milliseconds(200)
        let late = Task { await cache.cover(unitId: 1) }
        while fake.thumbnailCallCount < 2 { await Task.yield() }
        await cache.forget()
        #expect(await late.value == nil)
        _ = await cache.cover(unitId: 1)
        #expect(fake.thumbnailCallCount == 3, "nothing of the account before was kept")
    }
}
