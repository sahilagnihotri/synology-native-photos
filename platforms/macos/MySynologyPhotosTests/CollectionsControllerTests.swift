import AppKit
import Testing
import PhotosCore
@testable import MySynologyPhotos

@MainActor
struct CollectionsControllerTests {
    private final class Log { var changes: [CollectionsController.Change] = []; var account = 1 }

    private func make() -> (CollectionsController, FakePhotosCore, Log) {
        let fake = FakePhotosCore(), log = Log()
        let controller = CollectionsController(
            client: PhotosCoreClient(core: fake), status: ActionStatus(account: { log.account }))
        controller.onChanged = { log.changes.append($0) }
        return (controller, fake, log)
    }

    private func album(_ id: Int64, _ name: String = "Trip", smart: Bool = false, shared: Bool = false) -> Album {
        Album(id: id, name: name, itemCount: 1, coverCacheKey: nil, coverUnitId: nil, isShared: shared, isSmart: smart, space: .personal)
    }
    private func tile(_ id: Int64, smart: Bool = false, shared: Bool = false) -> DiscoveryTile {
        DiscoveryTile(album: album(id, smart: smart, shared: shared))
    }

    // MARK: - Favorites

    @Test func setsAndClearsFavorites() async {
        let (controller, fake, log) = make()
        await controller.setFavorite(true, in: .personal) { [testPhoto(1), testPhoto(2)] }
        #expect(controller.status.notice == "2 items added to Favorites")
        await controller.setFavorite(false, in: .personal) { [testPhoto(1)] }
        #expect(controller.status.notice == "1 item removed from Favorites")
        #expect(fake.collectionCalls == [.favorite([1, 2], true), .favorite([1], false)])
        #expect(log.changes == [.favorites(photosLeft: false), .favorites(photosLeft: true)])
        #expect(!controller.status.isBusy)
    }

    @Test func sharedPhotosAreNeverSent() async {
        let (controller, fake, log) = make()
        await controller.setFavorite(true, in: .shared) { [testPhoto(1, space: .shared)] }
        // The space on screen was Personal, the photos are not.
        await controller.setFavorite(true, in: .personal) { [testPhoto(1, space: .shared)] }
        await controller.remove(from: 5, in: .shared) { [testPhoto(1, space: .shared)] }
        await controller.requestAdd(in: .shared) { [testPhoto(1, space: .shared)] }
        #expect(fake.collectionCalls.isEmpty && log.changes.isEmpty)
        #expect(controller.choice == nil && !controller.status.isBusy)
    }

    @Test func aSelectionThatChangedDoesNothing() async {
        let (controller, fake, log) = make()
        await controller.setFavorite(true, in: .personal) { nil }
        #expect(fake.collectionCalls.isEmpty && log.changes.isEmpty)
        #expect(controller.status.errorMessage == ActionStatus.listChangedMessage)
        #expect(!controller.status.isBusy)
    }

    @Test func aFailureSaysThatAPartMayBeDoneAndStillRefreshes() async {
        let (controller, fake, log) = make()
        fake.collectionChangeResult = .failure(.Network(message: "dropped"))
        await controller.remove(from: 5, in: .personal) { [testPhoto(1), testPhoto(2)] }
        #expect(controller.status.errorMessage == "Network problem. dropped Some of the photos may be done already.")
        #expect(controller.status.notice == nil)
        #expect(log.changes == [.albums(id: 5, photosLeft: true)])
    }

    @Test func aNasWithoutFavoritesDidNothing() async {
        let (controller, fake, _) = make()
        fake.collectionChangeResult = .failure(.CapabilityUnavailable(api: "x"))
        await controller.setFavorite(true, in: .personal) { [testPhoto(1), testPhoto(2)] }
        #expect(controller.status.errorMessage == CoreError.CapabilityUnavailable(api: "x").userMessage)
    }

    @Test func onlyOneChangeRunsAtATime() async {
        let (controller, fake, _) = make()
        let gate = Gate()
        fake.onCollectionCall = { await gate.pass() }
        let first = Task { await controller.setFavorite(true, in: .personal) { [testPhoto(1)] } }
        await waitUntil { gate.isWaiting }
        #expect(controller.status.working == "Adding to Favorites...")
        await controller.setFavorite(false, in: .personal) { [testPhoto(2)] }
        #expect(controller.status.notice == ActionStatus.busyMessage)
        controller.requestNewAlbum()
        controller.requestDelete(tile(5))
        #expect(controller.choice == nil && controller.albumToDelete == nil)
        gate.open()
        await first.value
        #expect(fake.collectionCalls == [.favorite([1], true)])
    }

