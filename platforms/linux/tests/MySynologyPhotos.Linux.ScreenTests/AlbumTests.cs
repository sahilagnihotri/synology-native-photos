using System.Reflection;
using Avalonia;
using Avalonia.Automation;
using Avalonia.Controls;
using Avalonia.Headless;
using Avalonia.Input;
using Avalonia.Interactivity;
using Avalonia.VisualTree;
using MySynologyPhotos.Desktop;
using MySynologyPhotos.Desktop.Demo;

namespace MySynologyPhotos.ScreenTests;

/// <summary>Albums and favorites, from the grid, the viewer and the page with the albums.</summary>
public partial class AlbumScreens
{
    // Helpers

    private static Button? Tile(Screen s, string name) => s.Every<Button>().FirstOrDefault(b => b.Classes.Contains("quiet") && b.GetVisualDescendants().OfType<TextBlock>().Any(t => t.Text == name));

    private static async Task Albums(Screen s)
    {
        await s.Click("Nav.Albums");
        await s.Until(() => (s.Now("Title") as TextBlock)?.Text == "Albums", "the albums");
        await s.Text("Album 12");
    }

    /// <summary>Opens an album from the page with all of them, and waits for its photos.</summary>
    private static async Task OpenAlbum(Screen s, string name)
    {
        await Albums(s);
        s.Click(await Screen.Until(() => Tile(s, name), () => name));
        await s.Until(() => (s.Now("Title") as TextBlock)?.Text == name && s.Photos.Length > 0, $"photos of {name}");
    }

    private static string[] Names(Screen s) => [.. s.Photos.Select(p => p.Asset!.filename)];

    /// <summary>What the open menu offers.</summary>
    private static async Task<string[]> Offered(Screen s)
    {
        await s.Until(() => s.Every<MenuItem>().Any(), "a menu");
        var items = s.Every<MenuItem>().Select(m => (string)m.Header!).ToArray();
        s.Press(Key.Escape);
        await s.Until(() => !s.Every<MenuItem>().Any(), "the menu closed");
        return items;
    }

    private static async Task<string[]> OfferedByRightClick(Screen s, int photo = 0)
    {
        s.Click(s.Photos[photo], button: MouseButton.Right);
        return await Offered(s);
    }

    private static async Task<uint> Count(Screen s, string album) => (await s.Services.Client.Remote(c => c.FetchAlbums(0, 500))).Single(a => a.name == album).itemCount;

    /// <summary>A window on a made up NAS that a test can break or hold back.</summary>
    private static Task RunOn(Func<string, Task>? before, Func<Screen, Task> test, Action<SlowCore>? slow = null) => Screen.Run(async outer =>
    {
        var core = DispatchProxy.Create<IPhotosCore, Between>();
        IPhotosCore library = new DemoCore(outer.Services.Paths.Cache, false, false);
        if (slow is not null) { (library, var pages) = SlowCore.Around(library); slow(pages); }
        (((Between)(object)core).Library, ((Between)(object)core).Before) = (library, before);
        var services = new Services(core, new Secrets(), outer.Services.Paths);
        var screen = new Screen { Services = services, Window = new MainWindow(services) };
        screen.Window.Show();
        try
        {
            await screen.SignIn();
            await test(screen);
        }
        finally { screen.Window.CloseViewer(); screen.Window.Close(); }
    }, signIn: false);

    public class Between : DispatchProxy
    {
        internal IPhotosCore Library = null!;
        internal Func<string, Task>? Before;

        protected override object? Invoke(MethodInfo? method, object?[]? args)
        {
            object? Run() => method!.Invoke(Library, BindingFlags.DoNotWrapExceptions, null, args, null);
            // Only the calls that the tests break or hold. Pages of an album have the place of their first photo behind the name.
            if (method!.ReturnType == typeof(Task)) return First(async () => { await (Task)Run()!; return true; });
            if (method.ReturnType == typeof(Task<Album[]>)) return First(() => (Task<Album[]>)Run()!);
            if (method.ReturnType == typeof(Task<Album>)) return First(() => (Task<Album>)Run()!);
            if (method.ReturnType == typeof(Task<RecycleBinStatus>)) return First(() => (Task<RecycleBinStatus>)Run()!);
            if (method.Name == nameof(IPhotosCore.FetchAssetsFor)) return First(() => (Task<Asset[]>)Run()!, $" {args![1]}");
            if (method.Name == nameof(IPhotosCore.DownloadOriginal)) return First(() => (Task<string>)Run()!);
            return Run();

            async Task<T> First<T>(Func<Task<T>> run, string page = "") { if (Before is not null) await Before(method.Name + page); return await run(); }
        }
    }

