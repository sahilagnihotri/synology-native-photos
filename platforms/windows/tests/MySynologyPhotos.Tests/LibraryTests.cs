using MySynologyPhotos.Editing;
using MySynologyPhotos.Library;
using MySynologyPhotos.Map;

namespace MySynologyPhotos.Tests;

public class GridLayoutTests
{
    private static readonly DayCount[] Days = [new(172800, 5), new(86400, 1), new(long.MinValue, 7)];
    private static GridLayout Layout(double width = 12 * 2 + 3 * 100 + 2 * 4) => new(Days, 13, width, 100);

    [Fact]
    public void Cells_are_placed_in_rows_under_their_day()
    {
        var l = Layout();
        Assert.Equal((3, 100.0), (l.Columns, l.CellSize));
        Assert.Equal(new CellRect(12, 44, 100), l.RectOf(0));
        Assert.Equal(new CellRect(116, 148, 100), l.RectOf(4));
        Assert.Equal(new CellRect(12, 252 + 44, 100), l.RectOf(5));
        Assert.Equal(252 + 148 + 44 + 3 * 104 + 12, l.Height);
    }

    [Fact]
    public void Visible_matches_a_plain_search_for_every_band()
    {
        foreach (var l in new[] { Layout(), new GridLayout([], 13, 332, 100), new GridLayout(Days, 13, 900, 60) })
            for (double top = 0; top < l.Height; top += 7)
                foreach (var height in new[] { 1.0, 90, 400 })
                {
                    var (first, last) = l.Visible(top, top + height);
                    var expected = Enumerable.Range(0, 13).Where(i => l.RectOf(i) is var r && r.Y < top + height && r.Y + r.Size > top);
                    Assert.All(expected, i => Assert.InRange(i, first, last));
                    Assert.True(last - first < 13 && first >= 0);
                }
        Assert.Equal((0, 2), Layout().Visible(44, 100)); // and not more than needed
    }

    [Fact]
    public void A_point_finds_its_photo_and_gaps_find_none()
    {
        var l = Layout();
        for (var i = 0; i < 13; i++)
        {
            var r = l.RectOf(i);
            Assert.Equal(i, l.IndexAt(r.X + 50, r.Y + 50));
            Assert.Equal(-1, l.IndexAt(r.X + 102, r.Y + 50));
        }
        Assert.Equal(-1, l.IndexAt(50, 20));                 // header
        Assert.Equal(-1, l.IndexAt(12 + 2 * 104 + 50, 198)); // empty end of a row
        Assert.Equal(-1, l.IndexAt(50, l.Height + 500));
    }

    [Fact]
    public void Arrow_keys_cross_days()
    {
        var l = Layout();
        Assert.Equal(5, l.Move(3, GridMove.Down, 300)); // day 2 has one photo
        Assert.Equal(5, l.Move(4, GridMove.Down, 300));
        Assert.Equal(3, l.Move(5, GridMove.Up, 300));
        Assert.Equal(6, l.Move(5, GridMove.Down, 300));
        Assert.Equal(12, l.Move(12, GridMove.Down, 300));
        Assert.Equal(12, l.Move(12, GridMove.Right, 300));
        Assert.Equal(0, l.Move(-1, GridMove.Right, 300));
        Assert.Equal(12, l.Move(0, GridMove.PageDown, 1e6));
    }

    [Fact]
    public void Days_that_do_not_add_up_are_not_used() => Assert.Empty(new GridLayout(Days, 12, 500, 100).Days);

    [Fact]
    public void Titles() => Assert.Equal(("3 January 1970", "Unknown Date"), (GridLayout.DayTitle(172800), GridLayout.DayTitle(long.MinValue)));
}

public class PhotoSourceTests
{
    private readonly FakeCore _fake;
    private readonly PhotoSource _source;
    private readonly PhotosClient _client;
    private int _total = 25;

    public PhotoSourceTests()
    {
        (var core, _fake) = FakeCore.Create();
        _client = Make.Client(core);
        _source = new(_client, 10);
        Asset[] Page(object? offset, object? limit) =>
            [.. Enumerable.Range(0, _total).Skip((int)(uint)offset!).Take((int)(uint)limit!).Select(i => Make.Asset(i))];
        _fake.On("AssetCount", _ => (ulong)_total).On("DateHistogram", _ => new[] { new DayCount(0, (uint)_total) })
             .On("FetchAssets", a => Page(a[1], a[2])).On("FetchAssetsFor", a => Page(a[1], a[2]))
             .On("SearchAssetsFiltered", a => Page(a[2], a[3]));
    }

    private static readonly PhotoQuery Favorites = new PhotoQuery.Collection(new DiscoveryCollection.Favorites());

