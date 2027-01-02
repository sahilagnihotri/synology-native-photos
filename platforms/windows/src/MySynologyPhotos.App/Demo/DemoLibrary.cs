using MySynologyPhotos.Auth;

namespace MySynologyPhotos.Desktop.Demo;

/// <summary>
/// A made up library for development: start a Debug build with the argument
/// "demo". No NAS, no network and no real settings are touched. Not compiled
/// into Release builds. The Linux app compiles this file too. Any password signs in; the two-factor code is 123456.
/// "demo away" starts with a remembered session while the NAS does not answer the
/// first time; "demo full-bin" starts with 3,000 items in the recycle bin.
/// </summary>
internal static class DemoLibrary
{
    public static string Folder { get; } = Path.Combine(Path.GetTempPath(), "MySynologyPhotos-demo");

    public static Services Services(bool away, bool fullBin)
    {
        var paths = AppPaths.Under(Folder);
        paths.Create();
        var memory = new Memory();
        if (away)
        {
            const string host = "https://demo-nas";
            var secrets = new AccountSecrets(memory);
            secrets.SaveCertificate(host, [1, 2, 3]);
            secrets.SaveSession(host, new Session("demo", null, "demo", "device"));
            var settings = AppSettings.Load(paths.Settings);
            (settings.Host, settings.Username, settings.RememberMe, settings.SessionActive) = (host, "demo", true, true);
            settings.Save();
        }
        return new Services(new DemoCore(paths.Cache, away, fullBin), memory, paths);
    }

    private sealed class Memory : ISecretStore
    {
        private readonly Dictionary<string, byte[]> _items = [];
        public byte[]? Read(string name) => _items.GetValueOrDefault(name);
        public void Write(string name, byte[] value) => _items[name] = value;
        public void Delete(string name) => _items.Remove(name);
    }
}

internal sealed class DemoCore : IPhotosCore
{
    private readonly string _cache;
    private string _user = "";
    private readonly Lock _lock = new();
    private readonly List<Asset> _assets = [], _shared = [];
    private readonly List<(Asset Asset, RecycleItem Item)> _bin = [];
    private readonly HashSet<Space> _imported = [];
    private readonly HashSet<long> _favorites;
    private readonly List<(long Id, string Name, HashSet<long> Photos)> _albums;

    private static readonly (string Name, double Lat, double Lon)[] Places =
        [("Oslo", 59.91, 10.75), ("Bergen", 60.39, 5.32), ("Lisbon", 38.72, -9.14), ("Kyoto", 35.01, 135.77), ("Mumbai", 19.08, 72.88), ("New York", 40.71, -74.0)];

    private bool _away;

    public DemoCore(string cache, bool away, bool fullBin)
    {
        (_cache, _away) = (cache, away);
        var random = new Random(7);
        var time = new DateTimeOffset(2026, 12, 30, 18, 0, 0, TimeSpan.Zero).ToUnixTimeSeconds();
        for (var i = 0; i < 20_000; i++)
        {
            time -= random.Next(20) == 0 ? random.Next(86400 * 6) : random.Next(3000);
            var video = i % 17 == 5;
            var place = random.Next(3) == 0 ? Places[random.Next(Places.Length)] : default;
            _assets.Add(new Asset(i + 1, i + 100_001, $"{i}_{time}", $"IMG_{9999 - i % 9000:0000}.{(video ? "MOV" : "JPG")}", video ? MediaKind.Video : MediaKind.Photo,
                time, null, 4032, 3024, (ulong)(2_000_000 + i), Space.Personal, null, (byte)(i % 11 == 0 ? 5 : 0), "", "Demo Camera", "f/1.8", "1/120 s", "26 mm", "100", "",
                video ? "83000" : "", video ? "30" : "", video ? "h264" : "", video ? "mov" : "",
                place.Name is null ? null : place.Lat + random.NextDouble() * .3, place.Name is null ? null : place.Lon + random.NextDouble() * .3));
        }
        _shared.AddRange(_assets.Where(a => a.id % 40 == 0).Select(a => a with { id = a.id + 500_000, unitId = a.unitId + 500_000, filename = "SHARED_" + a.filename, space = Space.Shared }));
        _favorites = [.. _assets.Where(a => a.rating == 5).Select(a => a.id)];
        _albums = [.. Enumerable.Range(1, 12).Select(i => ((long)i, $"Album {i}", _assets.Where(a => a.id % 40 == i).Select(a => a.id).ToHashSet()))];
        if (!fullBin) return;
        _bin.AddRange(_assets.Take(3_000).Select(a => (a, Binned(a))));
        _assets.RemoveRange(0, 3_000);
    }

