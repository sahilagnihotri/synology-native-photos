import Testing
import PhotosCore
@testable import MySynologyPhotos

@MainActor
struct WindowedDataSourceTests {
    private func asset(_ id: Int64) -> Asset {
        Asset(id: id, unitId: id + 10_000, cacheKey: "v", filename: "\(id).jpg", mediaKind: .photo,
              takenAt: 1_700_000_000 + id, addedAt: nil, width: 100, height: 100,
              fileSize: nil, space: .personal, serverVersion: id)
    }

    @Test func loadsOnlyRequestedWindow() async {
        let fake = FakePhotosCore()
        fake.assets[.personal] = (0..<500).map { asset(Int64($0)) }
        fake.progressBySpace[.personal] = CrawlProgress(space: .personal, done: 500, total: 500, complete: true)
        let ds = WindowedDataSource(client: PhotosCoreClient(core: fake), space: .personal, pageSize: 50)
        await ds.refreshCount()
        #expect(ds.totalCount == 500)
        #expect(ds.isReady == true)
        let window = await ds.loadWindow(offset: 100, limit: 50)
        #expect(window.count == 50)
        #expect(window.first?.id == 100)
        #expect(ds.item(at: 120)?.id == 120)
        #expect(ds.item(at: 400) == nil)
    }

    @Test func notReadyWhenCrawlIncomplete() async {
        let fake = FakePhotosCore()
        fake.assets[.personal] = (0..<10).map { asset(Int64($0)) }
        fake.progressBySpace[.personal] = CrawlProgress(space: .personal, done: 3, total: 10, complete: false)
        let ds = WindowedDataSource(client: PhotosCoreClient(core: fake), space: .personal, pageSize: 50)
        await ds.refreshCount()
        #expect(ds.isReady == false)
    }

    @Test func setSpaceRequeries() async {
        let fake = FakePhotosCore()
        fake.assets[.personal] = (0..<10).map { asset(Int64($0)) }
        fake.assets[.shared] = (0..<3).map { asset(Int64($0)) }
        fake.progressBySpace[.personal] = CrawlProgress(space: .personal, done: 10, total: 10, complete: true)
        fake.progressBySpace[.shared] = CrawlProgress(space: .shared, done: 3, total: 3, complete: true)
        let ds = WindowedDataSource(client: PhotosCoreClient(core: fake), space: .personal, pageSize: 50)
        await ds.refreshCount()
        #expect(ds.totalCount == 10)
        await ds.setSpace(.shared)
        #expect(ds.totalCount == 3)
        #expect(ds.item(at: 9) == nil)
    }

    @Test func unloadedIndexTriggersFetchThenResolves() async {
        let fake = FakePhotosCore()
        fake.assets[.personal] = (0..<500).map { asset(Int64($0)) }
        fake.progressBySpace[.personal] = CrawlProgress(space: .personal, done: 500, total: 500, complete: true)
        let ds = WindowedDataSource(client: PhotosCoreClient(core: fake), space: .personal, pageSize: 50)
        await ds.refreshCount()

        // Nothing loaded yet: item(at:) returns nil and schedules a page fetch.
        #expect(ds.item(at: 220) == nil)

        // Give the scheduled Task a chance to run and populate the cache.
        await Task.yield()
        try? await Task.sleep(for: .milliseconds(20))

        #expect(ds.item(at: 220)?.id == 220)
        // The whole page (200..<250) should have resolved, not just index 220.
        #expect(ds.item(at: 200)?.id == 200)
        #expect(ds.item(at: 249)?.id == 249)
    }

    @Test func loadedWindowsAreNotRefetched() async {
        let fake = FakePhotosCore()
        fake.assets[.personal] = (0..<500).map { asset(Int64($0)) }
        fake.progressBySpace[.personal] = CrawlProgress(space: .personal, done: 500, total: 500, complete: true)
        let ds = WindowedDataSource(client: PhotosCoreClient(core: fake), space: .personal, pageSize: 50)
        await ds.refreshCount()

        await ds.loadWindow(offset: 0, limit: 50)

        // Mutate the backing store after the first load: if item(at:) ever
        // re-fetches an already-loaded page, these reads would observe the
        // new sentinel values instead of the originally cached ones.
        fake.assets[.personal] = (0..<500).map { _ in
            Asset(id: -1, unitId: -1, cacheKey: "stale", filename: "stale.jpg", mediaKind: .photo,
                  takenAt: nil, addedAt: nil, width: nil, height: nil,
                  fileSize: nil, space: .personal, serverVersion: nil)
        }

        for i in 0..<50 {
            #expect(ds.item(at: i)?.id == Int64(i))
        }

        // A page that was never loaded still reflects live core state,
        // proving the sentinel swap above would have been visible had the
        // already-loaded page above actually been re-fetched.
        let fresh = await ds.loadWindow(offset: 450, limit: 50)
        #expect(fresh.allSatisfy { $0.id == -1 })
    }

    @Test func inFlightPageIsNotRequestedTwice() async {
        let fake = FakePhotosCore()
        fake.assets[.personal] = (0..<500).map { asset(Int64($0)) }
        fake.progressBySpace[.personal] = CrawlProgress(space: .personal, done: 500, total: 500, complete: true)
        let ds = WindowedDataSource(client: PhotosCoreClient(core: fake), space: .personal, pageSize: 50)
        await ds.refreshCount()

        // Querying several indices in the same unloaded page back-to-back
        // must only schedule one background load for that page.
        #expect(ds.item(at: 300) == nil)
        #expect(ds.item(at: 301) == nil)
        #expect(ds.item(at: 349) == nil)

        try? await Task.sleep(for: .milliseconds(20))

        #expect(ds.item(at: 300)?.id == 300)
        #expect(ds.item(at: 301)?.id == 301)
        #expect(ds.item(at: 349)?.id == 349)
    }

    // MARK: - Date sections (space grid only)

    @Test func refreshCountPopulatesDateSectionsForSpace() async {
        let fake = FakePhotosCore()
        fake.assets[.personal] = (0..<10).map { asset(Int64($0)) }
        fake.progressBySpace[.personal] = CrawlProgress(space: .personal, done: 10, total: 10, complete: true)
        let ds = WindowedDataSource(client: PhotosCoreClient(core: fake), space: .personal, pageSize: 50)
        await ds.refreshCount()
        // The whole fixture shares one taken_at day, so it is a single section
        // whose total matches the flat count the grid pages by.
        #expect(ds.dateSections != nil)
        #expect(ds.dateSections?.totalCount == 10)
        #expect(ds.dateSections?.totalCount == ds.totalCount)
    }

    @Test func setSearchClearsDateSections() async {
        let fake = FakePhotosCore()
        fake.assets[.personal] = (0..<10).map { asset(Int64($0)) }
        fake.progressBySpace[.personal] = CrawlProgress(space: .personal, done: 10, total: 10, complete: true)
        fake.assetsForKeyword["food"] = (0..<3).map { asset(Int64($0) + 100) }
        let ds = WindowedDataSource(client: PhotosCoreClient(core: fake), space: .personal, pageSize: 50)
        await ds.refreshCount()
        #expect(ds.dateSections != nil)
        // Switching to a live search drops the space's section geometry, so the
        // grid falls back to a single flat section for search results.
        await ds.setSearch("food")
        #expect(ds.dateSections == nil)
    }

