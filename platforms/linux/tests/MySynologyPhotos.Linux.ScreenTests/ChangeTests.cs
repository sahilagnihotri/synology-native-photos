using System.Reflection;
using Avalonia.Automation;
using Avalonia.Controls;
using Avalonia.Headless;
using Avalonia.Input;
using Avalonia.Platform.Storage;
using Avalonia.VisualTree;
using MySynologyPhotos.Desktop;

namespace MySynologyPhotos.ScreenTests;

/// <summary>What the user sees and can do while a change to albums, Favorites or photos takes long.</summary>
public partial class AlbumScreens
{
    private const string Ignored = "Another change is still running, so nothing was done. Try again when it has ended.";

    /// <summary>Calls to the made up NAS that wait until the test lets them go.</summary>
    private sealed class Gates
    {
        private readonly Dictionary<string, TaskCompletionSource> _held = [];
        private readonly HashSet<string> _waiting = [];
        public void Hold(string call) { lock (_held) { _held[call] = new(TaskCreationOptions.RunContinuationsAsynchronously); _waiting.Remove(call); } }
        /// <summary>Later calls of this kind do not wait. The one that waits goes on when the result is completed.</summary>
        public TaskCompletionSource Forget(string call) { lock (_held) { _held.Remove(call, out var gate); return gate!; } }
        public void Release(string call) => Forget(call).SetResult();
        public bool IsWaiting(string call) { lock (_held) return _waiting.Contains(call); }
        public Task Before(string call) { lock (_held) { if (!_held.TryGetValue(call, out var gate)) return Task.CompletedTask; _waiting.Add(call); return gate.Task; } }
    }

    private static Task RunHeld(Func<Screen, Gates, Task> test) { var gates = new Gates(); return RunOn(gates.Before, s => test(s, gates)); }

    private static string? Toast(Screen s) => (s.Now("Toast") as NoticeBar)?.Message;
    private static Task Toast(Screen s, string? text) => s.Until(() => Toast(s) == text, $"the message {text ?? "gone"}");

    private static async Task Favorite(Screen s, int photo)
    {
        s.Click(s.Photos[photo]);
        await s.Click("More");
        await s.Menu("Add to Favorites");
    }

    private static async Task SignInAgain(Screen s)
    {
        s.Services.SignIn.SessionLost();
        await s.Text("Sign in to your NAS");
        await s.Enter("Password", "secret");
        s.Press(Key.Enter);
        await s.Text("20,000 items");
        await s.Until(() => s.Photos.Length > 10 && !s.Services.Sync.IsRunning, "photos");
        s.Frame();
    }

    [Fact]
    public Task A_change_that_hangs_does_not_hold_up_the_next_user() => RunHeld(async (s, gates) =>
    {
        gates.Hold("SetFavorite");
        await Favorite(s, 1);
        await s.Until(() => gates.IsWaiting("SetFavorite"), "the change of the first user");
        await SignInAgain(s);
        Assert.Null(Toast(s));
        s.Window.ShowToast("Something else");
        s.Window.OnToastEnded();
        Assert.Null(Toast(s)); // nothing of the first user comes back
        var first = gates.Forget("SetFavorite");
        await Favorite(s, 2);
        await Toast(s, "1 item added to Favorites");

        // The late end of the first one ends neither the turn nor the message of a later one.
        gates.Hold("SetFavorite");
        await Favorite(s, 3);
        await s.Until(() => gates.IsWaiting("SetFavorite"), "the change of the next user");
        first.SetResult();
        await Task.Delay(200);
        Assert.Equal("Adding...", Toast(s));
        await Favorite(s, 4);
        await Toast(s, Ignored);
        gates.Release("SetFavorite");
        await Toast(s, "1 item added to Favorites");
    });

    [Fact]
    public Task A_delete_that_hangs_does_not_hold_up_the_next_user() => RunHeld(async (s, gates) =>
    {
        async Task Delete()
        {
            s.Click(s.Photos[0]);
            s.Press(Key.Delete);
            await s.Click("Dialog.Action");
        }
        gates.Hold("DeleteAssets");
        await Delete();
        await s.Until(() => gates.IsWaiting("DeleteAssets"), "the delete of the first user");
        await SignInAgain(s);
        var first = gates.Forget("DeleteAssets");
        await Delete();
        await Toast(s, "1 item deleted");
        s.Window.OnToastEnded();
        first.SetResult();
        await Task.Delay(200);
        Assert.Null(Toast(s));
    });

    private static string Number(Screen s) => s.Every<TextBlock>().First(t => AutomationProperties.GetAutomationId(t) == "Status").Text!;