    private static Asset[] Page(IEnumerable<Asset> all, uint offset, uint limit) => [.. all.Skip((int)offset).Take((int)limit)];
    private T Locked<T>(Func<T> read) { lock (_lock) return read(); }
    private IEnumerable<Asset> In(Space space) => !_imported.Contains(space) ? [] : space == Space.Shared ? _shared : _assets;
    private IEnumerable<Asset> Visible => In(Space.Personal);

    // The UI tests make these files in the cache folder, to reach what a real NAS does when it is slow or away.
    private bool Asked(string file) => File.Exists(Path.Combine(_cache, file));
    /// <summary>Waits while the file is there.</summary>
    private async Task HeldAsync(string file) { while (Asked(file)) await Task.Delay(50); }
    private async Task<Asset[]> LaterPage(uint offset, Func<Asset[]> read)
    {
        if (offset > 0) await HeldAsync("hold-pages");
        if (offset > 0 && Asked("fail-pages")) throw new CoreException.Network("The made up NAS is away.");
        return Locked(read);
    }

    // Session
    public Task<CertInfo> FetchCertificate(string host) => Task.FromResult(new CertInfo([1, 2, 3], string.Concat(Enumerable.Range(16, 32).Select(i => i.ToString("x2"))), "CN=demo-nas"));
    public async Task<Session> Login(Connection connection, string username, string password, string? otpCode, string? deviceToken)
    {
        await Task.Delay(300);
        if (deviceToken is null && otpCode != "123456") throw new CoreException.OtpRequired();
        _user = username;
        return new Session("demo", null, username, "device");
    }
    public Task<SessionState> RestoreSession(Connection connection, Session session)
    {
        if (_away) { _away = false; throw new CoreException.Network("The made up NAS is away."); }
        _user = session.username;
        return Task.FromResult(SessionState.Valid);
    }
    public Task SignOut() => Task.CompletedTask;
    public Task EndSession(Connection connection, Session session) => Task.CompletedTask;
    public Task<ApiCapability[]> ProbeCapabilities() => Task.FromResult<ApiCapability[]>([]);

    // Library
    public ulong AssetCount(Space space) => Locked(() => (ulong)In(space).Count());
    public Asset[] FetchAssets(Space space, uint offset, uint limit)
    {
        while (offset > 0 && Asked("hold-pages")) Thread.Sleep(50); // on a worker thread, as all calls
        return Locked(() => Page(In(space), offset, limit));
    }
    public DayCount[] DateHistogram(Space space) => Locked(() => In(space).GroupBy(a => a.takenAt!.Value / 86400 * 86400).Select(g => new DayCount(g.Key, (uint)g.Count())).ToArray());
    public Asset[] LocatedAssets(Space space) => Locked(() => In(space).Where(a => a.latitude is not null).ToArray());
    public CrawlProgress CrawlProgress(Space space) => new(space, 0, 0, _imported.Contains(space));
    public async Task<CrawlProgress> CrawlSpace(Space space, FfiCrawlObserver observer)
    {
        var total = (uint)(space == Space.Shared ? _shared : _assets).Count;
        for (uint i = 1; i <= 8; i++) { await Task.Delay(150); observer.OnProgress(new(space, i * total / 8, total, false)); }
        lock (_lock) _imported.Add(space);
        return new(space, total, total, true);
    }
    public async Task<CrawlProgress> ReconcileDelta(Space space) { await Task.Delay(500); AddNewPhoto(); var n = AssetCount(space); return new(space, n, n, true); }

