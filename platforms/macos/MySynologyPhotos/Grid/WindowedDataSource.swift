import Foundation
import PhotosCore

/// Identity for a single grid cell: an asset's server id scoped to the space
/// it came from, so ids from Personal and Shared never collide once the grid
/// mixes data from more than one space over its lifetime.
struct AssetItemID: Hashable {
    let space: Space
    let serverId: Int64
}

/// What a `WindowedDataSource` is currently windowing: either the local
/// library index for a `Space` (the original, crawl-backed behavior), a
/// discovery-browse `DiscoveryCollection` fetched live from the NAS on
/// every page, or a live keyword `search` (no local index for either of
/// the latter two in this pass).
///
/// Kept as an internal enum rather than separate data source types so
/// the grid controller, which only ever calls the small shared surface
/// (`item(at:)`, `totalCount`, `isReady`, `loadWindow`, `pageSize`), does
/// not need to know or care which kind of source is backing it. Selecting a
/// discovery tile or typing a search query therefore reuses the exact same
/// `PhotoGridController` the Library grid uses, per the brief.
private enum FetchSource: Equatable {
    case space(Space)
    case collection(DiscoveryCollection)
    /// A live keyword search, optionally narrowed by `SearchFilters` (the
    /// confirmed start_time/end_time date range; see `models::SearchFilters`
    /// for why no other facet is wired as a real filter yet). A default
    /// `SearchFilters()` behaves exactly like the plain keyword search this
    /// case always supported.
    case search(String, SearchFilters)
    /// The library's Quick Filter: a compound, LOCAL-index filter over a
    /// space's assets by `FilterQuery` (file type, date-taken range, minimum
    /// rating). Like `.space` it is a cheap local read with an exact count, so
    /// unlike `.collection`/`.search` its count and readiness come from a real
    /// `filterCount`, not a page-size estimate. It stays a single flat section
    /// (no date-section headers or scrubber) while active.
    case filter(Space, FilterQuery)
    /// The library's Quick Filter routed SERVER-side, for a People and/or
    /// Geolocation cluster (optionally narrowed by a taken-at date range).
    /// Unlike `.filter`, these clusters are Browse.Item query params with no
    /// local index, so this is a live windowed fetch (`filterItemsRemote`) with
    /// count/readiness estimated from short pages exactly like `.collection`/
    /// `.search`, and a single flat section (no date headers).
    case remoteFilter(Space, personId: Int64?, geocodingId: Int64?, startTime: Int64?, endTime: Int64?)
    /// An explicit, already-in-memory set of assets (the photos behind a tapped
    /// map cluster or pin), served straight from the array with no network or
    /// index read. Like `.filter` its count is exact and it is ready
    /// immediately, and it stays a single flat section (no date headers). This
    /// is what lets a map cluster open in the REAL library grid, inheriting
    /// selection, delete, the full detail viewer, and context menus.
    case fixed(Space, [Asset])
}

/// Bridges the NSCollectionView grid to the core's windowed reads.
///
/// A 20k-100k library must never be pulled into memory or onto the main
/// thread as one shot: the grid only ever asks for the rows it can actually
/// show, and this type is the single place that turns "the grid wants row N"
/// into a bounded fetch call against either the local index
/// (`fetchAssets(space:offset:limit:)`) or, for a discovery collection, a
/// live NAS call (`fetchAssetsFor(collection:offset:limit:)`). It keeps a
/// sparse cache of the pages it has already loaded, keyed by absolute
/// index, so scrolling back over rows already seen is a dictionary lookup,
/// not a re-fetch.
///
/// `isReady` gates on crawl completion for a `Space` source: while a
/// space's crawl is still in progress, `totalCount` reflects however many
/// rows have been indexed so far, and the grid is expected to treat that as
/// a partial, still-growing library rather than the final one. A discovery
/// collection has no crawl barrier at all (it is fetched live, not
/// indexed), so `isReady` is true as soon as the first page comes back, and
/// `totalCount` grows the same way the Rust `ApiPageSource` estimates it:
/// a full page means there may be more, a short page means that was the
/// last one.
@MainActor
@Observable
final class WindowedDataSource {
    private let client: PhotosCoreClient
    private var source: FetchSource
    let pageSize: Int
    private(set) var totalCount: Int = 0
    private(set) var isReady: Bool = false
    /// Why the last page of a live source (collection, search, server side
    /// filter) or the last count of a local one failed, or `nil`. Without it
    /// a live page would show its spinner forever, because only an answer
    /// makes the source ready, and a local one would look like "No photos".
    private(set) var loadError: String?
    /// Why photos in the grid stay grey: a page could not be read. `nil` again
    /// once every page that failed is there.
    private(set) var pageError: String?
    @ObservationIgnored private var failedPages: Set<Int> = []