    /// <summary>The NAS does not answer a delete, so only the library can tell after a sync what is gone.</summary>
    [Theory]
    [InlineData("grid", true)]
    [InlineData("grid", false)]
    [InlineData("viewer", true)]
    public Task A_delete_without_an_answer_takes_from_an_open_marker_only_what_is_gone(string from, bool happened) => RunHeld(async (s, gates) =>
    {
        await s.Click("Nav.Map");
        await s.Text("*photos with a location");
        var map = await s.Find("Map");
        map.Focus();
        s.Press(Key.N);
        s.Press(Key.Enter);
        await s.Text("*photos on the map");
        await s.Until(() => s.Photos.Length > 3, "photos");
        s.Frame();
        var (before, photo) = (Number(s), s.Photos[1].Asset!);
        var all = int.Parse(before.Split(' ')[0], System.Globalization.NumberStyles.AllowThousands, System.Globalization.CultureInfo.InvariantCulture);
        var grid = s.Every<PhotoGrid>().Single();
        bool Shown() => s.Photos.Any(p => p.Asset!.id == photo.id);

        gates.Hold("DeleteAssets");
        s.Click(s.Photos[1]);
        if (from == "viewer") { s.Press(Key.Enter); await s.Find("Viewer.Close"); }
        s.Press(Key.Delete);
        await s.Click("Dialog.Action");
        await s.Until(() => gates.IsWaiting("DeleteAssets"), "the delete");
        var answer = gates.Forget("DeleteAssets");
        if (happened) await s.Services.Client.Remote(c => c.DeleteAssets(Space.Personal, [photo.id]));
        var synced = 0;
        s.Services.Sync.Completed += () => synced++;
        answer.SetException(new CoreException.Network("The made up NAS is away."));
        await s.Until(() => Toast(s)?.Contains("Some of the items may have been deleted") == true, "the warning");
        var generation = grid.SelectionGeneration;
        await s.Until(() => synced > 0, "the sync");
        if (from == "viewer")
        {
            await Task.Delay(200);
            Assert.Equal(generation, grid.SelectionGeneration); // nothing moves under the open photo
            s.Press(Key.Escape);
            await s.Gone("Viewer");
        }
        if (!happened)
        {
            await Task.Delay(300);
            Assert.Equal(before, Number(s));
            Assert.True(Shown());
            return;
        }
        await s.Until(() => Number(s) == $"{all - 1:N0} items" && s.Photos.Length > 3, "one photo less");
        Assert.False(Shown());

        // Nor does it come back with the marker that a search covered.
        await s.Enter("Search", "IMG_1");
        await s.Text("Results for*");
        await s.Enter("Search", "");
        await s.Text("*photos on the map");
        await s.Until(() => Number(s) == $"{all - 1:N0} items" && s.Photos.Length > 3, "the marker");
        Assert.False(Shown());
    });

    /// <param name="way">The button that leads to the map: in the sidebar, or "Back" in an open marker.</param>
    private static async Task OpenMarker(Screen s, string way = "Nav.Map")
    {
        await s.Click(way);
        await s.Text("*photos with a location");
        (await s.Find("Map")).Focus();
        s.Press(Key.N);
        s.Press(Key.Enter);
        await s.Text("*photos on the map");
        await s.Until(() => s.Photos.Length > 3, "photos");
        s.Frame();
    }

    /// <summary>A sync can miss a photo for a while. It is a photo of the marker again once the library has it.</summary>
    [Theory]
    [InlineData("search")]
    [InlineData("Nav.Map")]
    [InlineData("Back")]
    public Task A_photo_that_one_sync_missed_is_in_the_marker_again(string way) => RunHeld(async (s, gates) =>
    {
        await OpenMarker(s);
        var (before, photo) = (Number(s), s.Photos[1].Asset!);
        await s.Services.Client.Remote(c => c.DeleteAssets(Space.Personal, [photo.id])); // not by this app's user, so nothing is told
        await s.Services.Sync.SyncAsync();
        await s.Until(() => Number(s) != before, "one photo less");
        if (way == "search")
        {
            await s.Enter("Search", "IMG_1");
            await s.Text("Results for*");
        }
        var bin = await s.Services.Client.Remote(c => c.RecycleBinContents());
        await s.Services.Client.Remote(c => c.RestoreRecentlyDeleted([.. bin.items.Select(i => i.recyclePath).Where(p => p.Contains($"/{photo.id}/"))]));
        await s.Services.Sync.SyncAsync();
        if (way == "search") await s.Enter("Search", ""); else await OpenMarker(s, way);
        await s.Text("*photos on the map");
        await s.Until(() => Number(s) == before && s.Photos.Any(p => p.Asset?.id == photo.id), "all photos of the marker");
    });

    [Theory]
    [InlineData("Nav.Map")]
    [InlineData("Back")]
    public Task A_photo_restored_from_Recently_Deleted_is_on_the_map_again(string way) => RunHeld(async (s, gates) =>
    {
        await OpenMarker(s);
        var (before, photo) = (Number(s), s.Photos[1].Asset!);
        s.Click(s.Photos[1]);
        s.Press(Key.Delete);
        await s.Click("Dialog.Action");
        await Toast(s, "1 item deleted");
        await s.Until(() => Number(s) != before, "one photo less");

        if (way == "Back") await s.Services.Trash.LoadAsync(); else await s.Click("Nav.Trash"); // the marker stays open, or not
        await s.Until(() => s.Services.Trash.Items.Any(i => i.filename == photo.filename), "the photo in the bin");
        await s.Services.Trash.RestoreAsync(s.Services.Trash.Items.Where(i => i.recyclePath.Contains($"/{photo.id}/")));
        await s.Until(() => !s.Services.Sync.IsRunning, "the sync");
        Assert.Contains(s.Services.Client.Local(c => c.LocatedAssets(Space.Personal)).Result, a => a.id == photo.id);
        await OpenMarker(s, way);
        await s.Until(() => Number(s) == before, "all photos of the marker");
        Assert.Contains(s.Photos, p => p.Asset!.id == photo.id);
    });

