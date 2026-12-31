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

    [Fact]
    public async Task Asking_deletes_nothing_and_confirming_deletes_exactly_those()
    {
        var ask = await Ask(Make.Asset(1), Make.Asset(2));
        Assert.Contains("can be restored", ask.Message);
        Assert.Equal(0, _fake.Count("DeleteAssets"));
        Assert.Null(await _model.ConfirmAsync(ask.Request));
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
        await _model.ConfirmAsync(ask.Request);
        Assert.False(_model.CanUndo);
    }

    [Fact]
    public async Task Undo_restores_the_exact_file()
    {
        await _model.ConfirmAsync((await Ask(Make.Asset(1, "A.jpg", 5))).Request);
        _fake.On("FetchRecentlyDeleted", _ => new[] { Make.Recycled("A.jpg", 6, "old"), Make.Recycled("A.jpg", 5, "new") });
        Assert.Null(await _model.UndoAsync());
        Assert.Equal(new[] { "/home/#recycle/Photos/new/A.jpg" }, _fake.Calls.Single(c => c.Name == "RestoreRecentlyDeleted").Args[0]);
        Assert.False(_model.CanUndo);
    }

    [Fact]
    public async Task Undo_runs_once_and_leaves_a_newer_delete_alone()
    {
        var (first, second) = (Make.Asset(1, "a.jpg"), Make.Asset(2, "b.jpg"));
        var bin = new TaskCompletionSource<RecycleItem[]>(TaskCreationOptions.RunContinuationsAsynchronously);
        _fake.On("DeleteAssets", _ => null).On("RestoreRecentlyDeleted", _ => null).On("FetchRecentlyDeleted", _ => bin.Task);
        async Task Delete(Asset asset) => Assert.Null(await _model.ConfirmAsync(((DeleteCheck.Ask)(await _model.CheckAsync(Space.Personal, [asset]))!).Request));
        await Delete(first);
        var undo = _model.UndoAsync();
        Assert.False(_model.CanUndo);
        Assert.Null(await _model.UndoAsync()); // a second click does nothing
        await Delete(second);
        bin.SetResult([Make.Recycled("a.jpg"), Make.Recycled("b.jpg")]);
        Assert.Null(await undo);
        Assert.Equal(["/home/#recycle/Photos/a/a.jpg"], (string[])_fake.Calls.Single(c => c.Name == "RestoreRecentlyDeleted").Args[0]!);
        Assert.True(_model.CanUndo); // the second delete
    }

    [Fact]
    public async Task Undo_never_guesses_between_equal_files()
    {
        await _model.ConfirmAsync((await Ask(Make.Asset(1, "A.jpg", 5))).Request);
        _fake.On("FetchRecentlyDeleted", _ => new[] { Make.Recycled("A.jpg", 5, "x"), Make.Recycled("A.jpg", 5, "y") });
        Assert.Contains("Recently Deleted", await _model.UndoAsync());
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
        Assert.NotNull(await _model.ConfirmAsync((await Ask(Make.Asset(1))).Request));
        Assert.False(_model.CanUndo);
    }

    [Fact]
    public async Task A_failed_delete_never_leaves_an_older_one_to_undo()
    {
        await _model.ConfirmAsync((await Ask(Make.Asset(1))).Request);
        Assert.True(_model.CanUndo);
        _fake.On("DeleteAssets", _ => throw new CoreException.Network("timeout"));
        Assert.NotNull(await _model.ConfirmAsync((await Ask(Make.Asset(2))).Request));
        Assert.False(_model.CanUndo);
    }

    [Fact]
    public async Task A_sign_out_during_a_delete_leaves_nothing_to_undo_for_the_next_account()
    {
        var answer = new TaskCompletionSource<object?>(TaskCreationOptions.RunContinuationsAsynchronously);
        var request = (await Ask(Make.Asset(1))).Request;
        _fake.On("DeleteAssets", _ => answer.Task);
        var deleting = _model.ConfirmAsync(request);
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
        Assert.NotNull(await _model.ConfirmAsync(old));
        Assert.Equal(0, _fake.Count("DeleteAssets"));
    }

    [Fact]
    public async Task An_undo_stops_at_a_sign_out_before_it_restores()
    {
        var bin = new TaskCompletionSource<RecycleItem[]>(TaskCreationOptions.RunContinuationsAsynchronously);
        await _model.ConfirmAsync((await Ask(Make.Asset(1, "a.jpg"))).Request);
        _fake.On("FetchRecentlyDeleted", _ => bin.Task);
        var undo = _model.UndoAsync();
        _model.Forget();
        bin.SetResult([Make.Recycled("a.jpg")]);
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
}