    /// The date-section geometry for the current source, or `nil` when the
    /// grid is not date-sectioned (a discovery collection or a live search,
    /// which stay a single flat section). Only a `.space` source populates
    /// this, from the core's per-day histogram read in `refreshCount`; it is
    /// cleared the moment the source switches away from a space. The grid's
    /// controller reads it to build one section per day and to map a grid
    /// `(section, item)` coordinate to the flat absolute index this data
    /// source pages by. Rebuilt on every `refreshCount`, so it tracks the
    /// space's real state across a crawl, a delete, or a manual refresh.
    private(set) var dateSections: GridDateSections?

    /// The space rows in the current window belong to, for `AssetItemID`
    /// purposes. For a `.space` source this is that space; for a
    /// `.collection` or `.search` source it is always `.personal`, since
    /// every discovery-browse collection (see
    /// `synology_api::browse::CollectionFilter`'s own scope) and the search
    /// API itself are personal-space-only.
    var space: Space {
        switch source {
        case .space(let s): return s
        case .filter(let s, _): return s
        case .remoteFilter(let s, _, _, _, _): return s
        case .fixed(let s, _): return s
        case .collection, .search(_, _): return .personal
        }
    }

    /// Rows already fetched, keyed by their absolute index in the current
    /// source's ordering. Cleared whenever the source changes.
    private var resident: [Int: Asset] = [:]
    /// Page indices (0-based, `pageSize` wide) already requested from the
    /// core, so a page already in flight or already loaded is never
    /// re-fetched just because a second cell in the same page is queried.
    private var loadedPages: Set<Int> = []
    /// Running page loads, so a second caller waits for the first one's answer.
    private var pagesInFlight: [Int: Task<Void, Never>] = [:]
    /// Changes whenever places stop meaning the same photos (another source, a
    /// reload). An answer asked for in an older generation is dropped.
    private(set) var generation = 0
    /// Changes whenever a row or the total changes, so the grid can tell an
    /// idle prefetch tick from news.
    private(set) var revision = 0
    /// Set by `reload()` for a live source: its total came from before the
    /// reload and must be replaced, not raised, by the first page 0 read.
    private var totalIsStale = false

    /// The `indexWatch.mark` from before this list was counted. Nil before the
    /// first count, and `.some(nil)` when something wrote to the index then.
    @ObservationIgnored private var countedAt: Int??

    /// Whether a place that was never loaded still means the same photo. After
    /// a write another one can be there, with the same count and days.
    private var isIndexUnchanged: Bool {
        if case .fixed = source { return true }
        guard case let mark?? = countedAt else { return false }
        return mark == client.indexWatch.mark
    }

    init(client: PhotosCoreClient, space: Space, pageSize: Int = 200) {
        self.client = client
        self.source = .space(space)
        self.pageSize = pageSize
    }