    [Fact]
    public Task A_sign_out_during_a_drag_hands_over_nothing_and_tells_the_next_user_nothing() => Screen.Run(async s =>
    {
        var photo = s.Photos[1].Asset!;
        await s.Services.Originals.GetAsync(Space.Personal, photo);
        var actions = new PhotoActions(s.Window, s.Services);
        using (var data = await actions.OfferAsync(Space.Personal, [photo])) Assert.NotNull(data); // without a sign out it works
        var drag = actions.OfferAsync(Space.Personal, [photo]);
        s.Services.SignIn.SessionLost(); // before the answer can arrive: it needs this thread
        Assert.Null(await drag);
        Assert.Null(Toast(s));
    });

    private static async Task DeleteFirst(Screen s)
    {
        s.Click(s.Photos[0]);
        s.Press(Key.Delete);
        await s.Click("Dialog.Action");
        await Toast(s, "1 item deleted");
        await s.Until(() => s.Photos.Length > 10 && !s.Services.Sync.IsRunning, "photos");
        s.Frame();
    }

    private const string Restored = "Restored. Your NAS needs a moment to show the photos again. Albums and favorite marks do not come back.";

    [Theory]
    [InlineData(false)]
    [InlineData(true)]
    public Task Nothing_else_starts_while_an_undo_restores(bool fails) => RunHeld(async (s, gates) =>
    {
        await DeleteFirst(s);
        gates.Hold("RestoreRecentlyDeleted");
        s.Press(Key.Z, RawInputModifiers.Control);
        await s.Until(() => gates.IsWaiting("RestoreRecentlyDeleted"), "the restore");
        s.Window.OnToastEnded();
        Assert.Equal("Restoring...", Toast(s)); // stays as long as it runs
        s.Press(Key.Z, RawInputModifiers.Control); // a second time changes nothing
        Assert.Equal("Restoring...", Toast(s));
        s.Click(s.Photos[0]);
        s.Press(Key.Delete);
        await Toast(s, Ignored);
        await Task.Delay(100);
        Assert.Null(s.Now("Dialog"));
        var restore = gates.Forget("RestoreRecentlyDeleted");
        if (fails) restore.SetException(new CoreException.Network("The made up NAS is away.")); else restore.SetResult();
        await Toast(s, fails ? "Network problem. The made up NAS is away." : Restored);
        s.Press(Key.Delete); // the turn is free again
        await s.Find("Dialog");
        s.Press(Key.Escape);
        await s.Gone("Dialog");
        if (!fails) return;
        s.Press(Key.Z, RawInputModifiers.Control);
        await Toast(s, Restored);
    });

    [Fact]
    public Task An_undo_that_was_refused_during_a_change_works_after_it() => RunHeld(async (s, gates) =>
    {
        await DeleteFirst(s);
        gates.Hold("SetFavorite");
        await Favorite(s, 1);
        await Toast(s, "Adding...");
        s.Press(Key.Z, RawInputModifiers.Control);
        await Toast(s, Ignored);
        gates.Release("SetFavorite");
        await Toast(s, "1 item added to Favorites");
        s.Press(Key.Z, RawInputModifiers.Control);
        await Toast(s, Restored);
    });

    [Fact]
    public Task An_undo_that_hangs_does_not_hold_up_the_next_user() => RunHeld(async (s, gates) =>
    {
        await DeleteFirst(s);
        gates.Hold("RestoreRecentlyDeleted");
        s.Press(Key.Z, RawInputModifiers.Control);
        await s.Until(() => gates.IsWaiting("RestoreRecentlyDeleted"), "the restore");
        s.Services.SignIn.SessionLost();
        await s.Text("Sign in to your NAS");
        await s.Enter("Password", "secret");
        s.Press(Key.Enter);
        await s.Text("19,999 items");
        await s.Until(() => s.Photos.Length > 10 && !s.Services.Sync.IsRunning, "photos");
        s.Frame();
        Assert.Null(Toast(s));
        await Favorite(s, 2);
        await Toast(s, "1 item added to Favorites");
        gates.Release("RestoreRecentlyDeleted");
        await Task.Delay(200);
        Assert.Equal("1 item added to Favorites", Toast(s));
    });