    private sealed class Secrets : Auth.ISecretStore
    {
        private readonly Dictionary<string, byte[]> _items = [];
        public byte[]? Read(string name) => _items.GetValueOrDefault(name);
        public void Write(string name, byte[] value) => _items[name] = value;
        public void Delete(string name) => _items.Remove(name);
    }

    // Grid and viewer

    [Fact]
    public Task Photos_go_into_a_new_album_and_out_again_and_stay_in_the_library() => Screen.Run(async s =>
    {
        var names = Names(s)[..2];
        s.Click(s.Photos[0]);
        s.Click(s.Photos[1], RawInputModifiers.Control);
        await s.Click("More");
        s.Shot("album-more");
        await s.Menu("Add to album...");
        await s.Text("Add to Album");
        await s.Until(() => s.Every<ListBoxItem>().Any(i => AutomationProperties.GetName(i) == "Album 1, 500 items"), "the albums");
        Assert.Same(await s.Find("Album.Name"), s.Focused);
        await s.Enabled("Dialog.Action", false);
        s.Window.KeyTextInput("   ");
        await s.Enabled("Dialog.Action", false); // spaces are no name
        s.Window.KeyTextInput("Summer ");
        await s.Enabled("Dialog.Action");
        s.Shot("album-dialog");
        s.Press(Key.Enter);
        await s.Text("Album \"Summer\" created with 2 items");
        await s.Text("2 of 20,000 items selected"); // nothing here changed
        Assert.IsType<PhotoGrid>(s.Focused);

        await OpenAlbum(s, "Summer");
        await s.Text("2 items");
        Assert.Equal(names, Names(s));

        s.Click(s.Photos[0]);
        await s.Click("More");
        await s.Menu("Remove from album");
        await s.Text("1 item removed from the album, and still in your library");
        await s.Text("1 item");
        await s.Until(() => Names(s).SequenceEqual(names[1..]), "only the other photo");
        Assert.Null(s.Now("Dialog"));
        s.Click(s.Photos[0]);
        s.Press(Key.Apps);
        await s.Menu("Remove from album");
        await s.Text("No photos");
        await s.Text("To put photos here*");
        s.Shot("album-empty");
        await s.Click("Nav.Library");
        await s.Text("20,000 items");
        await s.Until(() => s.Photos.Length > 2, "photos");
        Assert.Equal(names, Names(s)[..2]);
    });

    [Fact]
    public Task An_album_from_the_list_takes_photos_and_a_name_takes_its_place() => Screen.Run(async s =>
    {
        s.Click(s.Photos[0], button: MouseButton.Right);
        await s.Menu("Add to album...");
        var list = await s.Find<ListBox>("Album.List");
        // Not the smart one and not the shared one: nobody can or should put photos there.
        Assert.Equal(["Album 1", "Album 10", "Album 11", "Album 12", "Album 4"], list.Items.OfType<Library.Tile>().Select(t => t.Name).Take(5));
        await s.Enter("Album.Name", "Winter");
        ListBoxItem Item(string name) => s.Every<ListBoxItem>().First(i => AutomationProperties.GetName(i)?.StartsWith(name + ",", StringComparison.Ordinal) == true);
        s.Click(Item("Album 10"));
        Assert.Equal("", (await s.Find<TextBox>("Album.Name")).Text);
        await s.Enabled("Dialog.Action");
        await s.Enter("Album.Name", "Winter");
        Assert.Null(list.SelectedItem);
        await s.Enter("Album.Name", "");
        await s.Enabled("Dialog.Action", false);
        // With the keys: into the list, to where it was left, one down, and done.
        s.Press(Key.Tab);
        s.Press(Key.Down);
        Assert.Equal("Album 11", (list.SelectedItem as Library.Tile)?.Name);
        s.Press(Key.Enter);
        await s.Text("1 item added to \"Album 11\"");
        Assert.Equal((500u, 501u), (await Count(s, "Album 10"), await Count(s, "Album 11")));
        Assert.Equal(12, (await s.Services.Client.Remote(c => c.FetchAlbums(0, 500))).Length); // no "Winter"
    });

