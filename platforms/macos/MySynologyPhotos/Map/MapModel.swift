import Foundation
import CoreLocation
import PhotosCore

/// One located photo plotted on the map: the asset plus its resolved
/// coordinate. Kept as a plain value type (not the AppKit `MKAnnotation`
/// class) so the model layer, and its tests, never have to touch MapKit;
/// `PhotoMapView` wraps each of these in an `MKAnnotation` when it builds
/// the map.
struct PhotoAnnotationData: Identifiable {
    let asset: Asset
    let latitude: Double
    let longitude: Double

    var id: Int64 { asset.id }
    var coordinate: CLLocationCoordinate2D {
        CLLocationCoordinate2D(latitude: latitude, longitude: longitude)
    }
}

/// Backs the Map view: loads every located photo in a space through
/// `locatedAssets(space:)` and exposes them as annotation data for the map.
///
/// A local-index read (no crawl barrier, no windowing): the located set is
/// bounded by however many of the user's photos carry GPS, which is far
/// smaller than the whole library, so the whole set is fetched at once the
/// way the discovery tile lists are.
///
/// GRACEFUL EMPTY STATE: the GPS columns are populated by the crawl, and
/// were added in a `requires_recrawl` schema step, so on the first launch
/// after that upgrade `locatedAssets` can briefly return nothing while the
/// re-crawl repopulates lat/lon. `hasLoaded` lets the view tell "still
/// loading" from "loaded and genuinely empty" so that transient window
/// shows the calm empty state, never an error.
@MainActor
@Observable
final class MapModel {
    private let client: PhotosCoreClient

    /// The located photos, newest first (the order the core returns), each
    /// carrying a non-nil coordinate. Rows the core returns without a usable
    /// coordinate are filtered out here so every annotation is plottable.
    private(set) var annotations: [PhotoAnnotationData] = []
    /// True once at least one load has completed, so the view can distinguish
    /// "not loaded yet" (spinner) from "loaded and empty" (empty state).
    private(set) var hasLoaded = false
    /// The space the annotations belong to.
    private(set) var loadedSpace: Space?
    /// Why the last load failed. Pins read before stay.
    private(set) var errorMessage: String?

    init(client: PhotosCoreClient) {
        self.client = client
    }

    /// Loads (or reloads) the located photos for `space`. Filters out any row
    /// missing a latitude or longitude so every published annotation is
    /// plottable.
    func load(space: Space) async {
        if loadedSpace != space {
            loadedSpace = space
            annotations = []
            hasLoaded = false
            errorMessage = nil
        }
        let epoch = client.sessionWatch.epoch
        // The user can change the space or the account while this reads.
        func isCurrent() -> Bool { loadedSpace == space && epoch == client.sessionWatch.epoch }
        do {
            let assets = try await client.locatedAssets(space: space)
            guard isCurrent() else { return }
            annotations = assets.compactMap { asset in
                guard let latitude = asset.latitude, let longitude = asset.longitude else { return nil }
                // A (0,0) "no fix" default, NaN or an out of range value is not a
                // real place and would zoom the map out around one stray pin.
                guard latitude.isFinite, longitude.isFinite,
                      (-90...90).contains(latitude), (-180...180).contains(longitude),
                      !(latitude == 0 && longitude == 0) else { return nil }
                return PhotoAnnotationData(asset: asset, latitude: latitude, longitude: longitude)
            }
            errorMessage = nil
        } catch {
            guard isCurrent() else { return }
            errorMessage = (error as? CoreError)?.userMessage ?? "Could not load the map."
        }
        hasLoaded = true
    }

    /// What an open cluster shows after a delete, or nil when nothing is left
    /// and the map comes back.
    static func left(of photos: [Asset], without gone: [Int64]) -> [Asset]? {
        let gone = Set(gone)
        let left = photos.filter { !gone.contains($0.id) }
        return left.isEmpty ? nil : left
    }

    /// The photos of an open cluster that the library no longer has. Read after
    /// a sync, when the NAS did not say what a delete removed. Empty when the
    /// library cannot be read: then nothing is known to be gone.
    static func gone(from photos: [Asset], space: Space, client: PhotosCoreClient) async -> [Int64] {
        guard let left = try? await client.locatedAssets(space: space) else { return [] }
        return Array(Set(photos.map(\.id)).subtracting(left.map(\.id)))
    }
}
