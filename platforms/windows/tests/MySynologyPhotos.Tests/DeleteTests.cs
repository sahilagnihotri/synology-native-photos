using MySynologyPhotos.Trash;

namespace MySynologyPhotos.Tests;

public class DeleteTests
{
    private readonly FakeCore _fake;
    private readonly DeleteModel _model;
    private readonly PhotosClient _client;

    public DeleteTests()
    {
        (var core, _fake) = FakeCore.Create();
        _client = Make.Client(core);
        _model = new(_client);
        _fake.On("DeleteAssets", _ => null).On("RestoreRecentlyDeleted", _ => null).On("RecycleBinStatus", _ => RecycleBinStatus.Enabled);
    }

    private async Task<DeleteCheck.Ask> Ask(params Asset[] assets) =>
        Assert.IsType<DeleteCheck.Ask>(await _model.CheckAsync(Space.Personal, assets));

    private static RecycleBinContents Bin(params RecycleItem[] items) => new(items, true);
    private static Asset[] Photos(int count) => [.. Enumerable.Range(1, count).Select(i => Make.Asset(i, $"{i}.jpg"))];
    private long[][] Parts => [.. _fake.Calls.Where(c => c.Name == "DeleteAssets").Select(c => (long[])c.Args[1]!)];

    [Fact]
    public async Task Asking_deletes_nothing_and_confirming_deletes_exactly_those()
    {
        var ask = await Ask(Make.Asset(1), Make.Asset(2));
        Assert.Contains("can be restored", ask.Message);
        Assert.Equal(0, _fake.Count("DeleteAssets"));
        Assert.Null((await _model.ConfirmAsync(ask.Request)).Problem);
        await _model.ConfirmAsync(ask.Request); // a second click
        Assert.Equal(new long[] { 1, 2 }, _fake.Calls.Single(c => c.Name == "DeleteAssets").Args[1]);
    }

    [Fact]
    public async Task A_recycle_bin_that_is_off_refuses()
    {
        _fake.On("RecycleBinStatus", _ => RecycleBinStatus.Disabled);
        Assert.IsType<DeleteCheck.Refuse>(await _model.CheckAsync(Space.Personal, [Make.Asset(1)]));
        Assert.Equal(0, _fake.Count("DeleteAssets"));
    }

    [Fact]
    public async Task A_failed_check_refuses()
    {
        _fake.On("RecycleBinStatus", _ => throw new CoreException.Network("down"));
        Assert.IsType<DeleteCheck.Refuse>(await _model.CheckAsync(Space.Personal, [Make.Asset(1)]));
    }

    [Fact]
    public async Task An_unknown_recycle_bin_warns()
    {
        _fake.On("RecycleBinStatus", _ => RecycleBinStatus.Unknown);
        var ask = await Ask(Make.Asset(1));
        Assert.Contains("permanent and cannot be undone", ask.Message);
        Assert.DoesNotContain("can be restored", ask.Message);
    }

    [Fact]
    public async Task Shared_photos_get_the_warning_and_no_undo()
    {
        var ask = Assert.IsType<DeleteCheck.Ask>(await _model.CheckAsync(Space.Shared, [Make.Asset(1)]));
        Assert.Contains("permanent and cannot be undone", ask.Message);
        // An Undo after this one must not bring back the delete before it.
        await _model.ConfirmAsync((await Ask(Make.Asset(2))).Request);
        Assert.True(_model.CanUndo);
        await _model.ConfirmAsync(ask.Request);
        Assert.False(_model.CanUndo);
    }

    [Fact]
    public async Task Undo_restores_the_exact_file()
    {
        await _model.ConfirmAsync((await Ask(Make.Asset(1, "A.jpg", 5))).Request);
        _fake.On("RecycleBinContents", _ => Bin(Make.Recycled("A.jpg", 6, "old"), Make.Recycled("A.jpg", 5, "new")));
        Assert.Null((await _model.UndoAsync()).Problem);
        Assert.Equal(new[] { "/home/#recycle/Photos/new/A.jpg" }, _fake.Calls.Single(c => c.Name == "RestoreRecentlyDeleted").Args[0]);
        Assert.False(_model.CanUndo);
    }

