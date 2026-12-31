namespace MySynologyPhotos.Library;

/// <summary>What to tell the user after a change. A failed one can still have changed a part.</summary>
public sealed record Change(string Text, bool Done);

/// <summary>
/// Changes to albums and favorites. None of them touches a photo: an album and
/// a favorite mark live in Synology Photos, not in the files. Personal photos only.
/// </summary>
/// <param name="account">Changes at every sign out. The ids of one account mean other photos in the next.</param>
public sealed class Collections(PhotosClient client, Func<int> account)
{
    /// <summary>To pass to a change that starts now, before the user is asked anything.</summary>
    public int Account => account();

    /// <summary>The albums that photos can be put in, by name. A smart album fills itself, and a shared one shows its photos to others.</summary>
    public async Task<IReadOnlyList<Tile>> AlbumsAsync() =>
        [.. (await Tile.LoadAsync(client, TileKind.Albums)).Where(t => t.CanChange).OrderBy(t => t.Name, StringComparer.CurrentCultureIgnoreCase)];

    /// <summary>The name as it will be used, or null when it is not one.</summary>
    public static string? AlbumName(string? typed) => typed?.Trim() is { Length: > 0 } name ? name : null;

    public static string DeleteQuestion(Tile album) => $"Delete the album \"{album.Title}\"? Its photos stay in your library.";

    /// <summary>Makes an album, with these photos in it when there are some. Null when the user signed out meanwhile.</summary>
    public async Task<Change?> CreateAsync(int started, string name, IReadOnlyList<Asset> assets)
    {
        long album = 0;
        var made = await RunAsync(started, async c => album = (await c.CreateAlbum(name)).id, $"Album \"{name}\" created", "Could not create the album.");
        if (made is not { Done: true } || assets.Count == 0) return made;
        var filled = await RunAsync(started, c => c.AddToAlbum(album, Ids(assets)), $"Album \"{name}\" created with {Items(assets)}", "Could not add the photos.");
        return filled is { Done: false } ? filled with { Text = $"The album \"{name}\" was created, but not all photos could be added. {filled.Text}" } : filled;
    }

    public Task<Change?> AddAsync(int started, Tile album, IReadOnlyList<Asset> assets) => RunAsync(started,
        c => c.AddToAlbum(Id(album), Ids(assets)), $"{Items(assets)} added to \"{album.Title}\"", "Could not add the photos to the album.");

    public Task<Change?> RemoveAsync(int started, long album, IReadOnlyList<Asset> assets) => RunAsync(started,
        c => c.RemoveFromAlbum(album, Ids(assets)), $"{Items(assets)} removed from the album, and still in your library", "Could not remove the photos from the album.");

    public Task<Change?> DeleteAsync(int started, Tile album) => RunAsync(started,
        c => c.DeleteAlbum(Id(album)), $"Album \"{album.Title}\" deleted. Its photos are still in your library.", "Could not delete the album.");

    public Task<Change?> SetFavoriteAsync(int started, IReadOnlyList<Asset> assets, bool favorite) => RunAsync(started,
        c => c.SetFavorite(Ids(assets), favorite), $"{Items(assets)} {(favorite ? "added to" : "removed from")} Favorites", "Could not change your favorites.");

    private async Task<Change?> RunAsync(int started, Func<IPhotosCore, Task> change, string done, string failed)
    {
        if (started != account()) return null;
        Change result;
        try
        {
            await client.Remote(change);
            result = new(done, true);
        }
        catch (Exception e) { result = new(e.UserMessage(failed), false); }
        return started == account() ? result : null;
    }

    /// <summary>A last guard: the pages offer only albums that <see cref="Tile.CanChange"/>.</summary>
    private static long Id(Tile album) => album is { CanChange: true, Collection: DiscoveryCollection.Album { id: var id } }
        ? id : throw new ArgumentException("This album cannot be changed.", nameof(album));

    /// <summary>Photos of the Shared Space have ids of their own, which mean other photos here.</summary>
    private static long[] Ids(IReadOnlyList<Asset> assets) => assets.All(a => a.space == Space.Personal)
        ? [.. assets.Select(a => a.id)] : throw new ArgumentException("Only personal photos can be in an album or a favorite.", nameof(assets));

    private static string Items(IReadOnlyList<Asset> assets) => assets.Count == 1 ? "1 item" : $"{assets.Count:N0} items";
}
