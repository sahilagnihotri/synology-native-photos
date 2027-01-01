namespace MySynologyPhotos.Library;

/// <summary>What the grid shows.</summary>
public abstract record PhotoQuery
{
    public sealed record Library(Space Space) : PhotoQuery;
    public sealed record Filtered(Space Space, FilterQuery Filter) : PhotoQuery;
    public sealed record Collection(DiscoveryCollection Id, bool CanChange = false) : PhotoQuery;
    public sealed record Search(string Keyword, SearchFilters Filters) : PhotoQuery;
    /// <summary>A given list, for example the photos of one map marker.</summary>
    public sealed record Fixed(Space Space, IReadOnlyList<Asset> Assets) : PhotoQuery
    {
        /// <summary>It does not come from the index, so deleted photos must be taken out here.</summary>
        public Fixed Without(IReadOnlySet<long> deleted) => this with { Assets = Assets.Where(a => !deleted.Contains(a.id)).ToArray() };
    }

    /// <summary>The space its photos live in, which every action on them needs.</summary>
    public Space Home => this switch
    {
        Library q => q.Space,
        Filtered q => q.Space,
        Fixed q => q.Space,
        _ => Space.Personal, // the NAS offers collections and search for personal photos only
    };

    /// <summary>The album that shown photos can be taken out of.</summary>
    public long? Album => this is Collection { CanChange: true, Id: DiscoveryCollection.Album { id: var id } } ? id : null;
    public bool IsFavorites => this is Collection { Id: DiscoveryCollection.Favorites };

    /// <summary>The NAS gives no total for these, so the end is found by paging.</summary>
    internal bool GrowsWhilePaging => this is Collection or Search || this is Filtered { Filter.UsesServer: true };
}

public sealed record FilterQuery(
    MediaKind? Kind = null, DateOnly? From = null, DateOnly? To = null, byte? MinRating = null,
    long? PersonId = null, long? PlaceId = null)
{
    public bool IsActive => this != new FilterQuery();

    /// <summary>What the filter does, for the title. The same words as the Mac app.</summary>
    public string Summary => string.Join(", ", new[]
    {
        PersonId is null ? null : "Person", PlaceId is null ? null : "Place",
        Kind switch { MediaKind.Photo => "Photos", MediaKind.Video => "Videos", _ => null },
        From is null && To is null ? null : "Date", MinRating is { } stars ? $"{stars}+ stars" : null,
    }.OfType<string>());

    /// <summary>
    /// People and places exist only on the NAS, and its filter knows only those
    /// and dates. Kind and rating cannot be combined with them.
    /// </summary>
    public bool UsesServer => PersonId is not null || PlaceId is not null;

    public long? TakenAfter => From is { } d ? DayStart(d) : null;
    public long? TakenBefore => To is { } d ? DayStart(d.AddDays(1)) - 1 : null;
    public SearchFilters ToSearchFilters() => new(TakenAfter, TakenBefore);

    /// <summary>In UTC, because the NAS stores the clock of the camera as if it were UTC.</summary>
    private static long DayStart(DateOnly day) =>
        new DateTimeOffset(day.ToDateTime(TimeOnly.MinValue), TimeSpan.Zero).ToUnixTimeSeconds();
}

/// <summary>
/// The photos of one query, loaded in pages as the grid asks for them. Use from
/// one thread (the UI thread). Every query change or reload starts a new
/// generation, and a page that belongs to an older one is dropped.
/// </summary>
public sealed class PhotoSource(PhotosClient client, int pageSize = 200)
{
    private readonly Dictionary<int, Asset> _items = [];
    private readonly Dictionary<int, Task> _loading = [];
    private readonly HashSet<int> _loaded = [];
    /// <summary>Not asked for again until the next reload, or a view that keeps asking would never stop.</summary>
    private readonly HashSet<int> _failed = [];
    private Dictionary<int, Asset> _stale = [];
    private int _generation;
    private int _moves;
    /// <summary>Changes whenever a place may mean another photo: a new list or a reload.</summary>
    public int Generation => _generation;