    [Fact]
    public async Task Undo_runs_once_and_leaves_a_newer_delete_alone()
    {
        var (first, second) = (Make.Asset(1, "a.jpg"), Make.Asset(2, "b.jpg"));
        var bin = new TaskCompletionSource<RecycleBinContents>(TaskCreationOptions.RunContinuationsAsynchronously);
        _fake.On("DeleteAssets", _ => null).On("RestoreRecentlyDeleted", _ => null).On("RecycleBinContents", _ => bin.Task);
        async Task Delete(Asset asset) => Assert.Null((await _model.ConfirmAsync(((DeleteCheck.Ask)(await _model.CheckAsync(Space.Personal, [asset]))!).Request)).Problem);
        await Delete(first);
        var undo = _model.UndoAsync();
        Assert.False(_model.CanUndo);
        Assert.Null((await _model.UndoAsync()).Problem); // a second click does nothing
        await Delete(second);
        bin.SetResult(Bin(Make.Recycled("a.jpg"), Make.Recycled("b.jpg")));
        Assert.Null((await undo).Problem);
        Assert.Equal(["/home/#recycle/Photos/a/a.jpg"], (string[])_fake.Calls.Single(c => c.Name == "RestoreRecentlyDeleted").Args[0]!);
        Assert.True(_model.CanUndo); // the second delete
    }

    [Fact]
    public async Task Undo_never_guesses_between_equal_files()
    {
        await _model.ConfirmAsync((await Ask(Make.Asset(1, "A.jpg", 5))).Request);
        _fake.On("RecycleBinContents", _ => Bin(Make.Recycled("A.jpg", 5, "x"), Make.Recycled("A.jpg", 5, "y")));
        Assert.Contains("Recently Deleted", (await _model.UndoAsync()).Problem);
        Assert.Equal(0, _fake.Count("RestoreRecentlyDeleted"));
    }

    [Fact]
    public void Undo_skips_unknown_sizes_and_twins_among_the_deleted()
    {
        Assert.Empty(DeleteModel.Match([Make.Asset(1, "A.jpg", null)], [Make.Recycled("A.jpg", 0)]));
        Assert.Empty(DeleteModel.Match([Make.Asset(1, "A.jpg", 5), Make.Asset(2, "A.jpg", 5)], [Make.Recycled("A.jpg", 5)]));
    }

    [Fact]
    public async Task A_failed_delete_leaves_nothing_to_undo()
    {
        _fake.On("DeleteAssets", _ => throw new CoreException.Network("down"));
        Assert.NotNull((await _model.ConfirmAsync((await Ask(Make.Asset(1))).Request)).Problem);
        Assert.False(_model.CanUndo);
    }

    [Fact]
    public async Task A_failed_delete_never_leaves_an_older_one_to_undo()
    {
        await _model.ConfirmAsync((await Ask(Make.Asset(1))).Request);
        Assert.True(_model.CanUndo);
        _fake.On("DeleteAssets", _ => throw new CoreException.Network("timeout"));
        Assert.NotNull((await _model.ConfirmAsync((await Ask(Make.Asset(2))).Request)).Problem);
        Assert.False(_model.CanUndo);
    }

    [Fact]
    public async Task A_sign_out_during_a_delete_leaves_nothing_to_undo_for_the_next_account()
    {
        var answer = new TaskCompletionSource<object?>(TaskCreationOptions.RunContinuationsAsynchronously);
        var request = (await Ask(Make.Asset(1))).Request;
        _fake.On("DeleteAssets", _ => answer.Task);
        var deleting = _model.ConfirmAsync(request);
        while (_fake.Count("DeleteAssets") == 0) await Task.Delay(1); // the NAS is at it
        _model.Forget();
        answer.SetResult(null);
        await deleting;
        Assert.False(_model.CanUndo);
    }