    [Theory]
    [InlineData("SetFavorite", "Adding...", "1 item added to Favorites")]
    [InlineData("SetFavorite", "Removing...", "1 item removed from Favorites")]
    [InlineData("AddToAlbum", "Adding...", "1 item added to \"Album 1\"")]
    [InlineData("RemoveFromAlbum", "Removing...", "1 item removed from the album, and still in your library")]
    [InlineData("CreateAlbum", "Creating the album...", "Album \"Trip\" created")]
    [InlineData("DeleteAlbum", "Deleting the album...", "Album \"Album 4\" deleted. Its photos are still in your library.")]
    [InlineData("DeleteAssets", "Deleting...", "1 item deleted")]
    public Task A_change_shows_that_it_runs_until_it_ends(string call, string running, string done) => RunHeld(async (s, gates) =>
    {
        gates.Hold(call);
        switch (call, running)
        {
            case ("SetFavorite", "Adding..."): await Favorite(s, 1); break;
            case ("SetFavorite", _):
                await s.Click("Nav.Favorites");
                await s.Until(() => s.Photos.Length > 2, "favorites");
                s.Click(s.Photos[0]);
                await s.Click("More");
                await s.Menu("Remove from Favorites");
                break;
            case ("AddToAlbum", _):
                s.Click(s.Photos[0]);
                await s.Click("More");
                await s.Menu("Add to album...");
                await s.Find("Album.List");
                Assert.Null(Toast(s)); // a question is not a change
                s.Press(Key.Tab);
                s.Press(Key.Enter);
                s.Press(Key.Enter);
                break;
            case ("RemoveFromAlbum", _):
                await OpenAlbum(s, "Album 1");
                s.Click(s.Photos[0]);
                await s.Click("More");
                await s.Menu("Remove from album");
                break;
            case ("CreateAlbum", _):
                await Albums(s);
                await s.Click("Album.New");
                await s.Find("Dialog");
                Assert.Null(Toast(s));
                s.Window.KeyTextInput("Trip");
                s.Press(Key.Enter);
                break;
            case ("DeleteAlbum", _):
                await Albums(s);
                s.Click(Tile(s, "Album 4")!, button: MouseButton.Right);
                await s.Menu("Delete album");
                await s.Find("Dialog");
                Assert.Null(Toast(s));
                await s.Click("Dialog.Action");
                break;
            default:
                s.Click(s.Photos[0]);
                s.Press(Key.Delete);
                await s.Find("Dialog");
                Assert.Null(Toast(s));
                await s.Click("Dialog.Action");
                break;
        }
        await Toast(s, running);
        s.Window.OnToastEnded(); // other messages go away now, this one stays
        Assert.Equal(running, Toast(s));
        gates.Release(call);
        await Toast(s, done);
        s.Window.OnToastEnded();
        Assert.Null(Toast(s));
    });

    [Fact]
    public Task A_message_of_a_running_change_that_was_closed_stays_closed_and_its_end_is_told() => RunHeld(async (s, gates) =>
    {
        gates.Hold("SetFavorite");
        await Favorite(s, 1);
        await Toast(s, "Adding...");
        s.Frame();
        s.Click(s.Now("Toast")!.GetVisualDescendants().OfType<Button>().Single(b => AutomationProperties.GetName(b) == "Close this message"));
        await Toast(s, null);
        s.Window.OnToastEnded();
        Assert.Null(Toast(s));
        gates.Release("SetFavorite");
        await Toast(s, "1 item added to Favorites");
    });

    [Fact]
    public Task What_is_loaded_before_a_question_is_told_and_gone_when_it_is_asked() => RunHeld(async (s, gates) =>
    {
        gates.Hold("RecycleBinStatus");
        s.Click(s.Photos[0]);
        s.Down(Key.Delete);
        s.Down(Key.Delete); // held down is still one delete
        s.Up(Key.Delete);
        Assert.Null(Toast(s));
        await Toast(s, "Preparing to delete...");
        gates.Release("RecycleBinStatus");
        await s.Find("Dialog");
        Assert.Null(Toast(s));
        s.Press(Key.Escape);
        await s.Gone("Dialog");

        gates.Hold("FetchAssetsFor 200");
        await OpenAlbumWithKeys(s);
        s.Click(s.Photos[0]);
        s.Press(Key.End); // the place whose photo is not here yet
        await s.Click("More");
        await s.Menu("Add to album...");
        await Toast(s, "Loading the selected photos...");
        gates.Release("FetchAssetsFor 200");
        await s.Find("Dialog");
        Assert.Null(Toast(s));
    });

    private static async Task CancelRunning(Screen s, string running, string? after = null, bool shownAgain = false)
    {
        if (!shownAgain) await Toast(s, running);
        s.Window.ShowToast("Something else");
        s.Window.OnToastEnded(); // it comes back with its button
        Assert.Equal(running, Toast(s));
        s.Frame();
        var button = ((NoticeBar)s.Now("Toast")!).Action;
        Assert.Equal("Cancel", button.Content);
        s.Click(button);
        await Toast(s, after);
    }

    [Theory]
    [InlineData(false)]
    [InlineData(true)]
    public Task A_recycle_bin_check_that_was_given_up_asks_nothing_when_it_ends(bool signOut) => RunHeld(async (s, gates) =>
    {
        gates.Hold("RecycleBinStatus");
        s.Click(s.Photos[0]);
        s.Press(Key.Delete);
        if (signOut) { await Toast(s, "Preparing to delete..."); await SignInAgain(s); }
        else await CancelRunning(s, "Preparing to delete...");
        gates.Release("RecycleBinStatus");
        await Task.Delay(300);
        Assert.Null(s.Now("Dialog"));
        Assert.Null(Toast(s));
        if (signOut) return;
        await s.Text("1 of 20,000 items selected");
        s.Press(Key.Delete); // the photos have the keyboard, and the next delete asks as ever
        await s.Text("Delete \"*");
        s.Press(Key.Escape);
        await s.Gone("Dialog");
    });

    [Theory]
    [InlineData(false)]
    [InlineData(true)]
    public Task Selected_photos_that_are_no_longer_wanted_are_not_loaded_further(bool signOut)
    {
        SlowCore core = null!;
        return Screen.Run(async s =>
        {
            s.Every<PhotoGrid>().Single().Focus();
            s.Press(Key.A, RawInputModifiers.Control);
            await s.Text("20,000 of 20,000 items selected");
            await s.Click("More");
            await s.Menu("Add to album...");
            await s.Until(() => core.Waiting.ContainsKey(1000), "a page on its way");
            if (signOut) { await Toast(s, "Loading the selected photos..."); s.Services.SignIn.SessionLost(); await s.Text("Sign in to your NAS"); }
            else await CancelRunning(s, "Loading the selected photos...");
            core.Release(1000);
            await Task.Delay(300);
            Assert.False(core.Waiting.ContainsKey(1200));
            Assert.Null(s.Now("Dialog"));
            Assert.Null(Toast(s));
            if (signOut) return;
            s.Press(Key.Escape); // the photos have the keyboard
            await s.Text("20,000 items");
        }, slow: c => { core = c; c.Hold(1000); c.Hold(1200); });
    }