    /// Refreshes `totalCount` and `isReady` from the core. For a `.space`
    /// source this is a cheap local read only, never touching the network.
    /// For a `.collection` source there is no local count to read (no
    /// index), so this is a no-op: `totalCount`/`isReady` for a collection
    /// are instead driven entirely by `loadWindow`'s own page-size
    /// heuristic, updated as pages arrive.
    func refreshCount() async {
        // A new count over the old places would hide that they changed.
        if !isLive, countedAt != nil, !isIndexUnchanged { resetResident() }
        let (asked, mark) = (generation, client.indexWatch.mark)
        defer { revision += 1 }
        // A live source has no local count: its pages drive totalCount and
        // isReady as they arrive, see `noteLivePage`.
        guard !isLive else { return }
        do {
            let now = try await localState()
            guard asked == generation else { return }
            (totalCount, isReady, dateSections) = now
            countedAt = .some(mark)
            loadError = nil
        } catch {
            guard asked == generation else { return }
            clearCount()
            loadError = Self.message(for: error)
        }
    }

    /// Fetches exactly the requested slice from the core and merges it into
    /// the resident cache. Callers (tests, or the grid's own prefetch logic)
    /// can call this directly for a precise window; `item(at:)` uses the
    /// page-aligned variant below for on-demand loading as the user scrolls.
    @discardableResult
    func loadWindow(offset: Int, limit: Int) async -> [Asset] {
        guard offset >= 0, limit > 0 else { return [] }
        let asked = generation
        do {
            let isLive = self.isLive
            let rows: [Asset]
            switch source {
            case .collection(let collection):
                rows = try await client.fetchAssetsFor(
                    collection: collection, offset: UInt32(offset), limit: UInt32(limit))
            case .search(let keyword, let filters):
                rows = try await client.searchAssetsFiltered(
                    keyword: keyword, filters: filters, offset: UInt32(offset), limit: UInt32(limit))
            case .remoteFilter(let space, let personId, let geocodingId, let startTime, let endTime):
                rows = try await client.filterItemsRemote(
                    space: space,
                    startTime: startTime,
                    endTime: endTime,
                    personId: personId,
                    geocodingId: geocodingId,
                    offset: UInt32(offset),
                    limit: UInt32(limit))
            case .space, .filter, .fixed:
                rows = try await localRows(offset: offset, limit: limit)
            }
            // The source changed or was reloaded meanwhile: these rows belong
            // to places that mean other photos now.
            guard asked == generation else { return [] }
            if isLive { noteLivePage(offset: offset, rows: rows.count, limit: limit) }
            if !rows.isEmpty { revision += 1 }
            for (i, asset) in rows.enumerated() { resident[offset + i] = asset }
            markPagesLoaded(coveringOffset: offset, limit: rows.count)
            failedPages.subtract(pages(from: offset, count: limit))
            if failedPages.isEmpty, pageError != nil { pageError = nil }
            return rows
        } catch {
            guard asked == generation else { return [] }
            if isLive { loadError = Self.message(for: error) }
            failedPages.formUnion(pages(from: offset, count: limit))
            pageError = Self.message(for: error)
            return []
        }
    }

    /// Returns the asset already resident at `index`, or `nil` if it has not
    /// been loaded yet. When `nil` is returned for an in-range index, this
    /// also schedules a background load of the page containing `index` (a
    /// no-op if that page is already loaded or already in flight), so a
    /// follow-up call after the fetch completes will resolve. The grid is
    /// expected to reload the cell once `resident` changes.
    func item(at index: Int) -> Asset? {
        if let cached = resident[index] { return cached }
        guard index >= 0, index < totalCount else { return nil }
        schedulePageLoad(containing: index)
        return nil
    }

    /// Read-only lookup of an already-resident row that NEVER schedules a
    /// page load for a missing one (unlike `item(at:)`).
    func residentItem(at index: Int) -> Asset? { resident[index] }

