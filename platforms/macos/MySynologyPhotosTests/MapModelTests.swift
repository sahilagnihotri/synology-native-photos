import Testing
import Foundation
import PhotosCore
@testable import MySynologyPhotos

/// Exercises the Map's model layer against `FakePhotosCore` (scripted via
/// `locatedAssetsResult` / `lastLocatedAssetsSpace`): it loads the located
/// assets for the active space, exposes them as plottable annotations, drops
/// rows with no coordinate, and stays graceful on an empty or failed load.
/// The AppKit `MKMapView` wrapper is not exercised here (user-verified).
@MainActor
struct MapModelTests {
    /// Builds an `Asset` with an optional coordinate via the full generated
    /// initializer, since the test fixture shim always defaults lat/lon to nil.
    @Test func aDeleteLeavesTheOtherPhotosOfAnOpenClusterInOrder() {
        let photos = [3, 1, 2].map { asset(id: $0, latitude: 1, longitude: 1) }
        #expect(MapModel.left(of: photos, without: [1, 99])?.map(\.id) == [3, 2])
        #expect(MapModel.left(of: photos, without: [])?.map(\.id) == [3, 1, 2])
        #expect(MapModel.left(of: photos, without: [1, 2, 3]) == nil, "the map comes back")
    }

    private func asset(id: Int64, latitude: Double?, longitude: Double?) -> Asset {
        Asset(
            id: id,
            unitId: id,
            cacheKey: "key\(id)",
            filename: "IMG_\(id).jpg",
            mediaKind: .photo,
            takenAt: 1_600_000_000 + id,
            addedAt: nil,
            width: 4000,
            height: 3000,
            fileSize: 1_000,
            space: .personal,
            serverVersion: nil,
            rating: 0,
            description: "",
            camera: "",
            aperture: "",
            exposureTime: "",
            focalLength: "",
            iso: "",
            lens: "",
            duration: "",
            framerate: "",
            videoCodec: "",
            containerType: "",
            latitude: latitude,
            longitude: longitude)
    }

    @Test func loadsLocatedAssetsForTheCurrentSpace() async {
        let fake = FakePhotosCore()
        fake.locatedAssetsResult = .success([
            asset(id: 1, latitude: 59.91, longitude: 10.75),
            asset(id: 2, latitude: 51.50, longitude: -0.12),
        ])
        let model = MapModel(client: PhotosCoreClient(core: fake))

        await model.load(space: .personal)

        #expect(model.hasLoaded)
        #expect(model.annotations.count == 2)
        #expect(model.errorMessage == nil)
        #expect(fake.locatedAssetsCallCount == 1)
        #expect(fake.lastLocatedAssetsSpace == .personal)
    }

    /// R5-12: (0,0), NaN and out of range coordinates are not plottable.
    @Test func dropsNullIslandNaNAndOutOfRangeCoordinates() async {
        let fake = FakePhotosCore()
        fake.locatedAssetsResult = .success([
            asset(id: 1, latitude: 0, longitude: 0),
            asset(id: 2, latitude: 91, longitude: 10),
            asset(id: 3, latitude: .nan, longitude: 5),
            asset(id: 4, latitude: 10, longitude: 181),
            asset(id: 5, latitude: 59.91, longitude: 10.75),
        ])
        let model = MapModel(client: PhotosCoreClient(core: fake))

        await model.load(space: .personal)

        #expect(model.annotations.map(\.asset.id) == [5])
    }

    @Test func exposesEachLocatedAssetAsAnAnnotationCarryingItsCoordinate() async {
        let fake = FakePhotosCore()
        fake.locatedAssetsResult = .success([
            asset(id: 7, latitude: 59.91, longitude: 10.75),
        ])
        let model = MapModel(client: PhotosCoreClient(core: fake))

        await model.load(space: .personal)

        let annotation = model.annotations.first
        #expect(annotation?.asset.id == 7)
        #expect(annotation?.latitude == 59.91)
        #expect(annotation?.longitude == 10.75)
        #expect(annotation?.coordinate.latitude == 59.91)
        #expect(annotation?.coordinate.longitude == 10.75)
        #expect(annotation?.id == 7)
    }

    @Test func dropsRowsThatHaveNoCoordinate() async {
        // A row missing latitude or longitude cannot be plotted, so it must be
        // filtered out even if the core hands one back.
        let fake = FakePhotosCore()
        fake.locatedAssetsResult = .success([
            asset(id: 1, latitude: 59.91, longitude: 10.75),
            asset(id: 2, latitude: nil, longitude: 10.75),
            asset(id: 3, latitude: 51.50, longitude: nil),
        ])
        let model = MapModel(client: PhotosCoreClient(core: fake))

        await model.load(space: .personal)

        #expect(model.annotations.count == 1)
        #expect(model.annotations.first?.asset.id == 1)
    }

