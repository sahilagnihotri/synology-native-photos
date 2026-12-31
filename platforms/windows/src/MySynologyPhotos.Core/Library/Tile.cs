namespace MySynologyPhotos.Library;

public enum TileKind { Albums, People, Places, Subjects, Tags }

/// <summary>One album, person, place, subject or tag.</summary>
public sealed record Tile(
    string Name, uint ItemCount, DiscoveryCollection Collection, long? CoverUnitId = null, string CoverCacheKey = "",
    bool IsSmart = false, bool IsShared = false)
{
    public string Title => Name.Length > 0 ? Name : "Unnamed";
    /// <summary>For a list without pictures, where several "Unnamed" could not be told apart.</summary>
    public string Label => Name.Length > 0 ? Name : $"Unnamed, {Caption}";
    public string Caption => ItemCount == 1 ? "1 item" : $"{ItemCount:N0} items";

    /// <summary>An album the user can put photos in, take them out of, and delete.</summary>
    public bool CanChange => Collection is DiscoveryCollection.Album && !IsSmart && !IsShared;
    public PhotoQuery Query => new PhotoQuery.Collection(Collection, CanChange);

    private const uint PageSize = 500;

    public static Task<IReadOnlyList<Tile>> LoadAsync(PhotosClient client, TileKind kind)
    {
        return kind switch
        {
            TileKind.Albums => All((c, o) => c.FetchAlbums(o, PageSize), a => new Tile(
                a.name, a.itemCount, new DiscoveryCollection.Album(a.id), a.coverUnitId, a.coverCacheKey ?? "", a.isSmart, a.isShared)),
            // People hidden in DSM stay hidden here.
            TileKind.People => All((c, o) => c.FetchPeople(o, PageSize), p => p.show ? new Tile(
                p.name, p.itemCount, new DiscoveryCollection.Person(p.id), p.coverUnitId) : null),
            TileKind.Places => All((c, o) => c.FetchPlaces(o, PageSize), p => new Tile(
                p.name, p.itemCount, new DiscoveryCollection.Place(p.id))),
            TileKind.Subjects => All((c, o) => c.FetchSubjects(o, PageSize), s => new Tile(
                s.name, s.itemCount, new DiscoveryCollection.Subject(s.id))),
            _ => All((c, o) => c.FetchTags(o, PageSize), t => new Tile(
                t.name, t.itemCount, new DiscoveryCollection.Tag(t.id))),
        };

        async Task<IReadOnlyList<Tile>> All<T>(Func<IPhotosCore, uint, Task<T[]>> fetch, Func<T, Tile?> map)
        {
            var tiles = new List<Tile>();
            for (uint offset = 0; ; offset += PageSize)
            {
                var page = await client.Remote(c => fetch(c, offset));
                tiles.AddRange(page.Select(map).OfType<Tile>());
                if (page.Length < PageSize) return tiles;
            }
        }
    }
}