    /// The photos behind a selection, in grid order, for an action on them.
    /// Loads what is missing. Returns `nil` when they cannot all be loaded or
    /// the list changed meanwhile: acting on a part, or on whatever moved into
    /// those places, would be wrong.
    ///
    /// - Parameters:
    ///   - asked: the `generation` the places were selected in.
    ///   - shown: the photos the user saw there, by id. Another one there now
    ///     also gives `nil`.
    func resolve(_ indices: [Int], generation asked: Int, shown: [Int: Int64]) async -> [Asset]? {
        guard asked == generation else { return nil }
        let (count, days) = (totalCount, dateSections)
        let missing = Set(indices.filter { resident[$0] == nil }.map(pageIndex(for:)))
        for page in missing.sorted() {
            await loadPage(page)
            guard asked == generation else { return nil }
        }
        var found: [Asset] = []
        var ids: Set<Int64> = []
        for index in indices.sorted() {
            guard let asset = resident[index] else {
                // The spare cell after a full page of a live source (see
                // `noteLivePage`) turned out to have no photo.
                if isLive, index == totalCount, shown[index] == nil { continue }
                return nil
            }
            if let seen = shown[index], seen != asset.id { return nil }
            // Places moved between two pages when a photo is there twice.
            guard ids.insert(asset.id).inserted else { return nil }
            found.append(asset)
        }
        // A sync writes page by page, so a photo nobody has seen can be among
        // the ones that were loaded only now.
        if !missing.isEmpty, !isLive {
            guard let now = try? await localState(), asked == generation,
                  now.count == count, now.days == days else { return nil }
        }
        // Nobody saw what is at a place without an id, also when it loaded since.
        guard isLive || isIndexUnchanged || indices.allSatisfy({ shown[$0] != nil }) else { return nil }
        return found
    }

    /// A live source had its last page.
    private var isAtEnd = false

    /// The number of photos for the user, which claims no more than is known:
    /// "499 items" or "200+ items". `nil` while nothing is known.
    var countText: String? {
        guard isReady else { return nil }
        // The last place of a live list stands for what may follow.
        if isLive, !isAtEnd, totalCount > 0 { return "\((totalCount - 1).formatted())+ items" }
        return totalCount == 1 ? "1 item" : "\(totalCount.formatted()) items"
    }

    /// Whether `reload(keeping:moved:)` works for the current source.
    var canReloadInPlace: Bool { !isLive }

    /// True for a source that is read from the NAS page by page.
    private var isLive: Bool {
        switch source {
        case .collection, .search, .remoteFilter: return true
        case .space, .filter, .fixed: return false
        }
    }

    /// What the local index says now about the current source.
    private func localState() async throws -> (count: Int, isReady: Bool, days: GridDateSections?) {
        switch source {
        case .space(let space):
            let count = Int(try await client.assetCount(space: space))
            let progress = try await client.crawlProgress(space: space)
            // The histogram's counts sum to the count above, so the sections
            // of the grid stay in step with the places it pages by.
            let days = GridDateSections(histogram: try await client.dateHistogram(space: space))
            return (count, progress.complete, days)
        case .filter(let space, let query):
            let count = try await client.filterCount(
                space: space, mediaKind: query.mediaKind, takenAfter: query.takenAfter,
                takenBefore: query.takenBefore, minRating: query.minRating)
            return (Int(count), true, nil)
        case .fixed(_, let assets):
            return (assets.count, true, nil)
        case .collection, .search, .remoteFilter:
            return (totalCount, isReady, nil)
        }
    }

    private func localRows(offset: Int, limit: Int) async throws -> [Asset] {
        try await Self.localRows(of: source, client: client, offset: offset, limit: limit)
    }

    private nonisolated static func localRows(
        of source: FetchSource, client: PhotosCoreClient, offset: Int, limit: Int
    ) async throws -> [Asset] {
        switch source {
        case .space(let space):
            return try await client.fetchAssets(space: space, offset: UInt32(offset), limit: UInt32(limit))
        case .filter(let space, let query):
            return try await client.filterAssets(
                space: space, mediaKind: query.mediaKind, takenAfter: query.takenAfter,
                takenBefore: query.takenBefore, minRating: query.minRating,
                offset: UInt32(offset), limit: UInt32(limit))
        case .fixed(_, let assets):
            return Array(assets.dropFirst(offset).prefix(limit))
        case .collection, .search, .remoteFilter:
            return []
        }
    }