    private void AddNewPhoto()
    {
        if (!Asked("new-photo")) return;
        File.Delete(Path.Combine(_cache, "new-photo"));
        lock (_lock) _assets.Insert(0, _assets[0] with { id = 800_000, unitId = 800_000, cacheKey = "new", filename = "NEW_0001.JPG", mediaKind = MediaKind.Photo });
    }

    private IEnumerable<Asset> Filter(Space space, MediaKind? kind, long? after, long? before, byte? rating) => In(space).Where(a =>
        (kind is null || a.mediaKind == kind) && (after is null || a.takenAt >= after) && (before is null || a.takenAt <= before) && (rating is null || a.rating >= rating));
    public Asset[] FilterAssets(Space space, MediaKind? mediaKind, long? takenAfter, long? takenBefore, byte? minRating, uint offset, uint limit) =>
        Locked(() => Page(Filter(space, mediaKind, takenAfter, takenBefore, minRating), offset, limit));
    public ulong FilterCount(Space space, MediaKind? mediaKind, long? takenAfter, long? takenBefore, byte? minRating) =>
        Locked(() => (ulong)Filter(space, mediaKind, takenAfter, takenBefore, minRating).Count());
    public Task<Asset[]> FilterItemsRemote(Space space, long? startTime, long? endTime, long? personId, long? geocodingId, uint offset, uint limit) =>
        Task.FromResult(Locked(() => Page(Filter(space, null, startTime, endTime, null).Where(a => a.id % 9 == (personId ?? geocodingId) % 9), offset, limit)));
    public Task<Asset[]> FetchAssetsFor(DiscoveryCollection collection, uint offset, uint limit) => LaterPage(offset, () => Page(Visible.Where(a => collection switch
    {
        DiscoveryCollection.Favorites => _favorites.Contains(a.id), DiscoveryCollection.Album c => PhotosOf(c.id).Contains(a.id), DiscoveryCollection.Person c => a.id % 60 == c.id,
        DiscoveryCollection.Place c => a.id % 50 == c.id, DiscoveryCollection.Tag c => a.id % 70 == c.id, DiscoveryCollection.Subject c => a.id % 80 == c.id, _ => false,
    }), offset, limit));
    public Task<Asset[]> SearchAssets(string keyword, uint offset, uint limit) => SearchAssetsFiltered(keyword, new(null, null), offset, limit);
    public Task<Asset[]> SearchAssetsFiltered(string keyword, SearchFilters filters, uint offset, uint limit) =>
        LaterPage(offset, () => Page(Filter(Space.Personal, null, filters.startTime, filters.endTime, null).Where(a => a.filename.Contains(keyword, StringComparison.OrdinalIgnoreCase)), offset, limit));

    // Collections
    private static Task<T[]> Once<T>(uint offset, IEnumerable<T> items) => Task.FromResult<T[]>(offset == 0 ? [.. items] : []);
    public Task<Album[]> FetchAlbums(uint offset, uint limit) => Once(offset, Locked(() => _albums.Select(a =>
        new Album(a.Id, a.Name, (uint)a.Photos.Count, a.Photos.Count > 0 ? $"{a.Id}_x" : null, a.Photos.Count > 0 ? 100_000 + a.Photos.Min() : null, a.Id == 2, a.Id == 3, Space.Personal)).ToArray()));
    private HashSet<long> PhotosOf(long album) => _albums.Find(a => a.Id == album).Photos ?? [];
    public Album[] FetchLocalAlbums(Space space) => [];
    public Task<Person[]> FetchPeople(uint offset, uint limit) => Once(offset, Enumerable.Range(1, 9).Select(i => new Person(i, i == 9 ? "" : _user == "demo" ? $"Person {i}" : $"{_user} {i}", 333, 100_000 + i, true)));
    public Task<Place[]> FetchPlaces(uint offset, uint limit) => Once(offset, Places.Select((p, i) => new Place(i + 1, p.Name, "", "", "", 400)));
    public Task<Subject[]> FetchSubjects(uint offset, uint limit) => Once(offset, new[] { new Subject(1, "Beach", 12), new Subject(2, "Dog", 40) });
    public Task<Tag[]> FetchTags(uint offset, uint limit) => Once(offset, new[] { new Tag(1, "family", 285), new Tag(2, "travel", 285) });
    public Task<SearchFacets> FetchSearchFacets() => Task.FromResult(new SearchFacets([new(1, "Demo Camera")], [], [.. Places.Select((p, i) => new Facet(i, p.Name))], []));