    [Fact]
    public void Pages_load_once_and_only_where_needed() => UiThread.Run(async () =>
    {
        await _source.ShowAsync(new PhotoQuery.Library(Space.Personal));
        Assert.Equal(25, _source.Count);
        await Task.WhenAll(_source.EnsureAsync(12, 14), _source.EnsureAsync(12, 14));
        await _source.EnsureAsync(10, 19);
        Assert.Equal(1, _fake.Count("FetchAssets"));
        Assert.Equal(12, _source[12]!.id);
        Assert.Null(_source[0]);
    });

    [Fact]
    public void A_list_without_a_total_grows_to_its_real_end() => UiThread.Run(async () =>
    {
        await _source.ShowAsync(Favorites);
        Assert.Equal(11, _source.Count);
        await _source.EnsureAsync(10, 10);
        await _source.EnsureAsync(20, 20);
        Assert.Equal(25, _source.Count);
        _total = 20;
        await _source.ShowAsync(Favorites);
        await _source.EnsureAsync(10, 10);
        await _source.EnsureAsync(20, 20);
        Assert.Equal(20, _source.Count);
    });

    [Fact]
    public void An_empty_page_that_answers_last_does_not_raise_the_count() => UiThread.Run(async () =>
    {
        await _source.ShowAsync(Favorites);
        await _source.EnsureAsync(10, 10);
        await _source.EnsureAsync(20, 20);
        Assert.Equal(25, _source.Count);
        _total = 15; // ten were deleted, and pages 1 and 2 are read again at the same time
        var empty = new TaskCompletionSource<Asset[]>(TaskCreationOptions.RunContinuationsAsynchronously);
        _fake.On("FetchAssetsFor", a => (uint)a[1]! == 20 ? empty.Task
            : Enumerable.Range(0, _total).Skip((int)(uint)a[1]!).Take(10).Select(i => Make.Asset(i)).ToArray());
        await _source.ReloadAsync();
        var both = _source.EnsureAsync(10, 24);
        await _source.EnsureAsync(10, 10);
        empty.SetResult([]);
        await both;
        Assert.Equal(15, _source.Count);
    });

    private Task RemoveAsync(params long[] ids)
    {
        var left = Enumerable.Range(0, _total).Select(i => Make.Asset(i)).Where(a => !ids.Contains(a.id)).ToArray();
        _fake.On("FetchAssetsFor", a => left.Skip((int)(uint)a[1]!).Take((int)(uint)a[2]!).ToArray());
        return _source.ReloadAsync(ids.ToHashSet());
    }

    [Fact]
    public void The_number_says_more_may_follow_until_the_end_is_loaded() => UiThread.Run(async () =>
    {
        await _source.ShowAsync(new PhotoQuery.Library(Space.Personal));
        Assert.Equal((true, "25 items"), (_source.IsCountFinal, _source.CountText)); // the index knows
        await _source.ShowAsync(Favorites);
        Assert.Equal((false, "10+ items"), (_source.IsCountFinal, _source.CountText));
        await _source.EnsureAsync(10, 10);
        Assert.Equal("20+ items", _source.CountText);
        await _source.EnsureAsync(20, 20);
        Assert.Equal((true, "25 items"), (_source.IsCountFinal, _source.CountText));
        foreach (var (total, text) in new[] { (1, "1 item"), (0, "0 items"), (10, "10+ items") })
        {
            _total = total;
            await _source.ShowAsync(Favorites);
            Assert.Equal(text, _source.CountText);
        }
        await _source.LoadToEndAsync();
        Assert.Equal("10 items", _source.CountText);
    });

    [Fact]
    public void After_a_removal_the_number_is_lower_at_once_and_not_called_exact() => UiThread.Run(async () =>
    {
        await _source.ShowAsync(Favorites);
        await _source.LoadToEndAsync();
        await RemoveAsync(1, 2, 22, 900); // 900 was never in this list
        Assert.Equal((22, "about 22 items", 4), (_source.Count, _source.CountText, _fake.Count("FetchAssetsFor"))); // one page, as for any reload
        await _source.ReloadAsync(); // a sync
        Assert.Equal("about 22 items", _source.CountText);
        await _source.LoadToEndAsync();
        Assert.Equal("22 items", _source.CountText);
    });

    [Fact]
    public void A_removal_before_the_end_was_known_claims_no_total() => UiThread.Run(async () =>
    {
        await _source.ShowAsync(Favorites);
        await _source.EnsureAsync(10, 10);
        await RemoveAsync(3);
        Assert.Equal((20, "19+ items"), (_source.Count, _source.CountText)); // 20 were seen, and one left
        await _source.LoadToEndAsync();
        Assert.Equal("24 items", _source.CountText);
    });