    /// The ids of the whole list, in order. Read in large steps and away from
    /// the main thread, as the list can have 100,000 photos.
    private nonisolated static func localIds(of source: FetchSource, client: PhotosCoreClient, count: Int) async throws -> [Int64] {
        var ids: [Int64] = []
        ids.reserveCapacity(count)
        for offset in stride(from: 0, to: count, by: 1000) {
            try Task.checkCancellation()
            ids += try await localRows(of: source, client: client, offset: offset, limit: 1000).map(\.id)
        }
        return ids
    }

    private nonisolated static func places(of ids: [Int64]) async -> [Int64: Int] {
        Dictionary(ids.enumerated().map { ($1, $0) }, uniquingKeysWith: { first, _ in first })
    }

    /// The photo at every place of a local list, also where no row is loaded.
    /// `nil` when that cannot be read or is not the list the places belong to.
    func readIds() async -> [Int64]? {
        guard !isLive else { return nil }
        let (asked, count, days) = (generation, totalCount, dateSections)
        guard let ids = try? await Self.localIds(of: source, client: client, count: count),
              let now = try? await localState(),
              asked == generation, now.count == count, now.days == days,
              await Self.places(of: ids).count == count, asked == generation, isIndexUnchanged else { return nil }
        return ids
    }

    /// Reads a live source to its end, so that its count is the real one. True
    /// at once for a source with a known count. False when a page cannot be
    /// read, the task was cancelled or another source took over.
    ///
    /// - Parameter place: stop already when this place has its photo. Without
    ///   that, a place behind the first page does not exist after a reload.
    func loadToEnd(orTo place: Int = .max) async -> Bool {
        let asked = generation
        while isLive, !isAtEnd, resident[place] == nil {
            // The spare cell after the last known photo is on the next page.
            // After a reload the count is still the old one.
            let page = totalIsStale ? 0 : pageIndex(for: max(0, totalCount - 1))
            await loadPage(page)
            guard asked == generation, !Task.isCancelled else { return false }
            guard isAtEnd || loadedPages.contains(page) else { return false }
        }
        return true
    }

    /// Makes sure these rows are loaded. Rows that are here are not read
    /// again, and a page that is on its way is waited for.
    func ensureLoaded(_ indices: [Int]) async {
        let asked = generation
        let missing = indices.filter { resident[$0] == nil && $0 < totalCount }
        for page in Set(missing.map(pageIndex(for:))).sorted() {
            guard asked == generation else { return }
            await loadPage(page)
        }
    }

    /// True when the data source is currently windowing `space`'s plain
    /// library, as opposed to a search, collection, filter or fixed set.
    func isShowingSpace(_ space: Space) -> Bool {
        if case .space(let current) = source { return current == space }
        return false
    }

    /// Switches the active space, drops every cached row and page marker
    /// from the previous source, and re-queries count/readiness for the new
    /// one. Grid indices are meaningless across a source switch, so nothing
    /// from the old source is retained.
    func setSpace(_ newSpace: Space) async {
        source = .space(newSpace)
        resetResident()
        clearCount()
        await refreshCount()
    }

    /// Drops every cached row and re-reads count/readiness for the CURRENT
    /// source, without switching sources. Used after a delete (or a manual
    /// Refresh) so the grid reflects the new server state: a plain page
    /// reload cannot be trusted after rows are
    /// removed, since every absolute index at or beyond the removed row shifts
    /// and the resident cache would otherwise keep serving stale entries at
    /// those indices. Callers `loadWindow` + re-apply the snapshot after this.
    func reload() async {
        resetResident()
        if isLive { totalIsStale = true }
        await refreshCount()
    }

