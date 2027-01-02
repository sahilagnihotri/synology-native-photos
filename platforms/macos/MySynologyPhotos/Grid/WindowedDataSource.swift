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
        let asked = generation
        defer { revision += 1 }
        switch source {
        case .space(let space):
            do {
                let count = try await client.assetCount(space: space)
                let progress = try await client.crawlProgress(space: space)
                // Same DB snapshot as the count above: the histogram's counts
                // sum to `assetCount`, so `dateSections.totalCount` matches
                // `totalCount` and the grid's section geometry stays in step
                // with the flat count it pages by.
                let histogram = try await client.dateHistogram(space: space)
                guard asked == generation else { return }
                totalCount = Int(count)
                isReady = progress.complete
                dateSections = GridDateSections(histogram: histogram)
                loadError = nil
            } catch {
                guard asked == generation else { return }
                totalCount = 0
                isReady = false
                dateSections = nil
                loadError = Self.message(for: error)
            }
        case .filter(let space, let query):
            do {
                let count = try await client.filterCount(
                    space: space,
                    mediaKind: query.mediaKind,
                    takenAfter: query.takenAfter,
                    takenBefore: query.takenBefore,
                    minRating: query.minRating)
                guard asked == generation else { return }
                totalCount = Int(count)
                // A filtered read is a local-index read like `fetchAssets`:
                // the count is authoritative the instant we have it, so the
                // grid is ready to page it (there is no separate crawl barrier
                // to wait on here). The filtered grid is a single flat section,
                // never date-sectioned, so its section geometry is cleared.
                isReady = true
                dateSections = nil
                loadError = nil
            } catch {
                guard asked == generation else { return }
                totalCount = 0
                isReady = false
                dateSections = nil
                loadError = Self.message(for: error)
            }
        case .fixed(_, let assets):
            // The map-cluster set is already in memory: its count is exact and
            // it is ready to page immediately, exactly like a `.filter` read but
            // with the count taken straight from the array rather than a
            // `filterCount` call. A single flat section, never date-sectioned.
            totalCount = assets.count
            isReady = true
            dateSections = nil
        case .collection, .search, .remoteFilter:
            // No local count for a live-fetched source (discovery, search, or a
            // server-side People/Geolocation filter): totalCount/isReady are
            // driven by `loadWindow`'s page-size heuristic as pages arrive.
            break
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
            let rows: [Asset]
            // A live source has no local count, see `noteLivePage`.
            var isLive = false
            switch source {
            case .space(let space):
                rows = try await client.fetchAssets(space: space, offset: UInt32(offset), limit: UInt32(limit))
            case .collection(let collection):
                rows = try await client.fetchAssetsFor(collection: collection, offset: UInt32(offset), limit: UInt32(limit))
                isLive = true
            case .search(let keyword, let filters):
                rows = try await client.searchAssetsFiltered(keyword: keyword, filters: filters, offset: UInt32(offset), limit: UInt32(limit))
                isLive = true
            case .filter(let space, let query):
                // Like `.space`, a local read whose count/readiness are owned
                // by `refreshCount` (from `filterCount`), so this only fetches
                // the requested slice and never touches totalCount/isReady.
                rows = try await client.filterAssets(
                    space: space,
                    mediaKind: query.mediaKind,
                    takenAfter: query.takenAfter,
                    takenBefore: query.takenBefore,
                    minRating: query.minRating,
                    offset: UInt32(offset),
                    limit: UInt32(limit))
            case .remoteFilter(let space, let personId, let geocodingId, let startTime, let endTime):
                rows = try await client.filterItemsRemote(
                    space: space,
                    startTime: startTime,
                    endTime: endTime,
                    personId: personId,
                    geocodingId: geocodingId,
                    offset: UInt32(offset),
                    limit: UInt32(limit))
                isLive = true
            case .fixed(_, let assets):
                // Served straight from the in-memory array; count/readiness are
                // owned by `refreshCount` (from the array length), so this only
                // slices the requested window and never touches them.
                let lower = min(offset, assets.count)
                let upper = min(offset + limit, assets.count)
                rows = lower < upper ? Array(assets[lower..<upper]) : []
            }
            // The source changed or was reloaded meanwhile: these rows belong
            // to places that mean other photos now.
            guard asked == generation else { return [] }
            if isLive { noteLivePage(offset: offset, rows: rows.count, limit: limit) }
            if !rows.isEmpty { revision += 1 }
            for (i, asset) in rows.enumerated() { resident[offset + i] = asset }
            markPagesLoaded(coveringOffset: offset, limit: rows.count)
            return rows
        } catch {
            guard asked == generation else { return [] }
            switch source {
            case .collection, .search, .remoteFilter:
                loadError = Self.message(for: error)
            case .space, .filter, .fixed:
                break
            }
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
                if index >= totalCount, shown[index] == nil { continue }
                return nil
            }
            if let seen = shown[index], seen != asset.id { return nil }
            // Places moved between two pages when a photo is there twice.
            guard ids.insert(asset.id).inserted else { return nil }
            found.append(asset)
        }
        return found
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
        switch source {
        case .collection, .search, .remoteFilter: totalIsStale = true
        default: break
        }
        await refreshCount()
    }

    /// Like `reload()` for the plain library, but what is on screen stays until
    /// the new rows are here, so the grid and an open photo do not blink.
    /// Loads the pages of `places` and the ones around where they went. Calls
    /// `moved` in the same turn in which the new rows take over.
    ///
    /// - Returns: false when the new state cannot be read or another source
    ///   took over. Then nothing changed.
    func reload(keeping places: [Int], moved: (Moves) -> Void) async -> Bool {
        guard case .space(let space) = source else { return false }
        let asked = generation
        do {
            let count = Int(try await client.assetCount(space: space))
            let progress = try await client.crawlProgress(space: space)
            let histogram = try await client.dateHistogram(space: space)
            // Most syncs add or remove a few photos above these places.
            let lastPage = max(0, pageIndex(for: count - 1))
            var pages: Set<Int> = [0]
            for place in places {
                for now in [place, place + count - totalCount] {
                    let page = pageIndex(for: max(0, now))
                    pages.formUnion((page - 1...page + 1).filter { (0...lastPage).contains($0) })
                }
            }
            var rows: [Int: Asset] = [:]
            for page in pages.sorted() {
                let offset = page * pageSize
                let found = try await client.fetchAssets(
                    space: space, offset: UInt32(offset), limit: UInt32(pageSize))
                for (i, asset) in found.enumerated() { rows[offset + i] = asset }
            }
            guard asked == generation else { return false }
            let before = resident
            resetResident()
            resident = rows
            loadedPages = pages
            totalCount = count
            isReady = progress.complete
            dateSections = GridDateSections(histogram: histogram)
            moved(Moves(before: before, now: rows))
            return true
        } catch {
            return false
        }
    }

    /// Where photos went in a `reload(keeping:moved:)`.
    struct Moves {
        private let before: [Int: Asset]
        private let places: [Int64: Int]

        init(before: [Int: Asset], now: [Int: Asset]) {
            self.before = before
            places = Dictionary(now.map { ($0.value.id, $0.key) }, uniquingKeysWith: min)
        }

        func place(ofPhoto id: Int64) -> Int? { places[id] }
        /// The new place of the photo that was at `old`, nil when it is gone.
        func place(ofOldPlace old: Int) -> Int? { before[old].flatMap { places[$0.id] } }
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
        }
        loadError = nil
        isReady = true
        revision += 1
    }

    private func resetResident() {
        generation += 1
        revision += 1
        loadError = nil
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
        let firstPage = pageIndex(for: offset)
        let lastPage = pageIndex(for: offset + limit - 1)
        for page in firstPage...lastPage { loadedPages.insert(page) }
    }
}