    [Fact]
    public async Task A_question_from_before_a_sign_out_is_dropped_and_its_yes_deletes_nothing()
    {
        var status = new TaskCompletionSource<RecycleBinStatus>(TaskCreationOptions.RunContinuationsAsynchronously);
        var old = (await Ask(Make.Asset(1))).Request;
        _fake.On("RecycleBinStatus", _ => status.Task);
        var asking = _model.CheckAsync(Space.Personal, [Make.Asset(2)]);
        _model.Forget();
        status.SetResult(RecycleBinStatus.Enabled);
        Assert.Null(await asking);
        _fake.On("RecycleBinStatus", _ => RecycleBinStatus.Enabled);
        // The next user has an undo of their own, which the old yes must not take.
        await _model.ConfirmAsync((await Ask(Make.Asset(3))).Request);
        Assert.NotNull((await _model.ConfirmAsync(old)).Problem);
        Assert.True(_model.CanUndo);
        Assert.Equal(new long[] { 3 }, Assert.Single(Parts));
    }

    [Fact]
    public async Task An_undo_stops_at_a_sign_out_before_it_restores()
    {
        var bin = new TaskCompletionSource<RecycleBinContents>(TaskCreationOptions.RunContinuationsAsynchronously);
        await _model.ConfirmAsync((await Ask(Make.Asset(1, "a.jpg"))).Request);
        _fake.On("RecycleBinContents", _ => bin.Task);
        var undo = _model.UndoAsync();
        _model.Forget();
        bin.SetResult(Bin(Make.Recycled("a.jpg")));
        await undo;
        Assert.Equal(0, _fake.Count("RestoreRecentlyDeleted"));
    }

    [Fact]
    public async Task A_list_asked_for_while_busy_is_loaded_afterwards()
    {
        var first = new TaskCompletionSource<RecycleItem[]>(TaskCreationOptions.RunContinuationsAsynchronously);
        _fake.On("FetchRecentlyDeleted", _ => first.Task);
        var trash = new RecentlyDeletedModel(_client);
        var loading = trash.LoadAsync();
        while (_fake.Count("FetchRecentlyDeleted") == 0) await Task.Delay(1);
        _fake.On("FetchRecentlyDeleted", _ => Array.Empty<RecycleItem>());
        await trash.LoadAsync(); // an undo happened
        first.SetResult([Make.Recycled("a.jpg")]);
        await loading;
        Assert.Empty(trash.Items);
    }

    [Fact]
    public async Task A_failed_list_leaves_no_error_when_the_repeat_works()
    {
        var first = new TaskCompletionSource<RecycleItem[]>(TaskCreationOptions.RunContinuationsAsynchronously);
        _fake.On("FetchRecentlyDeleted", _ => first.Task);
        var trash = new RecentlyDeletedModel(_client);
        var loading = trash.LoadAsync();
        while (_fake.Count("FetchRecentlyDeleted") == 0) await Task.Delay(1);
        _fake.On("FetchRecentlyDeleted", _ => new[] { Make.Recycled("a.jpg") });
        await trash.LoadAsync();
        first.SetException(new CoreException.Network("gone"));
        await loading;
        Assert.Single(trash.Items);
        Assert.Null(trash.Error);
    }

    [Theory, InlineData(false), InlineData(true)]
    public async Task A_confirmed_permanent_delete_waits_for_a_running_list(bool signedOut)
    {
        var item = Make.Recycled("a");
        _fake.On("FetchRecentlyDeleted", _ => new[] { item }).On("EmptyRecentlyDeleted", _ => null);
        var trash = new RecentlyDeletedModel(_client);
        await trash.LoadAsync();
        var request = trash.RequestEmpty(trash.Items)!;
        var slow = new TaskCompletionSource<RecycleItem[]>(TaskCreationOptions.RunContinuationsAsynchronously);
        _fake.On("FetchRecentlyDeleted", _ => slow.Task);
        var loading = trash.LoadAsync(); // behind the question
        var confirmed = trash.ConfirmEmptyAsync(request);
        Assert.Equal(0, _fake.Count("EmptyRecentlyDeleted"));
        if (signedOut) trash.Forget();
        slow.SetResult([item]);
        await Task.WhenAll(loading, confirmed);
        Assert.Equal(signedOut ? 0 : 1, _fake.Count("EmptyRecentlyDeleted"));
        await trash.ConfirmEmptyAsync(request);
        Assert.Equal(signedOut ? 0 : 1, _fake.Count("EmptyRecentlyDeleted"));
    }