    /// <summary>In the place of the desktop's questions for a file or folder: counts them, and is answered by the test.</summary>
    public class Picker : DispatchProxy
    {
        public int Asked { get; private set; }
        /// <summary>The queue in which whoever asked goes on after the answer.</summary>
        public SynchronizationContext? Queue { get; private set; }
        public TaskCompletionSource<IReadOnlyList<IStorageFolder>> Folders { get; } = new();
        public TaskCompletionSource<IStorageFile?> File { get; } = new();

        internal static Picker For(Screen s)
        {
            var picker = Create<IStorageProvider, Picker>();
            s.Window.Pickers = picker;
            return (Picker)(object)picker;
        }

        protected override object? Invoke(MethodInfo? method, object?[]? args)
        {
            object answer = method!.Name switch
            {
                nameof(IStorageProvider.OpenFolderPickerAsync) => Folders.Task,
                nameof(IStorageProvider.SaveFilePickerAsync) => File.Task,
                _ => throw new NotSupportedException(method.Name),
            };
            Asked++;
            Queue = SynchronizationContext.Current;
            return answer;
        }
    }

    /// <summary>All 20,000 photos are selected, and two pages of them do not come until the test lets them.</summary>
    private static Task RunAllSelected(Func<Screen, SlowCore, Gates, Picker, Task> test)
    {
        SlowCore core = null!;
        var gates = new Gates();
        return RunOn(gates.Before, async s =>
        {
            var picker = Picker.For(s);
            s.Every<PhotoGrid>().Single().Focus();
            s.Press(Key.A, RawInputModifiers.Control);
            await s.Text("20,000 of 20,000 items selected");
            await test(s, core, gates, picker);
        }, slow: c => { core = c; c.Hold(1000); c.Hold(1200); });
    }

    public static TheoryData<string, string> Loads => new() { { "Delete", "Preparing to delete..." }, { "SaveCopy", "Loading the selected photos..." } };

    [Theory]
    [MemberData(nameof(Loads))]
    public Task A_delete_or_a_copy_can_be_cancelled_while_its_photos_load(string button, string running) => RunAllSelected(async (s, core, gates, picker) =>
    {
        await s.Click(button);
        await s.Until(() => core.Waiting.ContainsKey(1000), "a page on its way");
        await CancelRunning(s, running);
        core.Release(1000);
        await Task.Delay(300);
        Assert.False(core.Waiting.ContainsKey(1200));
        Assert.Null(s.Now("Dialog"));
        Assert.Null(Toast(s));
        Assert.Equal(0, picker.Asked);
        await s.Text("20,000 of 20,000 items selected"); // for another try
        s.Press(Key.Escape); // the photos have the keyboard
        await s.Text("20,000 items");
    });

    [Theory]
    [MemberData(nameof(Loads))]
    public Task A_delete_or_a_copy_whose_photos_load_ends_with_a_sign_out(string button, string running) => RunAllSelected(async (s, core, gates, picker) =>
    {
        await s.Click(button);
        await Toast(s, running);
        await s.Until(() => core.Waiting.ContainsKey(1000), "a page on its way");
        await SignInAgain(s);
        Assert.Null(Toast(s));
        core.Release(1000);
        await Task.Delay(300);
        Assert.False(core.Waiting.ContainsKey(1200)); // no further page, which would come from the next account
        Assert.Null(s.Now("Dialog"));
        Assert.Null(Toast(s));
        Assert.Equal(0, picker.Asked);
    });

    [Fact]
    public Task A_delete_asks_about_what_was_selected_when_it_was_asked_for() => RunAllSelected(async (s, core, gates, picker) =>
    {
        gates.Hold("RecycleBinStatus");
        await s.Click("Delete");
        await Toast(s, "Preparing to delete...");
        s.Press(Key.Escape);
        await s.Text("20,000 items");
        s.Click(s.Photos[2]);
        core.Release(1000);
        core.Release(1200);
        await s.Until(() => gates.IsWaiting("RecycleBinStatus"), "the check of the recycle bin");
        Assert.Equal("Preparing to delete...", Toast(s)); // one message for both
        Assert.Null(s.Now("Dialog"));
        gates.Release("RecycleBinStatus");
        await s.Text("Delete 20,000 items?*");
        Assert.Null(Toast(s));
        s.Press(Key.Escape);
        await s.Gone("Dialog");
        await s.Text("1 of 20,000 items selected");
    });

