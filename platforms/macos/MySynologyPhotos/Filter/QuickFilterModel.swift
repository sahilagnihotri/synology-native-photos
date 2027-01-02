import Foundation
import PhotosCore

/// Holds the in-memory selection for the library grid's Quick Filter popover
/// (file type, a date-taken range, a minimum rating, and the People /
/// Geolocation clusters) and maps it to the `FilterQuery` the data source and
/// core understand.
///
/// Read-only, no saved filters per the brief: this only ever holds the current
/// selection, never persists it. Applying builds a `FilterQuery` from
/// `currentQuery`; clearing drops the selection and the grid returns to the
/// plain library.
///
/// Unlike file type / date / rating (which map directly onto local-index
/// columns and need nothing fetched), the People and Geolocation facets are
/// populated from the NAS: `loadFacets` fills `people`/`places` from
/// `fetchPeople`/`fetchPlaces` when the popover opens (this account has 0
/// people and few/one geo region, so the lists are commonly empty, matching
/// Synology's "No conditions available").
@MainActor
@Observable
final class QuickFilterModel {
    /// The file-type selection. `nil` means All (no file-type constraint);
    /// `MediaKind.unknown` is never offered in the UI.
    var mediaKind: MediaKind?
    /// The "at least this many stars" floor, 1...5, or `nil` for All (any
    /// rating, including unrated).
    var minRating: UInt8?
    /// The user's selected start of the date range, inclusive. `nil` means no
    /// lower bound.
    var startDate: Date?
    /// The user's selected end of the date range, inclusive. `nil` means no
    /// upper bound.
    var endDate: Date?
    /// The selected People cluster id, or `nil` for Any. Selecting one routes
    /// the filter server-side (see `FilterQuery.usesServerFilter`).
    var personId: Int64?
    /// The selected Geolocation cluster id, or `nil` for Any. Also routes the
    /// filter server-side.
    var geocodingId: Int64?

    /// The People clusters offered in the popover, loaded from the NAS. Empty
    /// until `loadFacets` runs (and commonly empty afterward on this account).
    private(set) var people: [Person] = []
    /// The Geolocation clusters offered in the popover, loaded from the NAS.
    private(set) var places: [Place] = []
    /// Whether `loadFacets` has completed at least once, so the popover can
    /// tell "still loading" apart from "loaded, but genuinely empty".
    private(set) var facetsLoaded = false
    /// Why a list could not be read. Without it that would look like none.
    private(set) var peopleError: String?
    private(set) var placesError: String?
    @ObservationIgnored private var account = 0

    init() {}

    /// Whether any facet is currently selected. Drives the filter bar's active
    /// (filled) icon and whether Apply does anything.
    var hasActiveFilter: Bool { currentQuery.isActive }

    /// Whether a server-side (People/Geolocation) facet is selected, so the
    /// popover can disable the file-type and rating controls (which do not
    /// combine with a server filter) and show the explanatory hint.
    var usesServerFilter: Bool { personId != nil || geocodingId != nil }

    /// Loads the People and Geolocation cluster lists from the NAS for the
    /// popover to offer. Called when the popover opens. A list that cannot be
    /// read never blocks the rest of the filter: what was loaded before stays,
    /// and the error is told in its place when there is nothing. `facetsLoaded`
    /// flips true once both attempts finish regardless of outcome.
    func loadFacets(using client: PhotosCoreClient) async {
        let asked = account
        let people = await Self.read { try await client.fetchPeople(offset: 0, limit: 1000) }
        guard asked == account else { return }
        (self.people, peopleError) = (people.rows ?? self.people, people.error)
        let places = await Self.read { try await client.fetchPlaces(offset: 0, limit: 1000) }
        guard asked == account else { return }
        (self.places, placesError) = (places.rows ?? self.places, places.error)
        facetsLoaded = true
    }

    private static func read<T>(_ rows: () async throws -> [T]) async -> (rows: [T]?, error: String?) {
        do { return (try await rows(), nil) } catch {
            return (nil, (error as? CoreError)?.userMessage ?? "Could not load this list.")
        }
    }

    /// Another account: nothing of the one before may show, also not an answer
    /// that is still on its way.
    func forget() {
        account += 1
        clear()
        (people, places) = ([], [])
        (peopleError, placesError) = (nil, nil)
        facetsLoaded = false
    }

    /// Maps the current UI selection to the `FilterQuery` the data source and
    /// core understand. The date range runs from the start of the first day to
    /// the end of the last one (see `CaptureDay`), so a one-sided or same-day
    /// range still covers the whole day it names, matching
    /// `SearchFilterModel.currentFilters`.
    var currentQuery: FilterQuery {
        return FilterQuery(
            mediaKind: mediaKind,
            takenAfter: startDate.map { CaptureDay.start(of: $0) },
            takenBefore: endDate.map { CaptureDay.end(of: $0) },
            minRating: minRating,
            personId: personId,
            geocodingId: geocodingId
        )
    }

    /// Clears every facet back to All / no range, so the next Apply returns to
    /// the plain library. The loaded `people`/`places` lists are kept (they are
    /// catalog data, not a selection) so a cleared popover still offers them.
    func clear() {
        mediaKind = nil
        minRating = nil
        startDate = nil
        endDate = nil
        personId = nil
        geocodingId = nil
    }
}

/// The day a date picker names, as the range of capture times on that day.
///
/// The picker's `Date` is a moment in the Mac's own time zone, but the NAS
/// stores the camera's clock as if it were UTC. So the year, month and day are
/// read in the Mac's zone and the range is that same day in UTC.
enum CaptureDay {
    static func start(of picked: Date, in zone: TimeZone = .current) -> Int64 {
        var local = Calendar(identifier: .gregorian)
        local.timeZone = zone
        var utc = Calendar(identifier: .gregorian)
        utc.timeZone = TimeZone(secondsFromGMT: 0) ?? zone
        let day = local.dateComponents([.year, .month, .day], from: picked)
        return Int64((utc.date(from: day) ?? picked).timeIntervalSince1970)
    }

    /// The last second of the day.
    static func end(of picked: Date, in zone: TimeZone = .current) -> Int64 {
        start(of: picked, in: zone) + 86_399
    }
}