    @Test func handlesAnEmptyLocatedSetGracefully() async {
        // The graceful empty state that matters right after an upgrade that
        // re-crawls: loaded, empty, and NOT an error.
        let fake = FakePhotosCore()
        fake.locatedAssetsResult = .success([])
        let model = MapModel(client: PhotosCoreClient(core: fake))

        await model.load(space: .personal)

        #expect(model.hasLoaded)
        #expect(model.annotations.isEmpty)
        #expect(model.errorMessage == nil)
    }

    @Test func loadsForTheRequestedSpace() async {
        let fake = FakePhotosCore()
        fake.locatedAssetsResult = .success([])
        let model = MapModel(client: PhotosCoreClient(core: fake))

        await model.load(space: .shared)

        #expect(fake.lastLocatedAssetsSpace == .shared)
        #expect(model.loadedSpace == .shared)
    }

    @Test func recordsAMessageAndStaysEmptyOnFailure() async {
        let fake = FakePhotosCore()
        fake.locatedAssetsResult = .failure(.Network(message: "offline"))
        let model = MapModel(client: PhotosCoreClient(core: fake))

        await model.load(space: .personal)

        #expect(model.hasLoaded)
        #expect(model.annotations.isEmpty)
        #expect(model.errorMessage != nil)
    }

    @Test func aFailedReloadKeepsThePinsAndTheNextOneClearsTheError() async {
        let fake = FakePhotosCore()
        fake.locatedAssetsResult = .success([asset(id: 1, latitude: 59.91, longitude: 10.75)])
        let model = MapModel(client: PhotosCoreClient(core: fake))
        await model.load(space: .personal)
        fake.locatedAssetsResult = .failure(.Network(message: "offline"))
        await model.load(space: .personal)
        #expect(model.annotations.count == 1)
        #expect(model.errorMessage != nil)
        fake.locatedAssetsResult = .success([])
        await model.load(space: .personal)
        #expect(model.annotations.isEmpty)
        #expect(model.errorMessage == nil)
    }

    @Test func pinsOfOneSpaceAreNotShownForTheOther() async {
        let fake = FakePhotosCore()
        fake.locatedAssetsResult = .success([asset(id: 1, latitude: 59.91, longitude: 10.75)])
        let model = MapModel(client: PhotosCoreClient(core: fake))
        await model.load(space: .personal)
        fake.locatedAssetsResult = .failure(.Network(message: "offline"))
        await model.load(space: .shared)
        #expect(model.annotations.isEmpty)
        #expect(model.errorMessage != nil)
    }

    @Test func pinsOfTheLastAccountAreNotShown() async {
        let fake = FakePhotosCore(), client = PhotosCoreClient(core: fake)
        fake.locatedAssetsResult = .success([asset(id: 1, latitude: 59.91, longitude: 10.75)])
        fake.onLocatedAssets = { [watch = client.sessionWatch] _ in watch.advance() }
        let model = MapModel(client: client)
        await model.load(space: .personal)
        #expect(model.annotations.isEmpty && !model.hasLoaded)
    }

    @Test func newPhotosDoNotMoveTheMap() {
        #expect(PhotoMapView.isOtherSet([], [1, 2]))
        #expect(PhotoMapView.isOtherSet([1, 2], [3]))
        #expect(!PhotoMapView.isOtherSet([1, 2], [3, 2, 1]))
    }

    @Test func afterAnUnclearDeleteTheClusterAsksTheLibrary() async {
        let fake = FakePhotosCore()
        let client = PhotosCoreClient(core: fake)
        let cluster = [asset(id: 1, latitude: 1, longitude: 1), asset(id: 2, latitude: 1, longitude: 1)]
        fake.locatedAssetsResult = .success([cluster[1], asset(id: 3, latitude: 5, longitude: 5)])
        #expect(await MapModel.gone(from: cluster, space: .shared, client: client) == [1])
        #expect(fake.lastLocatedAssetsSpace == .shared)
        // Not readable: nothing is known to be gone.
        fake.locatedAssetsResult = .failure(.Storage(message: "locked"))
        #expect(await MapModel.gone(from: cluster, space: .shared, client: client).isEmpty)
    }
}