    [Theory]
    [InlineData(false)]
    [InlineData(true)]
    public Task A_change_beside_photos_that_load_to_be_saved_keeps_its_message(bool cancel) => RunAllSelected(async (s, core, gates, picker) =>
    {
        gates.Hold("SetFavorite");
        await s.Click("SaveCopy");
        await Toast(s, "Loading the selected photos...");
        s.Press(Key.Escape);
        await s.Text("20,000 items");
        await Favorite(s, 1);
        await Toast(s, "Adding...");
        if (cancel) // the loading comes second, so its message is the one on top
        {
            s.Press(Key.Escape);
            await s.Text("20,000 items");
            s.Click(s.Photos[3]);
            s.Press(Key.A, RawInputModifiers.Control);
            await s.Text("20,000 of 20,000 items selected");
            await s.Click("SaveCopy");
            await CancelRunning(s, "Loading the selected photos...", "Adding...");
        }
        core.Release(1000);
        core.Release(1200);
        await s.Until(() => picker.Asked == 1, "the question for a folder");
        Assert.Equal("Adding...", Toast(s));
        gates.Release("SetFavorite");
        await Toast(s, "1 item added to Favorites");
        picker.Folders.SetResult([]);
        await Task.Delay(100);
        Assert.Equal("1 item added to Favorites", Toast(s));
    });

    [Fact]
    public Task The_end_of_a_change_leaves_the_message_of_photos_that_load_to_be_saved() => RunAllSelected(async (s, core, gates, picker) =>
    {
        gates.Hold("SetFavorite");
        await s.Click("SaveCopy");
        await Toast(s, "Loading the selected photos...");
        s.Press(Key.Escape);
        await s.Text("20,000 items");
        await Favorite(s, 1);
        await Toast(s, "Adding...");
        gates.Release("SetFavorite");
        await Toast(s, "1 item added to Favorites");
        await CancelRunning(s, "Loading the selected photos...", shownAgain: true);
        core.Release(1000);
        await Task.Delay(300);
        Assert.Equal(0, picker.Asked);
    });

    [Fact]
    public Task A_folder_that_is_chosen_after_a_sign_out_gets_no_copies() => RunAllSelected(async (s, core, gates, picker) =>
    {
        core.Release(1000);
        core.Release(1200);
        await s.Click("SaveCopy");
        await s.Until(() => picker.Asked == 1, "the question for a folder");
        await SignInAgain(s);
        picker.Folders.SetResult([Folder.At("smb://demo-nas/photos")]); // not on this PC, so that nothing can be written
        await Task.Delay(300);
        Assert.Null(Toast(s));
    });

    /// <summary>One photo, so the question is for a file. Without a sign out the same steps save it.</summary>
    [Theory]
    [InlineData(false)]
    [InlineData(true)]
    public Task A_sign_out_while_the_save_window_is_open_saves_nothing(bool signOut) => RunHeld(async (s, gates) =>
    {
        var folder = Directory.CreateTempSubdirectory("mysynologyphotos-saved-").FullName;
        try
        {
            var picker = Picker.For(s);
            gates.Hold("DownloadOriginal");
            s.Click(s.Photos[1]);
            await s.Click("SaveCopy");
            await s.Until(() => picker.Asked == 1, "the question for a file");
            if (signOut) await SignInAgain(s);
            var target = Path.Combine(folder, "copy.jpg");
            picker.File.SetResult(Folder.FileAt(target));
            if (signOut)
            {
                await Task.Delay(300);
                Assert.False(gates.IsWaiting("DownloadOriginal")); // not even asked for
                Assert.Null(Toast(s));
                Assert.Empty(Directory.GetFiles(folder));
                return;
            }
            await s.Until(() => gates.IsWaiting("DownloadOriginal"), "the original on its way");
            gates.Release("DownloadOriginal");
            await Toast(s, $"Saved to {target}");
            Assert.Equal([target], Directory.GetFiles(folder));
        }
        finally { Directory.Delete(folder, recursive: true); }
    });

    /// <summary>Two saves can have the same name while neither file is there yet, and then nobody was asked about replacing.</summary>
    [Theory]
    [InlineData(false)]
    [InlineData(true)]
    public Task Only_a_file_that_the_save_window_asked_about_is_replaced(bool asked) => RunHeld(async (s, gates) =>
    {
        var folder = Directory.CreateTempSubdirectory("mysynologyphotos-saved-").FullName;
        try
        {
            var (picker, target) = (Picker.For(s), Path.Combine(folder, "copy.jpg"));
            if (asked) File.WriteAllText(target, "other");
            gates.Hold("DownloadOriginal");
            s.Click(s.Photos[1]);
            await s.Click("SaveCopy");
            picker.File.SetResult(Folder.FileAt(target));
            await s.Until(() => gates.IsWaiting("DownloadOriginal"), "the original on its way");
            if (!asked) File.WriteAllText(target, "other");
            gates.Release("DownloadOriginal");
            var saved = asked ? target : Path.Combine(folder, "copy (2).jpg");
            await Toast(s, $"Saved to {saved}");
            Assert.True(new FileInfo(saved).Length > 100);
            if (!asked) Assert.Equal("other", File.ReadAllText(target));
            Assert.Equal(asked ? 1 : 2, Directory.GetFiles(folder).Length);
        }
        finally { Directory.Delete(folder, recursive: true); }
    });

    /// <summary>The answer to the question for a folder or a file.</summary>
    public class Folder : DispatchProxy
    {
        private Uri _path = null!;
        internal static IStorageFolder At(string path) => At<IStorageFolder>(path);
        internal static IStorageFile FileAt(string path) => At<IStorageFile>(path);
        private static T At<T>(string path) where T : class { var item = Create<T, Folder>(); ((Folder)(object)item)._path = new Uri(path); return item; }
        protected override object? Invoke(MethodInfo? method, object?[]? args) => method!.Name == "get_Path" ? _path : null;
    }

