import Foundation
import PhotosCore

/// Changes to albums and favorites. None of them touches a photo: an album and
/// a favorite mark live in Synology Photos, not in the files. Personal photos
/// only, and not smart albums (they fill themselves) or shared ones (their
/// photos are shown to others).
@MainActor
@Observable
final class CollectionsController {
    typealias Photos = @MainActor () async -> [Asset]?

    /// Something changed, or may have: a failed change can be done in part.
    /// `photosLeft` is true when photos may be gone from the list of that
    /// album or of Favorites.
    enum Change: Equatable {
        case albums(id: Int64?, photosLeft: Bool)
        case favorites(photosLeft: Bool)

        /// This list has other photos now, so it has to load again. Also after
        /// photos were added: the user can have opened it meanwhile.
        func affects(_ shown: DiscoveryCollection?) -> Bool {
            switch self {
            case .albums(let id?, _): return shown == .album(id: id)
            case .albums(nil, _): return false
            case .favorites: return shown == .favorites
            }
        }

        var photosMayBeGone: Bool {
            switch self {
            case .albums(_, let left), .favorites(let left): return left
            }
        }
    }

    /// The open question for an album, or only for the name of a new one when
    /// there are no photos.
    struct Choice: Identifiable {
        let id = UUID()
        let photos: [Asset]
        var title: String { photos.isEmpty ? "New Album" : "Add \(ActionStatus.items(photos.count)) to an album" }
    }

    enum AlbumList: Equatable {
        case loading
        case loaded([DiscoveryTile])
        case failed(String)
    }

    let status: ActionStatus
    private(set) var choice: Choice?
    private(set) var albumList: AlbumList = .loading
    /// The album the user is asked about before it is deleted.
    private(set) var albumToDelete: DiscoveryTile?
    @ObservationIgnored var onChanged: (Change) async -> Void = { _ in }
    @ObservationIgnored private let client: PhotosCoreClient

    init(client: PhotosCoreClient, status: ActionStatus) {
        self.client = client
        self.status = status
    }

    // MARK: - Favorites

    func setFavorite(_ favorite: Bool, in space: Space, photos: @escaping Photos) async {
        guard let assets = await begin(in: space, photos: photos) else { return }
        defer { status.finish() }
        let ids = assets.map(\.id)
        await change(
            favorite ? "Adding to Favorites..." : "Removing from Favorites...",
            done: "\(ActionStatus.items(ids.count)) \(favorite ? "added to" : "removed from") Favorites",
            failed: "Could not change your favorites.", photos: ids.count,
            then: .favorites(photosLeft: !favorite)
        ) { try await self.client.setFavorite(assetIds: ids, favorite: favorite) }
    }

    // MARK: - Photos of an album

    /// `album` is the one on screen when the user asked.
    func remove(from album: Int64, in space: Space, photos: @escaping Photos) async {
        guard let assets = await begin(in: space, photos: photos) else { return }
        defer { status.finish() }
        let ids = assets.map(\.id)
        await change(
            "Removing from the album...",
            done: "\(ActionStatus.items(ids.count)) removed from the album, and still in your library",
            failed: "Could not remove the photos from the album.", photos: ids.count,
            then: .albums(id: album, photosLeft: true)
        ) { try await self.client.removeFromAlbum(albumId: album, assetIds: ids) }
    }

    /// Loads the photos, then asks for an album or the name of a new one.
    func requestAdd(in space: Space, photos: @escaping Photos) async {
        guard let assets = await begin(in: space, photos: photos) else { return }
        albumList = .loading
        choice = Choice(photos: assets)
    }

    /// Asks for the name of an empty album.
    func requestNewAlbum() {
        guard status.begin() else { return }
        choice = Choice(photos: [])
    }

    func cancelChoice() {
        guard choice != nil else { return } // the sheet also closes after an answer
        choice = nil
        status.finish()
    }

    /// The albums that photos can be put in, by name.
    func loadAlbums() async {
        guard let asked = choice?.id else { return }
        albumList = .loading
        let list: AlbumList
        do {
            let tiles = try await DiscoveryTile.allAlbums(client).filter(\.canChange)
            list = .loaded(tiles.sorted { $0.displayName.localizedStandardCompare($1.displayName) == .orderedAscending })
        } catch { list = .failed((error as? CoreError)?.userMessage ?? "Could not load your albums.") }
        if choice?.id == asked { albumList = list }
    }