    @Test func setCollectionClearsDateSections() async {
        let fake = FakePhotosCore()
        fake.assets[.personal] = (0..<10).map { asset(Int64($0)) }
        fake.progressBySpace[.personal] = CrawlProgress(space: .personal, done: 10, total: 10, complete: true)
        let ds = WindowedDataSource(client: PhotosCoreClient(core: fake), space: .personal, pageSize: 50)
        await ds.refreshCount()
        #expect(ds.dateSections != nil)
        await ds.setCollection(.favorites)
        #expect(ds.dateSections == nil)
    }

    // MARK: - Discovery collection windowing

    @Test func setCollectionLoadsFromFetchAssetsForNotFetchAssets() async {
        let fake = FakePhotosCore()
        let personId = DiscoveryCollection.person(id: 12279)
        fake.assetsForCollection[personId] = (0..<5).map { asset(Int64($0) + 1000) }
        let ds = WindowedDataSource(client: PhotosCoreClient(core: fake), space: .personal, pageSize: 50)
        await ds.setCollection(personId)
        let window = await ds.loadWindow(offset: 0, limit: 50)
        #expect(window.count == 5)
        #expect(fake.fetchAssetsForCallCount == 1)
        #expect(fake.lastFetchAssetsForCollection == personId)
    }

    @Test func collectionWindowMarksReadyOnceAShortPageArrives() async {
        let fake = FakePhotosCore()
        let placeId = DiscoveryCollection.place(id: 756)
        fake.assetsForCollection[placeId] = (0..<5).map { asset(Int64($0) + 2000) }
        let ds = WindowedDataSource(client: PhotosCoreClient(core: fake), space: .personal, pageSize: 50)
        await ds.setCollection(placeId)
        #expect(ds.isReady == false, "no page has loaded yet, so readiness is unknown")
        _ = await ds.loadWindow(offset: 0, limit: 50)
        #expect(ds.isReady == true, "a short page (5 rows for a 50-row ask) means this was the last page")
        #expect(ds.totalCount == 5)
    }

    /// R5-2: this used to assert `isReady == false` on a full page, which is
    /// exactly what left the spinner up forever. A live source is displayable
    /// once its first page has come back, and keeps paging until a short page.
    @Test func collectionWindowIsReadyOnAFullPageAndKeepsPagingToTheEnd() async {
        let fake = FakePhotosCore()
        let tagId = DiscoveryCollection.tag(id: 5)
        fake.assetsForCollection[tagId] = (0..<120).map { asset(Int64($0) + 3000) }
        let ds = WindowedDataSource(client: PhotosCoreClient(core: fake), space: .personal, pageSize: 50)
        await ds.setCollection(tagId)
        _ = await ds.loadWindow(offset: 0, limit: 50)
        #expect(ds.isReady == true, "a full first page must be displayable")
        #expect(ds.totalCount > 50, "a full page means more may follow, so the grid must be able to ask for the next one")

        _ = await ds.loadWindow(offset: 50, limit: 50)
        #expect(ds.totalCount > 100)
        let last = await ds.loadWindow(offset: 100, limit: 50)
        #expect(last.count == 20)
        #expect(ds.isReady == true)
        #expect(ds.totalCount == 120, "a short page fixes the total exactly")
    }

    /// R5-2: a search and a server side filter behave the same on a full page.
    @Test func searchAndRemoteFilterAreReadyOnAFullPage() async {
        let fake = FakePhotosCore()
        fake.assetsForKeyword["dog"] = (0..<80).map { asset(Int64($0) + 7000) }
        let ds = WindowedDataSource(client: PhotosCoreClient(core: fake), space: .personal, pageSize: 50)
        await ds.setSearch("dog")
        _ = await ds.loadWindow(offset: 0, limit: 50)
        #expect(ds.isReady == true)
        #expect(ds.totalCount > 50)
    }

    /// R5-6: after rows disappear on the NAS, a reload must not keep the old
    /// total (the blank placeholder cells at the end of the grid).
    @Test func reloadOfALiveSourceDropsTheStaleTotal() async {
        let fake = FakePhotosCore()
        let tagId = DiscoveryCollection.tag(id: 9)
        fake.assetsForCollection[tagId] = (0..<5).map { asset(Int64($0) + 8000) }
        let ds = WindowedDataSource(client: PhotosCoreClient(core: fake), space: .personal, pageSize: 50)
        await ds.setCollection(tagId)
        _ = await ds.loadWindow(offset: 0, limit: 50)
        #expect(ds.totalCount == 5)

        fake.assetsForCollection[tagId] = Array(fake.assetsForCollection[tagId]!.dropFirst(2))
        await ds.reload()
        _ = await ds.loadWindow(offset: 0, limit: 50)
        #expect(ds.totalCount == 3)
        #expect(ds.item(at: 2) != nil)
    }

    /// R5-6 with a full first page: the old, larger total must not survive a
    /// reload either.
    @Test func reloadWithAFullPageDoesNotKeepAnOversizedTotal() async {
        let fake = FakePhotosCore()
        let tagId = DiscoveryCollection.tag(id: 10)
        fake.assetsForCollection[tagId] = (0..<75).map { asset(Int64($0) + 8500) }
        let ds = WindowedDataSource(client: PhotosCoreClient(core: fake), space: .personal, pageSize: 25)
        await ds.setCollection(tagId)
        _ = await ds.loadWindow(offset: 0, limit: 25)
        _ = await ds.loadWindow(offset: 25, limit: 25)
        _ = await ds.loadWindow(offset: 50, limit: 25)
        _ = await ds.loadWindow(offset: 75, limit: 25)
        #expect(ds.totalCount == 75)

        fake.assetsForCollection[tagId] = Array(fake.assetsForCollection[tagId]!.prefix(30))
        await ds.reload()
        _ = await ds.loadWindow(offset: 0, limit: 25)
        _ = await ds.loadWindow(offset: 25, limit: 25)
        #expect(ds.totalCount == 30)
    }

    @Test func setCollectionResetsResidentFromAPriorSpace() async {
        let fake = FakePhotosCore()
        fake.assets[.personal] = (0..<10).map { asset(Int64($0)) }
        fake.progressBySpace[.personal] = CrawlProgress(space: .personal, done: 10, total: 10, complete: true)
        let favorites = DiscoveryCollection.favorites
        fake.assetsForCollection[favorites] = (0..<3).map { asset(Int64($0) + 4000) }
        let ds = WindowedDataSource(client: PhotosCoreClient(core: fake), space: .personal, pageSize: 50)
        await ds.refreshCount()
        _ = await ds.loadWindow(offset: 0, limit: 50)
        #expect(ds.item(at: 0)?.id == 0)

        await ds.setCollection(favorites)
        #expect(ds.totalCount == 0, "switching source must reset totalCount until the collection's own first page loads")
        let window = await ds.loadWindow(offset: 0, limit: 50)
        #expect(window.map(\.id) == [4000, 4001, 4002], "must fetch from the collection, not the stale space cache")
    }