    [Fact]
    public Task Enter_in_the_list_never_adds_to_an_album_that_was_not_shown_as_chosen() => Screen.Run(async s =>
    {
        async Task<ListBox> Open()
        {
            s.Click(s.Photos[0], button: MouseButton.Right);
            await s.Menu("Add to album...");
            var list = await s.Find<ListBox>("Album.List");
            s.Window.KeyTextInput("Winter");
            s.Press(Key.Tab);
            Assert.True(list.IsKeyboardFocusWithin);
            Assert.Null(list.SelectedItem); // the keyboard alone chooses nothing
            await s.Enabled("Dialog.Action");
            return list;
        }
        async Task Unchanged()
        {
            await Task.Delay(100);
            Assert.NotNull(s.Now("Dialog"));
            Assert.Null(s.Now("Toast"));
            Assert.Equal((500u, 500u), (await Count(s, "Album 1"), await Count(s, "Album 10")));
        }
        var list = await Open();
        s.Down(Key.Enter); // chooses, and the name goes away
        s.Down(Key.Enter); // the same press, held down
        s.Up(Key.Enter);
        await Unchanged();
        Assert.Equal("Album 1", (list.SelectedItem as Library.Tile)?.Name);
        Assert.Equal("", (await s.Find<TextBox>("Album.Name")).Text);
        // Ctrl and an arrow moves the keyboard only. Then Enter means another album than the chosen one.
        s.Press(Key.Down, RawInputModifiers.Control);
        s.Press(Key.Enter);
        await Unchanged();
        s.Press(Key.Escape);
        await s.Gone("Dialog");

        list = await Open();
        s.Press(Key.Space);
        await Unchanged();
        Assert.Equal("Album 1", (list.SelectedItem as Library.Tile)?.Name);
        s.Press(Key.Down);
        Assert.Equal("Album 10", (list.SelectedItem as Library.Tile)?.Name);
        s.Press(Key.Up);
        await Unchanged();
        // Two clicks choose and add nothing.
        var at = s.Middle(s.Every<ListBoxItem>().First(i => AutomationProperties.GetName(i)?.StartsWith("Album 10,", StringComparison.Ordinal) == true));
        s.Click(at);
        s.Click(at);
        await Unchanged();
        Assert.Equal("Album 10", (list.SelectedItem as Library.Tile)?.Name);
        s.Press(Key.Enter); // it was chosen before
        await s.Text("1 item added to \"Album 10\"");
        Assert.Equal((500u, 501u), (await Count(s, "Album 1"), await Count(s, "Album 10")));
        Assert.Equal(12, (await s.Services.Client.Remote(c => c.FetchAlbums(0, 500))).Length); // no "Winter"

        await Open();
        s.Press(Key.Tab, RawInputModifiers.Shift); // back in the name box, Enter means the name
        s.Press(Key.Enter);
        await s.Text("Album \"Winter\" created with 1 item");
    });

    [Fact]
    public Task Letters_reach_the_name_box_and_Cancel_changes_nothing() => Screen.Run(async s =>
    {
        s.Click(s.Photos[0], button: MouseButton.Right);
        await s.Menu("Add to album...");
        await s.Until(() => s.Focused == s.Now("Album.Name"), "the name box has the keyboard");
        // The window system writes the letter only when nobody took the key.
        bool? taken = null;
        s.Window.AddHandler(InputElement.KeyDownEvent, (_, e) => { if (e.Key == Key.W) taken = e.Handled; }, RoutingStrategies.Bubble, handledEventsToo: true);
        s.Press(Key.W);
        Assert.False(taken);
        s.Window.KeyTextInput("Winter");
        for (var i = 0; i < 8; i++) { s.Press(Key.Tab); Assert.True(s.Now("Dialog")!.IsKeyboardFocusWithin, $"Tab {i} left the dialog: {s.Focused}"); }
        s.Press(Key.Escape);
        await s.Gone("Dialog");
        await s.Text("1 of 20,000 items selected");
        Assert.Equal(12, (await s.Services.Client.Remote(c => c.FetchAlbums(0, 500))).Length);
        Assert.Null(s.Now("Toast"));
        Assert.IsType<PhotoGrid>(s.Focused);
    });