    @Test func aSignOutMeanwhileEndsItWithoutAWord() async {
        let (controller, fake, log) = make()
        fake.onCollectionCall = { log.account = 2 }
        await controller.setFavorite(true, in: .personal) { [testPhoto(1)] }
        #expect(fake.collectionCalls.count == 1)
        #expect(controller.status.notice == nil && controller.status.errorMessage == nil)
        #expect(log.changes.isEmpty)
    }

    @Test func aSignOutWhileAskedSendsNothing() async {
        let (controller, fake, log) = make()
        await controller.requestAdd(in: .personal) { [testPhoto(1)] }
        log.account = 2
        await controller.create(named: "Trip")
        controller.status.finish()
        controller.requestDelete(tile(5))
        log.account = 3
        await controller.confirmDelete()
        #expect(fake.collectionCalls.isEmpty)
    }

    // MARK: - Albums

    @Test func addsThePhotosThatWereSelectedToTheChosenAlbum() async {
        let (controller, fake, log) = make()
        await controller.requestAdd(in: .personal) { [testPhoto(1), testPhoto(2)] }
        #expect(controller.choice?.title == "Add 2 items to an album")
        #expect(fake.collectionCalls.isEmpty)
        await controller.add(to: tile(5))
        #expect(fake.collectionCalls == [.add(5, [1, 2])])
        #expect(controller.status.notice == "2 items added to \"Trip\"")
        #expect(log.changes == [.albums(id: 5, photosLeft: false)])
        #expect(controller.choice == nil && !controller.status.isBusy)
    }

    @Test func removesFromTheAlbumOnScreen() async {
        let (controller, fake, log) = make()
        await controller.remove(from: 5, in: .personal) { [testPhoto(1)] }
        #expect(fake.collectionCalls == [.remove(5, [1])])
        #expect(controller.status.notice == "1 item removed from the album, and still in your library")
        #expect(log.changes == [.albums(id: 5, photosLeft: true)])
    }

    @Test func offersOrdinaryAlbumsByName() async {
        let (controller, fake, _) = make()
        fake.liveAlbumsResult = .success([album(1, "b 10"), album(2, "B 9"), album(3, smart: true), album(4, shared: true), album(5, "a")])
        await controller.requestAdd(in: .personal) { [testPhoto(1)] }
        await controller.loadAlbums()
        guard case .loaded(let albums) = controller.albumList else { Issue.record("not loaded"); return }
        #expect(albums.map(\.id) == [5, 2, 1])
        fake.liveAlbumsResult = .failure(.Network(message: "off"))
        await controller.loadAlbums()
        #expect(controller.albumList == .failed("Network problem. off"))
    }

    @Test func makesAnEmptyAlbum() async {
        let (controller, fake, log) = make()
        controller.requestNewAlbum()
        #expect(controller.choice?.title == "New Album")
        await controller.create(named: "  ")
        #expect(fake.collectionCalls.isEmpty && controller.choice != nil)
        await controller.create(named: " Trip ")
        #expect(fake.collectionCalls == [.create("Trip")])
        #expect(controller.status.notice == "Album \"Trip\" created")
        #expect(log.changes == [.albums(id: nil, photosLeft: false)])
    }

    @Test func makesAnAlbumFromTheSelection() async {
        let (controller, fake, _) = make()
        await controller.requestAdd(in: .personal) { [testPhoto(1), testPhoto(2)] }
        await controller.create(named: "Trip")
        #expect(fake.collectionCalls == [.create("Trip"), .add(900, [1, 2])])
        #expect(controller.status.notice == "Album \"Trip\" created with 2 items")
    }