    @Test func setCollectionLoadsAlbumPhotosFromFetchAssetsFor() async {
        let fake = FakePhotosCore()
        let albumId = DiscoveryCollection.album(id: 42)
        fake.assetsForCollection[albumId] = (0..<7).map { asset(Int64($0) + 5000) }
        let ds = WindowedDataSource(client: PhotosCoreClient(core: fake), space: .personal, pageSize: 50)
        await ds.setCollection(albumId)
        let window = await ds.loadWindow(offset: 0, limit: 50)
        #expect(window.count == 7)
        #expect(fake.fetchAssetsForCallCount == 1)
        #expect(fake.lastFetchAssetsForCollection == albumId)
    }

    @Test func discoverySourceDefaultsToPersonalSpaceForItemIdentity() async {
        let fake = FakePhotosCore()
        let ds = WindowedDataSource(client: PhotosCoreClient(core: fake), space: .shared, pageSize: 50)
        await ds.setCollection(.favorites)
        #expect(ds.space == .personal, "every discovery collection is personal-space-only")
    }

    // MARK: - Search windowing

    @Test func setSearchLoadsFromSearchAssetsFilteredNotFetchAssets() async {
        let fake = FakePhotosCore()
        fake.assetsForKeyword["food"] = (0..<5).map { asset(Int64($0) + 6000) }
        let ds = WindowedDataSource(client: PhotosCoreClient(core: fake), space: .personal, pageSize: 50)
        await ds.setSearch("food")
        let window = await ds.loadWindow(offset: 0, limit: 50)
        #expect(window.count == 5)
        #expect(fake.searchAssetsFilteredCallCount == 1)
        #expect(fake.lastSearchKeyword == "food")
    }

    @Test func setSearchWithFiltersPassesThemThroughToTheCore() async {
        let fake = FakePhotosCore()
        fake.assetsForKeyword["food"] = (0..<5).map { asset(Int64($0) + 6000) }
        let ds = WindowedDataSource(client: PhotosCoreClient(core: fake), space: .personal, pageSize: 50)
        let filters = SearchFilters(startTime: 1_400_000_000, endTime: 1_500_000_000)
        await ds.setSearch("food", filters: filters)
        _ = await ds.loadWindow(offset: 0, limit: 50)
        #expect(fake.lastSearchFilters == filters)
    }

    @Test func setSearchWithNoFiltersDefaultsToEmptyRange() async {
        let fake = FakePhotosCore()
        fake.assetsForKeyword["food"] = (0..<5).map { asset(Int64($0) + 6000) }
        let ds = WindowedDataSource(client: PhotosCoreClient(core: fake), space: .personal, pageSize: 50)
        await ds.setSearch("food")
        _ = await ds.loadWindow(offset: 0, limit: 50)
        #expect(fake.lastSearchFilters == SearchFilters(startTime: nil, endTime: nil))
    }

    @Test func searchWindowMarksReadyOnceAShortPageArrives() async {
        let fake = FakePhotosCore()
        fake.assetsForKeyword["food"] = (0..<5).map { asset(Int64($0) + 6000) }
        let ds = WindowedDataSource(client: PhotosCoreClient(core: fake), space: .personal, pageSize: 50)
        await ds.setSearch("food")
        #expect(ds.isReady == false, "no page has loaded yet, so readiness is unknown")
        _ = await ds.loadWindow(offset: 0, limit: 50)
        #expect(ds.isReady == true, "a short page (5 rows for a 50-row ask) means this was the last page")
        #expect(ds.totalCount == 5)
    }

    @Test func searchWindowReturnsCleanEmptyOnNoMatch() async {
        let fake = FakePhotosCore()
        // No entry for this keyword at all: the fake's default (an empty
        // array) mirrors the core's own clean-empty-list behavior on a
        // keyword that matches nothing.
        let ds = WindowedDataSource(client: PhotosCoreClient(core: fake), space: .personal, pageSize: 50)
        await ds.setSearch("zzzznosuchthing123")
        let window = await ds.loadWindow(offset: 0, limit: 50)
        #expect(window.isEmpty)
        #expect(ds.totalCount == 0)
        #expect(ds.isReady == true, "an empty result is itself a short page and must resolve ready, not hang loading")
    }

    @Test func setSearchResetsResidentFromAPriorSpace() async {
        let fake = FakePhotosCore()
        fake.assets[.personal] = (0..<10).map { asset(Int64($0)) }
        fake.progressBySpace[.personal] = CrawlProgress(space: .personal, done: 10, total: 10, complete: true)
        fake.assetsForKeyword["food"] = (0..<3).map { asset(Int64($0) + 7000) }
        let ds = WindowedDataSource(client: PhotosCoreClient(core: fake), space: .personal, pageSize: 50)
        await ds.refreshCount()
        _ = await ds.loadWindow(offset: 0, limit: 50)
        #expect(ds.item(at: 0)?.id == 0)

        await ds.setSearch("food")
        #expect(ds.totalCount == 0, "switching source must reset totalCount until the search's own first page loads")
        let window = await ds.loadWindow(offset: 0, limit: 50)
        #expect(window.map(\.id) == [7000, 7001, 7002], "must fetch from the search, not the stale space cache")
    }

    @Test func searchSourceDefaultsToPersonalSpaceForItemIdentity() async {
        let fake = FakePhotosCore()
        let ds = WindowedDataSource(client: PhotosCoreClient(core: fake), space: .shared, pageSize: 50)
        await ds.setSearch("food")
        #expect(ds.space == .personal, "the search API is personal-space-only")
    }

    // MARK: - Quick Filter windowing

    /// Builds a photo/video asset at a given rating on top of `asset(_:)`,
    /// mutating the `var` fields the base helper leaves at photo/rating-0.
    private func kindedAsset(_ id: Int64, kind: MediaKind, rating: Int32 = 0) -> Asset {
        var a = asset(id)
        a.mediaKind = kind
        a.rating = rating
        return a
    }

    @Test func setFilterLoadsFromFilterAssetsNotFetchAssets() async {
        let fake = FakePhotosCore()
        // A mix of photos and videos in the personal space.
        fake.assets[.personal] = [
            kindedAsset(0, kind: .photo),
            kindedAsset(1, kind: .video),
            kindedAsset(2, kind: .photo),
            kindedAsset(3, kind: .video),
        ]
        let ds = WindowedDataSource(client: PhotosCoreClient(core: fake), space: .personal, pageSize: 50)
        await ds.setFilter(space: .personal, query: FilterQuery(mediaKind: .video, takenAfter: nil, takenBefore: nil, minRating: nil))
        // The exact local count seeds totalCount/isReady up front, unlike a
        // live collection/search source.
        #expect(ds.totalCount == 2)
        #expect(ds.isReady == true)
        #expect(fake.filterCountCallCount == 1)
        #expect(fake.lastFilterMediaKind == .video)

        let window = await ds.loadWindow(offset: 0, limit: 50)
        #expect(window.map(\.id) == [1, 3], "only the videos, in the source's order")
        #expect(fake.filterAssetsCallCount == 1)
        #expect(fake.fetchAssetsForCallCount == 0, "a filter is a local read, never the discovery path")
    }

