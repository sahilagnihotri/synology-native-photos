import Foundation
import PhotosCore
@testable import MySynologyPhotos

/// Deterministic in-memory test double conforming to `PhotosCoreProtocol`.
///
/// Every method result is driven by a script the test configures up front
/// (a `Result`, a canned array, a list of progress events to emit) so tests
/// stay fast, offline, and free of any dependency on the real Rust core or
/// a live NAS. Call counts and last-seen arguments are recorded for tests
/// that need to assert on how the fake was used, not just what it returned.
final class FakePhotosCore: PhotosCoreProtocol, @unchecked Sendable {
    // MARK: - Scripted results

    var loginResult: Result<Session, CoreError> = .success(
        Session(sid: "FAKE", synoToken: nil, username: "photo", deviceDid: nil))
    var restoreResult: Result<SessionState, CoreError> = .success(.valid)
    var signOutResult: Result<Void, CoreError> = .success(())
    var capabilitiesResult: Result<[ApiCapability], CoreError> = .success([])
    var thumbnailResult: Result<ThumbnailData, CoreError> =
        .success(ThumbnailData(cachedPath: "/tmp/fake.jpg", bytes: Data()))
    /// Per-size override for `thumbnailResult`, keyed by `ThumbnailSize`.
    /// Checked before the per-asset and default results, so a test can make one
    /// size fail (e.g. `sm` still `converting`) while another succeeds (`preview`
    /// ready), exercising the cache's preview fallback.
    var thumbnailResultBySize: [ThumbnailSize: Result<ThumbnailData, CoreError>] = [:]
    var downloadResult: Result<String, CoreError> = .success("/tmp/original.jpg")

    /// Answers `downloadOriginal` instead of `downloadResult`: space and unit id.
    var onDownloadOriginal: ((Space, Int64) async throws -> String)?

    /// Result for `videoPlaybackSource`. Defaults to a plausible LocalFile
    /// payload so a test that never scripts it still gets something sensible.
    var videoPlaybackSourceResult: Result<VideoPlaybackSource, CoreError> = .success(
        .localFile(path: "/tmp/original.mov"))

    /// Result for `saveEditedPhoto` (the non-destructive edit save). Defaults
    /// to success so a test that only checks it was called with the right
    /// filename/bytes need not script it.
    var saveEditedPhotoResult: Result<Void, CoreError> = .success(())

    /// Result for `fetchCertificate`. Defaults to a plausible TOFU-approval
    /// payload so a test that never touches this still gets something
    /// sensible if it happens to call the method.
    var fetchCertificateResult: Result<CertInfo, CoreError> = .success(
        CertInfo(der: Data([0xCE, 0x27]), sha256Hex: "aa:bb:cc:dd", subject: "CN=fake.nas.local"))

    // MARK: - Real delete + recycle bin scripted results

    var deleteAssetsResult: Result<Void, CoreError> = .success(())
    /// Result for `recycleBinStatus`. Defaults to enabled so a delete test
    /// that never scripts it sees the ordinary recoverable delete.
    var recycleBinStatusResult: Result<RecycleBinStatus, CoreError> = .success(.enabled)
    var restoreRecentlyDeletedResult: Result<Void, CoreError> = .success(())
    var emptyRecentlyDeletedResult: Result<Void, CoreError> = .success(())
    /// Recycle paths the fake bin loses before a scripted restore or empty
    /// failure is thrown, modelling the core's partial progress (it stops at
    /// the first failing path after earlier ones already moved or went).
    var recycleOpRemovesBeforeFailing: Set<String> = []
    /// Result for `recycleThumbnail`. Defaults to a tiny non-empty payload so
    /// a test that never scripts it still gets bytes rather than an error.
    var recycleThumbnailResult: Result<Data, CoreError> = .success(Data([0xFF, 0xD8, 0xFF]))
    /// Canned recycle-bin contents, newest first, windowed by
    /// `fetchRecentlyDeleted` exactly the way `assets` is by `fetchAssets`.
    var recentlyDeleted: [RecycleItem] = []
    /// Overrides `fetchRecentlyDeleted` entirely when set (e.g. to simulate a
    /// load failure), taking precedence over `recentlyDeleted`.
    var fetchRecentlyDeletedResult: Result<[RecycleItem], CoreError>?
    /// What `recycleBinContents` says about its list.
    var recycleBinIsComplete = true
    /// Runs inside `fetchRecentlyDeleted` and `recycleBinContents`, before they answer.
    var onFetchRecentlyDeleted: (@MainActor () async -> Void)?