    // Pictures: a colour and a hill per photo, as an uncompressed bitmap
    private static byte[] Picture(long seed, int w, int h)
    {
        var r = new Random((int)seed);
        byte[] sky = [(byte)r.Next(120, 256), (byte)r.Next(90, 220), (byte)r.Next(60, 220)], ground = [(byte)r.Next(100), (byte)r.Next(60, 160), (byte)r.Next(100)];
        var (peak, high) = (r.NextDouble(), .3 + r.NextDouble() * .4);
        var row = (w * 3 + 3) / 4 * 4;
        var data = new byte[54 + row * h];
        (data[0], data[1]) = ((byte)'B', (byte)'M');
        BitConverter.TryWriteBytes(data.AsSpan(2), data.Length); data[10] = 54; data[14] = 40;
        BitConverter.TryWriteBytes(data.AsSpan(18), w); BitConverter.TryWriteBytes(data.AsSpan(22), h); data[26] = 1; data[28] = 24;
        for (var y = 0; y < h; y++)
            for (var x = 0; x < w; x++)
            {
                var hill = (double)y / h < high - Math.Abs((double)x / w - peak) * .6; // rows run from the bottom up
                for (var c = 0; c < 3; c++) data[54 + y * row + x * 3 + c] = hill ? ground[c] : (byte)(sky[c] * (.7 + .3 * y / h));
            }
        return data;
    }
    public async Task<ThumbnailData> Thumbnail(Space space, long unitId, string cacheKey, ThumbnailSize size)
    {
        await Task.Delay(30);
        return size == ThumbnailSize.Xl ? new("", Picture(unitId, 1280, 960)) : new("", Picture(unitId, 320, 240));
    }
    public async Task<string> DownloadOriginal(Space space, long unitId, string cacheKey)
    {
        await Task.Delay(400);
        var folder = Directory.CreateDirectory(Path.Combine(_cache, "originals")).FullName;
        var path = Path.Combine(folder, $"syno-orig-{unitId}");
        if ((unitId - 100_001) % 17 == 5) // the videos of the constructor
        {
#if WINDOWS
            var clips = new Windows.Media.Editing.MediaComposition();
            clips.Clips.Add(Windows.Media.Editing.MediaClip.CreateFromColor(Microsoft.UI.Colors.SteelBlue, TimeSpan.FromSeconds(20)));
            var target = await (await Windows.Storage.StorageFolder.GetFolderFromPathAsync(folder)).CreateFileAsync($"syno-orig-{unitId}", Windows.Storage.CreationCollisionOption.ReplaceExisting);
            await clips.RenderToFileAsync(target, Windows.Media.Editing.MediaTrimmingPreference.Fast, Windows.Media.MediaProperties.MediaEncodingProfile.CreateMp4(Windows.Media.MediaProperties.VideoEncodingQuality.Qvga));
#else
            await File.WriteAllBytesAsync(path, Clip());
#endif
            return path;
        }
        await File.WriteAllBytesAsync(path, Picture(unitId, 4032, 3024));
        return path;
    }
#if !WINDOWS
    /// <summary>20 seconds in the simplest video format there is: a header, then every picture as it is. It gets brighter.</summary>
    private static byte[] Clip()
    {
        const int width = 160, height = 120, frames = 200;
        using var file = new MemoryStream();
        file.Write("YUV4MPEG2 W160 H120 F10:1 Ip A1:1 C420jpeg\n"u8);
        for (var i = 0; i < frames; i++)
        {
            file.Write("FRAME\n"u8);
            file.Write([.. Enumerable.Repeat((byte)(60 + i / 2), width * height), .. Enumerable.Repeat((byte)170, width * height / 4), .. Enumerable.Repeat((byte)90, width * height / 4)]);
        }
        return file.ToArray();
    }
#endif
    public Task<VideoPlaybackSource> VideoPlaybackSource(Space space, Asset asset) => throw new CoreException.Network("demo");