    @Test func setFilterStaysASingleFlatSection() async {
        let fake = FakePhotosCore()
        fake.assets[.personal] = (0..<10).map { asset(Int64($0)) }
        fake.progressBySpace[.personal] = CrawlProgress(space: .personal, done: 10, total: 10, complete: true)
        let ds = WindowedDataSource(client: PhotosCoreClient(core: fake), space: .personal, pageSize: 50)
        await ds.refreshCount()
        #expect(ds.dateSections != nil, "the plain library is date-sectioned")

        await ds.setFilter(space: .personal, query: FilterQuery(mediaKind: .photo, takenAfter: nil, takenBefore: nil, minRating: nil))
        #expect(ds.dateSections == nil, "a filtered grid is a single flat section, no date headers or scrubber")
    }

    @Test func clearingAFilterRestoresTheDateSectionedLibrary() async {
        let fake = FakePhotosCore()
        fake.assets[.personal] = (0..<10).map { asset(Int64($0)) }
        fake.progressBySpace[.personal] = CrawlProgress(space: .personal, done: 10, total: 10, complete: true)
        let ds = WindowedDataSource(client: PhotosCoreClient(core: fake), space: .personal, pageSize: 50)
        await ds.setFilter(space: .personal, query: FilterQuery(mediaKind: .video, takenAfter: nil, takenBefore: nil, minRating: nil))
        #expect(ds.dateSections == nil)

        // Clearing a filter switches back to the space source (what
        // LibraryView.clearQuickFilter does), which restores the date sections
        // and the full library count.
        await ds.setSpace(.personal)
        #expect(ds.dateSections != nil, "the sectioned library returns after clearing the filter")
        #expect(ds.totalCount == 10, "back to the full library count")
    }

    // MARK: - Fixed source (map cluster into the real grid)

    @Test func setFixedAssetsServesTheArrayWithoutTouchingTheClient() async {
        let fake = FakePhotosCore()
        // The space's own library is unrelated to the fixed set; a fixed source
        // must read neither the local index nor any live path.
        fake.assets[.personal] = (0..<100).map { asset(Int64($0)) }
        let cluster = [asset(7), asset(3), asset(42)]
        let ds = WindowedDataSource(client: PhotosCoreClient(core: fake), space: .personal, pageSize: 50)
        await ds.setFixedAssets(space: .personal, assets: cluster)
        #expect(ds.totalCount == 3, "exact count from the array, seeded up front")
        #expect(ds.isReady == true, "an in-memory set is ready to page immediately")
        #expect(ds.dateSections == nil, "a cluster grid is a single flat section")

        let window = await ds.loadWindow(offset: 0, limit: 50)
        #expect(window.map(\.id) == [7, 3, 42], "served in the array's own order, not sorted")
        #expect(fake.filterAssetsCallCount == 0)
        #expect(fake.fetchAssetsForCallCount == 0)
        #expect(fake.filterItemsRemoteCallCount == 0, "a fixed source never calls the core")
    }

    @Test func fixedSourceWindowsTheArrayAndClampsPastTheEnd() async {
        let fake = FakePhotosCore()
        let cluster = (0..<5).map { asset(Int64($0)) }
        let ds = WindowedDataSource(client: PhotosCoreClient(core: fake), space: .personal, pageSize: 2)
        await ds.setFixedAssets(space: .personal, assets: cluster)
        let page = await ds.loadWindow(offset: 2, limit: 2)
        #expect(page.map(\.id) == [2, 3])
        let tail = await ds.loadWindow(offset: 4, limit: 50)
        #expect(tail.map(\.id) == [4], "a window past the end clamps to what exists")
        let beyond = await ds.loadWindow(offset: 10, limit: 50)
        #expect(beyond.isEmpty, "an offset past the end is empty, not a crash")
    }

    @Test func clearingAFixedSourceRestoresTheDateSectionedLibrary() async {
        let fake = FakePhotosCore()
        fake.assets[.personal] = (0..<10).map { asset(Int64($0)) }
        fake.progressBySpace[.personal] = CrawlProgress(space: .personal, done: 10, total: 10, complete: true)
        let ds = WindowedDataSource(client: PhotosCoreClient(core: fake), space: .personal, pageSize: 50)
        await ds.setFixedAssets(space: .personal, assets: [asset(1), asset(2)])
        #expect(ds.dateSections == nil)
        // Selecting a sidebar row returns to the space source (what RootView
        // does on sidebar change), restoring the sectioned library.
        await ds.setSpace(.personal)
        #expect(ds.dateSections != nil, "the sectioned library returns after leaving the cluster")
        #expect(ds.totalCount == 10)
    }

    @Test func filterWithNoMatchesReportsEmptyReadyResult() async {
        let fake = FakePhotosCore()
        // Only photos exist, so a video filter matches nothing.
        fake.assets[.personal] = (0..<5).map { kindedAsset(Int64($0), kind: .photo) }
        let ds = WindowedDataSource(client: PhotosCoreClient(core: fake), space: .personal, pageSize: 50)
        await ds.setFilter(space: .personal, query: FilterQuery(mediaKind: .video, takenAfter: nil, takenBefore: nil, minRating: nil))
        #expect(ds.totalCount == 0)
        #expect(ds.isReady == true, "an empty filtered result is ready (shows the empty state), never a stuck spinner")
        let window = await ds.loadWindow(offset: 0, limit: 50)
        #expect(window.isEmpty)
    }

    @Test func setFilterResetsResidentFromAPriorSpace() async {
        let fake = FakePhotosCore()
        fake.assets[.personal] = [
            kindedAsset(0, kind: .photo),
            kindedAsset(1, kind: .video),
            kindedAsset(2, kind: .video),
        ]
        fake.progressBySpace[.personal] = CrawlProgress(space: .personal, done: 3, total: 3, complete: true)
        let ds = WindowedDataSource(client: PhotosCoreClient(core: fake), space: .personal, pageSize: 50)
        await ds.refreshCount()
        _ = await ds.loadWindow(offset: 0, limit: 50)
        #expect(ds.item(at: 0)?.id == 0)

        await ds.setFilter(space: .personal, query: FilterQuery(mediaKind: .video, takenAfter: nil, takenBefore: nil, minRating: nil))
        #expect(ds.totalCount == 2, "the filtered count replaces the full-library count")
        let window = await ds.loadWindow(offset: 0, limit: 50)
        #expect(window.map(\.id) == [1, 2], "must read the filtered rows, not the stale unfiltered cache")
    }

    @Test func filterSourceUsesTheGivenSpaceForItemIdentity() async {
        let fake = FakePhotosCore()
        fake.assets[.shared] = [kindedAsset(0, kind: .video)]
        let ds = WindowedDataSource(client: PhotosCoreClient(core: fake), space: .shared, pageSize: 50)
        await ds.setFilter(space: .shared, query: FilterQuery(mediaKind: .video, takenAfter: nil, takenBefore: nil, minRating: nil))
        #expect(ds.space == .shared, "unlike search/collections, a filter is space-scoped and keeps its space")
    }

    // MARK: - Server-side (People/Geolocation) remote filter source