    public PhotoQuery Query { get; private set; } = new PhotoQuery.Library(Space.Personal);
    /// <summary>How many places to show. Not always how many photos there are, see <see cref="IsCountFinal"/>.</summary>
    public int Count { get; private set; }
    /// <summary>False while the end of a list without a total is not loaded.</summary>
    public bool IsCountFinal => !Query.GrowsWhilePaging || Count == 0 || _loaded.Contains((Count - 1) / pageSize);
    /// <summary>The number was right before the list loaded again, and no more photos than that were found since.</summary>
    private bool _wasFinal;
    /// <summary>The number of photos for the user, which claims no more than is known: "499 items", "about 499 items" or "200+ items".</summary>
    public string CountText => (IsCountFinal, _wasFinal) switch
    {
        (true, _) => Count == 1 ? "1 item" : $"{Count:N0} items",
        (_, true) => Count == 1 ? "about 1 item" : $"about {Count:N0} items",
        _ => $"{Count - 1:N0}+ items", // the last place stands for what may follow
    };
    public IReadOnlyList<DayCount> Days { get; private set; } = [];
    /// <summary>False until the first answer, so the view can tell "empty" from "not known yet".</summary>
    public bool IsReady { get; private set; }
    public string? Error { get; private set; }
    /// <summary>A sync held the index for longer than a read waits. Not an error: load again when the sync ends.</summary>
    public bool IsWaiting { get; private set; }

    /// <summary>A new generation started. Places selected before it are void.</summary>
    public event Action? Restarted;
    /// <summary>The number of photos or the sections changed.</summary>
    public event Action? LayoutChanged;
    /// <summary>Photos from the first index, that many, are now available.</summary>
    public event Action<int, int>? ItemsLoaded;

    public Asset? this[int index] => _items.GetValueOrDefault(index) ?? _stale.GetValueOrDefault(index);

    public Task ShowAsync(PhotoQuery query)
    {
        Query = query;
        _stale = [];
        Count = 0;
        Days = [];
        IsReady = false;
        LayoutChanged?.Invoke(); // the old photos must not stay on screen, where a click would mean a new one
        return StartAsync();
    }

    /// <summary>Reads the same query again. The old photos stay visible until the new ones arrive.</summary>
    /// <param name="gone">Photos that are known to have left the list. Without a total only this tells how many are left.</param>
    public Task ReloadAsync(IReadOnlySet<long>? gone = null)
    {
        if (Query.GrowsWhilePaging)
        {
            _wasFinal |= IsReady && IsCountFinal;
            // Not down to none: only the NAS can say that the list is empty.
            if (gone is not null) Count = Math.Max(Math.Min(Count, 1), Count - _items.Values.Count(a => gone.Contains(a.id)));
        }
        foreach (var (index, asset) in _items) _stale[index] = asset;
        return StartAsync();
    }

    private async Task StartAsync()
    {
        var generation = ++_generation;
        _items.Clear();
        _loaded.Clear();
        _loading.Clear();
        _failed.Clear();
        Error = null;
        IsWaiting = false;
        Restarted?.Invoke();
        if (Query.GrowsWhilePaging) { await LoadPageAsync(0); return; }
        try
        {
            int count;
            IReadOnlyList<DayCount> days = [];
            switch (Query)
            {
                case PhotoQuery.Library q:
                    (count, days) = await client.Local(c => ((int)c.AssetCount(q.Space), c.DateHistogram(q.Space)));
                    break;
                case PhotoQuery.Filtered { Filter: var f } q:
                    count = (int)await client.Local(c => c.FilterCount(q.Space, f.Kind, f.TakenAfter, f.TakenBefore, f.MinRating));
                    break;
                default:
                    count = ((PhotoQuery.Fixed)Query).Assets.Count;
                    break;
            }
            if (generation != _generation) return;
            // A changed count means shifted rows, so the old ones would be wrong.
            if (count != Count) _stale = [];
            (Count, Days, IsReady) = (count, days, true);
        }
        catch (Exception e)
        {
            if (generation != _generation) return;
            if (PhotosClient.IsBusy(e)) IsWaiting = true;
            else Error = e.UserMessage("Could not load your library.");
        }
        LayoutChanged?.Invoke();
    }

    /// <summary>Loads the pages that cover these photos, unless loaded or on the way.</summary>
    public Task EnsureAsync(int first, int last)
    {
        first = Math.Max(0, first);
        last = Math.Min(Count - 1, last);
        if (last < first) return Task.CompletedTask;
        var pages = Enumerable.Range(first / pageSize, last / pageSize - first / pageSize + 1);
        return Task.WhenAll(pages.Where(p => !_loaded.Contains(p) && !_failed.Contains(p)).Select(LoadPageAsync).ToArray());
    }

    /// <summary>
    /// The photo at a place, for a viewer that moves there. Null when it could not
    /// be loaded, or when the list changed, the viewer closed or it was asked to
    /// go elsewhere while it loaded.
    /// </summary>
    public async Task<Asset?> LoadAtAsync(int index, Func<bool> isWanted)
    {
        var (generation, move) = (_generation, ++_moves);
        if (this[index] is null) await EnsureAsync(index, index);
        return generation == _generation && move == _moves && isWanted() ? this[index] : null;
    }

