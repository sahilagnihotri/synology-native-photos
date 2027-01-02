import PhotosCore

/// A single tile in a discovery-browse grid (People/Places/Subjects/Tags/
/// Albums), normalized from whichever core model backs it so the grid view
/// has one shape to render regardless of collection type.
///
/// `coverUnitId` is `nil` for every kind except Person and Album:
/// Places/Subjects/Tags carry no cover thumbnail on the real NAS (verified:
/// Geocoding, Concept, and GeneralTag list rows have no thumbnail field),
/// so those tiles show a glyph placeholder instead of a photo. An Album's
/// `coverUnitId` is `nil` whenever the album has no cover yet (e.g. empty).
///
/// `isSmart`/`isShared` are only ever set for an Album tile (`false` for
/// every other kind); the grid view uses them to show a small smart/shared
/// badge, per the brief.
struct DiscoveryTile: Identifiable, Hashable {
    let id: Int64
    let displayName: String
    let itemCount: UInt32
    let coverUnitId: Int64?
    /// The cache key to send alongside `coverUnitId` when fetching the
    /// cover thumbnail. Empty for every kind except Album (Person carries
    /// no cache_key on the real NAS, see `DiscoveryCoverCache`'s doc
    /// comment).
    let coverCacheKey: String
    let isSmart: Bool
    let isShared: Bool
    /// What selecting this tile should route to, or `nil` if the tile is
    /// not selectable.
    let collection: DiscoveryCollection?

    init(person: Person) {
        id = person.id
        displayName = person.name
        itemCount = person.itemCount
        coverUnitId = person.coverUnitId
        coverCacheKey = ""
        isSmart = false
        isShared = false
        collection = .person(id: person.id)
    }

    init(place: Place) {
        id = place.id
        displayName = place.name
        itemCount = place.itemCount
        coverUnitId = nil
        coverCacheKey = ""
        isSmart = false
        isShared = false
        collection = .place(id: place.id)
    }

    init(subject: Subject) {
        id = subject.id
        displayName = subject.name
        itemCount = subject.itemCount
        coverUnitId = nil
        coverCacheKey = ""
        isSmart = false
        isShared = false
        collection = .subject(id: subject.id)
    }

    init(tag: Tag) {
        id = tag.id
        displayName = tag.name
        itemCount = tag.itemCount
        coverUnitId = nil
        coverCacheKey = ""
        isSmart = false
        isShared = false
        collection = .tag(id: tag.id)
    }

    init(album: Album) {
        id = album.id
        displayName = album.name
        itemCount = album.itemCount
        coverUnitId = album.coverUnitId
        coverCacheKey = album.coverCacheKey ?? ""
        isSmart = album.isSmart
        isShared = album.isShared
        collection = .album(id: album.id)
    }
}

extension DiscoveryTile {
    /// An album the user can put photos in, take them out of, and delete. A
    /// smart album fills itself, a shared one shows its photos to others.
    var canChange: Bool {
        guard case .album = collection else { return false }
        return !isSmart && !isShared
    }

    /// What the tile is called on screen. DSM finds people before they have a name.
    var title: String { displayName.isEmpty ? "Unnamed" : displayName }

    private static let pageSize: UInt32 = 500

    static func allAlbums(_ client: PhotosCoreClient) async throws -> [DiscoveryTile] {
        try await all(.albums, client)
    }

    /// Every tile of a kind, also past the first page.
    static func all(_ kind: DiscoveryKind, _ client: PhotosCoreClient) async throws -> [DiscoveryTile] {
        switch kind {
        case .people:
            // People hidden in DSM stay hidden here.
            try await pages({ try await client.fetchPeople(offset: $0, limit: pageSize) }) {
                $0.show ? DiscoveryTile(person: $0) : nil
            }
        case .places:
            try await pages({ try await client.fetchPlaces(offset: $0, limit: pageSize) }, DiscoveryTile.init(place:))
        case .subjects:
            try await pages({ try await client.fetchSubjects(offset: $0, limit: pageSize) }, DiscoveryTile.init(subject:))
        case .tags:
            try await pages({ try await client.fetchTags(offset: $0, limit: pageSize) }, DiscoveryTile.init(tag:))
        case .albums:
            try await pages({ try await client.fetchAlbums(offset: $0, limit: pageSize) }, DiscoveryTile.init(album:))
        }
    }

    private static func pages<Row>(
        _ fetch: (UInt32) async throws -> [Row], _ tile: (Row) -> DiscoveryTile?
    ) async throws -> [DiscoveryTile] {
        var all: [DiscoveryTile] = [], offset: UInt32 = 0
        while true {
            let page = try await fetch(offset)
            all += page.compactMap(tile)
            if page.count < Int(pageSize) { return all }
            // By rows read, not by tiles kept: a hidden person has no tile.
            offset += pageSize
        }
    }
}