    [Fact]
    public void More_photos_than_expected_void_the_number_from_before() => UiThread.Run(async () =>
    {
        _total = 12;
        await _source.ShowAsync(Favorites);
        await _source.LoadToEndAsync();
        _total = 25;
        await _source.ReloadAsync(new HashSet<long> { 1 });
        Assert.Equal("about 11 items", _source.CountText);
        await _source.EnsureAsync(10, 10);
        Assert.Equal("20+ items", _source.CountText);
        await _source.ShowAsync(Favorites);
        Assert.Equal("10+ items", _source.CountText);
    });

    [Fact]
    public void A_list_looks_empty_only_when_the_NAS_says_so() => UiThread.Run(async () =>
    {
        _total = 3;
        await _source.ShowAsync(Favorites);
        var counts = new List<int>();
        _source.Restarted += () => counts.Add(_source.Count);
        _source.LayoutChanged += () => counts.Add(_source.Count);
        await RemoveAsync(0, 1, 2);
        Assert.Equal([1, 0], counts);
    });

    [Fact]
    public void A_list_with_a_total_is_counted_by_the_index_alone() => UiThread.Run(async () =>
    {
        await _source.ShowAsync(new PhotoQuery.Library(Space.Personal));
        await _source.EnsureAsync(0, 5);
        await _source.ReloadAsync(new HashSet<long> { 1 });
        Assert.Equal((25, "25 items"), (_source.Count, _source.CountText));
        Assert.NotNull(_source[3]); // the old pictures stay meanwhile
    });

    /// <summary>What happens while the page loads decides whether the viewer moves (WIN-12).</summary>
    [Theory]
    [InlineData("nothing", true), InlineData("closed", false), InlineData("other list", false), InlineData("failed", false)]
    public void A_viewer_moves_to_a_late_photo_only_when_it_still_should(string meanwhile, bool moves) => UiThread.Run(async () =>
    {
        await _source.ShowAsync(Favorites);
        var page = new TaskCompletionSource<Asset[]>(TaskCreationOptions.RunContinuationsAsynchronously);
        _fake.On("FetchAssetsFor", _ => page.Task);
        var isOpen = true;
        var move = _source.LoadAtAsync(10, () => isOpen);
        Assert.False(move.IsCompleted);
        if (meanwhile == "closed") isOpen = false;
        if (meanwhile == "other list")
        {
            await _source.ShowAsync(new PhotoQuery.Library(Space.Personal));
            await _source.EnsureAsync(10, 10); // another photo has this place now
        }
        if (meanwhile == "failed") page.SetException(new CoreException.Network("gone"));
        else page.SetResult([Make.Asset(10)]);
        Assert.Equal(moves ? 10L : null, (await move)?.id);
    });

    [Fact]
    public void A_later_step_of_the_viewer_wins_over_one_that_still_loads() => UiThread.Run(async () =>
    {
        await _source.ShowAsync(Favorites);
        var page = new TaskCompletionSource<Asset[]>(TaskCreationOptions.RunContinuationsAsynchronously);
        _fake.On("FetchAssetsFor", _ => page.Task);
        var next = _source.LoadAtAsync(10, () => true);
        Assert.Equal(8, (await _source.LoadAtAsync(8, () => true))!.id); // back, to one that is here
        page.SetResult([Make.Asset(10)]);
        Assert.Null(await next);
        Assert.NotNull(await _source.LoadAtAsync(10, () => true));
    });

    [Theory]
    [InlineData(25), InlineData(20), InlineData(10), InlineData(3), InlineData(0)]
    public void The_end_of_a_list_without_a_total_is_found_before_all_is_selected(int total) => UiThread.Run(async () =>
    {
        _total = total;
        await _source.ShowAsync(Favorites);
        Assert.True(await _source.LoadToEndAsync());
        Assert.Equal(total, _source.Count);
        var all = await _source.ResolveAsync([.. Enumerable.Range(0, _source.Count)], _source.Generation);
        Assert.Equal(total, all!.Count);
        var asked = _fake.Count("FetchAssetsFor");
        Assert.True(await _source.LoadToEndAsync());
        Assert.Equal(asked, _fake.Count("FetchAssetsFor"));
    });

    [Fact]
    public void A_list_with_a_total_needs_no_pages_to_find_its_end() => UiThread.Run(async () =>
    {
        await _source.ShowAsync(new PhotoQuery.Library(Space.Personal));
        Assert.True(await _source.LoadToEndAsync());
        Assert.Equal((25, 0), (_source.Count, _fake.Count("FetchAssets")));
    });