    // Changes, in memory only
    public async Task<RecycleBinStatus> RecycleBinStatus() { await HeldAsync("hold-bin"); return Interop.RecycleBinStatus.Enabled; }
    private static RecycleItem Binned(Asset a) =>
        new($"/home/#recycle/Photos/{a.id}/{a.filename}", a.filename, DateTimeOffset.UtcNow.ToUnixTimeSeconds(), a.fileSize!.Value, a.mediaKind);
    public async Task DeleteAssets(Space space, long[] assetIds)
    {
        await HeldAsync("hold-changes");
        lock (_lock)
            foreach (var asset in In(space).Where(a => assetIds.Contains(a.id)).ToArray())
            {
                if (space == Space.Shared) { _shared.Remove(asset); continue; } // its recycle bin is another one
                _assets.Remove(asset);
                _bin.Add((asset, Binned(asset)));
            }
    }
    public Task<Album> CreateAlbum(string name) => Task.FromResult(Locked(() =>
    {
        _albums.Add((_albums.Count == 0 ? 1 : _albums.Max(a => a.Id) + 1, name, []));
        return new Album(_albums[^1].Id, name, 0, null, null, false, false, Space.Personal);
    }));
    public async Task AddToAlbum(long albumId, long[] assetIds) { await HeldAsync("hold-changes"); lock (_lock) PhotosOf(albumId).UnionWith(assetIds); }
    public async Task RemoveFromAlbum(long albumId, long[] assetIds) { await HeldAsync("hold-changes"); lock (_lock) PhotosOf(albumId).ExceptWith(assetIds); }
    public async Task DeleteAlbum(long albumId) { await HeldAsync("hold-changes"); lock (_lock) _albums.RemoveAll(a => a.Id == albumId); }
    public async Task SetFavorite(long[] assetIds, bool favorite)
    {
        await HeldAsync("hold-changes");
        lock (_lock) if (favorite) _favorites.UnionWith(assetIds); else _favorites.ExceptWith(assetIds);
    }
    public Task<RecycleItem[]> FetchRecentlyDeleted(uint offset, uint limit) => Task.FromResult(Locked(() => _bin.Skip((int)offset).Take((int)limit).Select(b => b.Item).ToArray()));
    public Task<RecycleBinContents> RecycleBinContents() => Task.FromResult(new RecycleBinContents(Locked(() => _bin.Select(b => b.Item).ToArray()), true));
    public Task RestoreRecentlyDeleted(string[] recyclePaths)
    {
        lock (_lock)
            foreach (var entry in _bin.Where(b => recyclePaths.Contains(b.Item.recyclePath)).ToArray())
            {
                _bin.Remove(entry);
                _assets.Insert(Math.Max(0, _assets.FindIndex(a => a.takenAt <= entry.Asset.takenAt)), entry.Asset);
            }
        return Task.CompletedTask;
    }
    public Task EmptyRecentlyDeleted(string[] recyclePaths) { lock (_lock) _bin.RemoveAll(b => recyclePaths.Contains(b.Item.recyclePath)); return Task.CompletedTask; }
    public Task<byte[]> RecycleThumbnail(string recyclePath, string size) => Task.FromResult(Picture(100_000 + long.Parse(recyclePath.Split('/')[4]), 320, 240));
    public async Task SaveEditedPhoto(string filename, byte[] jpeg)
    {
        if (Asked("end-session")) throw new CoreException.Auth("The session ended.");
        await File.WriteAllBytesAsync(Path.Combine(_cache, filename), jpeg);
        lock (_lock) _assets.Insert(0, _assets[0] with { id = 900_000 + _assets.Count, unitId = 900_000 + _assets.Count, cacheKey = filename, filename = filename });
    }
}