    /// <summary>
    /// Finds the end of a list without a total, so that <see cref="Count"/> is
    /// right, which "select all" needs. False when it could not be found or the
    /// list changed meanwhile. Pages that failed before are tried again.
    /// </summary>
    public async Task<bool> LoadToEndAsync()
    {
        var generation = _generation;
        while (!IsCountFinal)
        {
            var last = (Count - 1) / pageSize;
            await LoadPageAsync(last);
            if (generation != _generation || _failed.Contains(last)) return false;
        }
        return IsReady;
    }

    private Task LoadPageAsync(int page)
    {
        if (_loading.TryGetValue(page, out var running)) return running;
        var generation = _generation;
        var task = Load();
        if (!task.IsCompleted && generation == _generation) _loading[page] = task;
        return task;

        async Task Load()
        {
            var (query, offset) = (Query, page * pageSize);
            Asset[]? rows = null;
            string? error = null;
            var busy = false;
            try { rows = await FetchAsync(query, (uint)offset, (uint)pageSize); }
            catch (Exception e) { (busy, error) = (PhotosClient.IsBusy(e), e.UserMessage("Could not load these photos.")); }
            if (generation != _generation) return;
            _loading.Remove(page);
            if (rows is null)
            {
                if (busy) IsWaiting = true; else Error = error;
                _failed.Add(page);
                LayoutChanged?.Invoke();
                return;
            }
            _failed.Remove(page);
            if (_failed.Count == 0) Error = null;
            for (var i = 0; i < rows.Length; i++) _items[offset + i] = rows[i];
            _loaded.Add(page);
            if (query.GrowsWhilePaging) Grow(offset, rows.Length);
            if (rows.Length > 0) ItemsLoaded?.Invoke(offset, rows.Length);
        }
    }

    /// <summary>A full page means there may be more: show one more place, whose page is then asked for.</summary>
    private void Grow(int offset, int rows)
    {
        var end = offset + rows;
        _stale = []; // without a total there is no telling whether the old rows still fit
        if (rows == pageSize && end + 1 > Count) _wasFinal = false;
        // An empty page only tells that the end is not after its start: a page before it may have ended sooner.
        Count = rows == pageSize ? Math.Max(Count, end + 1) : rows == 0 ? Math.Min(Count, end) : end;
        IsReady = true;
        LayoutChanged?.Invoke();
    }

    private Task<Asset[]> FetchAsync(PhotoQuery query, uint offset, uint limit) => query switch
    {
        PhotoQuery.Library q => client.Local(c => c.FetchAssets(q.Space, offset, limit)),
        PhotoQuery.Filtered { Filter: { UsesServer: true } f } q => client.Remote(c =>
            c.FilterItemsRemote(q.Space, f.TakenAfter, f.TakenBefore, f.PersonId, f.PlaceId, offset, limit)),
        PhotoQuery.Filtered { Filter: var f } q => client.Local(c =>
            c.FilterAssets(q.Space, f.Kind, f.TakenAfter, f.TakenBefore, f.MinRating, offset, limit)),
        PhotoQuery.Collection q => client.Remote(c => c.FetchAssetsFor(q.Id, offset, limit)),
        PhotoQuery.Search q => client.Remote(c => c.SearchAssetsFiltered(q.Keyword, q.Filters, offset, limit)),
        PhotoQuery.Fixed q => Task.FromResult(q.Assets.Skip((int)offset).Take((int)limit).ToArray()),
        _ => throw new InvalidOperationException(),
    };

    /// <summary>
    /// The photos behind a selection, for an action on them. Null when they
    /// cannot all be loaded or the list changed meanwhile: acting on a part, or
    /// on whatever moved into those places, would be wrong.
    /// </summary>
    /// <param name="generation">The <see cref="Generation"/> the places were selected in.</param>
    /// <param name="shown">The photos the user saw there, by id. Another one there now also gives null.</param>
    /// <param name="cancel">Gives null too, and no further page is asked for.</param>
    public async Task<IReadOnlyList<Asset>?> ResolveAsync(IReadOnlyCollection<int> indices, int generation, IReadOnlyDictionary<int, long>? shown = null, CancellationToken cancel = default)
    {
        if (generation != _generation) return null;
        foreach (var page in indices.Select(i => i / pageSize).Distinct().Order())
        {
            if (!_loaded.Contains(page)) await LoadPageAsync(page);
            if (generation != _generation || cancel.IsCancellationRequested) return null;
        }
        var found = new List<Asset>(indices.Count);
        var ids = new HashSet<long>();
        foreach (var index in indices.Order())
        {
            if (!_items.TryGetValue(index, out var asset)) return null;
            if (shown is not null && shown.TryGetValue(index, out var id) && id != asset.id) return null;
            // The index moved between two pages when a photo is there twice.
            if (!ids.Add(asset.id)) return null;
            found.Add(asset);
        }
        return found;
    }
}