    [Fact]
    public void The_end_is_not_found_when_a_page_fails_or_the_list_changes() => UiThread.Run(async () =>
    {
        await _source.ShowAsync(Favorites);
        _fake.On("FetchAssetsFor", _ => throw new CoreException.Network("down"));
        Assert.False(await _source.LoadToEndAsync());
        var page = new TaskCompletionSource<Asset[]>(TaskCreationOptions.RunContinuationsAsynchronously);
        _fake.On("FetchAssetsFor", _ => page.Task);
        var end = _source.LoadToEndAsync(); // tries the failed page again
        Assert.False(end.IsCompleted);
        await _source.ShowAsync(new PhotoQuery.Library(Space.Personal));
        page.SetResult([Make.Asset(10)]);
        Assert.False(await end);
    });

    [Fact]
    public void A_late_page_of_an_old_list_is_dropped() => UiThread.Run(async () =>
    {
        using var gate = new ManualResetEventSlim();
        _fake.On("SearchAssetsFiltered", _ => { gate.Wait(5000); return new[] { Make.Asset(999) }; });
        var slow = _source.ShowAsync(new PhotoQuery.Search("cat", new SearchFilters(null, null)));
        await _source.ShowAsync(new PhotoQuery.Library(Space.Personal));
        await _source.EnsureAsync(0, 0);
        gate.Set();
        await slow;
        Assert.Equal((0L, 25), (_source[0]!.id, _source.Count));
    });

    [Fact]
    public void A_failed_page_is_reported_and_not_asked_for_in_a_loop() => UiThread.Run(async () =>
    {
        await _source.ShowAsync(new PhotoQuery.Library(Space.Personal));
        _fake.On("FetchAssets", _ => throw new CoreException.Network("down"));
        for (var i = 0; i < 3; i++) await _source.EnsureAsync(0, 5);
        Assert.Contains("down", _source.Error);
        Assert.Equal(1, _fake.Count("FetchAssets"));
        await _source.ReloadAsync();
        await _source.EnsureAsync(0, 5);
        Assert.Equal(2, _fake.Count("FetchAssets"));
    });

    [Fact]
    public void A_reload_keeps_showing_photos_only_while_the_places_still_fit() => UiThread.Run(async () =>
    {
        await _source.ShowAsync(new PhotoQuery.Library(Space.Personal));
        await _source.EnsureAsync(0, 5);
        await _source.ReloadAsync();
        Assert.NotNull(_source[3]);
        await _source.EnsureAsync(0, 5);
        _total = 24;
        await _source.ReloadAsync();
        Assert.Null(_source[3]);
    });

    [Fact]
    public void A_selection_resolves_to_all_its_photos_or_to_nothing() => UiThread.Run(async () =>
    {
        await _source.ShowAsync(new PhotoQuery.Library(Space.Personal));
        Assert.Equal([2L, 24L], (await _source.ResolveAsync([24, 2], _source.Generation))!.Select(a => a.id));
        Assert.Null(await _source.ResolveAsync([2, 30], _source.Generation));
        _fake.On("FetchAssets", _ => throw new CoreException.Network("down"));
        await _source.ReloadAsync();
        Assert.Null(await _source.ResolveAsync([2], _source.Generation));
    });

    [Fact]
    public void A_cancelled_selection_asks_for_no_more_pages() => UiThread.Run(async () =>
    {
        await _source.ShowAsync(new PhotoQuery.Library(Space.Personal));
        using var gate = new ManualResetEventSlim();
        _fake.On("FetchAssets", a => { gate.Wait(5000); return new[] { Make.Asset((uint)a[1]!) }; });
        using var cancel = new CancellationTokenSource();
        var selected = _source.ResolveAsync([0, 10, 20], _source.Generation, cancel: cancel.Token);
        cancel.Cancel();
        gate.Set();
        Assert.Null(await selected);
        Assert.Equal(1, _fake.Count("FetchAssets"));
    });

    [Fact]
    public void A_selection_does_not_resolve_when_the_list_changes_meanwhile() => UiThread.Run(async () =>
    {
        await _source.ShowAsync(new PhotoQuery.Library(Space.Personal));
        using var gate = new ManualResetEventSlim();
        _fake.On("FetchAssets", _ => { gate.Wait(5000); return new[] { Make.Asset(2) }; });
        var selected = _source.ResolveAsync([0], _source.Generation);
        await _source.ShowAsync(Favorites); // other photos now sit in the same places
        Assert.NotNull(_source[0]);
        gate.Set();
        Assert.Null(await selected);
    });