    [Fact]
    public Task A_favorite_comes_and_goes() => Screen.Run(async s =>
    {
        var (first, name) = (s.Photos[1], s.Photos[1].Asset!.filename); // the first one is a favorite already
        s.Click(first);
        Assert.DoesNotContain("Remove from Favorites", await OfferedByRightClick(s, 1));
        await s.Click("More");
        await s.Menu("Add to Favorites");
        await s.Text("1 item added to Favorites");
        await s.Click("Nav.Favorites");
        await s.Until(() => s.Photos.Length > 2, "favorites");
        Assert.Equal(name, Names(s)[1]);
        s.Click(s.Photos[1]);
        Assert.DoesNotContain("Add to Favorites", await OfferedByRightClick(s, 1));
        await s.Click("More");
        await s.Menu("Remove from Favorites");
        await s.Text("1 item removed from Favorites");
        await s.Until(() => s.Photos.Length > 2 && !Names(s).Contains(name), "without it");
        Assert.Equal(0, s.Every<PhotoGrid>().Single().Selection.Count);
        await s.Click("Nav.Library");
        await s.Text("20,000 items");
        await s.Until(() => s.Photos.Length > 2, "photos");
        Assert.Equal(name, Names(s)[1]);
    });

    [Fact]
    public Task Smart_and_shared_albums_do_not_let_photos_be_removed() => Screen.Run(async s =>
    {
        foreach (var (album, can) in new[] { ("Album 2", false), ("Album 3", false), ("Album 1", true) })
        {
            await OpenAlbum(s, album);
            var offered = await OfferedByRightClick(s);
            Assert.Contains("Add to album...", offered);
            Assert.Equal(can, offered.Contains("Remove from album"));
            await s.Click("More");
            Assert.Equal(can, (await Offered(s)).Contains("Remove from album"));
        }
    });

    [Fact]
    public Task Shared_photos_offer_neither_albums_nor_favorites() => Screen.Run(async s =>
    {
        await s.Click("Nav.Shared");
        await s.Text("500 items");
        await s.Until(() => s.Photos.Length > 0, "photos");
        s.Click(s.Photos[0]);
        Assert.Equal(["Open", "Save a copy", "Delete"], await OfferedByRightClick(s));
        await s.Find("SaveCopy");
        Assert.Null(s.Now("More"));
        s.Press(Key.Enter);
        await s.Find("Viewer.Close");
        Assert.Null(s.Now("Viewer.More"));
        s.Click(s.Middle(await s.Find("Viewer.Name")), button: MouseButton.Right);
        Assert.Equal(["Back", "Show info", "Save a copy", "Open in default app", "Delete"], await Offered(s));
        s.Press(Key.Escape);
        await s.Gone("Viewer");
        await s.Click("Nav.Library"); // and the button comes back
        await s.Until(() => s.Photos.Length > 0, "photos");
        s.Click(s.Photos[0]);
        await s.Find("More");
    });