    /// When set, `login` only succeeds (skipping the `OtpRequired` path)
    /// when the caller's `deviceToken` exactly matches this value; any
    /// other token (including `nil`) is treated as if none had been given
    /// at all and falls back to `loginResult`. Mirrors the real DSM
    /// behavior documented on `synology_api::auth::login`: a stale/expired
    /// device token fails closed into the same `OtpRequired` an absent
    /// token would produce, it never itself grants a session.
    ///
    /// Left `nil` (the default) means device-token gating is off entirely
    /// and `login` always just returns `loginResult` regardless of what
    /// token (if any) was passed, which is what every pre-existing login
    /// test in this suite relies on.
    var acceptedDeviceToken: String?

    /// Session returned once `acceptedDeviceToken` matches. Defaults to
    /// `loginResult`'s success value when unset.
    var deviceTokenLoginResult: Result<Session, CoreError>?

    /// Artificial delay applied before every `thumbnail(...)` call resolves.
    /// Zero by default so existing tests that don't care about timing are
    /// unaffected. Set this to force a load to still be in flight while a
    /// test performs a reuse, reproducing the race a plain `Task.yield()`
    /// cannot: `Task.yield()` only cedes the thread for one hop, so a
    /// zero-delay fake resolves before the test ever gets a chance to
    /// reuse the cell, which is why the previous reuse test never actually
    /// exercised the guard's recheck path.
    var thumbnailDelay: Duration = .zero

    /// Per-asset override for `thumbnailDelay`, keyed by `assetId`. Checked
    /// first; falls back to `thumbnailDelay` when an asset has no entry.
    /// Lets a test race a slow load for one asset against a fast (or
    /// instant) load for another without a single global delay slowing
    /// down every call in the same test.
    var thumbnailDelayByAssetId: [Int64: Duration] = [:]

    /// Per-asset override for `thumbnailResult`, keyed by `assetId`. Checked
    /// first; falls back to `thumbnailResult` when an asset has no entry.
    /// Needed alongside `thumbnailDelayByAssetId`: reassigning the shared
    /// `thumbnailResult` for a second asset while a first asset's delayed
    /// call is still sleeping would make that first call read back the
    /// second asset's result once it wakes, since both calls share the same
    /// var. Keying by asset id keeps each call's result pinned to the
    /// asset it was issued for regardless of resolution order.
    var thumbnailResultByAssetId: [Int64: Result<ThumbnailData, CoreError>] = [:]

    /// Progress events replayed to the observer during `crawlSpace`, in order.
    var crawlProgressToEmit: [CrawlProgress] = []
    /// Final value returned by `crawlSpace` / `reconcileDelta` per space.
    var crawlFinal: [Space: CrawlProgress] = [:]
    /// Overrides the outcome of `crawlSpace` entirely when set. Lets a test
    /// simulate a crawl that fails outright (e.g. network drop mid-crawl)
    /// rather than always succeeding with `crawlFinal`.
    var crawlSpaceResult: Result<Void, CoreError>?
    var reconcileResult: Result<Void, CoreError>?
    /// Runs inside `crawlSpace` and `reconcileDelta`, before they answer.
    var onSync: (@MainActor (Space) async -> Void)?
    /// Runs in the calls that sign in or out, sync, delete, restore or save an
    /// edit, before they answer, with the name of the function.
    var onCall: ((String) async -> Void)?
    private(set) var lastCrawlObserver: FfiCrawlObserver?
    /// Value returned by the synchronous `crawlProgress(space:)` read per space.
    var progressBySpace: [Space: CrawlProgress] = [:]

    /// Canned local data, keyed by space, windowed by `fetchAssets`.
    var assets: [Space: [Asset]] = [:]
    var albums: [Space: [Album]] = [:]

    // MARK: - Discovery browse