    [Fact]
    public async Task An_undo_that_hangs_does_not_take_the_undo_of_the_next_user()
    {
        var bin = new TaskCompletionSource<RecycleBinContents>(TaskCreationOptions.RunContinuationsAsynchronously);
        await _model.ConfirmAsync((await Ask(Make.Asset(1, "a.jpg"))).Request);
        _fake.On("RecycleBinContents", _ => bin.Task);
        var hanging = _model.UndoAsync();
        _model.Forget();
        await _model.ConfirmAsync((await Ask(Make.Asset(2, "b.jpg"))).Request);
        Assert.True(_model.CanUndo);
        _fake.On("RecycleBinContents", _ => Bin(Make.Recycled("b.jpg")));
        Assert.Equal([2L], (await _model.UndoAsync()).Restored);
        bin.SetResult(Bin(Make.Recycled("a.jpg")));
        await hanging;
        Assert.Equal(1, _fake.Count("RestoreRecentlyDeleted")); // nothing of the first user
    }

    [Fact]
    public async Task Undo_tells_which_photos_are_back()
    {
        _fake.On("RecycleBinStatus", _ => RecycleBinStatus.Enabled).On("DeleteAssets", _ => null).On("RestoreRecentlyDeleted", _ => null)
            .On("RecycleBinContents", _ => Bin(Make.Recycled("IMG_1.jpg")));
        async Task Delete(params Asset[] assets) => await _model.ConfirmAsync(((DeleteCheck.Ask)(await _model.CheckAsync(Space.Personal, assets))!).Request);
        await Delete(Make.Asset(1), Make.Asset(2));
        var (problem, restored) = await _model.UndoAsync();
        Assert.NotNull(problem); // the second one is not in the bin
        Assert.Equal([1L], restored);

        await Delete(Make.Asset(1));
        _fake.On("RestoreRecentlyDeleted", _ => throw new CoreException.Network("gone"));
        (problem, restored) = await _model.UndoAsync();
        Assert.NotNull(problem);
        Assert.Empty(restored);
    }

    [Fact]
    public void Another_file_at_the_same_recycle_bin_path_gets_its_own_picture()
    {
        var item = Make.Recycled("a.jpg");
        Assert.Equal(item.PictureKey(), (item with { }).PictureKey());
        Assert.NotEqual(item.PictureKey(), (item with { deletedAt = item.deletedAt + 1 }).PictureKey());
        Assert.NotEqual(item.PictureKey(), (item with { fileSize = item.fileSize + 1 }).PictureKey());
        Assert.NotEqual(item.PictureKey(), Make.Recycled("a.jpg", folder: "b").PictureKey());
    }

    [Fact]
    public async Task Permanent_delete_takes_only_the_paths_that_were_asked_about()
    {
        var items = new List<RecycleItem> { Make.Recycled("a"), Make.Recycled("b") };
        _fake.On("FetchRecentlyDeleted", _ => items.ToArray()).On("EmptyRecentlyDeleted", _ => null);
        var trash = new RecentlyDeletedModel(_client);
        await trash.LoadAsync();
        var request = trash.RequestEmpty([trash.Items[0]])!;
        Assert.Contains("1 item", request.Message);
        Assert.Equal(0, _fake.Count("EmptyRecentlyDeleted"));
        await trash.ConfirmEmptyAsync(request);
        await trash.ConfirmEmptyAsync(request);
        Assert.Equal(new[] { items[0].recyclePath }, _fake.Calls.Single(c => c.Name == "EmptyRecentlyDeleted").Args[0]);
        Assert.Null(trash.RequestEmpty([]));
    }

    [Fact]
    public async Task The_question_names_the_one_photo() =>
        Assert.Contains("\"Beach.jpg\"", (await Ask(Make.Asset(1, "Beach.jpg"))).Message);