    @Test func setRemoteFilterLoadsFromFilterItemsRemoteNotTheLocalPath() async {
        let fake = FakePhotosCore()
        // The local index has unrelated rows the remote filter must NOT read.
        fake.assets[.personal] = (0..<10).map { asset(Int64($0)) }
        fake.filterItemsRemoteResult = .success([asset(100), asset(101)])
        let ds = WindowedDataSource(client: PhotosCoreClient(core: fake), space: .personal, pageSize: 50)

        await ds.setRemoteFilter(space: .personal, personId: nil, geocodingId: 768, startTime: 1_400_000_000, endTime: nil)
        let window = await ds.loadWindow(offset: 0, limit: 50)

        #expect(window.map(\.id) == [100, 101], "rows come from the live remote filter, not the local index")
        #expect(fake.filterItemsRemoteCallCount == 1)
        #expect(fake.filterAssetsCallCount == 0, "a server filter must never hit the local filterAssets path")
        #expect(fake.fetchAssetsForCallCount == 0, "nor the discovery path")
        // The People/Geolocation + date args pass straight through.
        #expect(fake.lastRemoteFilterGeocodingId == 768)
        #expect(fake.lastRemoteFilterPersonId == nil)
        #expect(fake.lastRemoteFilterStartTime == 1_400_000_000)
        #expect(fake.lastRemoteFilterEndTime == nil)
        #expect(fake.lastRemoteFilterSpace == .personal)
    }

    @Test func remoteFilterEstimatesReadinessFromShortPageAndStaysFlat() async {
        let fake = FakePhotosCore()
        fake.filterItemsRemoteResult = .success([asset(1), asset(2), asset(3)])
        let ds = WindowedDataSource(client: PhotosCoreClient(core: fake), space: .personal, pageSize: 50)

        await ds.setRemoteFilter(space: .personal, personId: 42, geocodingId: nil, startTime: nil, endTime: nil)
        // A live-fetch source starts unseeded (no cheap local count), same as
        // search/collection.
        #expect(ds.totalCount == 0)
        #expect(ds.isReady == false)
        #expect(ds.dateSections == nil, "a server filter is a single flat section, never date-sectioned")

        _ = await ds.loadWindow(offset: 0, limit: 50)
        // A short page (3 < 50) means that was the last one: ready, count settles.
        #expect(ds.isReady)
        #expect(ds.totalCount == 3)
        #expect(ds.dateSections == nil)
    }

    @Test func clearingARemoteFilterRestoresTheDateSectionedLibrary() async {
        let fake = FakePhotosCore()
        fake.assets[.personal] = (0..<10).map { asset(Int64($0)) }
        fake.progressBySpace[.personal] = CrawlProgress(space: .personal, done: 10, total: 10, complete: true)
        fake.filterItemsRemoteResult = .success([asset(100)])
        let ds = WindowedDataSource(client: PhotosCoreClient(core: fake), space: .personal, pageSize: 50)

        await ds.setRemoteFilter(space: .personal, personId: nil, geocodingId: 768, startTime: nil, endTime: nil)
        _ = await ds.loadWindow(offset: 0, limit: 50)
        #expect(ds.dateSections == nil)

        // Clearing routes back to the space source (what clearQuickFilter does),
        // exactly as clearing a local filter does.
        await ds.setSpace(.personal)
        #expect(ds.dateSections != nil, "the sectioned library returns after clearing the server filter")
        #expect(ds.totalCount == 10, "back to the full library count")
    }

    @Test func aFailedLiveReadIsToldAndClearedByTheNextAnswer() async {
        let fake = FakePhotosCore()
        let ds = WindowedDataSource(client: PhotosCoreClient(core: fake), space: .personal, pageSize: 50)
        fake.fetchAssetsForResult = .failure(.CapabilityUnavailable(api: "SYNO.Foto.Browse.Item"))
        await ds.setCollection(.favorites)
        _ = await ds.loadWindow(offset: 0, limit: 50)
        #expect(ds.isReady == false)
        #expect(ds.loadError == "Your NAS does not offer a required feature: SYNO.Foto.Browse.Item.")
        #expect(LibraryContentRoute.route(isComplete: ds.isReady, itemCount: ds.totalCount, failure: ds.loadError)
            == .failed(message: ds.loadError ?? ""))