    var peopleResult: Result<[Person], CoreError> = .success([])
    var placesResult: Result<[Place], CoreError> = .success([])
    var subjectsResult: Result<[Subject], CoreError> = .success([])
    var tagsResult: Result<[Tag], CoreError> = .success([])
    var liveAlbumsResult: Result<[Album], CoreError> = .success([])
    /// Runs inside `fetchAlbums`, after its answer is fixed.
    var onFetchAlbums: (@MainActor () async -> Void)?
    /// Canned assets per collection, windowed the same way `assets` is for
    /// `fetchAssets`. Keyed by the collection's own equality (DiscoveryCollection
    /// conforms to Equatable via its generated Hashable/Equatable), so a test
    /// can script different photos per person/place/tag/favorites.
    var assetsForCollection: [DiscoveryCollection: [Asset]] = [:]
    /// Overrides `fetchAssetsFor` entirely when set, taking precedence over
    /// `assetsForCollection`; lets a test simulate a fetch failure (e.g. the
    /// Subjects collection with no working filter) without needing a real
    /// error path through the windowing logic below.
    var fetchAssetsForResult: Result<[Asset], CoreError>?

    /// Canned assets per keyword, windowed the same way `assetsForCollection`
    /// is for `fetchAssetsFor`. Keyed by the exact keyword string a test
    /// scripts, so different keywords can return different result sets.
    var assetsForKeyword: [String: [Asset]] = [:]
    /// Overrides `searchAssets` entirely when set, taking precedence over
    /// `assetsForKeyword`; lets a test simulate a search failure without
    /// needing a real error path through the windowing logic below.
    var searchAssetsResult: Result<[Asset], CoreError>?

    /// Overrides `searchAssetsFiltered` entirely when set; falls back to
    /// `assetsForKeyword` (ignoring the filters) when unset, matching the
    /// plain `searchAssets` fallback above -- a test that only cares about
    /// the keyword-routing part of the fake does not also need to script
    /// filters.
    var searchAssetsFilteredResult: Result<[Asset], CoreError>?
    /// Runs inside every search call, before it answers; lets a test change
    /// state (clear the search box, retype) while a search is in flight.
    var onSearchCall: (@MainActor () async -> Void)?

    /// Canned rows returned by `filterItemsRemote` (the server-side
    /// People/Geolocation + date filter), windowed the same way as the other
    /// live-fetch sources. A test scripts the whole result set here; the last
    /// person/geo/date args seen are recorded below.
    var filterItemsRemoteResult: Result<[Asset], CoreError> = .success([])
    /// Canned rows returned by `locatedAssets` (the Map view's located-photo
    /// query). A test scripts the located set here; the last space seen and the
    /// call count are recorded below.
    var locatedAssetsResult: Result<[Asset], CoreError> = .success([])
    /// Runs inside `locatedAssets`, off the main actor.
    var onLocatedAssets: (@Sendable (Space) -> Void)?
    /// Result for `fetchSearchFacets`. Defaults to an empty catalog.
    var searchFacetsResult: Result<SearchFacets, CoreError> = .success(
        SearchFacets(cameras: [], apertures: [], geocodings: [], mediaTypes: []))

    // MARK: - Quick Filter (local) call tracking

    private(set) var filterAssetsCallCount = 0
    private(set) var filterCountCallCount = 0
    private(set) var lastFilterMediaKind: MediaKind?
    private(set) var lastFilterTakenAfter: Int64?
    private(set) var lastFilterTakenBefore: Int64?
    private(set) var lastFilterMinRating: UInt8?

    private(set) var fetchPeopleCallCount = 0
    private(set) var fetchPlacesCallCount = 0
    private(set) var fetchSubjectsCallCount = 0
    private(set) var fetchTagsCallCount = 0
    private(set) var fetchLiveAlbumsCallCount = 0
    private(set) var fetchAssetsForCallCount = 0
    private(set) var searchAssetsCallCount = 0
    private(set) var searchAssetsFilteredCallCount = 0
    private(set) var fetchSearchFacetsCallCount = 0
    private(set) var filterItemsRemoteCallCount = 0
    private(set) var locatedAssetsCallCount = 0
    private(set) var lastLocatedAssetsSpace: Space?
    private(set) var lastFetchAssetsForCollection: DiscoveryCollection?
    private(set) var lastSearchKeyword: String?
    private(set) var lastSearchFilters: SearchFilters?
    private(set) var lastRemoteFilterSpace: Space?
    private(set) var lastRemoteFilterPersonId: Int64?
    private(set) var lastRemoteFilterGeocodingId: Int64?
    private(set) var lastRemoteFilterStartTime: Int64?
    private(set) var lastRemoteFilterEndTime: Int64?