    [Fact]
    public void A_click_on_an_old_picture_never_means_the_photo_that_took_its_place() => UiThread.Run(async () =>
    {
        await _source.ShowAsync(new PhotoQuery.Library(Space.Personal));
        await _source.EnsureAsync(0, 5);
        var selection = new Selection { Identify = i => _source[i]?.id };
        // The same number of photos, one new at the front: every place moved by one.
        _fake.On("FetchAssets", a => Enumerable.Range((int)(uint)a[1]!, 10).Select(i => Make.Asset(i - 1)).ToArray());
        await _source.ReloadAsync();
        selection.Only(3); // the old picture is still on screen
        await _source.EnsureAsync(0, 5);
        Assert.NotEqual(3, _source[3]!.id);
        Assert.Null(await _source.ResolveAsync(selection.Items, _source.Generation, selection.Shown));
        selection.Only(3);
        Assert.Equal([2L], (await _source.ResolveAsync(selection.Items, _source.Generation, selection.Shown))!.Select(a => a.id));
    });

    [Fact]
    public void A_selection_over_an_index_that_moved_between_pages_is_void() => UiThread.Run(async () =>
    {
        await _source.ShowAsync(new PhotoQuery.Library(Space.Personal));
        await _source.EnsureAsync(0, 0);
        _fake.On("FetchAssets", a => Enumerable.Range((int)(uint)a[1]!, 10).Select(i => Make.Asset(i - 1)).ToArray());
        Assert.Null(await _source.ResolveAsync(Enumerable.Range(5, 10).ToArray(), _source.Generation));
    });

    [Fact]
    public void Deleted_photos_leave_a_given_list() => UiThread.Run(async () =>
    {
        var list = new PhotoQuery.Fixed(Space.Personal, new[] { Make.Asset(1), Make.Asset(2), Make.Asset(3) });
        await _source.ShowAsync(list.Without(new HashSet<long> { 2 }));
        await _source.EnsureAsync(0, 5);
        Assert.Equal((2, 1L, 3L), (_source.Count, _source[0]!.id, _source[1]!.id));
    });

    [Fact]
    public void Another_list_clears_the_screen_at_once() => UiThread.Run(async () =>
    {
        await _source.ShowAsync(new PhotoQuery.Library(Space.Personal));
        var counts = new List<int>();
        _source.LayoutChanged += () => counts.Add(_source.Count);
        var next = _source.ShowAsync(new PhotoQuery.Library(Space.Personal));
        Assert.Equal([0], counts);
        await next;
        Assert.Equal([0, 25], counts);
    });

    [Fact]
    public void A_selection_made_before_a_reload_is_void() => UiThread.Run(async () =>
    {
        await _source.ShowAsync(new PhotoQuery.Library(Space.Personal));
        var before = _source.Generation;
        var restarted = 0;
        _source.Restarted += () => restarted++;
        await _source.ReloadAsync();
        await _source.EnsureAsync(0, 5);
        Assert.Null(await _source.ResolveAsync([2], before));
        Assert.NotNull(await _source.ResolveAsync([2], _source.Generation));
        Assert.Equal(1, restarted);
    });

    [Fact]
    public void A_busy_index_is_tried_again_and_another_error_is_not() => UiThread.Run(async () =>
    {
        var calls = 0;
        _fake.On("AssetCount", _ => ++calls < 3 ? throw new CoreException.Storage("store busy") : 7UL);
        Assert.Equal(7UL, await _client.Local(c => c.AssetCount(Space.Personal)));
        calls = 0;
        _fake.On("AssetCount", _ => { calls++; throw new CoreException.Storage("disk full"); });
        await Assert.ThrowsAsync<CoreException.Storage>(() => _client.Local(c => c.AssetCount(Space.Personal)));
        Assert.Equal(1, calls);
    });

    [Fact]
    public void First_a_full_import_then_only_changes() => UiThread.Run(async () =>
    {
        var complete = false;
        _fake.On("CrawlProgress", _ => new CrawlProgress(Space.Personal, 0, 0, complete))
             .On("CrawlSpace", _ => { complete = true; return new CrawlProgress(Space.Personal, 25, 25, true); })
             .On("ReconcileDelta", _ => new CrawlProgress(Space.Personal, 26, 26, true));
        var sync = new SyncModel(_client, Space.Personal);
        await sync.SyncAsync();
        Assert.Equal("25 items", sync.Status);
        await sync.SyncIfDueAsync(SyncModel.MinimumInterval);
        Assert.Equal(0, _fake.Count("ReconcileDelta"));
        await sync.SyncAsync();
        Assert.Equal((1, 1), (_fake.Count("CrawlSpace"), _fake.Count("ReconcileDelta")));
    });