    [Fact]
    public void Sign_out_drops_the_recycle_bin_and_an_answer_still_on_its_way() => UiThread.Run(async () =>
    {
        var trash = new RecentlyDeletedModel(_client);
        _fake.On("FetchRecentlyDeleted", _ => new[] { Make.Recycled("a") });
        await trash.LoadAsync();
        Assert.Single(trash.Items);
        using var gate = new ManualResetEventSlim();
        _fake.On("FetchRecentlyDeleted", _ => { gate.Wait(5000); return new[] { Make.Recycled("old account") }; });
        var late = trash.LoadAsync();
        trash.Forget();
        Assert.Empty(trash.Items);
        gate.Set();
        await late;
        Assert.Empty(trash.Items);
        Assert.False(trash.IsBusy);
    });

    [Fact]
    public async Task A_restore_that_stops_halfway_shows_the_error_and_the_new_list()
    {
        var items = new List<RecycleItem> { Make.Recycled("a"), Make.Recycled("b") };
        _fake.On("FetchRecentlyDeleted", _ => items.ToArray())
             .On("RestoreRecentlyDeleted", _ => { items.RemoveAt(0); throw new CoreException.Network("cut"); });
        var trash = new RecentlyDeletedModel(_client);
        await trash.LoadAsync();
        var restored = 0;
        trash.Restored += () => restored++;
        await trash.RestoreAsync(trash.Items);
        Assert.Contains("cut", trash.Error);
        Assert.Single(trash.Items);
        Assert.Equal(1, restored);
    }

    /// <summary>The right file can be the one that is missing, so the only match proves nothing.</summary>
    [Fact]
    public async Task Undo_restores_nothing_from_a_list_with_gaps()
    {
        await _model.ConfirmAsync((await Ask(Make.Asset(1, "a.jpg"))).Request);
        _fake.On("RecycleBinContents", _ => new RecycleBinContents([Make.Recycled("a.jpg")], false));
        var (problem, restored) = await _model.UndoAsync();
        Assert.Contains("could not be read completely", problem);
        Assert.Empty(restored);
        Assert.Equal(0, _fake.Count("RestoreRecentlyDeleted"));
        // The gap can be gone a moment later.
        Assert.True(_model.CanUndo);
        _fake.On("RecycleBinContents", _ => Bin(Make.Recycled("a.jpg")));
        Assert.Null((await _model.UndoAsync()).Problem);
        Assert.Equal(1, _fake.Count("RestoreRecentlyDeleted"));
    }

    [Theory, InlineData(100, new[] { 100 }), InlineData(101, new[] { 100, 1 }), InlineData(250, new[] { 100, 100, 50 })]
    public async Task Many_photos_go_in_parts_and_come_back_together(int count, int[] parts)
    {
        var photos = Photos(count);
        var (problem, deleted) = await _model.ConfirmAsync((await Ask(photos)).Request);
        Assert.Null(problem);
        Assert.Equal(photos, deleted);
        Assert.Equal(parts, Parts.Select(p => p.Length));
        Assert.Equal(photos.Select(a => a.id), Parts.SelectMany(p => p));
        _fake.On("RecycleBinContents", _ => Bin([.. photos.Select(a => Make.Recycled(a.filename))]));
        Assert.Equal(count, (await _model.UndoAsync()).Restored.Count);
    }

    [Fact]
    public async Task A_refused_part_stops_the_delete_and_the_parts_before_it_can_come_back()
    {
        _fake.On("DeleteAssets", a => ((long[])a[1]!)[0] == 101 ? throw new CoreException.UnexpectedResponse("unhandled synology error code 105") : null);
        var (problem, deleted) = await _model.ConfirmAsync((await Ask(Photos(250))).Request);
        Assert.StartsWith("100 of 250 items were deleted.", problem);
        Assert.DoesNotContain("may have been deleted", problem);
        Assert.Equal(100, deleted.Count);
        Assert.Equal(2, Parts.Length);
        Assert.True(_model.CanUndo);
    }