    // MARK: - Call tracking

    private(set) var loginCallCount = 0
    private(set) var restoreSessionCallCount = 0
    private(set) var signOutCallCount = 0
    private(set) var probeCapabilitiesCallCount = 0
    private(set) var crawlSpaceCallCount = 0
    private(set) var reconcileDeltaCallCount = 0
    private(set) var thumbnailCallCount = 0
    private(set) var downloadOriginalCallCount = 0
    private(set) var videoPlaybackSourceCallCount = 0
    private(set) var saveEditedPhotoCallCount = 0
    private(set) var fetchCertificateCallCount = 0

    private(set) var lastOtpCode: String??
    private(set) var lastDeviceToken: String??
    private(set) var lastLoginConnection: Connection?
    private(set) var lastFetchCertificateHost: String?
    private(set) var lastCrawledSpace: Space?
    private(set) var lastReconciledSpace: Space?
    private(set) var lastThumbnailRequest: (space: Space, unitId: Int64, cacheKey: String, size: ThumbnailSize)?
    private(set) var lastDownloadRequest: (space: Space, unitId: Int64, cacheKey: String)?
    private(set) var lastVideoPlaybackRequest: (space: Space, asset: Asset)?
    private(set) var lastSaveEditedPhotoFilename: String?
    private(set) var lastSaveEditedPhotoJpeg: Data?

    // MARK: - Real delete + recycle bin call tracking

    private(set) var deleteAssetsCallCount = 0
    private(set) var recycleBinStatusCallCount = 0
    private(set) var fetchRecentlyDeletedCallCount = 0
    private(set) var restoreRecentlyDeletedCallCount = 0
    private(set) var emptyRecentlyDeletedCallCount = 0
    private(set) var recycleThumbnailCallCount = 0

    private(set) var lastDeleteAssetsIds: [Int64]?
    private(set) var lastDeleteAssetsSpace: Space?
    private(set) var lastRestoreRecentlyDeletedPaths: [String]?
    private(set) var lastEmptyRecentlyDeletedPaths: [String]?
    private(set) var lastRecycleThumbnailRequest: (recyclePath: String, size: String)?

    init() {}

    // MARK: - Auth