    /// Like `reload()` for a local source, but what is on screen stays until the
    /// new rows are here, so the grid and an open photo do not blink. Calls
    /// `moved` in the same turn in which the new rows take over.
    ///
    /// - Parameter places: the places whose photos must be followed, and the
    ///   ones on screen, which must have a photo afterwards. Asked again after
    ///   every read, as the user can scroll or click meanwhile.
    /// - Parameter ids: photos that must be followed and are known by id only,
    ///   as their rows were never loaded.
    /// - Parameter everywhere: true when too many photos must be followed to
    ///   name them. Then the place of every photo is found.
    /// - Returns: false when the new state cannot be read, changed while it was
    ///   read, or another source took over. Then nothing changed.
    func reload(
        keeping places: () -> (photos: [Int], visible: [Int]), ids: () -> Set<Int64> = { [] },
        everywhere: () -> Bool = { false },
        moved: (Moves) -> Void
    ) async -> Bool {
        guard !isLive else { return false }
        let (asked, mark) = (generation, client.indexWatch.mark)
        do {
            let new = try await localState()
            guard asked == generation else { return false }
            let lastPage = max(0, pageIndex(for: new.count - 1))
            var rows: [Int: Asset] = [:]
            var pages: Set<Int> = []
            var placeOf: [Int64: Int] = [:]
            func load(_ wanted: Set<Int>) async throws -> Bool {
                for page in wanted.subtracting(pages).sorted() {
                    let offset = page * pageSize
                    for (i, asset) in try await localRows(offset: offset, limit: pageSize).enumerated() {
                        // Twice means that the index changed between two reads.
                        guard placeOf.updateValue(offset + i, forKey: asset.id) == nil else { return false }
                        rows[offset + i] = asset
                    }
                    pages.insert(page)
                    guard asked == generation else { return false }
                }
                return true
            }

            guard try await load([0]) else { return false }
            var searched: Set<Int64> = []
            var all: [Int64: Int]?
            // `Moves` calls a photo without a place gone, so each one must have
            // been looked for in the whole list.
            func unplaced(_ photos: [Int]) -> Set<Int64> {
                ids().union(photos.compactMap { resident[$0]?.id }).subtracting(placeOf.keys).subtracting(searched)
            }
            while true {
                let wanted = places()
                if all == nil, everywhere() {
                    let ids = try await Self.localIds(of: source, client: client, count: new.count)
                    let found = await Self.places(of: ids)
                    guard asked == generation, found.count == new.count else { return false }
                    all = found
                    continue
                }
                // Most syncs add or remove a few photos above these places.
                var near: Set<Int> = []
                for place in wanted.photos + wanted.visible {
                    for now in [place, place + new.count - totalCount] {
                        let page = pageIndex(for: max(0, now))
                        near.formUnion((page - 1...page + 1).filter { (0...lastPage).contains($0) })
                    }
                }
                if !near.isSubset(of: pages) {
                    guard try await load(near) else { return false }
                    continue
                }
                // The others went further, or are gone. Only a look at the
                // whole list can tell.
                let lost = unplaced(wanted.photos)
                if lost.isEmpty { break }
                let found = try await findPlaces(of: lost, count: new.count)
                guard asked == generation, try await load(Set(found.map(pageIndex(for:)))),
                      // One that was seen and is not there now moved meanwhile.
                      lost.filter({ placeOf[$0] != nil }).count == found.count else { return false }
                searched.formUnion(lost)
            }
            // The rows above were read one page after the other.
            let now = try await localState()
            guard asked == generation, now.count == new.count, now.days == new.days else { return false }
            if let all {
                guard placeOf.allSatisfy({ all[$0.key] == $0.value }) else { return false }
            } else if everywhere() || !unplaced(places().photos).isEmpty {
                // Chosen or identified during the last read.
                return false
            }
            let before = resident
            resetResident()
            resident = rows
            loadedPages = pages
            (totalCount, isReady, dateSections) = now
            countedAt = .some(mark)
            moved(Moves(before: before, now: all ?? placeOf, count: now.count))
            return true
        } catch {
            return false
        }
    }