    /// <summary>Two photos are being saved to a folder made for the test, and the original of the first one is on its way.</summary>
    private static Task RunSaving(Func<Screen, Gates, Func<string[]>, Task<string>, Task> test) => RunHeld(async (s, gates) =>
    {
        var folder = Directory.CreateTempSubdirectory("mysynologyphotos-saved-").FullName;
        try
        {
            var picker = Picker.For(s);
            gates.Hold("DownloadOriginal");
            s.Click(s.Photos[1]);
            s.Click(s.Photos[2], RawInputModifiers.Control);
            await s.Text("2 of 20,000 items selected");
            await s.Click("SaveCopy");
            picker.Folders.SetResult([Folder.At(folder)]);
            await s.Until(() => gates.IsWaiting("DownloadOriginal"), "the first original on its way");
            Assert.Equal("Saving 1 of 2...", Toast(s));
            await test(s, gates, () => Directory.GetFiles(folder), s.Services.Originals.GetAsync(Space.Personal, s.Photos[1].Asset!)); // the same download
        }
        finally { Directory.Delete(folder, recursive: true); }
    });

    [Fact]
    public Task Two_photos_are_saved_to_the_chosen_folder() => RunSaving(async (s, gates, saved, original) =>
    {
        gates.Release("DownloadOriginal");
        await s.Until(() => Toast(s)?.StartsWith("2 items saved to ") == true, "the end of the saving");
        Assert.Equal(2, saved().Length);
    });

    [Theory]
    [InlineData(false)]
    [InlineData(true)]
    public Task An_original_that_ends_after_a_sign_out_is_not_saved_and_not_told(bool fails) => RunSaving(async (s, gates, saved, original) =>
    {
        await SignInAgain(s);
        Assert.Null(Toast(s));
        var first = gates.Forget("DownloadOriginal");
        if (fails) first.SetException(new CoreException.Network("The made up NAS is away.")); else first.SetResult();
        await Assert.ThrowsAnyAsync<Exception>(() => original); // a late one is thrown away
        await Task.Delay(200);
        Assert.Empty(saved());
        Assert.Null(Toast(s));
    });

    [Fact]
    public Task A_sign_out_while_a_copy_is_written_ends_the_saving_and_keeps_that_copy() => RunHeld(async (s, gates) =>
    {
        var folder = Directory.CreateTempSubdirectory("mysynologyphotos-saved-").FullName;
        try
        {
            var picker = Picker.For(s);
            await s.Services.Originals.GetAsync(Space.Personal, s.Photos[1].Asset!); // the first one is here, the second one is not
            gates.Hold("DownloadOriginal");
            s.Click(s.Photos[1]);
            s.Click(s.Photos[2], RawInputModifiers.Control);
            await s.Text("2 of 20,000 items selected");
            await s.Click("SaveCopy");
            await s.Until(() => picker.Asked == 1, "the question for a folder");
            var copied = false;
            picker.Folders.SetResult([Folder.At(folder)]); // goes on up to the copy,
            picker.Queue!.Post(_ => // then this has the thread, and what follows the copy comes after it
            {
                copied = SpinWait.SpinUntil(() => Directory.GetFiles(folder).Length == 1, TimeSpan.FromSeconds(5));
                s.Services.SignIn.SessionLost();
            }, null);
            await s.Text("Sign in to your NAS");
            Assert.True(copied);
            await Task.Delay(300);
            Assert.Null(Toast(s));
            Assert.False(gates.IsWaiting("DownloadOriginal")); // the second one is not asked for
            Assert.Single(Directory.GetFiles(folder));
        }
        finally { Directory.Delete(folder, recursive: true); }
    });

    [Fact]
    public Task A_photo_that_loads_too_late_to_open_says_nothing_while_a_question_is_open() => RunHeld(async (s, gates) =>
    {
        gates.Hold("FetchAssetsFor 200");
        await OpenAlbumWithKeys(s);
        s.Click(s.Photos[0]);
        s.Press(Key.End);
        s.Press(Key.Enter); // opens it when it is here
        s.Press(Key.Home);
        s.Press(Key.Delete);
        await s.Find("Dialog");
        gates.Release("FetchAssetsFor 200");
        await Task.Delay(300);
        Assert.NotNull(s.Now("Dialog"));
        Assert.Null(s.Now("Viewer"));
        Assert.Null(Toast(s));
    });