    @Test func saysThatTheAlbumIsThereWhenOnlyThePhotosFailed() async {
        let (controller, fake, log) = make()
        fake.collectionChangeResult = .failure(.Network(message: "dropped"))
        await controller.requestAdd(in: .personal) { [testPhoto(1)] }
        await controller.create(named: "Trip")
        #expect(controller.status.errorMessage
            == "The album \"Trip\" was created, but not all photos could be added. Network problem. dropped")
        #expect(log.changes == [.albums(id: nil, photosLeft: false)])
    }

    @Test func aCancelledQuestionChangesNothingAndFreesTheTurn() async {
        let (controller, fake, _) = make()
        await controller.requestAdd(in: .personal) { [testPhoto(1)] }
        controller.cancelChoice()
        #expect(!controller.status.isBusy)
        controller.requestDelete(tile(5))
        controller.cancelDelete()
        await controller.confirmDelete()
        #expect(fake.collectionCalls.isEmpty && !controller.status.isBusy)
    }

    /// The sheet reports its own closing after the answer was taken.
    @Test func theClosingSheetDoesNotEndTheRunningChange() async {
        let (controller, fake, _) = make()
        let gate = Gate()
        fake.onCollectionCall = { await gate.pass() }
        controller.requestNewAlbum()
        let create = Task { await controller.create(named: "Trip") }
        await waitUntil { gate.isWaiting }
        controller.cancelChoice()
        #expect(controller.status.isBusy)
        gate.open()
        await create.value
    }

    @Test func anAlbumIsDeletedOnlyAfterTheQuestion() async {
        let (controller, fake, log) = make()
        controller.requestDelete(tile(5))
        #expect(controller.albumToDelete?.id == 5)
        #expect(fake.collectionCalls.isEmpty)
        #expect(CollectionsController.deleteQuestion(tile(5)) == "Delete the album \"Trip\"? Its photos stay in your library.")
        await controller.confirmDelete()
        #expect(fake.collectionCalls == [.delete(5)])
        #expect(fake.deleteAssetsCallCount == 0)
        #expect(controller.status.notice == "Album \"Trip\" deleted. Its photos are still in your library.")
        #expect(log.changes == [.albums(id: 5, photosLeft: true)])
    }

    @Test func smartAndSharedAlbumsAreLeftAlone() async {
        let (controller, fake, _) = make()
        controller.requestDelete(tile(5, smart: true))
        controller.requestDelete(tile(6, shared: true))
        #expect(controller.albumToDelete == nil && !controller.status.isBusy)
        await controller.requestAdd(in: .personal) { [testPhoto(1)] }
        await controller.add(to: tile(6, shared: true))
        #expect(fake.collectionCalls.isEmpty)
        #expect(controller.choice != nil)
    }

    @Test func onlyTheListThatChangedLoadsAgain() {
        typealias Change = CollectionsController.Change
        #expect(Change.albums(id: 5, photosLeft: true).affects(.album(id: 5)))
        #expect(!Change.albums(id: 5, photosLeft: true).affects(.album(id: 6)))
        #expect(Change.albums(id: 5, photosLeft: false).affects(.album(id: 5)))
        #expect(Change.favorites(photosLeft: true).affects(.favorites))
        #expect(Change.favorites(photosLeft: false).affects(.favorites))
        #expect(!Change.favorites(photosLeft: true).affects(nil))
        #expect(!Change.albums(id: nil, photosLeft: false).affects(nil))
        #expect(!Change.favorites(photosLeft: false).photosMayBeGone, "an open photo stays")
        #expect(Change.albums(id: 5, photosLeft: true).photosMayBeGone)
    }

    // MARK: - What is offered

    private func offered(
        _ hasPhotos: Bool = true, _ space: Space = .personal, _ shown: DiscoveryCollection? = nil, ordinary: Bool = true
    ) -> PhotoActionAvailability {
        .compute(hasPhotos: hasPhotos, space: space, collection: shown, albumCanChange: ordinary)
    }

    @Test func offersOnlyWhatApplies() {
        #expect(offered(false) == PhotoActionAvailability())
        #expect(offered(true, .shared) == PhotoActionAvailability(canSaveCopy: true))
        #expect(offered() == PhotoActionAvailability(canSaveCopy: true, canAddToFavorites: true, canAddToAlbum: true))
        #expect(offered(true, .personal, .favorites)
            == PhotoActionAvailability(canSaveCopy: true, canRemoveFromFavorites: true, canAddToAlbum: true))
        #expect(offered(true, .personal, .album(id: 5)).canRemoveFromAlbum)
        #expect(!offered(true, .personal, .album(id: 5), ordinary: false).canRemoveFromAlbum)
        #expect(!offered(true, .personal, .person(id: 5)).canRemoveFromAlbum)
    }

    @Test func theRightClickMenuHasWhatAppliesAndRunsIt() {
        var ran: [String] = []
        let actions = PhotoActions(saveCopy: { ran.append("save") }, removeFromFavorites: { ran.append("unfavorite") })
        let items = actions.menuItems()
        #expect(items.map(\.title) == ["Save a Copy...", "Remove from Favorites"])
        for item in items {
            if let action = item.action { NSApplication.shared.sendAction(action, to: item.target, from: item) }
        }
        #expect(ran == ["save", "unfavorite"])
        #expect(PhotoActions().menuItems().isEmpty)
    }

    @Test func theGridPutsThemBetweenOpenAndDelete() {
        let client = PhotosCoreClient(core: FakePhotosCore())
        let grid = PhotoGridController(
            dataSource: WindowedDataSource(client: client, space: .personal), cache: ThumbnailCache(client: client), client: client)
        #expect(grid.makeContextMenu().items.map(\.title) == ["Open", "", "Delete", "Undo Delete"])
        grid.photoMenuItems = { PhotoActions(saveCopy: {}).menuItems() }
        #expect(grid.makeContextMenu().items.map(\.title) == ["Open", "", "Save a Copy...", "", "Delete", "Undo Delete"])
    }
}