    [Fact]
    public Task The_viewer_adds_the_photo_on_screen_and_stays_open() => Screen.Run(async s =>
    {
        var name = Names(s)[1];
        s.Click(s.Photos[0]);
        s.Press(Key.Enter);
        await s.Find("Viewer.Close");
        s.Press(Key.Right);
        await s.Until(() => (s.Now("Viewer.Name") as TextBlock)?.Text == name, name);
        await s.Click("Viewer.More");
        s.Shot("viewer-more");
        await s.Menu("Add to Favorites");
        await s.Text("1 item added to Favorites");
        await s.Until(() => s.Now("Viewer")!.IsKeyboardFocusWithin, "the keys work in the viewer");
        await s.Click("Viewer.More");
        await s.Menu("Add to album...");
        await s.Until(() => s.Focused == s.Now("Album.Name"), "the name box has the keyboard");
        s.Window.KeyTextInput("Right");
        s.Press(Key.Right); // moves in the text, not to the next photo
        s.Press(Key.Enter);
        await s.Text("Album \"Right\" created with 1 item");
        Assert.Equal(name, (await s.Find<TextBlock>("Viewer.Name")).Text);
        s.Press(Key.Left); // the keys go on
        await s.Until(() => (s.Now("Viewer.Name") as TextBlock)?.Text != name, "the photo before");
        s.Press(Key.Escape);
        await s.Gone("Viewer");
        await OpenAlbum(s, "Right");
        Assert.Equal([name], Names(s));
        await s.Click("Nav.Favorites");
        await s.Until(() => s.Photos.Length > 2, "favorites");
        Assert.Equal(name, Names(s)[1]);
        s.Click(s.Photos[1]);
        s.Press(Key.Enter);
        await s.Click("Viewer.More");
        Assert.Equal(["Add to album..."], await Offered(s));
    });

    [Fact]
    public Task Everything_fits_in_the_smallest_window() => Screen.Run(async s =>
    {
        (s.Window.Width, s.Window.Height) = (s.Window.MinWidth, s.Window.MinHeight);
        await s.Until(() => s.Window.Bounds.Width == s.Window.MinWidth, "the small window");
        s.Frame();
        s.Click(s.Photos[0]);
        await s.Text("1 of 20,000 items selected");
        s.Frame();
        s.Shot("small-grid");
        void Fits(params string[] ids)
        {
            s.Frame();
            foreach (var id in ids)
            {
                var c = s.Now(id)!;
                Assert.True(c.TranslatePoint(new Point(c.Bounds.Width, 0), s.Window)!.Value.X <= s.Window.Bounds.Width, $"{id} is cut off");
            }
        }
        Fits("More", "SaveCopy", "Delete", "ClearSelection", "Filter", "Sync");
        Assert.True((await s.Find("Status")).Bounds.Width > 60, $"{s.Now("Status")!.Bounds.Width} left for the status");
        await s.Click("More");
        await s.Menu("Add to album...");
        await s.Find("Album.List");
        Fits("Dialog.Action", "Dialog.Close");
        s.Shot("small-dialog");
        Assert.True(s.Middle(await s.Find("Dialog.Action")).Y < s.Window.Bounds.Height - 30, "the buttons are in the window");
        s.Press(Key.Escape);
        await s.Gone("Dialog");
        s.Press(Key.Enter);
        await s.Find("Viewer.Close");
        Fits("Viewer.More", "Viewer.Info", "Viewer.Delete");
        s.Shot("small-viewer");
    });

    [Fact]
    public Task A_sign_out_closes_the_dialog_and_changes_nothing() => Screen.Run(async s =>
    {
        s.Click(s.Photos[0]);
        await s.Click("More");
        await s.Menu("Add to album...");
        await s.Find("Album.List");
        s.Window.KeyTextInput("Late");
        await s.Enabled("Dialog.Action");
        s.Services.SignIn.SessionLost();
        await s.Gone("Dialog");
        await s.Text("Sign in to your NAS");
        await Task.Delay(100);
        Assert.Null(s.Now("Toast"));
        Assert.Equal(12, (await s.Services.Client.Remote(c => c.FetchAlbums(0, 500))).Length);
        // The next user finds everything working.
        await s.Enter("Password", "secret");
        s.Press(Key.Enter);
        await s.Text("20,000 items");
        await s.Until(() => s.Photos.Length > 10 && !s.Services.Sync.IsRunning, "photos");
        s.Frame();
        s.Click(s.Photos[0]);
        await s.Click("More");
        await s.Menu("Add to album...");
        await s.Find("Dialog");
    });

    [Fact]
    public Task A_change_that_ends_after_the_sign_out_says_nothing()
    {
        var (gate, asked) = (new TaskCompletionSource(), false);
        return RunOn(call => { if (call != nameof(IPhotosCore.SetFavorite)) return Task.CompletedTask; asked = true; return gate.Task; }, async s =>
        {
            s.Click(s.Photos[1]);
            await s.Click("More");
            await s.Menu("Add to Favorites");
            await s.Until(() => asked, "the change is under way");
            s.Services.SignIn.SessionLost();
            await s.Text("Sign in to your NAS");
            gate.SetResult();
            await Task.Delay(200);
            Assert.Null(s.Now("Toast"));
        });
    }