        fake.fetchAssetsForResult = .success([asset(1)])
        _ = await ds.loadWindow(offset: 0, limit: 50)
        #expect(ds.loadError == nil)
        #expect(ds.isReady)
    }

    @Test func remoteFilterKeepsItsGivenSpace() async {
        let fake = FakePhotosCore()
        fake.filterItemsRemoteResult = .success([asset(1)])
        let ds = WindowedDataSource(client: PhotosCoreClient(core: fake), space: .personal, pageSize: 50)
        await ds.setRemoteFilter(space: .personal, personId: 42, geocodingId: nil, startTime: nil, endTime: nil)
        #expect(ds.space == .personal)
    }

    // MARK: - Generations and resolving a selection

    private func library(_ count: Int, pageSize: Int = 50) async -> (WindowedDataSource, FakePhotosCore) {
        let fake = FakePhotosCore()
        fake.assets[.personal] = (0..<count).map { asset(Int64($0)) }
        fake.progressBySpace[.personal] = CrawlProgress(
            space: .personal, done: UInt64(count), total: UInt64(count), complete: true)
        let ds = WindowedDataSource(client: PhotosCoreClient(core: fake), space: .personal, pageSize: pageSize)
        await ds.refreshCount()
        return (ds, fake)
    }

    /// R5-13: a library that cannot be read must not look empty.
    @Test func aCountThatFailsSaysSoUntilTheNextOneWorks() async {
        let (ds, fake) = await library(10)
        fake.assetCountError = .Network(message: "x")
        await ds.reload()
        #expect(ds.loadError != nil)
        fake.assetCountError = nil
        await ds.reload()
        #expect(ds.loadError == nil)
        #expect(ds.totalCount == 10)
    }

    @Test func aReloadInPlaceKeepsEverythingWhenItFails() async {
        let (ds, fake) = await library(10)
        await ds.loadWindow(offset: 0, limit: 50)
        let before = ds.generation
        fake.assetCountError = .Network(message: "x")
        #expect(await ds.reload(keeping: { ([3], []) }) { _ in Issue.record("nothing moved") } == false)
        #expect(ds.totalCount == 10)
        #expect(ds.residentItem(at: 3)?.id == 3)
        #expect(ds.generation == before)
    }

    @Test func aReloadInPlaceFollowsPhotosFarDownTheLibrary() async {
        let (ds, fake) = await library(1000)
        await ds.loadWindow(offset: 700, limit: 50)
        // 120 new photos in front, more than two pages.
        fake.assets[.personal]?.insert(contentsOf: (5000..<5120).map { asset(Int64($0)) }, at: 0)
        var place: Int?
        #expect(await ds.reload(keeping: { ([720], []) }) { place = $0.place(ofOldPlace: 720) })
        #expect(place == 840)
        #expect(ds.residentItem(at: 840)?.id == 720)
        #expect(ds.totalCount == 1120)
        #expect(ds.residentItem(at: 400) == nil, "only the pages around are read")
    }

    @Test func aReloadInPlaceLeavesAnotherSourceAlone() async {
        let (ds, _) = await library(10)
        await ds.setSearch("dog")
        #expect(await ds.reload(keeping: { ([1], []) }) { _ in } == false)
    }

    /// R5-3: an answer for the previous source must not land in the new one.
    @Test func aPageThatArrivesAfterASwitchIsDropped() async {
        let (ds, fake) = await library(10)
        fake.assetsForKeyword["dog"] = [asset(900)]
        await ds.setSearch("dog")
        fake.onSearchCall = { await ds.setCollection(.favorites) }
        let rows = await ds.loadWindow(offset: 0, limit: 50)
        #expect(rows.isEmpty)
        #expect(ds.residentItem(at: 0) == nil)
        #expect(ds.totalCount == 0)
        #expect(!ds.isReady)
    }

    @Test func aFailureThatArrivesAfterASwitchIsDropped() async {
        let (ds, fake) = await library(10)
        fake.searchAssetsFilteredResult = .failure(.Network(message: "dropped"))
        await ds.setSearch("dog")
        fake.onSearchCall = { await ds.setCollection(.favorites) }
        await ds.loadWindow(offset: 0, limit: 50)
        #expect(ds.loadError == nil)
    }

    /// R5-10: idle prefetch ticks ask for the same rows over and over.
    @Test func ensureLoadedReadsNothingWhenTheRowsAreHere() async {
        let (ds, fake) = await library(0)
        fake.assetsForKeyword["dog"] = (0..<8).map { asset(Int64($0)) }
        await ds.setSearch("dog")
        await ds.loadWindow(offset: 0, limit: 5)
        let before = fake.searchAssetsFilteredCallCount
        await ds.ensureLoaded([0, 1, 2])
        #expect(fake.searchAssetsFilteredCallCount == before)
    }

    @Test func ensureLoadedWaitsForAPageThatIsOnItsWay() async {
        let (ds, fake) = await library(0)
        fake.assetsForKeyword["dog"] = (0..<80).map { asset(Int64($0)) }
        await ds.setSearch("dog")
        await ds.loadWindow(offset: 0, limit: 50)
        #expect(ds.item(at: 50) == nil) // schedules the page
        await ds.ensureLoaded([50])
        #expect(ds.residentItem(at: 50)?.id == 50)
        #expect(fake.searchAssetsFilteredCallCount == 2)
    }

    @Test func resolveLoadsTheRowsThatWereNeverScrolledTo() async {
        let (ds, _) = await library(120)
        await ds.loadWindow(offset: 0, limit: 50)
        let found = await ds.resolve(Array(0..<120), generation: ds.generation, shown: [:])
        #expect(found?.map(\.id) == (0..<120).map(Int64.init))
    }

    @Test func resolveGivesNothingAfterAReload() async {
        let (ds, _) = await library(10)
        await ds.loadWindow(offset: 0, limit: 50)
        let before = ds.generation
        await ds.reload()
        await ds.loadWindow(offset: 0, limit: 50)
        #expect(await ds.resolve([0], generation: before, shown: [:]) == nil)
    }

    @Test func resolveGivesNothingWhenTheListChangesWhileItLoads() async {
        let (ds, fake) = await library(0)
        fake.assetsForKeyword["dog"] = (0..<80).map { asset(Int64($0)) }
        await ds.setSearch("dog")
        await ds.loadWindow(offset: 0, limit: 50)
        fake.onSearchCall = { await ds.setCollection(.favorites) }
        #expect(await ds.resolve([0, 50], generation: ds.generation, shown: [:]) == nil)
    }

    @Test func resolveGivesNothingWhenAnotherPhotoIsThereThanTheUserSaw() async {
        let (ds, _) = await library(10)
        await ds.loadWindow(offset: 0, limit: 50)
        #expect(await ds.resolve([3], generation: ds.generation, shown: [3: 3])?.map(\.id) == [3])
        #expect(await ds.resolve([3], generation: ds.generation, shown: [3: 4]) == nil)
    }

    @Test func resolveGivesNothingForAPartOfTheSelection() async {
        let (ds, fake) = await library(0)
        fake.assetsForKeyword["dog"] = (0..<80).map { asset(Int64($0)) }
        await ds.setSearch("dog")
        await ds.loadWindow(offset: 0, limit: 50)
        fake.searchAssetsFilteredResult = .failure(.Network(message: "dropped"))
        #expect(await ds.resolve([0, 50], generation: ds.generation, shown: [:]) == nil)
    }

    @Test func resolveGivesNothingWhenAPhotoIsThereTwice() async {
        let (ds, _) = await library(0)
        await ds.setFixedAssets(space: .personal, assets: [asset(1), asset(1)])
        #expect(await ds.resolve([0, 1], generation: ds.generation, shown: [:]) == nil)
    }

    /// Select All over a live source includes its spare trailing cell.
    @Test func resolveLeavesOutTheSpareCellThatHasNoPhoto() async {
        let (ds, fake) = await library(0)
        fake.assetsForKeyword["dog"] = (0..<50).map { asset(Int64($0)) }
        await ds.setSearch("dog")
        await ds.loadWindow(offset: 0, limit: 50)
        #expect(ds.totalCount == 51)
        #expect(await ds.resolve(Array(0..<51), generation: ds.generation, shown: [:])?.count == 50)
    }

    /// Only what lies past the end of a live source may be left out.
    @Test func resolveGivesNothingWhenTheListBecameShorter() async {
        let (ds, _) = await library(10)
        await ds.loadWindow(offset: 0, limit: 50)
        #expect(await ds.resolve(Array(0..<12), generation: ds.generation, shown: [:]) == nil)
        #expect(await ds.resolve([9, 10], generation: ds.generation, shown: [:]) == nil)
    }

    /// A running sync writes a photo that the user never saw into a part of the
    /// library that was not loaded.
    @Test func resolveGivesNothingWhenThePhotosThatWereNotLoadedChanged() async {
        let (ds, fake) = await library(120)
        await ds.loadWindow(offset: 0, limit: 50)
        fake.assets[.personal]?.insert(asset(900), at: 70)
        #expect(await ds.resolve(Array(0..<120), generation: ds.generation, shown: [:]) == nil)
    }

    /// 120 photos in a filter, the first 50 loaded. Each sync puts a photo that
    /// nobody saw at place 70, with the same count.
    private func filterWithASync() async -> (WindowedDataSource, FakePhotosCore, PhotosCoreClient) {
        let fake = FakePhotosCore()
        fake.assets[.personal] = (0..<120).map { asset(Int64($0)) }
        let client = PhotosCoreClient(core: fake)
        let ds = WindowedDataSource(client: client, space: .personal, pageSize: 50)
        await ds.setFilter(space: .personal, query: FilterQuery())
        await ds.loadWindow(offset: 0, limit: 50)
        var next: Int64 = 900
        fake.onSync = { _ in
            fake.assets[.personal]?[70] = self.asset(next)
            next += 1
        }
        return (ds, fake, client)
    }

    /// RR-5: a delete must not take a photo that was never in the list.
    @Test(arguments: [false, true]) func aPlaceNobodySawIsNotResolvedAfterASync(loadedSince: Bool) async throws {
        let (ds, _, client) = await filterWithASync()
        let seen = Dictionary(uniqueKeysWithValues: (0..<50).map { ($0, Int64($0)) })
        #expect(await ds.readIds()?.count == 120)
        _ = try await client.reconcileDelta(space: .personal)
        if loadedSince { await ds.loadWindow(offset: 50, limit: 70) }
        #expect(await ds.readIds() == nil)
        #expect(await ds.resolve(Array(0..<120), generation: ds.generation, shown: seen) == nil)
        // What the user saw can still be used.
        #expect(await ds.resolve(Array(0..<50), generation: ds.generation, shown: seen)?.count == 50)
        await ds.reload()
        #expect(await ds.readIds()?.contains(900) == true)
        #expect(await ds.resolve(Array(0..<120), generation: ds.generation, shown: [:])?.count == 120)
    }

    /// Also a list that was read while the sync ran is not certain, by either
    /// way to load it again.
    @Test func aPlaceNobodySawIsNotResolvedDuringASync() async throws {
        let (ds, fake, client) = await filterWithASync()
        let change = fake.onSync
        fake.onSync = { space in
            await change?(space)
            #expect(await ds.readIds() == nil)
            await ds.reload()
            #expect(await ds.readIds() == nil)
            #expect(await ds.reload(keeping: { ([], []) }) { _ in })
            #expect(await ds.resolve([70], generation: ds.generation, shown: [:]) == nil)
        }
        _ = try await client.reconcileDelta(space: .personal)
        #expect(await ds.resolve([70], generation: ds.generation, shown: [:]) == nil)
        #expect(await ds.reload(keeping: { ([], []) }) { _ in })
        #expect(await ds.resolve([70], generation: ds.generation, shown: [:])?.map(\.id) == [900])
    }

    /// The sync starts after the first look, while the rows are read.
    @Test func aSyncWhileTheRowsAreReadIsSeen() async {
        let fake = FakePhotosCore()
        fake.assets[.personal] = (0..<120).map { asset(Int64($0)) }
        let client = PhotosCoreClient(core: fake)
        let ds = WindowedDataSource(client: client, space: .personal, pageSize: 50)
        await ds.refreshCount()
        fake.onFetchAssets = { _ in
            client.indexWatch.begin()
            client.indexWatch.end()
        }
        #expect(await ds.readIds() == nil)
        await ds.reload()
        #expect(await ds.resolve([70], generation: ds.generation, shown: [:]) == nil)
        await ds.reload()
        #expect(await ds.resolve([70], generation: ds.generation, shown: [70: 70])?.count == 1)
    }

    @Test func aNewCountAfterASyncStartsTheListOver() async throws {
        let (ds, _, client) = await filterWithASync()
        let before = ds.generation
        await ds.refreshCount()
        #expect(ds.generation == before)
        #expect(ds.residentItem(at: 0) != nil)
        _ = try await client.reconcileDelta(space: .personal)
        await ds.refreshCount()
        #expect(ds.generation != before)
        #expect(await ds.resolve([70], generation: before, shown: [:]) == nil)
    }

    /// The photos of a map marker do not come from the index.
    @Test func aFixedListDoesNotMindASync() async throws {
        let (ds, fake, client) = await filterWithASync()
        await ds.setFixedAssets(space: .personal, assets: fake.assets[.personal] ?? [])
        _ = try await client.reconcileDelta(space: .personal)
        #expect(await ds.resolve([70], generation: ds.generation, shown: [:])?.map(\.id) == [70])
    }

    @Test func anotherSourceStartsWithoutTheCountOfTheOneBefore() async {
        let (ds, fake) = await library(10)
        fake.assetCountError = .Network(message: "x")
        await ds.setSpace(.shared)
        #expect(ds.totalCount == 0)
        #expect(ds.dateSections == nil)
    }

    /// Half of the new photos came before the open one, half after it: it moved
    /// by 500, and neither to its old page nor by the whole change.
    @Test func aReloadInPlaceFindsAPhotoThatMovedByAnotherNumberThanTheChange() async {
        let (ds, fake) = await library(2000)
        await ds.loadWindow(offset: 700, limit: 50)
        fake.assets[.personal]?.append(contentsOf: (8000..<8500).map { asset(Int64($0)) })
        fake.assets[.personal]?.insert(contentsOf: (5000..<5500).map { asset(Int64($0)) }, at: 0)
        var (place, gone): (Int?, Int?) = (nil, 0)
        fake.assets[.personal]?.removeAll { $0.id == 721 }
        #expect(await ds.reload(keeping: { ([720, 721], []) }) {
            (place, gone) = ($0.place(ofOldPlace: 720), $0.place(ofOldPlace: 721))
        })
        #expect(place == 1220)
        #expect(ds.residentItem(at: 1220)?.id == 720)
        #expect(gone == nil)
    }

    /// The user scrolls and clicks while the new pages are read.
    @Test func aReloadInPlaceAlsoFollowsWhatIsChosenMeanwhile() async {
        let (ds, fake) = await library(1000)
        await ds.loadWindow(offset: 700, limit: 50)
        fake.assets[.personal]?.insert(asset(5000), at: 0)
        var (asked, place): (Int, Int?) = (0, nil)
        #expect(await ds.reload(keeping: {
            asked += 1
            return (asked == 1 ? [0] : [720], [])
        }) { place = $0.place(ofOldPlace: 720) })
        #expect(place == 721)
    }

    /// The ids of a selection can become known during the last read. Those
    /// photos were not looked for, so they must not count as gone.
    @Test func aReloadInPlaceStartsOverWhenAPhotoIsNamedTooLate() async {
        let (ds, fake) = await library(1000)
        await ds.loadWindow(offset: 0, limit: 50)
        fake.assets[.personal]?.insert(asset(5000), at: 0)
        var asked = 0
        #expect(await ds.reload(keeping: { ([], []) }, ids: {
            asked += 1
            return asked > 1 ? [700] : []
        }, moved: { _ in Issue.record("nothing moved") }) == false)
        #expect(asked == 2)
        #expect(ds.totalCount == 1000)
    }

    /// A photo moves after it was found and before its page is read.
    @Test func aReloadInPlaceStartsOverWhenAFoundPhotoMovesAgain() async {
        let (ds, fake) = await library(1000)
        await ds.loadWindow(offset: 0, limit: 50)
        fake.onFetchAssets = { offset in
            if offset == 700 { fake.assets[.personal]?.swapAt(700, 900) }
        }
        #expect(await ds.reload(keeping: { ([], []) }, ids: { [700] }, moved: { _ in
            Issue.record("nothing moved")
        }) == false)
    }

    /// An open photo whose page is still on its way is not gone.
    @Test func aPlaceWithoutAPhotoStaysInAReloadInPlace() async {
        let (ds, _) = await library(1000)
        var (place, past): (Int?, Int?) = (nil, 0)
        #expect(await ds.reload(keeping: { ([300], []) }) {
            (place, past) = ($0.place(ofOldPlace: 300), $0.place(ofOldPlace: 1000))
        })
        #expect(place == 300)
        #expect(past == nil)
    }

    @Test func aReloadInPlaceChangesNothingWhenTheIndexChangesWhileItReads() async {
        let (ds, fake) = await library(200)
        await ds.loadWindow(offset: 0, limit: 50)
        let before = ds.generation
        let new = asset(900)
        // At the end: no photo is seen twice, only the count tells.
        fake.onFetchAssets = { offset in
            if offset == 50, fake.assets[.personal]?.last?.id != 900 { fake.assets[.personal]?.append(new) }
        }
        #expect(await ds.reload(keeping: { ([3], []) }) { _ in Issue.record("taken over") } == false)
        #expect(ds.generation == before)
        #expect(ds.totalCount == 200)
    }

    @Test func aReloadInPlaceWorksForAQuickFilter() async {
        let (ds, fake) = await library(10)
        await ds.setFilter(space: .personal, query: FilterQuery())
        await ds.loadWindow(offset: 0, limit: 50)
        fake.assets[.personal]?.insert(asset(900), at: 0)
        var place: Int?
        #expect(await ds.reload(keeping: { ([4], []) }) { place = $0.place(ofOldPlace: 4) })
        #expect(place == 5)
        #expect(ds.totalCount == 11)
        #expect(ds.dateSections == nil)
    }

    // MARK: - Count for the user

    @Test(arguments: [(1, "1 item"), (0, "0 items"), (1200, "\(1200.formatted()) items")])
    func aLibraryKnowsItsCount(count: Int, text: String) async {
        let (ds, _) = await library(count)
        #expect(ds.countText == text)
    }

    @Test func anAlbumClaimsNoMoreThanIsKnown() async {
        let (ds, _) = await album(15)
        #expect(ds.countText == "10+ items")
        await ds.loadWindow(offset: 10, limit: 10)
        #expect(ds.countText == "15 items")
        await ds.setSearch("dog")
        #expect(ds.countText == nil)
    }

    /// The user selected all after the last look at the places.
    @Test func aReloadInPlaceStartsOverWhenTheWholeListIsWantedTooLate() async {
        let (ds, _) = await library(100)
        var asked = 0
        #expect(await ds.reload(keeping: { ([], []) }, everywhere: {
            asked += 1
            return asked > 1
        }, moved: { _ in Issue.record("nothing moved") }) == false)
        #expect(asked == 2)
    }

    /// Two photos change places between the page on screen and the whole list.
    /// Neither the count nor the days tell.
    @Test func aReloadInPlaceNeedsPagesThatAgreeWithTheWholeList() async {
        let (ds, fake) = await library(100)
        var reads = 0
        fake.onFetchAssets = { _ in
            reads += 1
            if reads == 2 { fake.assets[.personal]?.swapAt(0, 1) }
        }
        #expect(await ds.reload(keeping: { ([], []) }, everywhere: { true }, moved: { _ in
            Issue.record("nothing moved")
        }) == false)
        #expect(reads == 2)
    }

    /// A photo that is there twice means that the index changed meanwhile.
    @Test func idsAreOnlyReadFromAListThatHoldsStill() async {
        let (ds, fake) = await library(100)
        #expect(await ds.readIds() == (0..<100).map { Int64($0) })
        fake.assets[.personal]?[50] = asset(1)
        #expect(await ds.readIds() == nil)
        #expect(await ds.reload(keeping: { ([], []) }, everywhere: { true }, moved: { _ in }) == false)
        await ds.setSearch("dog")
        #expect(await ds.readIds() == nil)
    }

    // MARK: - Reading a live source to its end

    private func album(_ count: Int) async -> (WindowedDataSource, FakePhotosCore) {
        let fake = FakePhotosCore()
        fake.assetsForCollection[.tag(id: 1)] = (0..<count).map { asset(Int64($0)) }
        let ds = WindowedDataSource(client: PhotosCoreClient(core: fake), space: .personal, pageSize: 10)
        await ds.setCollection(.tag(id: 1))
        _ = await ds.loadWindow(offset: 0, limit: 10)
        return (ds, fake)
    }

    /// 20 is a multiple of the page size: only an empty page shows the end.
    @Test(arguments: [0, 7, 20, 35]) func aLiveSourceIsReadToItsEnd(count: Int) async {
        let (ds, _) = await album(count)
        #expect(await ds.loadToEnd())
        #expect(ds.totalCount == count)
        #expect((0..<count).allSatisfy { ds.residentItem(at: $0) != nil })
    }

    @Test func aPageThatCannotBeReadIsNotTheEnd() async {
        let (ds, fake) = await album(35)
        fake.fetchAssetsForResult = .failure(.Network(message: "offline"))
        #expect(await ds.loadToEnd() == false)
        fake.fetchAssetsForResult = nil
        #expect(await ds.loadToEnd())
        #expect(ds.totalCount == 35)
    }

    /// After a reload the list can be longer, so the old end does not count.
    @Test func aReloadForgetsTheEnd() async {
        let (ds, fake) = await album(7)
        fake.assetsForCollection[.tag(id: 1)] = (0..<25).map { asset(Int64($0)) }
        await ds.reload()
        #expect(await ds.loadToEnd())
        #expect(ds.totalCount == 25)
    }

    @Test func anotherSourceMeanwhileEndsTheReading() async {
        let fake = FakePhotosCore()
        fake.assetsForKeyword["dog"] = (0..<35).map { asset(Int64($0)) }
        let ds = WindowedDataSource(client: PhotosCoreClient(core: fake), space: .personal, pageSize: 10)
        await ds.setSearch("dog")
        _ = await ds.loadWindow(offset: 0, limit: 10)
        // The other one has the same page loaded, so only the change tells.
        fake.assetsForCollection[.tag(id: 1)] = (0..<35).map { asset(Int64($0)) }
        fake.onSearchCall = {
            fake.onSearchCall = nil
            await ds.setCollection(.tag(id: 1))
            await ds.loadWindow(offset: 0, limit: 20)
        }
        #expect(await ds.loadToEnd() == false)
    }

    /// An open photo behind the first page is still there after a reload.
    @Test func aLiveSourceIsReadOnlyUpToTheOpenPhoto() async {
        let (ds, fake) = await album(95)
        await ds.reload()
        #expect(await ds.loadToEnd(orTo: 25))
        #expect(ds.residentItem(at: 25)?.id == 25)
        #expect(ds.residentItem(at: 30) == nil, "no more than needed")
        // The photo is gone: the whole list is read, and that is the answer.
        fake.assetsForCollection[.tag(id: 1)] = (0..<12).map { asset(Int64($0)) }
        await ds.reload()
        #expect(await ds.loadToEnd(orTo: 25))
        #expect(ds.residentItem(at: 25) == nil)
        #expect(ds.totalCount == 12)
    }

    @Test func aPageThatCannotBeReadIsToldUntilAllAreThere() async {
        let fake = FakePhotosCore()
        fake.assets[.personal] = (0..<30).map { asset(Int64($0)) }
        let ds = WindowedDataSource(client: PhotosCoreClient(core: fake), space: .personal, pageSize: 10)
        await ds.refreshCount()
        await ds.loadWindow(offset: 0, limit: 10)
        #expect(ds.pageError == nil)

        fake.fetchAssetsError = .Storage(message: "locked")
        await ds.loadWindow(offset: 10, limit: 10)
        await ds.loadWindow(offset: 20, limit: 10)
        #expect(ds.pageError == "Local storage problem. locked")
        #expect(ds.totalCount == 30, "the grid stays")

        fake.fetchAssetsError = nil
        await ds.loadWindow(offset: 10, limit: 10)
        #expect(ds.pageError != nil, "one page is still missing")
        await ds.retryFailedPages()
        #expect(ds.pageError == nil)
        #expect(ds.residentItem(at: 29) != nil)

        fake.fetchAssetsError = .Storage(message: "locked")
        await ds.loadWindow(offset: 0, limit: 10)
        #expect(ds.pageError != nil)
        fake.fetchAssetsError = nil
        await ds.setSpace(.shared)
        #expect(ds.pageError == nil, "it was about another list")
    }
}