    [Fact]
    public async Task Without_an_answer_the_photos_may_be_gone_and_the_text_says_so()
    {
        foreach (var (error, unclear) in new (Exception, bool)[]
                 {
                     (new CoreException.Network("timeout"), true), (new CoreException.Decode("cut"), true),
                     (new CoreException.UnexpectedResponse("some items failed"), true),
                     (new CoreException.UnexpectedResponse("unhandled synology error code 105"), false), (new CoreException.WriteRefused(), false),
                 })
        {
            _fake.On("DeleteAssets", _ => throw error);
            var result = await _model.ConfirmAsync((await Ask(Make.Asset(1))).Request);
            var (problem, deleted) = result;
            Assert.Equal(unclear, result.IsUnclear);
            Assert.Equal(unclear, problem!.Contains("may have been deleted"));
            Assert.Empty(deleted);
            Assert.False(_model.CanUndo);
        }
    }

    [Fact]
    public async Task A_bin_switched_off_while_the_question_is_open_stops_the_delete()
    {
        foreach (var later in new Func<object?>[]
                 { () => RecycleBinStatus.Disabled, () => RecycleBinStatus.Unknown, () => throw new CoreException.Network("down") })
        {
            _fake.On("RecycleBinStatus", _ => RecycleBinStatus.Enabled);
            var request = (await Ask(Make.Asset(1))).Request;
            _fake.On("RecycleBinStatus", _ => later());
            var (problem, deleted) = await _model.ConfirmAsync(request);
            Assert.NotNull(problem);
            Assert.Empty(deleted);
        }
        Assert.Equal(0, _fake.Count("DeleteAssets"));
    }

    /// <summary>When the bin turns out to be off, an older file must not come back in place of the deleted one.</summary>
    [Fact]
    public async Task With_an_unknown_bin_undo_leaves_the_files_alone_that_were_there_before()
    {
        _fake.On("RecycleBinStatus", _ => RecycleBinStatus.Unknown).On("RecycleBinContents", _ => Bin(Make.Recycled("a.jpg", folder: "old")));
        await _model.ConfirmAsync((await Ask(Make.Asset(1, "a.jpg"), Make.Asset(2, "b.jpg"))).Request);
        _fake.On("RecycleBinContents", _ => Bin(Make.Recycled("a.jpg", folder: "old"), Make.Recycled("b.jpg")));
        var (problem, restored) = await _model.UndoAsync();
        Assert.NotNull(problem);
        Assert.Equal([2L], restored);
    }

    [Theory, InlineData(false), InlineData(true)]
    public async Task With_an_unknown_bin_that_cannot_be_read_there_is_no_undo(bool gaps)
    {
        _fake.On("RecycleBinStatus", _ => RecycleBinStatus.Unknown)
            .On("RecycleBinContents", _ => gaps ? new RecycleBinContents([], false) : throw new CoreException.Network("down"));
        var (problem, deleted) = await _model.ConfirmAsync((await Ask(Make.Asset(1))).Request);
        Assert.Null(problem);
        Assert.Single(deleted);
        Assert.False(_model.CanUndo);
    }

    [Fact]
    public async Task A_sign_out_between_two_parts_stops_the_delete()
    {
        var request = (await Ask(Photos(150))).Request;
        _fake.On("DeleteAssets", _ => { _model.Forget(); return null; });
        Assert.NotNull((await _model.ConfirmAsync(request)).Problem);
        Assert.Single(Parts);
        Assert.False(_model.CanUndo);
    }

    /// <summary>The core lists 5000 at most. A page that says nothing about it would look like the whole bin.</summary>
    [Theory, InlineData(4999, false), InlineData(5000, true)]
    public async Task A_full_list_is_shown_as_cut_off(int files, bool cut)
    {
        var all = Enumerable.Range(0, files).Select(i => Make.Recycled($"{i}.jpg")).ToArray();
        _fake.On("FetchRecentlyDeleted", a => all.Skip((int)(uint)a[0]!).Take((int)(uint)a[1]!).ToArray());
        var trash = new RecentlyDeletedModel(_client);
        await trash.LoadAsync();
        Assert.Equal(files, trash.Items.Count);
        Assert.Equal(cut, trash.IsTruncated);
    }
}