    [Fact]
    public Task What_cannot_start_during_a_change_is_told() => RunHeld(async (s, gates) =>
    {
        async Task Told(Action what)
        {
            Assert.Equal("Adding...", Toast(s));
            what();
            await Toast(s, Ignored);
            s.Window.OnToastEnded();
        }
        s.Click(s.Photos[0]);
        s.Press(Key.Delete);
        await s.Click("Dialog.Action");
        await Toast(s, "1 item deleted");
        await s.Until(() => s.Photos.Length > 10 && !s.Services.Sync.IsRunning, "photos");
        s.Frame();

        // From the grid
        gates.Hold("SetFavorite");
        await Favorite(s, 1);
        await Toast(s, "Adding...");
        await Told(() => s.Press(Key.Delete));
        await Told(() => s.Press(Key.Enter)); // opens the photo
        Assert.Null(s.Now("Viewer"));
        await Told(() => s.Press(Key.Z, RawInputModifiers.Control)); // the delete can be undone, but not now
        gates.Release("SetFavorite");
        await Toast(s, "1 item added to Favorites");
        s.Press(Key.Enter);
        await s.Find("Viewer.Close");
        s.Press(Key.Right);
        await s.Until(() => s.Now("Viewer.Previous")?.IsEffectivelyEnabled == true, "a photo with one before it");

        // From the viewer
        var name = (await s.Find<TextBlock>("Viewer.Name")).Text;
        gates.Hold("SetFavorite");
        await s.Click("Viewer.More");
        await s.Menu("Add to Favorites");
        await Toast(s, "Adding...");
        s.Frame();
        foreach (var key in new[] { Key.Left, Key.Right, Key.Space, Key.Escape, Key.Delete }) await Told(() => s.Press(key));
        foreach (var button in new[] { "Viewer.Next", "Viewer.Close", "Viewer.Edit", "Viewer.Delete" }) await Told(() => s.Click(s.Now(button)!));
        await Told(() => s.Click(s.Middle(s.Now("Viewer.Name")!), button: MouseButton.Right));
        await s.Click("Viewer.More");
        await s.Menu("Add to Favorites");
        await Toast(s, Ignored);
        s.Press(Key.I); // needs no turn, and does nothing meanwhile
        Assert.Equal(name, (await s.Find<TextBlock>("Viewer.Name")).Text);
        Assert.Null(s.Now("Dialog"));
        gates.Release("SetFavorite");
        await Toast(s, "1 item added to Favorites");
        s.Press(Key.Escape);
        await s.Gone("Viewer");
        s.Press(Key.Z, RawInputModifiers.Control);
        await s.Text("Restored.*");
        await Toast(s, "Restored. Your NAS needs a moment to show the photos again. Albums and favorite marks do not come back.");
        s.Window.OnToastEnded();
        s.Press(Key.Z, RawInputModifiers.Control); // nothing more to undo, and nothing runs
        Assert.Null(Toast(s));
    });

    [Fact]
    public Task An_album_opened_while_photos_go_into_it_shows_them_afterwards() => RunHeld(async (s, gates) =>
    {
        var name = Names(s)[0];
        gates.Hold("AddToAlbum");
        s.Click(s.Photos[0]);
        await s.Click("More");
        await s.Menu("Add to album...");
        await s.Find("Album.List");
        s.Window.KeyTextInput("Trip");
        s.Press(Key.Enter);
        await s.Until(() => gates.IsWaiting("AddToAlbum"), "the photo is on its way");
        await Albums(s);
        s.Click(await Screen.Until(() => Tile(s, "Trip"), () => "Trip"));
        await s.Text("No photos");
        gates.Release("AddToAlbum");
        await s.Until(() => Names(s).SequenceEqual([name]), "the photo in the open album");
    });

    [Fact]
    public Task The_open_list_is_loaded_again_only_when_needed_and_not_under_a_selection() => RunHeld(async (s, gates) =>
    {
        async Task Add()
        {
            gates.Hold("AddToAlbum");
            s.Click(s.Photos[0]);
            await s.Click("More");
            await s.Menu("Add to album...");
            await s.Find("Album.List");
            s.Press(Key.Tab);
            s.Press(Key.Enter);
            s.Press(Key.Enter);
            await s.Until(() => gates.IsWaiting("AddToAlbum"), "the photo is on its way");
        }
        var grid = s.Every<PhotoGrid>().Single();
        await Add();
        await OpenAlbum(s, "Album 1");
        s.Click(s.Photos[1]);
        var generation = grid.SelectionGeneration;
        gates.Release("AddToAlbum");
        await Toast(s, "1 item added to \"Album 1\"");
        await Task.Delay(100);
        Assert.Equal((generation, 1), (grid.SelectionGeneration, grid.Selection.Count));
        s.Press(Key.Escape);
        await s.Until(() => grid.SelectionGeneration > generation && s.Photos.Length > 2, "loaded again");

        // The same list is still open: the user keeps the place in it.
        generation = grid.SelectionGeneration;
        await Add();
        gates.Release("AddToAlbum");
        await Toast(s, "1 item added to \"Album 1\"");
        s.Press(Key.Escape);
        await Task.Delay(100);
        Assert.Equal(generation, grid.SelectionGeneration);

        // Nor has the library anything new.
        await Add();
        await s.Click("Nav.Library");
        await s.Until(() => (s.Now("Title") as TextBlock)?.Text == "Library" && s.Photos.Length > 2, "photos");
        generation = grid.SelectionGeneration;
        gates.Release("AddToAlbum");
        await Toast(s, "1 item added to \"Album 1\"");
        await Task.Delay(100);
        Assert.Equal(generation, grid.SelectionGeneration);
    });

    [Theory]
    [InlineData(true)]
    [InlineData(false)]
    public Task A_changed_list_is_told_but_not_to_the_next_user(bool signOut) => RunHeld(async (s, gates) =>
    {
        gates.Hold("FetchAssetsFor 200");
        await OpenAlbumWithKeys(s);
        s.Click(s.Photos[0]);
        s.Press(Key.End);
        await s.Click("SaveCopy");
        if (signOut) { s.Services.SignIn.SessionLost(); await s.Text("Sign in to your NAS"); }
        else await s.Click("Nav.Library");
        gates.Release("FetchAssetsFor 200");
        if (!signOut) await Toast(s, "The list changed or could not be loaded completely. Nothing was done. Select again.");
        await Task.Delay(200);
        if (signOut) Assert.Null(Toast(s));
    });
}