    [Fact]
    public Task A_sync_that_ends_during_a_change_shows_its_photos_after_it()
    {
        var (gate, asked) = (new TaskCompletionSource(), false);
        return RunOn(call => { if (call != nameof(IPhotosCore.SetFavorite)) return Task.CompletedTask; asked = true; return gate.Task; }, async s =>
        {
            var grid = s.Every<PhotoGrid>().Single();
            s.Click(s.Photos[1]);
            await s.Click("More");
            await s.Menu("Add to Favorites");
            await s.Until(() => asked, "the change is under way");
            s.Press(Key.Escape);
            await s.Text("20,000 items");
            var generation = grid.SelectionGeneration;
            await s.Services.Sync.SyncAsync();
            Assert.Equal(generation, grid.SelectionGeneration); // not while photos are worked on
            gate.SetResult();
            await s.Until(() => grid.SelectionGeneration > generation, "loaded again");
        });
    }

    [Fact]
    public Task A_failure_is_told_and_the_photos_are_loaded_again()
    {
        var broken = true;
        return RunOn(call => broken && call is (nameof(IPhotosCore.FetchAlbums) or nameof(IPhotosCore.RemoveFromAlbum))
            ? Task.FromException(new CoreException.Network("The made up NAS is away.")) : Task.CompletedTask, async s =>
        {
            // The dialog says that the albums did not load, and a new album works all the same.
            s.Click(s.Photos[0]);
            await s.Click("More");
            await s.Menu("Add to album...");
            await s.Until(() => (s.Now("Album.Message") as TextBlock)?.Text is { Length: > 0 }, "a message");
            Assert.Null(s.Now("Album.List"));
            Assert.Null(s.Now("Album.Loading"));
            s.Shot("album-error");
            broken = false;
            await s.Click("Album.Retry");
            await s.Find("Album.List");
            await s.Gone("Album.Retry");
            s.Press(Key.Escape);
            await s.Gone("Dialog");

            await OpenAlbum(s, "Album 1");
            s.Click(s.Photos[0]);
            broken = true;
            var generation = s.Every<PhotoGrid>().Single().SelectionGeneration;
            await s.Click("More");
            await s.Menu("Remove from album");
            await s.Until(() => s.Every<NoticeBar>().Any(n => n is { Severity: Severity.Error }), "the error");
            // A part can be done: what is on screen must come from the NAS again.
            await s.Until(() => s.Every<PhotoGrid>().Single() is { Selection.Count: 0 } g && g.SelectionGeneration > generation, "loaded again");
        });
    }

    // The page with the albums

    [Fact]
    public Task A_new_album_is_empty_and_in_the_list() => Screen.Run(async s =>
    {
        await Albums(s);
        await s.Click("Album.New");
        await s.Text("New Album");
        Assert.Same(await s.Find("Album.Name"), s.Focused);
        Assert.Null(s.Now("Album.List"));
        await s.Enabled("Dialog.Action", false);
        s.Press(Key.Enter); // no name yet
        Assert.NotNull(s.Now("Dialog"));
        s.Press(Key.Escape);
        await s.Gone("Dialog");
        await s.Click("Album.New");
        s.Window.KeyTextInput("Trip");
        await s.Click("Dialog.Action");
        await s.Text("Album \"Trip\" created");
        await s.Until(() => Tile(s, "Trip") is not null, "the new album");
        Assert.Equal("Trip, 0 items", AutomationProperties.GetName(Tile(s, "Trip")!));
        Assert.Single(s.Every<Button>(), b => b.GetVisualDescendants().OfType<TextBlock>().Any(t => t.Text == "Album 1")); // not twice
        s.Shot("albums");
    });