    func add(to album: DiscoveryTile) async {
        guard album.canChange, let photos = takeChoice() else { return }
        defer { status.finish() }
        let ids = photos.map(\.id)
        await change(
            "Adding to the album...",
            done: "\(ActionStatus.items(ids.count)) added to \"\(album.displayName)\"",
            failed: "Could not add the photos to the album.", photos: ids.count,
            then: .albums(id: album.id, photosLeft: false)
        ) { try await self.client.addToAlbum(albumId: album.id, assetIds: ids) }
    }

    /// Makes an album, with the photos in it that the user was asked about.
    func create(named typed: String) async {
        guard let name = Self.albumName(typed), let photos = takeChoice() else { return }
        defer { status.finish() }
        let ids = photos.map(\.id)
        var made: Int64?
        await change(
            "Creating the album...",
            done: ids.isEmpty ? "Album \"\(name)\" created" : "Album \"\(name)\" created with \(ActionStatus.items(ids.count))",
            failed: "Could not create the album.", photos: 0,
            then: .albums(id: nil, photosLeft: false)
        ) {
            let album = try await self.client.createAlbum(name: name).id
            made = album
            guard !ids.isEmpty, self.status.isCurrent else { return }
            try await self.client.addToAlbum(albumId: album, assetIds: ids)
        } explain: { reason in
            made == nil ? reason : "The album \"\(name)\" was created, but not all photos could be added. \(reason)"
        }
    }

    /// The name as it will be used, or nil when it is not one.
    static func albumName(_ typed: String) -> String? {
        let name = typed.trimmingCharacters(in: .whitespacesAndNewlines)
        return name.isEmpty ? nil : name
    }

    // MARK: - Delete an album

    func requestDelete(_ album: DiscoveryTile) {
        guard album.canChange, status.begin() else { return }
        albumToDelete = album
    }

    func cancelDelete() {
        guard albumToDelete != nil else { return }
        albumToDelete = nil
        status.finish()
    }

    func confirmDelete() async {
        guard let album = albumToDelete else { return }
        albumToDelete = nil
        defer { status.finish() }
        await change(
            "Deleting the album...",
            done: "Album \"\(album.displayName)\" deleted. Its photos are still in your library.",
            failed: "Could not delete the album.", photos: 0,
            then: .albums(id: album.id, photosLeft: true)
        ) { try await self.client.deleteAlbum(albumId: album.id) }
    }

    static func deleteQuestion(_ album: DiscoveryTile) -> String {
        "Delete the album \"\(album.displayName)\"? Its photos stay in your library."
    }

    // MARK: - Steps

    /// Photos of the Shared Space have ids of their own, which mean other
    /// photos here. Nil, with the turn given back, when there is nothing to do.
    private func begin(in space: Space, photos: @escaping Photos) async -> [Asset]? {
        guard space == .personal, status.begin() else { return nil }
        if let assets = await status.load(photos), assets.allSatisfy({ $0.space == .personal }) { return assets }
        status.finish()
        return nil
    }

    private func takeChoice() -> [Asset]? {
        defer { choice = nil }
        return choice?.photos
    }

    private func change(
        _ text: String, done: String, failed: String, photos: Int, then: Change,
        _ call: () async throws -> Void, explain: (String) -> String = { $0 }
    ) async {
        guard status.isCurrent else { return }
        status.show(text)
        do {
            try await call()
            guard status.isCurrent else { return }
            status.notice = done
        } catch {
            guard status.isCurrent else { return }
            var reason = (error as? CoreError)?.userMessage ?? failed
            // A long list goes out in parts.
            if photos > 1, !Self.isUnavailable(error) { reason += " Some of the photos may be done already." }
            status.errorMessage = explain(reason)
        }
        await onChanged(then)
    }

    private static func isUnavailable(_ error: Error) -> Bool {
        if case CoreError.CapabilityUnavailable = error { return true }
        return false
    }
}
