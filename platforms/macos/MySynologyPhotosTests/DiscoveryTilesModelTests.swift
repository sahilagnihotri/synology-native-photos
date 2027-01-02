import Testing
import PhotosCore
@testable import MySynologyPhotos

@MainActor
struct DiscoveryTilesModelTests {
    @Test func loadPopulatesTilesAndRoutesToTilesOnSuccess() async {
        let fake = FakePhotosCore()
        fake.peopleResult = .success([
            Person(id: 1, name: "", itemCount: 3, coverUnitId: 100, show: true),
            Person(id: 2, name: "Sahil", itemCount: 7, coverUnitId: nil, show: true),
        ])
        let model = DiscoveryTilesModel(client: PhotosCoreClient(core: fake), kind: .people)
        await model.load()
        #expect(model.route == .tiles)
        #expect(model.tiles.count == 2)
        #expect(fake.fetchPeopleCallCount == 1)
    }

    @Test func loadRoutesToEmptyWhenNoRowsComeBack() async {
        let fake = FakePhotosCore()
        fake.tagsResult = .success([])
        let model = DiscoveryTilesModel(client: PhotosCoreClient(core: fake), kind: .tags)
        await model.load()
        #expect(model.route == .empty)
        #expect(model.tiles.isEmpty)
    }

    @Test func loadRoutesToFailedOnCoreError() async {
        let fake = FakePhotosCore()
        fake.placesResult = .failure(.Network(message: "offline"))
        let model = DiscoveryTilesModel(client: PhotosCoreClient(core: fake), kind: .places)
        await model.load()
        guard case .failed = model.route else {
            Issue.record("expected .failed, got \(model.route)")
            return
        }
        #expect(model.tiles.isEmpty)
    }

    @Test func loadFetchesSubjectsForSubjectsKind() async {
        let fake = FakePhotosCore()
        fake.subjectsResult = .success([Subject(id: 103, name: "Food", itemCount: 2)])
        let model = DiscoveryTilesModel(client: PhotosCoreClient(core: fake), kind: .subjects)
        await model.load()
        #expect(model.route == .tiles)
        #expect(fake.fetchSubjectsCallCount == 1)
        #expect(model.tiles.first?.collection == .subject(id: 103))
    }

    @Test func loadFetchesAlbumsForAlbumsKind() async {
        let fake = FakePhotosCore()
        fake.liveAlbumsResult = .success([
            Album(id: 5, name: "Trip", itemCount: 42, coverCacheKey: "COVER5", coverUnitId: 55805, isShared: false, isSmart: false, space: .personal),
        ])
        let model = DiscoveryTilesModel(client: PhotosCoreClient(core: fake), kind: .albums)
        await model.load()
        #expect(model.route == .tiles)
        #expect(fake.fetchLiveAlbumsCallCount == 1)
        #expect(model.tiles.first?.collection == .album(id: 5))
    }

    @Test func reloadStartsFromLoadingBeforeSettling() async {
        let fake = FakePhotosCore()
        fake.peopleResult = .success([Person(id: 1, name: "A", itemCount: 1, coverUnitId: nil, show: true)])
        let model = DiscoveryTilesModel(client: PhotosCoreClient(core: fake), kind: .people)
        #expect(model.route == .loading, "a freshly constructed model has not fetched yet")
        await model.load()
        #expect(model.route == .tiles)
    }

    private func album(_ id: Int64, smart: Bool = false, shared: Bool = false) -> Album {
        Album(id: id, name: "A\(id)", itemCount: 1, coverCacheKey: nil, coverUnitId: nil, isShared: shared, isSmart: smart, space: .personal)
    }

    @Test func albumsAfterTheFirstPageAreLoadedToo() async {
        let fake = FakePhotosCore()
        fake.liveAlbumsResult = .success((1...501).map { album($0) })
        let model = DiscoveryTilesModel(client: PhotosCoreClient(core: fake), kind: .albums)
        await model.load()
        #expect(model.tiles.count == 501)
    }

    @Test(arguments: [DiscoveryKind.people, .places, .subjects, .tags])
    func whatComesAfterTheFirstPageIsLoadedToo(kind: DiscoveryKind) async {
        let fake = FakePhotosCore(), ids = (1...501).map { Int64($0) }
        fake.peopleResult = .success(ids.map { Person(id: $0, name: "P", itemCount: 1, coverUnitId: nil, show: true) })
        fake.placesResult = .success(ids.map { Place(id: $0, name: "P", country: "", firstLevel: "", secondLevel: "", itemCount: 1) })
        fake.subjectsResult = .success(ids.map { Subject(id: $0, name: "S", itemCount: 1) })
        fake.tagsResult = .success(ids.map { Tag(id: $0, name: "T", itemCount: 1) })
        let model = DiscoveryTilesModel(client: PhotosCoreClient(core: fake), kind: kind)
        await model.load()
        #expect(model.tiles.map(\.id) == ids)
    }

    /// The hidden ones still count for where the next page starts.
    @Test func peopleHiddenInDsmAreNotShown() async {
        let fake = FakePhotosCore()
        fake.peopleResult = .success((1...501).map { Person(id: $0, name: "P", itemCount: 1, coverUnitId: nil, show: $0 > 2) })
        let model = DiscoveryTilesModel(client: PhotosCoreClient(core: fake), kind: .people)
        await model.load()
        #expect(model.tiles.map(\.id) == (3...501).map { Int64($0) })
    }

    /// An open album takes its title and what can be done with it from here.
    @Test func aFailedReloadKeepsTheTiles() async {
        let fake = FakePhotosCore()
        fake.liveAlbumsResult = .success([album(1)])
        let model = DiscoveryTilesModel(client: PhotosCoreClient(core: fake), kind: .albums)
        await model.load()
        fake.liveAlbumsResult = .failure(.Network(message: "offline"))
        await model.load()
        #expect(model.tiles.map(\.id) == [1])
        #expect(model.route == .failed(message: CoreError.Network(message: "offline").userMessage))
    }

    /// The list loads again after a change, also while it is still loading.
    @Test func aSlowOlderAnswerDoesNotReplaceANewerOne() async {
        let fake = FakePhotosCore(), gate = Gate()
        fake.liveAlbumsResult = .success([album(1), album(2)])
        fake.onFetchAlbums = { await gate.pass() }
        let model = DiscoveryTilesModel(client: PhotosCoreClient(core: fake), kind: .albums)
        let older = Task { await model.load() }
        await waitUntil { gate.isWaiting }
        fake.onFetchAlbums = nil
        fake.liveAlbumsResult = .success([album(2)])
        await model.load()
        gate.open()
        await older.value
        #expect(model.tiles.map(\.id) == [2])
    }

    @Test func onlyAnOrdinaryAlbumCanBeChanged() {
        #expect(DiscoveryTile(album: album(1)).canChange)
        #expect(!DiscoveryTile(album: album(1, smart: true)).canChange)
        #expect(!DiscoveryTile(album: album(1, shared: true)).canChange)
        #expect(!DiscoveryTile(tag: Tag(id: 1, name: "t", itemCount: 1)).canChange)
    }
}