    [Fact]
    public Task Deleting_an_album_asks_first_and_keeps_its_photos() => Screen.Run(async s =>
    {
        await OpenAlbum(s, "Album 1");
        var names = Names(s)[..3];
        await s.Click("Back");
        await s.Text("Album 12");
        s.Click(await Screen.Until(() => Tile(s, "Album 1"), () => "Album 1"), button: MouseButton.Right);
        await s.Menu("Delete album");
        await s.Text("Delete the album \"Album 1\"? Its photos stay in your library.");
        s.Shot("album-delete");
        Assert.Same(await s.Find("Dialog.Close"), s.Focused);
        s.Press(Key.Enter); // Cancel is the default
        await s.Gone("Dialog");
        Assert.Equal(500u, await Count(s, "Album 1"));
        Assert.NotNull(Tile(s, "Album 1"));

        // With the keyboard only
        Tile(s, "Album 1")!.Focus(NavigationMethod.Tab);
        s.Press(Key.Apps);
        await s.Menu("Delete album");
        await s.Find("Dialog");
        await s.Click("Dialog.Action");
        await s.Text("Album \"Album 1\" deleted. Its photos are still in your library.");
        await s.Until(() => Tile(s, "Album 1") is null && Tile(s, "Album 2") is not null, "the list without it");
        Assert.DoesNotContain(await s.Services.Client.Remote(c => c.FetchAlbums(0, 500)), a => a.name == "Album 1");
        await s.Until(() => s.Focused == Tile(s, "Album 2"), "the keyboard is on the next album");
        await s.Click("Nav.Library");
        await s.Text("20,000 items");
        await s.Until(() => s.Photos.Length > 2, "photos");
        Assert.Equal(names[0], Names(s)[0]); // the newest photo was in the album
        await s.Enter("Search", names[1]);
        await s.Until(() => Names(s).Contains(names[1]), "another one of the album");
    });

    [Fact]
    public Task Only_own_albums_can_be_deleted_and_made() => Screen.Run(async s =>
    {
        await Albums(s);
        foreach (var name in new[] { "Album 2", "Album 3" }) // one smart, one shared
        {
            s.Click(Tile(s, name)!, button: MouseButton.Right);
            Tile(s, name)!.Focus(NavigationMethod.Tab);
            s.Press(Key.Apps);
            await Task.Delay(150);
            s.Frame();
            Assert.Empty(s.Every<MenuItem>());
        }
        s.Click(Tile(s, "Album 4")!, button: MouseButton.Right);
        Assert.Equal(["Open", "Delete album"], await Offered(s));
        await s.Click("Nav.People");
        await s.Text("Person 1");
        Assert.Null(s.Now("Album.New"));
        s.Click(Tile(s, "Person 1")!, button: MouseButton.Right);
        await Task.Delay(150);
        Assert.Empty(s.Every<MenuItem>());
    });

    [Fact]
    public Task A_sign_out_closes_the_question_about_an_album_and_keeps_it() => Screen.Run(async s =>
    {
        await Albums(s);
        s.Click(Tile(s, "Album 1")!, button: MouseButton.Right);
        await s.Menu("Delete album");
        await s.Find("Dialog");
        s.Services.SignIn.SessionLost();
        await s.Gone("Dialog");
        await s.Text("Sign in to your NAS");
        await Task.Delay(100);
        Assert.Null(s.Now("Toast"));
        Assert.Equal(500u, await Count(s, "Album 1"));
    });

    [Fact]
    public Task An_error_takes_the_place_of_the_albums_until_they_load_again()
    {
        var broken = false;
        return RunOn(call => broken ? Task.FromException(new CoreException.Network("The made up NAS is away.")) : Task.CompletedTask, async s =>
        {
            await Albums(s);
            s.Click(Tile(s, "Album 1")!, button: MouseButton.Right);
            await s.Menu("Delete album");
            await s.Find("Dialog");
            broken = true;
            await s.Click("Dialog.Action");
            await s.Until(() => s.Every<NoticeBar>().Any(n => n is { Severity: Severity.Error }), "the error");
            await s.Find("Tiles.Retry");
            Assert.Null(Tile(s, "Album 1"));
            broken = false;
            await s.Click("Tiles.Retry");
            await s.Until(() => Tile(s, "Album 1") is not null, "the albums");
            await s.Gone("Tiles.Retry");
        });
    }
}