    /// Reads the list in large steps until every photo is found.
    private func findPlaces(of ids: Set<Int64>, count: Int) async throws -> [Int] {
        let asked = generation
        let step = max(pageSize, 1000)
        var left = ids
        var found: [Int] = []
        for offset in stride(from: 0, to: count, by: step) where !left.isEmpty {
            for (i, asset) in try await localRows(offset: offset, limit: step).enumerated()
            where left.remove(asset.id) != nil { found.append(offset + i) }
            guard asked == generation else { break }
        }
        return found
    }

    /// Where photos went in a `reload(keeping:moved:)`.
    struct Moves {
        private let before: [Int: Asset]
        private let places: [Int64: Int]
        private let count: Int

        init(before: [Int: Asset], now places: [Int64: Int], count: Int) {
            (self.before, self.places, self.count) = (before, places, count)
        }

        func place(ofPhoto id: Int64) -> Int? { places[id] }
        /// The new place of the photo that was at `old`, nil when it is gone. A
        /// place where no photo was loaded yet stays as it is.
        func place(ofOldPlace old: Int) -> Int? {
            guard let photo = before[old] else { return old < count ? old : nil }
            return places[photo.id]
        }
    }

    private static func message(for error: Error) -> String {
        (error as? CoreError)?.userMessage ?? "Could not load these photos."
    }

    /// Switches to windowing one discovery-browse `collection` instead of a
    /// space's library. Same reset discipline as `setSpace`: every cached
    /// row/page marker from whatever was previously loaded is dropped, since
    /// indices are meaningless across the switch. `totalCount`/`isReady`
    /// start at zero/false and are populated by the first `loadWindow` call
    /// (there is no cheap local count to seed them with up front, unlike
    /// `setSpace`), so callers are expected to call `loadWindow` right after
    /// this, the same way `LibraryView` already does after `setSpace`.
    func setCollection(_ collection: DiscoveryCollection) async {
        source = .collection(collection)
        resetResident()
        totalCount = 0
        isReady = false
        // A discovery collection is never date-sectioned (no local histogram);
        // drop any section geometry left over from a `.space` source so the
        // grid falls back to a single flat section.
        dateSections = nil
    }

    /// Switches to windowing a live keyword `search` instead of a space's
    /// library or a discovery-browse collection, optionally narrowed by
    /// `filters` (the confirmed date range; defaults to no filter, matching
    /// the plain keyword search this method always supported). Same reset
    /// discipline as `setCollection`: every cached row/page marker from
    /// whatever was previously loaded is dropped, and `totalCount`/`isReady`
    /// start at zero/false, populated by the first `loadWindow` call the
    /// same way.
    func setSearch(_ keyword: String, filters: SearchFilters = SearchFilters(startTime: nil, endTime: nil)) async {
        source = .search(keyword, filters)
        resetResident()
        totalCount = 0
        isReady = false
        // Live search results are never date-sectioned; drop any section
        // geometry from a prior `.space` source (see `setCollection`).
        dateSections = nil
    }

    /// Switches to windowing `space`'s library narrowed by the Quick Filter
    /// `query`, instead of the plain library, a discovery collection, or a
    /// search. Same reset discipline as `setSpace`: every cached row/page
    /// marker is dropped since indices are meaningless across the switch.
    /// Unlike `setCollection`/`setSearch`, this then calls `refreshCount`
    /// because a filtered read HAS a cheap, exact local count (`filterCount`),
    /// which seeds `totalCount`/`isReady` up front and clears the date-section
    /// geometry so the filtered grid renders as a single flat section.
    /// Callers `loadWindow` + re-apply the snapshot after this, the same way
    /// `LibraryView` already does after `setSpace`.
    func setFilter(space: Space, query: FilterQuery) async {
        source = .filter(space, query)
        resetResident()
        clearCount()
        await refreshCount()
    }