    private static TaskCompletionSource<T> Later<T>() => new(TaskCreationOptions.RunContinuationsAsynchronously);

    [Fact]
    public void A_shared_space_that_is_off_is_explained() => UiThread.Run(async () =>
    {
        _fake.On("CrawlProgress", a => new CrawlProgress((Space)a[0]!, 0, 0, false))
             .On("CrawlSpace", _ => throw new CoreException.UnexpectedResponse("unhandled synology error code 801"));
        var (own, shared) = (new SyncModel(_client, Space.Personal), new SyncModel(_client, Space.Shared));
        await own.SyncAsync();
        await shared.SyncAsync();
        Assert.StartsWith("Shared Space is turned off", shared.Error);
        Assert.StartsWith("Unexpected response", own.Error);
    });

    [Fact]
    public void The_two_spaces_never_sync_at_the_same_time() => UiThread.Run(async () =>
    {
        var first = Later<CrawlProgress>();
        _fake.On("CrawlProgress", a => new CrawlProgress((Space)a[0]!, 0, 0, true))
             .On("ReconcileDelta", a => (Space)a[0]! == Space.Personal ? first.Task : Task.FromResult(new CrawlProgress(Space.Shared, 7, 7, true)));
        var turn = new SemaphoreSlim(1);
        var (own, shared) = (new SyncModel(_client, Space.Personal, turn), new SyncModel(_client, Space.Shared, turn));
        var running = own.SyncAsync();
        while (_fake.Count("ReconcileDelta") == 0) await Task.Delay(1);
        var waiting = shared.SyncAsync();
        await Task.Delay(50);
        Assert.Equal((1, "Waiting for the other library..."), (_fake.Count("ReconcileDelta"), shared.Status));
        first.SetResult(new CrawlProgress(Space.Personal, 5, 5, true));
        await Task.WhenAll(running, waiting);
        Assert.Equal(("5 items", "7 items"), (own.Status, shared.Status));
    });

    [Fact]
    public void A_sync_of_the_account_that_signed_out_reports_nothing() => UiThread.Run(async () =>
    {
        var old = Later<CrawlProgress>();
        _fake.On("CrawlProgress", _ => new CrawlProgress(Space.Personal, 0, 0, true)).On("ReconcileDelta", _ => old.Task);
        var sync = new SyncModel(_client, Space.Personal);
        var completed = 0;
        sync.Completed += () => completed++;
        var running = sync.SyncAsync();
        while (_fake.Count("ReconcileDelta") == 0) await Task.Delay(1);
        sync.Forget();
        Assert.False(sync.IsRunning);
        old.SetException(new CoreException.Network("gone"));
        await running;
        Assert.Equal((0, "", null), (completed, sync.Status, sync.Error));
        _fake.On("ReconcileDelta", _ => new CrawlProgress(Space.Personal, 3, 3, true));
        await sync.SyncIfDueAsync(SyncModel.AutomaticInterval); // due at once for the next account
        Assert.Equal((1, "3 items"), (completed, sync.Status));
    });

    [Fact]
    public void An_index_that_a_sync_holds_is_waited_for_and_is_not_an_error() => UiThread.Run(async () =>
    {
        var held = true;
        Exception Busy() => new CoreException.Storage("store is busy");
        _fake.On("AssetCount", _ => held ? throw Busy() : 3ul).On("DateHistogram", _ => Array.Empty<DayCount>())
             .On("FetchAssets", _ => held ? throw Busy() : new[] { Make.Asset(1), Make.Asset(2), Make.Asset(3) });
        var source = new PhotoSource(_client);
        await source.ShowAsync(new PhotoQuery.Library(Space.Personal));
        Assert.Equal((true, null, false), (source.IsWaiting, source.Error, source.IsReady));
        held = false;
        await source.ReloadAsync();
        Assert.Equal((false, 3), (source.IsWaiting, source.Count));
        held = true;
        await source.EnsureAsync(0, 2);
        Assert.Equal((true, null), (source.IsWaiting, source.Error));
    });

    [Fact]
    public void A_filter_says_what_it_does()
    {
        Assert.Equal("Videos, Date, 3+ stars", new FilterQuery(MediaKind.Video, new DateOnly(2026, 1, 1), null, 3).Summary);
        Assert.Equal("Person, Place", new FilterQuery(PersonId: 1, PlaceId: 2).Summary);
        Assert.Equal("", new FilterQuery().Summary);
    }