    func login(
        connection: Connection,
        username: String,
        password: String,
        otpCode: String?,
        deviceToken: String?
    ) async throws -> Session {
        loginCallCount += 1
        lastOtpCode = .some(otpCode)
        lastDeviceToken = .some(deviceToken)
        lastLoginConnection = connection
        await onCall?(#function)
        if let acceptedDeviceToken, let deviceToken, deviceToken == acceptedDeviceToken {
            return try (deviceTokenLoginResult ?? loginResult).get()
        }
        return try loginResult.get()
    }

    func fetchCertificate(host: String) async throws -> CertInfo {
        fetchCertificateCallCount += 1
        lastFetchCertificateHost = host
        return try fetchCertificateResult.get()
    }

    func restoreSession(connection: Connection, session: Session) async throws -> SessionState {
        restoreSessionCallCount += 1
        await onCall?(#function)
        return try restoreResult.get()
    }

    func signOut() async throws {
        signOutCallCount += 1
        await onCall?(#function)
        try signOutResult.get()
    }

    /// Sessions ended on their NAS, by sid and host.
    private(set) var endedSessions: [String] = []
    func endSession(connection: Connection, session: Session) async throws {
        endedSessions.append("\(session.sid) \(connection.host)")
    }

    // MARK: - Albums and favorites

    /// Every call that changes an album or a favorite, in order.
    enum CollectionCall: Equatable {
        case create(String)
        case add(Int64, [Int64])
        case remove(Int64, [Int64])
        case delete(Int64)
        case favorite([Int64], Bool)
    }
    private(set) var collectionCalls: [CollectionCall] = []
    /// The id of the album that `createAlbum` makes, or why it does not.
    var createAlbumResult: Result<Int64, CoreError> = .success(900)
    /// The answer to every other change of an album or a favorite.
    var collectionChangeResult: Result<Void, CoreError> = .success(())
    /// Runs inside every such call, before it answers.
    var onCollectionCall: (@MainActor () async -> Void)?

    func createAlbum(name: String) async throws -> Album {
        collectionCalls.append(.create(name))
        await onCollectionCall?()
        return Album(
            id: try createAlbumResult.get(), name: name, itemCount: 0, coverCacheKey: nil, coverUnitId: nil,
            isShared: false, isSmart: false, space: .personal)
    }
    func addToAlbum(albumId: Int64, assetIds: [Int64]) async throws { try await changeCollection(.add(albumId, assetIds)) }
    func removeFromAlbum(albumId: Int64, assetIds: [Int64]) async throws { try await changeCollection(.remove(albumId, assetIds)) }
    func deleteAlbum(albumId: Int64) async throws { try await changeCollection(.delete(albumId)) }
    func setFavorite(assetIds: [Int64], favorite: Bool) async throws { try await changeCollection(.favorite(assetIds, favorite)) }
    private func changeCollection(_ call: CollectionCall) async throws {
        collectionCalls.append(call)
        await onCollectionCall?()
        try collectionChangeResult.get()
    }

    // MARK: - Capability

    func probeCapabilities() async throws -> [ApiCapability] {
        probeCapabilitiesCallCount += 1
        return try capabilitiesResult.get()
    }

    // MARK: - Crawl / sync

    func crawlSpace(space: Space, observer: FfiCrawlObserver) async throws -> CrawlProgress {
        crawlSpaceCallCount += 1
        lastCrawledSpace = space
        lastCrawlObserver = observer
        await onCall?(#function)
        for progress in crawlProgressToEmit {
            observer.onProgress(progress: progress)
        }
        await onSync?(space)
        if let crawlSpaceResult {
            try crawlSpaceResult.get()
        }
        return crawlFinal[space] ?? CrawlProgress(space: space, done: 0, total: 0, complete: true)
    }

    func reconcileDelta(space: Space) async throws -> CrawlProgress {
        reconcileDeltaCallCount += 1
        lastReconciledSpace = space
        await onCall?(#function)
        await onSync?(space)
        try reconcileResult?.get()
        return crawlFinal[space] ?? CrawlProgress(space: space, done: 0, total: 0, complete: true)
    }

    func crawlProgress(space: Space) throws -> CrawlProgress {
        progressBySpace[space] ?? CrawlProgress(space: space, done: 0, total: 0, complete: false)
    }

    // MARK: - Windowed read (local only)

    func fetchAssets(space: Space, offset: UInt32, limit: UInt32) throws -> [Asset] {
        onFetchAssets?(Int(offset))
        if let fetchAssetsError { throw fetchAssetsError }
        let all = assets[space] ?? []
        let start = Int(offset)
        guard start < all.count else { return [] }
        let end = min(start + Int(limit), all.count)
        return Array(all[start..<end])
    }

    /// Runs before `fetchAssets` answers, with the offset that is asked for.
    var onFetchAssets: ((Int) -> Void)?
    /// Makes every page of the local index fail.
    var fetchAssetsError: CoreError?

    /// Makes the count of the local index fail.
    var assetCountError: CoreError?

    func assetCount(space: Space) throws -> UInt64 {
        if let assetCountError { throw assetCountError }
        return UInt64((assets[space] ?? []).count)
    }

    /// Buckets `assets[space]` by UTC calendar day, newest day first, with a
    /// trailing `dayStart = 0` bucket for undated rows, mirroring the real
    /// core's `date_histogram` so the grid's sectioning behaves the same
    /// against the fake. Counts sum to `assetCount`.
    func dateHistogram(space: Space) throws -> [DayCount] {
        var counts: [Int64: UInt32] = [:]
        var nullCount: UInt32 = 0
        for asset in assets[space] ?? [] {
            if let takenAt = asset.takenAt {
                let dayStart = (takenAt / 86_400) * 86_400
                counts[dayStart, default: 0] += 1
            } else {
                nullCount += 1
            }
        }
        var buckets = counts
            .map { DayCount(dayStart: $0.key, count: $0.value) }
            .sorted { $0.dayStart > $1.dayStart }
        if nullCount > 0 {
            buckets.append(DayCount(dayStart: Int64.min, count: nullCount))
        }
        return buckets
    }

    func fetchLocalAlbums(space: Space) throws -> [Album] {
        albums[space] ?? []
    }

    // MARK: - Quick Filter (local)

    func filterAssets(
        space: Space,
        mediaKind: MediaKind?,
        takenAfter: Int64?,
        takenBefore: Int64?,
        minRating: UInt8?,
        offset: UInt32,
        limit: UInt32
    ) throws -> [Asset] {
        filterAssetsCallCount += 1
        lastFilterMediaKind = mediaKind
        lastFilterTakenAfter = takenAfter
        lastFilterTakenBefore = takenBefore
        lastFilterMinRating = minRating
        let matched = filteredAssets(
            space: space, mediaKind: mediaKind, takenAfter: takenAfter,
            takenBefore: takenBefore, minRating: minRating)
        return try window(matched, offset: offset, limit: limit)
    }

    func filterCount(
        space: Space,
        mediaKind: MediaKind?,
        takenAfter: Int64?,
        takenBefore: Int64?,
        minRating: UInt8?
    ) throws -> UInt64 {
        filterCountCallCount += 1
        lastFilterMediaKind = mediaKind
        lastFilterTakenAfter = takenAfter
        lastFilterTakenBefore = takenBefore
        lastFilterMinRating = minRating
        return UInt64(filteredAssets(
            space: space, mediaKind: mediaKind, takenAfter: takenAfter,
            takenBefore: takenBefore, minRating: minRating).count)
    }

    /// Applies the same predicate the real core's SQL does to `assets[space]`,
    /// preserving the array's order (tests seed it newest-first, exactly like
    /// `fetchAssets` returns), so the fake mirrors the core faithfully: a
    /// date bound excludes undated rows, and an all-`nil` filter returns the
    /// whole space.
    private func filteredAssets(
        space: Space,
        mediaKind: MediaKind?,
        takenAfter: Int64?,
        takenBefore: Int64?,
        minRating: UInt8?
    ) -> [Asset] {
        (assets[space] ?? []).filter { asset in
            if let mediaKind, asset.mediaKind != mediaKind { return false }
            if takenAfter != nil || takenBefore != nil {
                guard let takenAt = asset.takenAt else { return false }
                if let takenAfter, takenAt < takenAfter { return false }
                if let takenBefore, takenAt > takenBefore { return false }
            }
            if let minRating, asset.rating < Int32(minRating) { return false }
            return true
        }
    }

    // MARK: - Media bytes

    func thumbnail(
        space: Space,
        unitId: Int64,
        cacheKey: String,
        size: ThumbnailSize
    ) async throws -> ThumbnailData {
        thumbnailCallCount += 1
        lastThumbnailRequest = (space, unitId, cacheKey, size)
        let delay = thumbnailDelayByAssetId[unitId] ?? thumbnailDelay
        // Captured before the delay, not read again after it: this is what
        // pins the result to the asset this call was made for even if
        // another asset's call reassigns the shared `thumbnailResult` var
        // while this call is still asleep.
        let result = thumbnailResultBySize[size] ?? thumbnailResultByAssetId[unitId] ?? thumbnailResult
        if delay > .zero {
            // Deliberately a *detached* sleep, not a plain `try? await
            // Task.sleep(for: delay)` inline here. `PhotoCellView` cancels
            // its `loadTask` on reuse, and that cancellation propagates
            // into any `Task.sleep` running as part of that same task tree,
            // making it throw (and, with `try?`, silently resume) almost
            // instantly instead of actually waiting out `delay`. That would
            // quietly defeat the whole point of this knob: it simulates a
            // real network/FFI call to the NAS, which does not abort the
            // instant Swift-side cancellation is requested. Detaching keeps
            // this sleep on its own task, immune to the caller's
            // cancellation, so the load stays genuinely in flight for the
            // full `delay`.
            await Task.detached { try? await Task.sleep(for: delay) }.value
        }
        return try result.get()
    }

    func downloadOriginal(space: Space, unitId: Int64, cacheKey: String) async throws -> String {
        downloadOriginalCallCount += 1
        lastDownloadRequest = (space, unitId, cacheKey)
        if let onDownloadOriginal { return try await onDownloadOriginal(space, unitId) }
        return try downloadResult.get()
    }

    func videoPlaybackSource(space: Space, asset: Asset) async throws -> VideoPlaybackSource {
        videoPlaybackSourceCallCount += 1
        lastVideoPlaybackRequest = (space, asset)
        return try videoPlaybackSourceResult.get()
    }

    func saveEditedPhoto(filename: String, jpeg: Data) async throws {
        saveEditedPhotoCallCount += 1
        lastSaveEditedPhotoFilename = filename
        lastSaveEditedPhotoJpeg = jpeg
        await onCall?(#function)
        try saveEditedPhotoResult.get()
    }

    // MARK: - Real delete + recycle bin

    /// Runs in `deleteAssets` before it answers, with the number of the call.
    var onDeleteAssets: ((Int) -> Void)?
    private(set) var deletedIds: [Int64] = []

    func deleteAssets(space: Space, assetIds: [Int64]) async throws {
        deleteAssetsCallCount += 1
        lastDeleteAssetsSpace = space
        lastDeleteAssetsIds = assetIds
        await onCall?(#function)
        onDeleteAssets?(deleteAssetsCallCount)
        try deleteAssetsResult.get()
        deletedIds += assetIds
    }

    func recycleBinStatus() async throws -> RecycleBinStatus {
        recycleBinStatusCallCount += 1
        return try recycleBinStatusResult.get()
    }

    func fetchRecentlyDeleted(offset: UInt32, limit: UInt32) async throws -> [RecycleItem] {
        fetchRecentlyDeletedCallCount += 1
        await onFetchRecentlyDeleted?()
        if let fetchRecentlyDeletedResult {
            return try window(try fetchRecentlyDeletedResult.get(), offset: offset, limit: limit)
        }
        return try window(recentlyDeleted, offset: offset, limit: limit)
    }

    /// The same bin in one piece, counted as one more read of it.
    func recycleBinContents() async throws -> RecycleBinContents {
        fetchRecentlyDeletedCallCount += 1
        await onFetchRecentlyDeleted?()
        return RecycleBinContents(
            items: try fetchRecentlyDeletedResult?.get() ?? recentlyDeleted, complete: recycleBinIsComplete)
    }

    func restoreRecentlyDeleted(recyclePaths: [String]) async throws {
        restoreRecentlyDeletedCallCount += 1
        lastRestoreRecentlyDeletedPaths = recyclePaths
        await onCall?(#function)
        if case .failure = restoreRecentlyDeletedResult {
            recentlyDeleted.removeAll { recycleOpRemovesBeforeFailing.contains($0.recyclePath) }
        }
        try restoreRecentlyDeletedResult.get()
    }

    func emptyRecentlyDeleted(recyclePaths: [String]) async throws {
        emptyRecentlyDeletedCallCount += 1
        lastEmptyRecentlyDeletedPaths = recyclePaths
        if case .failure = emptyRecentlyDeletedResult {
            recentlyDeleted.removeAll { recycleOpRemovesBeforeFailing.contains($0.recyclePath) }
        }
        try emptyRecentlyDeletedResult.get()
    }

    func recycleThumbnail(recyclePath: String, size: String) async throws -> Data {
        recycleThumbnailCallCount += 1
        lastRecycleThumbnailRequest = (recyclePath, size)
        return try recycleThumbnailResult.get()
    }

    // MARK: - Discovery browse

    /// Runs in the calls for people, places and search facets, before they answer.
    var onFacetCall: (@MainActor () async -> Void)?

    func fetchPeople(offset: UInt32, limit: UInt32) async throws -> [Person] {
        fetchPeopleCallCount += 1
        await onFacetCall?()
        return try window(try peopleResult.get(), offset: offset, limit: limit)
    }

    func fetchPlaces(offset: UInt32, limit: UInt32) async throws -> [Place] {
        fetchPlacesCallCount += 1
        await onFacetCall?()
        return try window(try placesResult.get(), offset: offset, limit: limit)
    }

    func fetchSubjects(offset: UInt32, limit: UInt32) async throws -> [Subject] {
        fetchSubjectsCallCount += 1
        return try window(try subjectsResult.get(), offset: offset, limit: limit)
    }

    func fetchTags(offset: UInt32, limit: UInt32) async throws -> [Tag] {
        fetchTagsCallCount += 1
        return try window(try tagsResult.get(), offset: offset, limit: limit)
    }

    func fetchAlbums(offset: UInt32, limit: UInt32) async throws -> [Album] {
        fetchLiveAlbumsCallCount += 1
        let answer = liveAlbumsResult
        await onFetchAlbums?()
        return try window(try answer.get(), offset: offset, limit: limit)
    }

    func fetchAssetsFor(collection: DiscoveryCollection, offset: UInt32, limit: UInt32) async throws -> [Asset] {
        fetchAssetsForCallCount += 1
        lastFetchAssetsForCollection = collection
        if let fetchAssetsForResult {
            return try window(try fetchAssetsForResult.get(), offset: offset, limit: limit)
        }
        return try window(assetsForCollection[collection] ?? [], offset: offset, limit: limit)
    }

    func searchAssets(keyword: String, offset: UInt32, limit: UInt32) async throws -> [Asset] {
        searchAssetsCallCount += 1
        lastSearchKeyword = keyword
        await onSearchCall?()
        if let searchAssetsResult {
            return try window(try searchAssetsResult.get(), offset: offset, limit: limit)
        }
        return try window(assetsForKeyword[keyword] ?? [], offset: offset, limit: limit)
    }

    func searchAssetsFiltered(keyword: String, filters: SearchFilters, offset: UInt32, limit: UInt32) async throws -> [Asset] {
        searchAssetsFilteredCallCount += 1
        lastSearchKeyword = keyword
        await onSearchCall?()
        lastSearchFilters = filters
        if let searchAssetsFilteredResult {
            return try window(try searchAssetsFilteredResult.get(), offset: offset, limit: limit)
        }
        return try window(assetsForKeyword[keyword] ?? [], offset: offset, limit: limit)
    }

    func fetchSearchFacets() async throws -> SearchFacets {
        fetchSearchFacetsCallCount += 1
        await onFacetCall?()
        return try searchFacetsResult.get()
    }

    func filterItemsRemote(
        space: Space,
        startTime: Int64?,
        endTime: Int64?,
        personId: Int64?,
        geocodingId: Int64?,
        offset: UInt32,
        limit: UInt32
    ) async throws -> [Asset] {
        filterItemsRemoteCallCount += 1
        lastRemoteFilterSpace = space
        lastRemoteFilterPersonId = personId
        lastRemoteFilterGeocodingId = geocodingId
        lastRemoteFilterStartTime = startTime
        lastRemoteFilterEndTime = endTime
        return try window(try filterItemsRemoteResult.get(), offset: offset, limit: limit)
    }

    /// The Map view's located-photo query. Not windowed (the real core returns
    /// the whole located set at once); returns the scripted `locatedAssetsResult`
    /// and records the space seen.
    func locatedAssets(space: Space) throws -> [Asset] {
        locatedAssetsCallCount += 1
        lastLocatedAssetsSpace = space
        onLocatedAssets?(space)
        return try locatedAssetsResult.get()
    }

    /// Shared windowing helper matching `fetchAssets`' own offset/limit
    /// slicing, reused across every discovery-browse list method above so
    /// each one honors the same paging contract the real core does.
    private func window<T>(_ all: [T], offset: UInt32, limit: UInt32) throws -> [T] {
        let start = Int(offset)
        guard start < all.count else { return [] }
        let end = min(start + Int(limit), all.count)
        return Array(all[start..<end])
    }
}