    /// Switches to windowing `space`'s library narrowed SERVER-side by a People
    /// (`personId`) and/or Geolocation (`geocodingId`) cluster, optionally with
    /// a taken-at date range. Used when the Quick Filter's built query
    /// `usesServerFilter`. Same reset discipline and live-fetch bookkeeping as
    /// `setCollection`/`setSearch` (there is no cheap local count, so
    /// `totalCount`/`isReady` start at zero/false and are populated by the first
    /// `loadWindow`), and the grid stays a single flat section (no date
    /// geometry). Callers `loadWindow` + re-apply the snapshot after this.
    func setRemoteFilter(space: Space, personId: Int64?, geocodingId: Int64?, startTime: Int64?, endTime: Int64?) async {
        source = .remoteFilter(space, personId: personId, geocodingId: geocodingId, startTime: startTime, endTime: endTime)
        resetResident()
        totalCount = 0
        isReady = false
        dateSections = nil
    }

    /// Switches to windowing an explicit in-memory set of `assets` (the photos
    /// behind a tapped map cluster/pin) in `space`, instead of any indexed or
    /// live source. Same reset discipline as `setSpace`; like `setFilter` it
    /// then calls `refreshCount`, which for a `.fixed` source seeds the exact
    /// count from the array and clears the date-section geometry so the grid
    /// renders as a single flat section. Callers `loadWindow` + re-apply the
    /// snapshot after this, the same way `LibraryView` does after `setSpace`.
    func setFixedAssets(space: Space, assets: [Asset]) async {
        source = .fixed(space, assets)
        resetResident()
        await refreshCount()
    }

    /// Bookkeeping for a page of a live source (collection, search, server
    /// side filter), which has no local count. The source is displayable as
    /// soon as any page has come back. A full page means more may follow, so
    /// the total is held one row past what is known: that spare cell is what
    /// the grid scrolls onto to request the next page. A short page is the
    /// end, and fixes the total exactly (also after rows were removed).
    private func noteLivePage(offset: Int, rows: Int, limit: Int) {
        if totalIsStale && offset == 0 {
            totalCount = 0
            totalIsStale = false
        }
        let known = offset + rows
        if rows >= limit {
            totalCount = max(totalCount, known + 1)
        } else {
            totalCount = known
            isAtEnd = true
        }
        loadError = nil
        isReady = true
        revision += 1
    }

    /// The count of one source says nothing about the places of the next.
    private func clearCount() {
        totalCount = 0
        isReady = false
        dateSections = nil
    }

    private func resetResident() {
        generation += 1
        countedAt = nil
        isAtEnd = false
        revision += 1
        loadError = nil
        pageError = nil
        failedPages.removeAll()
        totalIsStale = false
        resident.removeAll()
        loadedPages.removeAll()
        pagesInFlight.removeAll()
    }

    // MARK: - Page-aligned on-demand loading

    private func pageIndex(for index: Int) -> Int { index / pageSize }

    private func schedulePageLoad(containing index: Int) {
        let page = pageIndex(for: index)
        guard !loadedPages.contains(page), pagesInFlight[page] == nil else { return }
        startPageLoad(page)
    }

    /// Loads a page, or waits for the load of it that is already running.
    private func loadPage(_ page: Int) async {
        await (pagesInFlight[page] ?? startPageLoad(page)).value
    }

    @discardableResult
    private func startPageLoad(_ page: Int) -> Task<Void, Never> {
        let asked = generation
        let task = Task { @MainActor [weak self] in
            guard let self, asked == self.generation else { return }
            await self.loadWindow(offset: page * self.pageSize, limit: self.pageSize)
            // After a reset this entry is the new generation's.
            if asked == self.generation { self.pagesInFlight[page] = nil }
        }
        pagesInFlight[page] = task
        return task
    }

    private func markPagesLoaded(coveringOffset offset: Int, limit: Int) {
        guard limit > 0 else { return }
        loadedPages.formUnion(pages(from: offset, count: limit))
    }

    private func pages(from offset: Int, count: Int) -> ClosedRange<Int> {
        pageIndex(for: offset)...pageIndex(for: offset + count - 1)
    }

    /// For Try Again. Without it only scrolling asks for such a page again.
    func retryFailedPages() async {
        let asked = generation
        for page in failedPages.sorted() {
            await loadPage(page)
            guard asked == generation else { return }
        }
    }
}