    [Fact]
    public void A_search_keeps_its_dates() => UiThread.Run(async () =>
    {
        _fake.On("SearchAssetsFiltered", _ => new[] { Make.Asset(1) });
        var filter = new FilterQuery(From: new DateOnly(2026, 5, 1), To: new DateOnly(2026, 5, 2));
        await new PhotoSource(_client).ShowAsync(new PhotoQuery.Search("sea", filter.ToSearchFilters()));
        var sent = (SearchFilters)_fake.Calls.Single(c => c.Name == "SearchAssetsFiltered").Args[1]!;
        Assert.Equal(2 * 86400 - 1, sent.endTime - sent.startTime);
    });

    [Fact]
    public async Task A_subject_opens_its_photos()
    {
        _fake.On("FetchSubjects", _ => new[] { new Subject(7, "Beach", 2) });
        var tile = Assert.Single(await Tile.LoadAsync(_client, TileKind.Subjects));
        Assert.Equal(new DiscoveryCollection.Subject(7), tile.Collection);
    }

    [Fact]
    public void Tiles_page_to_the_end_and_leave_out_hidden_people() => UiThread.Run(async () =>
    {
        _fake.On("FetchPeople", a => Enumerable.Range((int)(uint)a[0]!, (uint)a[0]! == 0 ? 500 : 2)
            .Select(i => new Person(i, i == 1 ? "" : $"P{i}", 1, null, i != 0)).ToArray());
        var tiles = await Tile.LoadAsync(_client, TileKind.People);
        Assert.Equal(501, tiles.Count);
        Assert.Equal(("Unnamed", "1 item"), (tiles[0].Title, tiles[0].Caption));
    });
}

public class SmallRulesTests
{
    [Fact]
    public void Selection_follows_click_control_and_shift()
    {
        var s = new Selection();
        s.Only(5); s.ExtendTo(8);
        Assert.Equal([5, 6, 7, 8], s.Items.Order());
        s.ExtendTo(3);
        Assert.Equal([3, 4, 5], s.Items.Order());
        s.Toggle(4); s.Toggle(9);
        Assert.Equal([3, 5, 9], s.Items.Order());
        Assert.Equal(9, s.Focus);
        s.MoveTo(12);
        Assert.Equal([3, 5, 9], s.Items.Order()); // Ctrl and an arrow keeps them
        s.Toggle(s.Focus);
        Assert.Equal([3, 5, 9, 12], s.Items.Order());
        s.Reset();
        Assert.Equal((0, -1), (s.Count, s.Focus));
    }

    [Fact]
    public void Selection_remembers_what_was_on_screen_when_it_was_made()
    {
        var offset = 100;
        var s = new Selection { Identify = i => i == 9 ? null : i + offset };
        s.Only(1);
        offset = 200;
        s.Toggle(2); s.Toggle(9);
        Assert.Equal([(1, 101L), (2, 202L)], s.Shown.Select(p => (p.Key, p.Value)).Order());
        s.Only(1); // a new click means what is there now
        Assert.Equal(201L, s.Shown[1]);
        offset = 300;
        s.ExtendTo(2);
        Assert.Equal((201L, 302L), (s.Shown[1], s.Shown[2]));
        offset = 350;
        s.ExtendTo(2);
        Assert.Equal((201L, 352L), (s.Shown[1], s.Shown[2]));
        offset = 400;
        s.All(2);
        Assert.Equal((400L, 401L), (s.Shown[0], s.Shown[1]));
    }

    [Fact]
    public void Filter_days_cover_the_whole_last_day()
    {
        var f = new FilterQuery(From: new(2025, 3, 1), To: new(2025, 3, 1));
        // The NAS stores the clock of the camera as if it were UTC, so the day is a UTC day on every PC.
        Assert.Equal((1740787200L, 1740873599L), (f.TakenAfter, f.TakenBefore));
        Assert.True(f.IsActive);
        Assert.False(f.UsesServer);
        Assert.True(new FilterQuery(PlaceId: 1).UsesServer);
        Assert.False(new FilterQuery().IsActive);
    }

    [Theory]
    [InlineData("83000", "1:23"), InlineData("3723000", "1:02:03"), InlineData("0", null), InlineData("abc", "abc"), InlineData("NaN", null)]
    public void Durations(string raw, string? expected) => Assert.Equal(expected, AssetInfo.Duration(raw));

    [Fact]
    public void A_taken_time_is_the_clock_of_the_camera_and_an_added_time_is_local()
    {
        var a = Make.Asset(1) with { takenAt = 1626391800, addedAt = 1700000000 };
        Assert.Equal("15 July 2021, 23:30", AssetInfo.When(a));
        Assert.Contains(AssetInfo.Rows(a), r => r.ToString().Contains("15 July 2021, 23:30"));
        var added = DateTimeOffset.FromUnixTimeSeconds(1700000000).LocalDateTime.ToString("d MMMM yyyy, HH:mm", System.Globalization.CultureInfo.InvariantCulture);
        Assert.Equal(added, AssetInfo.When(a with { takenAt = null }));
        Assert.Equal("Unknown", AssetInfo.When(a with { takenAt = null, addedAt = null }));
        Assert.Equal("Unknown", AssetInfo.When(a with { takenAt = long.MaxValue }));
    }

    [Fact]
    public void Info_leaves_out_what_is_unknown()
    {
        var rows = AssetInfo.Rows(Make.Asset(1, size: 3 << 20));
        Assert.Contains(("Size", "3 MB"), rows);
        Assert.DoesNotContain(rows, r => r.Label is "Camera" or "Rating" or "Location" or "Duration");
        Assert.Equal("★★★☆☆", AssetInfo.Stars(3));
    }

    [Fact]
    public void A_crop_stays_inside_the_picture()
    {
        Assert.Equal((0u, 0u, 4000u, 3000u), Crop.Full.Pixels(4000, 3000));
        Assert.Equal((1000u, 750u, 2000u, 1500u), new Crop(.25, .25, .75, .75).Pixels(4000, 3000));
        Assert.Equal((0u, 0u, 1u, 1u), new Crop(.5, .5, .52, .52).Pixels(1, 1));
        var moved = new Crop(.2, .2, .6, .6).Drag(5, -5, true, true, true, true);
        Assert.Equal((.6, 0.0, 1.0, .4), (Math.Round(moved.Left, 9), moved.Top, moved.Right, Math.Round(moved.Bottom, 9)));
        Assert.Equal(.6 - Crop.Smallest, new Crop(.2, .2, .6, .6).Drag(5, 0, true, false, false, false).Left);
    }

    [Theory]
    [InlineData("IMG_1.HEIC", "IMG_1-edited-20260102-030405.jpg"), InlineData("../../evil.jpg", "evil-edited-20260102-030405.jpg")]
    [InlineData(@"a\b.png", "b-edited-20260102-030405.jpg"), InlineData(".jpg", "photo-edited-20260102-030405.jpg")]
    public void An_edited_copy_never_has_the_original_name(string original, string expected) =>
        Assert.Equal(expected, EditedCopy.FileName(original, new(2026, 1, 2, 3, 4, 5)));

    [Fact]
    public void Map_leaves_out_bad_positions_and_groups_neighbours()
    {
        var photos = MapModel.Locate([Make.Asset(1, latitude: 59.9, longitude: 10.7), Make.Asset(2, latitude: 59.91, longitude: 10.71),
            Make.Asset(3, latitude: -33, longitude: 151), Make.Asset(4, latitude: 0, longitude: 0), Make.Asset(5),
            Make.Asset(6, latitude: double.NaN, longitude: 3), Make.Asset(7, latitude: 95, longitude: 3)]);
        Assert.Equal([1L, 2, 3], photos.Select(p => p.Asset.id));
        Assert.Equal(2, MapModel.Group(photos, 1000).Count);
        Assert.Equal(3, MapModel.Group(photos, 1e8).Count);
        Assert.Equal((0.5, 0.5), Projection.Project(0, 0));
    }

    [Theory]
    [InlineData("complete", new long[] { 2 })]
    [InlineData("not complete", new long[0])] // the rows, or their places, may still come
    [InlineData("broken", new long[0])]
    public async Task A_marker_loses_only_what_the_library_really_no_longer_has(string library, long[] gone)
    {
        var (core, fake) = FakeCore.Create();
        fake.On("CrawlProgress", a => new CrawlProgress((Space)a[0]!, 2, 2, library != "not complete"))
            .On("LocatedAssets", a => library == "broken" ? throw new CoreException.Storage("disk error")
                : (Space)a[0]! == Space.Shared ? new[] { Make.Asset(1), Make.Asset(3), Make.Asset(4) } : []);
        var marker = new PhotoQuery.Fixed(Space.Shared, new[] { Make.Asset(1), Make.Asset(2), Make.Asset(3) });
        Assert.Equal(gone, await MapModel.GoneAsync(Make.Client(core), marker));
    }

    [Fact]
    public void Settings_survive_a_damaged_file()
    {
        var path = Path.Combine(Path.GetTempPath(), $"msp-{Guid.NewGuid():N}.json");
        try
        {
            File.WriteAllText(path, "{ not json");
            var s = AppSettings.Load(path);
            s.Host = "https://nas";
            s.Save();
            Assert.Equal("https://nas", AppSettings.Load(path).Host);
        }
        finally { File.Delete(path); }
    }
}
