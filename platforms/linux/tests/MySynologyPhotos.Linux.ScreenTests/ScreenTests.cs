using Avalonia;
using Avalonia.Automation;
using Avalonia.Automation.Peers;
using Avalonia.Automation.Provider;
using Avalonia.Controls;
using Avalonia.Headless;
using Avalonia.Input;
using Avalonia.Interactivity;
using Avalonia.Media.Imaging;
using Avalonia.VisualTree;
using MySynologyPhotos.Desktop;

namespace MySynologyPhotos.ScreenTests;

public class SignInScreen
{
    [Fact]
    public Task Asks_for_the_certificate_and_the_code_and_keeps_what_was_typed() => Screen.Run(async s =>
    {
        await s.Enter("Host", "http://demo-nas");
        await s.Enter("Username", "demo");
        await s.Enter("Password", "secret");
        s.Press(Key.Enter);
        await s.Text("Use an https:// address*");
        await s.Enter("Host", "https://demo-nas");
        await s.Click("SignIn");
        await s.Text("10:11:12:*");
        s.Shot("certificate");
        await s.Click("ApproveCertificate");
        await s.Text("Enter your two-factor code*");
        await s.Until(() => (s.Focused as TextBox) == s.Now("Otp"), "the code has the keyboard");
        s.Window.KeyTextInput("999999");
        s.Press(Key.Enter);
        await s.Text("That code was not accepted*");
        Assert.Equal("secret", (await s.Find<TextBox>("Password")).Text);
        await s.Enter("Otp", "123456");
        s.Press(Key.Enter);
        await s.Text("20,000 items");
        Assert.Equal("", s.Services.SignIn.Password);
    }, signIn: false);

    [Fact]
    public Task Without_an_answer_from_the_nas_the_session_stays_and_can_be_tried_again() => Screen.Run(async s =>
    {
        await s.Text("*The made up NAS is away.*");
        s.Click(s.Every<Button>().Single(b => b.Content as string == "Try again"));
        await s.Text("20,000 items");
    }, away: true);

    [Fact]
    public Task Sign_out_leaves_nothing_of_the_account_on_screen() => Screen.Run(async s =>
    {
        await s.Click("Nav.Settings");
        await s.Text("demo on https://demo-nas");
        await s.Text("*Author: Sahil Agnihotri*");
        s.Shot("settings");
        await s.Click("SignOut");
        await s.Text("Sign in to your NAS");
        Assert.Null(s.Now("Nav.Library"));
        Assert.Empty(s.Photos);
        Assert.Equal("", (await s.Find<TextBox>("Password")).Text);
    });
}

public class LibraryScreen
{
    [Fact]
    public Task Selects_with_the_mouse_and_the_keyboard() => Screen.Run(async s =>
    {
        s.Click(s.Photos[0]);
        await s.Text("1 of 20,000 items selected");
        s.Click(s.Photos[3], RawInputModifiers.Shift);
        await s.Text("4 of 20,000 items selected");
        s.Click(s.Photos[1], RawInputModifiers.Control);
        await s.Text("3 of 20,000 items selected");
        s.Click(s.Photos[0]); // one of several: only this one when the button comes up
        await s.Text("1 of 20,000 items selected");
        s.Press(Key.Right);
        s.Press(Key.Right, RawInputModifiers.Shift);
        await s.Text("2 of 20,000 items selected");
        s.Press(Key.A, RawInputModifiers.Control);
        await s.Text("20,000 of 20,000 items selected");
        s.Press(Key.Escape);
        await s.Text("20,000 items");
        s.Press(Key.End);
        await s.Until(() => s.Photos.Any(p => p.Index == 19_999), "the last photo");
        s.Shot("end");
        s.Press(Key.Home);
        await s.Until(() => s.Photos.Any(p => p.Index == 0), "the first photo");
    });

    [Fact]
    public Task A_rectangle_with_the_mouse_selects_what_it_touches() => Screen.Run(async s =>
    {
        var day = s.Every<TextBlock>().Single(t => t.Text == "24 December 2026");
        s.Drag(s.Middle(day), s.Middle(s.Photos[4]));
        await s.Text("3 of 20,000 items selected");
        s.Click(s.Middle(s.Photos[0]) + new Vector(0, -90)); // an empty place
        await s.Text("20,000 items");
    });

    [Fact]
    public Task Only_the_cells_near_the_window_exist_and_the_place_stays_when_the_size_changes() => Screen.Run(async s =>
    {
        for (var i = 0; i < 40; i++) s.Window.MouseWheel(new Point(700, 500), new Vector(0, -3));
        await s.Until(() => s.Photos.Length > 0 && s.Photos[0].Index > 30, "scrolled down");
        Assert.True(s.Photos.Length < 150, $"{s.Photos.Length} cells");
        PhotoCell Top() => s.Photos.First(p => s.Middle(p).Y > 170);
        var (before, size) = (Top().Index, Top().Width);
        s.Window.MouseWheel(new Point(700, 500), new Vector(0, 1), RawInputModifiers.Control);
        await s.Until(() => s.Photos[0].Width > size, "larger");
        Assert.InRange(Top().Index, before - 12, before + 12);
        s.Window.Width = 900;
        await s.Until(() => s.Window.Bounds.Width == 900 && s.Photos.All(p => s.Middle(p).X < 900), "in the smaller window");
        Assert.InRange(Top().Index, before - 14, before + 14);
        Assert.InRange(s.Photos[0].Width, s.Services.Settings.ThumbnailSize - 25, s.Services.Settings.ThumbnailSize + 25);
    });

    [Fact]
    public Task The_bar_with_the_years_scrolls_to_an_old_year() => Screen.Run(async s =>
    {
        var bar = s.Every<YearBar>().Single();
        var at = s.Middle(bar);
        s.Window.MouseMove(at);
        s.Shot("years");
        s.Click(at);
        await s.Until(() => s.Photos.Length > 0 && s.Photos[0].Index is > 5_000 and < 15_000, "the middle of the library");
    });

    [Fact]
    public Task Delete_asks_first_and_Undo_brings_the_photos_back() => Screen.Run(async s =>
    {
        var first = s.Photos[0].Asset!.filename;
        s.Click(s.Photos[0]);
        s.Click(s.Photos[1], RawInputModifiers.Control);
        await s.Click("Delete");
        await s.Text("Delete 2 items?*");
        s.Shot("delete");
        Assert.Same(await s.Find("Dialog.Close"), s.Focused); // Enter must not delete
        Assert.False((await s.Find("Nav.Library")).IsEffectivelyEnabled);
        s.Press(Key.Escape);
        await s.Gone("Dialog");
        await s.Text("2 of 20,000 items selected");
        Assert.IsType<PhotoGrid>(s.Focused);

        s.Press(Key.Delete);
        await s.Text("Delete 2 items?*");
        s.Press(Key.Enter);
        await s.Text("2 of 20,000 items selected");

        s.Press(Key.Delete);
        await s.Click("Dialog.Action");
        await s.Text("19,998 items");
        await s.Until(() => s.Photos.Length > 0 && s.Photos[0].Asset!.filename != first, "without the deleted photos");
        await s.Text("2 items deleted");
        s.Press(Key.Z, RawInputModifiers.Control);
        await s.Text("20,000 items");
        await s.Text("Restored.*");
        await s.Until(() => s.Photos.Length > 0 && s.Photos[0].Asset!.filename == first, "the photo is back");
    });

    [Fact]
    public Task A_right_click_opens_the_menu_for_that_photo() => Screen.Run(async s =>
    {
        s.Click(s.Photos[0]);
        var second = s.Photos[1].Asset!.filename;
        s.Click(s.Photos[1], button: MouseButton.Right);
        await s.Text("1 of 20,000 items selected");
        s.Shot("menu");
        await s.Menu("Open");
        await s.Find("Viewer.Close");
        Assert.Equal(second, (await s.Find<TextBlock>("Viewer.Name")).Text);
        s.Press(Key.Escape);
        await s.Gone("Viewer");
        Assert.IsType<PhotoGrid>(s.Focused);
        s.Press(Key.Apps);
        await s.Menu("Delete");
        await s.Text($"Delete \"{second}\"?*");
    });

    /// <summary>Whichever of the two keys goes up first: only the pressing counts.</summary>
    [Fact]
    public Task Shift_and_F10_open_the_menu() => Screen.Run(async s =>
    {
        s.Click(s.Photos[1]);
        s.Down(Key.F10, RawInputModifiers.Shift);
        await s.Menu("Open");
        await s.Find("Viewer.Close");
        s.Up(Key.F10);
        s.Down(Key.F10, RawInputModifiers.Shift);
        await s.Menu("Show info");
        await s.Until(() => (s.Now("Viewer.Info") as Avalonia.Controls.Primitives.ToggleButton)?.IsChecked == true, "the info");
        s.Press(Key.Apps);
        await s.Menu("Hide info");
    });

    [Fact]
    public Task Search_follows_the_typing_and_an_empty_box_brings_the_filtered_view_back() => Screen.Run(async s =>
    {
        await s.Click("Filter");
        (await s.Find<ComboBox>("Filter.Kind")).SelectedIndex = 2;
        await s.Text("Library, filtered: Videos");
        s.Shot("filter");
        s.Press(Key.Escape);
        await s.Gone("Filter.Kind");
        await s.Enter("Search", "IMG_9990");
        await s.Text("Results for \"IMG_9990\"");
        await s.Text("3 items");
        await s.Click("Filter");
        await s.Text("*Cameras: Demo Camera*");
        s.Press(Key.Escape);
        await s.Gone("Filter.Facets");
        await s.Enter("Search", "no such photo");
        await s.Text("No photos found for \"no such photo\".");
        await s.Enter("Search", "");
        await s.Text("Library, filtered: Videos");
        Assert.All(s.Photos, p => Assert.Equal(MediaKind.Video, p.Asset!.mediaKind));
        await s.Click("Nav.Albums");
        await s.Text("Album 1");
        await s.Enter("Search", "IMG_9990");
        await s.Text("3 items");
        await s.Enter("Search", "");
        await s.Text("Album 1");
    });

    [Fact]
    public Task A_person_and_a_type_cannot_be_combined() => Screen.Run(async s =>
    {
        await s.Click("Filter");
        var (kind, person) = (await s.Find<ComboBox>("Filter.Kind"), await s.Find<ComboBox>("Filter.Person"));
        await s.Until(() => person.ItemCount > 0, "people");
        kind.SelectedIndex = 1;
        await s.Text("Library, filtered: Photos");
        person.SelectedIndex = 0;
        await s.Until(() => kind is { SelectedIndex: 0, IsEnabled: false }, "the type is off");
        await s.Text("* items");
        await s.Click("Filter.Clear");
        await s.Until(() => kind.IsEnabled && person.SelectedItem is null, "cleared");
        await s.Text("20,000 items");
    });

    [Fact]
    public Task Screen_readers_open_and_select_a_photo_but_not_behind_the_viewer() => Screen.Run(async s =>
    {
        var cell = s.Photos[0];
        var peer = ControlAutomationPeer.CreatePeerForElement(cell);
        Assert.StartsWith("Photo IMG_9999.JPG, 30 December 2026", peer.GetName());
        peer.GetProvider<ISelectionItemProvider>()!.Select();
        await s.Text("1 of 20,000 items selected");
        Assert.EndsWith("selected", peer.GetName());
        peer.GetProvider<IInvokeProvider>()!.Invoke();
        await s.Find("Viewer.Close");
        Assert.Throws<ElementNotEnabledException>(() => peer.GetProvider<IInvokeProvider>()!.Invoke());
    });

    [Fact]
    public Task The_window_goes_dark_and_the_names_of_the_navigation_hide() => Screen.Run(async s =>
    {
        await s.Click("Nav.Settings");
        (await s.Find<ComboBox>("Theme")).SelectedIndex = 2;
        await s.Click("Nav.Library");
        await s.Until(() => s.Photos.Length > 0, "photos");
        Assert.Equal(Avalonia.Styling.ThemeVariant.Dark, s.Window.ActualThemeVariant);
        var width = (await s.Find("Nav")).Bounds.Width;
        s.Click(s.Photos[0]);
        s.Press(Key.B, RawInputModifiers.Control);
        await s.Until(() => s.Now("Nav")!.Bounds.Width < width / 2, "narrow navigation");
        s.Shot("dark");
        Assert.Equal("Dark", s.Services.Settings.Theme);
    });
}

public class OtherScreens
{
    [Fact]
    public Task Albums_open_and_go_back() => Screen.Run(async s =>
    {
        void Tile(string name) => s.Click(s.Every<Button>().First(b => b.GetVisualDescendants().OfType<TextBlock>().Any(t => t.Text == name)));
        foreach (var (page, tile) in new[] { ("Albums", "Album 1"), ("People", "Person 1"), ("Places", "Oslo"), ("Tags", "*"), ("Subjects", "*") })
        {
            await s.Click($"Nav.{page}");
            await s.Until(() => (s.Now("Title") as TextBlock)?.Text == page, page);
            await s.Text(tile);
        }
        await s.Click("Nav.Albums");
        await s.Text("Album 2");
        Tile("Album 2");
        await s.Text("* items");
        await s.Until(() => s.Photos.Length > 0, "photos of the album");
        await s.Click("Back");
        await s.Text("Album 3");
        Tile("Album 2");
        await s.Find("Back");
        await s.Click("Nav.Albums"); // the open item goes back to its start
        await s.Text("Album 3");
    });

    [Fact]
    public Task Shared_deletes_are_permanent_and_the_question_says_so() => Screen.Run(async s =>
    {
        await s.Click("Nav.Shared");
        await s.Text("500 items");
        await s.Until(() => s.Photos.Length > 0, "photos");
        s.Click(s.Photos[0]);
        s.Press(Key.Delete);
        await s.Text("*this delete is permanent and cannot be undone*");
        await s.Click("Dialog.Close");
        await s.Click("Nav.Map");
        await s.Text("Map of Shared");
    });

    [Fact]
    public Task A_marker_on_the_map_opens_its_photos() => Screen.Run(async s =>
    {
        await s.Click("Nav.Map");
        await s.Text("*photos with a location");
        s.Shot("map");
        var map = await s.Find("Map");
        s.Click(map.TranslatePoint(new Point(60, 400), s.Window)!.Value); // the sea: nothing opens
        s.Press(Key.Add);
        s.Press(Key.N);
        s.Press(Key.Enter);
        await s.Text("*photos on the map");
        await s.Until(() => s.Photos.Length > 0, "photos");
        Assert.IsType<PhotoGrid>(s.Focused);
        s.Click(s.Photos[0]);
        s.Press(Key.Delete);
        await s.Click("Dialog.Action");
        await s.Text("1 item deleted");
        await s.Click("Back");
        await s.Text("Map");
    });

    [Fact]
    public Task Recently_deleted_restores_and_deletes_for_good_only_after_the_question() => Screen.Run(async s =>
    {
        await s.Click("Nav.Trash");
        await s.Text("3,000 items in your Synology recycle bin");
        var list = await s.Find<ListBox>("Trash.Items");
        await s.Until(() => s.Every<ListBoxItem>().Count(i => i.DataContext is RecycleItem) > 5, "items");
        Assert.True(s.Every<ListBoxItem>().Count() < 100, "only the ones near the window exist");
        // After the list loaded again, an item has no view until the next layout.
        Task<ListBoxItem> Item(int i) => Screen.Until(() => list.ContainerFromIndex(i) is ListBoxItem { IsEffectivelyVisible: true } item && item.DataContext == list.Items[i] ? item : null, () => $"item {i}");
        await s.Enabled("Trash.Delete", false);
        s.Click(await Item(0));
        s.Click(await Item(1), RawInputModifiers.Control);
        await s.Text("2 of 3,000 selected");
        s.Shot("trash");
        await s.Click("Trash.Restore");
        await s.Text("2,998 items in your Synology recycle bin");
        s.Click(await Item(0));
        await s.Click("Trash.Delete");
        await s.Find("Dialog");
        Assert.Same(await s.Find("Dialog.Close"), s.Focused);
        s.Press(Key.Enter);
        await s.Gone("Dialog");
        await s.Text("1 of 2,998 selected");
        await s.Click("Trash.Delete");
        await s.Click("Dialog.Action");
        await s.Text("2,997 items in your Synology recycle bin");
        s.Click(await Item(0));
        s.Press(Key.End);
        await s.Until(() => list.SelectedIndex == 2_996 && list.ContainerFromIndex(2_996) is { } last && s.Window.Bounds.Contains(s.Middle(last)), "the last one");
        s.Press(Key.Up);
        Assert.True(list.SelectedIndex is > 2_980 and < 2_996, $"{list.SelectedIndex}");
        s.Click(await Item(list.SelectedIndex), button: MouseButton.Right);
        await s.Menu("Restore");
        await s.Text("2,996 items in your Synology recycle bin");
    }, fullBin: true);

    [Fact]
    public Task Settings_clears_the_kept_originals() => Screen.Run(async s =>
    {
        s.Click(s.Photos[0]);
        s.Press(Key.Enter);
        await s.Find("Viewer.Close");
        await s.Until(() => s.Services.Originals.Usage().Files > 0, "an original is kept");
        await s.Until(() => ((PhotoView)s.Now("Viewer.Picture")!).PictureSize.Width == 4032, "the original is shown");
        s.Press(Key.Escape);
        await s.Click("Nav.Settings");
        await s.Text("Now * in 1 file.");
        await s.Click("Cache.Clear");
        await s.Text("No originals are kept on this PC right now.");
    });

    [Fact]
    public Task A_number_in_Settings_counts_when_it_is_complete() => Screen.Run(async s =>
    {
        await s.Click("Nav.Settings");
        var before = s.Services.Settings.OriginalsLimitMegabytes;
        await s.Enter("Cache.Limit", "5000");
        Assert.Equal(before, s.Services.Settings.OriginalsLimitMegabytes); // not 100 on the way
        s.Press(Key.Enter);
        Assert.Equal(5000, s.Services.Settings.OriginalsLimitMegabytes);
        await s.Enter("Cache.Limit", "");
        await s.Click("Memory.Limit");
        Assert.Equal(5000, (await s.Find<NumericUpDown>("Cache.Limit")).Value); // the last one, not the first one
        await s.Enter("Memory.Limit", "300");
        await s.Click("Nav.Library"); // leaving the page keeps it too
        await s.Until(() => s.Photos.Length > 0, "photos");
        Assert.Equal((5000, 300), (s.Services.Settings.OriginalsLimitMegabytes, s.Services.Settings.ThumbnailMemoryMegabytes));
    });

    [Fact]
    public Task Only_a_click_on_the_item_itself_leaves_the_open_album() => Screen.Run(async s =>
    {
        await s.Click("Nav.Albums");
        await s.Text("Album 1");
        s.Click(s.Every<Button>().First(b => b.GetVisualDescendants().OfType<TextBlock>().Any(t => t.Text == "Album 1")));
        await s.Find("Back");
        s.Frame();
        var nav = await s.Find("Nav");
        s.Click(nav.TranslatePoint(new Point(nav.Bounds.Width / 2, nav.Bounds.Height - 20), s.Window)!.Value);
        s.Click(s.Middle(s.Every<TextBlock>().First(t => t.Text == "Collections")));
        s.Frame();
        Assert.NotNull(s.Now("Back"));
        await s.Click("Nav.Albums");
        await s.Gone("Back");
    });
}

public class ViewerScreen
{
    private static async Task Open(Screen s, int index = 0)
    {
        s.Click(s.Photos[index]);
        s.Press(Key.Enter);
        await s.Find("Viewer.Close");
    }

    [Fact]
    public Task The_keys_go_through_the_photos_and_close() => Screen.Run(async s =>
    {
        var names = s.Photos.Take(3).Select(p => p.Asset!.filename).ToArray();
        await Open(s);
        await s.Enabled("Nav.Library", false);
        Task Shows(string name) => s.Until(() => (s.Now("Viewer.Name") as TextBlock)?.Text == name, name);
        await Shows(names[0]);
        await s.Enabled("Viewer.Previous", false);
        s.Press(Key.Left); // nothing before the first
        s.Press(Key.Right);
        await Shows(names[1]);
        await s.Click("Viewer.Next");
        await Shows(names[2]);
        s.Press(Key.Left); // the keys go on after a click
        await Shows(names[1]);
        await s.Until(() => s.Focused is not null, "someone has the keyboard");
        s.Press(Key.Left);
        await Shows(names[0]);
        s.Press(Key.Right); // the button for the previous photo is off now
        await Shows(names[1]);
        s.Press(Key.I);
        await s.Text("Demo Camera");
        s.Shot("viewer");
        s.Click(await s.Find("Viewer.Picture"));
        s.Press(Key.Space);
        await s.Gone("Viewer");
        Assert.IsType<PhotoGrid>(s.Focused);
        await s.Enabled("Nav.Library");
    });

    /// <summary>The list arrives in pages of 200. The step to the next page has to wait for it, and the user can close the viewer meanwhile.</summary>
    [Fact]
    public Task Closing_while_the_next_page_loads_loads_no_photo_behind_the_closed_viewer()
    {
        SlowCore core = null!;
        return Screen.Run(async s =>
        {
            var grid = s.Every<PhotoGrid>().Single();
            string? Name() => (s.Now("Viewer.Name") as TextBlock)?.Text;
            // Opens the last photo of a page and asks for the next one, which is not here yet.
            async Task StepOver(int next)
            {
                grid.Selection.Only(next - 1);
                grid.BringIntoView(next - 1);
                s.Frame();
                grid.Focus();
                await s.Until(() => s.Photos.Any(p => p.Index == next - 1), $"photo {next - 1}");
                s.Press(Key.Enter);
                await s.Find("Viewer.Close");
                await s.Until(() => core.Waiting.ContainsKey((uint)next), "the next page is asked for");
                var before = Name();
                s.Press(Key.Right);
                await Task.Delay(100);
                Assert.Equal(before, Name());
            }
            Task Arrives(int index) => s.Until(() => s.Photos.Any(p => p.Index == index), $"photo {index}");
            // The made up library counts its unit ids from 100,001.
            bool IsLoaded(int index) => core.Loaded.Contains(index + 100_001);

            // An open viewer goes on when the page is there.
            await StepOver(200);
            core.Release(200);
            await s.Until(() => IsLoaded(200), "the next photo");
            Assert.Equal("IMG_9799.JPG", Name());
            s.Press(Key.Escape);
            await s.Gone("Viewer");

            // A closed one does not: it would download the photo, and play it if it is a video.
            await StepOver(400);
            s.Press(Key.Escape);
            await s.Gone("Viewer");
            core.Release(400);
            await Arrives(400);
            await Task.Delay(800); // the viewer asks for the preview at once and for the original after 250 ms
            Assert.False(IsLoaded(400));
            Assert.Null(s.Now("Viewer.Close"));
        }, slow: c => { core = c; c.Hold(200); c.Hold(400); });
    }

    [Fact]
    public Task Space_and_Enter_that_are_still_held_do_not_close_or_open_again() => Screen.Run(async s =>
    {
        s.Click(s.Photos[0]);
        s.Down(Key.Space);
        await s.Find("Viewer.Close");
        for (var i = 0; i < 5; i++) { s.Down(Key.Space); await Task.Delay(20); }
        Assert.NotNull(s.Now("Viewer.Close"));
        s.Up(Key.Space);
        s.Down(Key.Space);
        await s.Gone("Viewer");
        s.Down(Key.Space);
        await Task.Delay(100);
        Assert.Null(s.Now("Viewer.Close"));
        s.Up(Key.Space);
    });

    [Fact]
    public Task Zooms_with_the_keys_the_wheel_the_slider_and_a_double_click() => Screen.Run(async s =>
    {
        await Open(s);
        var (view, slider) = (await s.Find<PhotoView>("Viewer.Picture"), await s.Find<Slider>("Viewer.Zoom"));
        await s.Until(() => view.PictureSize.Width == 4032, "the original");
        s.Press(Key.Add);
        Assert.Equal(1.25, view.Zoom, 3);
        Assert.Equal(1.25, slider.Value, 3);
        s.Window.MouseWheel(s.Middle(view), new Vector(0, 1), RawInputModifiers.Control);
        Assert.Equal(1.5625, view.Zoom, 3);
        slider.Value = 4;
        Assert.Equal(4, view.Zoom, 3);
        using var before = s.Window.CaptureRenderedFrame();
        s.Drag(s.Middle(view), s.Middle(view) + new Vector(-300, 100));
        using var after = s.Window.CaptureRenderedFrame();
        Assert.False(Same(before!, after!), "the drag moved the picture");
        s.Press(Key.Right); // also while enlarged
        await s.Until(() => view.Zoom == 1, "the next photo starts whole");
        s.Click(view);
        s.Click(view);
        await s.Until(() => view.Zoom == 3, "a double click enlarges");
        for (var i = 0; i < 20; i++) s.Press(Key.Add);
        Assert.Equal(8, view.Zoom);
    });

    private static bool Same(Avalonia.Media.Imaging.Bitmap a, Avalonia.Media.Imaging.Bitmap b)
    {
        using MemoryStream x = new(), y = new();
        a.Save(x, new Avalonia.Media.Imaging.PngBitmapEncoderOptions());
        b.Save(y, new Avalonia.Media.Imaging.PngBitmapEncoderOptions());
        return x.ToArray().AsSpan().SequenceEqual(y.ToArray());
    }

    [Fact]
    public Task Delete_takes_the_photo_on_screen_after_the_question() => Screen.Run(async s =>
    {
        await Open(s);
        s.Press(Key.Right);
        var second = s.Photos[1].Asset!.filename;
        await s.Until(() => (s.Now("Viewer.Name") as TextBlock)?.Text == second, second);
        s.Press(Key.Delete);
        await s.Text($"Delete \"{second}\"?*");
        s.Press(Key.Right); // the question stays about the same photo
        await s.Click("Dialog.Close");
        await s.Text(second);
        Assert.True(s.Now("Viewer")!.IsKeyboardFocusWithin);
        await s.Click("Viewer.Delete");
        await s.Click("Dialog.Action");
        await s.Gone("Viewer");
        await s.Text("19,999 items");
        await s.Until(() => s.Photos.Length > 3, "photos");
        Assert.DoesNotContain(second, s.Photos.Take(3).Select(p => p.Asset!.filename));
    });

    [Fact]
    public void Only_a_video_is_given_to_the_player()
    {
        var path = Path.GetTempFileName();
        string? Reader(byte[] start) { File.WriteAllBytes(path, [.. start, .. new byte[600]]); return VideoPlayer.Reader(path); }
        Assert.Equal("mp4", Reader([0, 0, 0, 20, .. "ftypqt  "u8]));
        Assert.Equal("mp4", Reader([0, 0, 0, 8, .. "wide"u8]));
        Assert.Equal("mkv", Reader([0x1A, 0x45, 0xDF, 0xA3]));
        Assert.Equal("avi", Reader([.. "RIFF"u8, 1, 2, 3, 4, .. "AVI "u8]));
        Assert.Equal("ts", Reader([0x47, .. new byte[187], 0x47, .. new byte[187], 0x47]));
        Assert.Equal("ts", Reader([0, 0, 0, 0, 0x47, .. new byte[191], 0x47, .. new byte[191], 0x47]));
        foreach (var list in new[] { "#EXTM3U\nhttp://10.0.0.1/", "[playlist]\nFile1=http://10.0.0.1/", "<?xml version=\"1.0\"?><MPD>", "http://10.0.0.1/", "RIFF1234WAVE", "GGGGGG" })
            Assert.Null(Reader(System.Text.Encoding.ASCII.GetBytes(list)));
        File.WriteAllText(path, "");
        Assert.Null(VideoPlayer.Reader(path));
        File.Delete(path);
        Assert.Null(VideoPlayer.Reader(path));
    }

    /// <summary>A playlist that looks like an MP4 at first must not make VLC open what it names.</summary>
    [Fact]
    public Task A_playlist_in_disguise_opens_nothing_in_the_network() => Screen.Run(async s =>
    {
        using var server = new System.Net.Sockets.TcpListener(System.Net.IPAddress.Loopback, 0);
        server.Start();
        var address = $"http://127.0.0.1:{((System.Net.IPEndPoint)server.LocalEndpoint).Port}/";
        // A list of a stream (DASH). The comment puts the mark of an MP4 where our own check looks.
        var path = Path.Combine(s.Services.Paths.Cache, "list.mov");
        await File.WriteAllTextAsync(path, $"""
            <!--ftyp--><MPD xmlns="urn:mpeg:dash:schema:mpd:2011" type="static" mediaPresentationDuration="PT9S" minBufferTime="PT1S" profiles="urn:mpeg:dash:profile:isoff-on-demand:2011">
            <Period><AdaptationSet mimeType="video/mp4"><Representation id="1" bandwidth="1000" codecs="avc1.42c00d" width="64" height="48"><BaseURL>{address}a.mp4</BaseURL></Representation></AdaptationSet></Period></MPD>
            """);
        Assert.Equal("mp4", VideoPlayer.Reader(path));
        var (player, failed) = (new VideoPlayer(), false);
        player.Failed += _ => failed = true;
        player.Play(path);
        await s.Until(() => failed || server.Pending(), "the player gave up");
        player.Stop();
        Assert.False(server.Pending());
    }, signIn: false);

    [Fact]
    public Task A_video_plays_pauses_and_seeks() => Screen.Run(async s =>
    {
        var video = s.Photos.First(p => p.Asset!.mediaKind == MediaKind.Video);
        await Open(s, video.Index);
        var player = await s.Find<VideoPlayer>("Viewer.Player");
        await s.Until(() => player.Frames > 3, "pictures of the video", 20);
        Assert.Equal(new PixelSize(160, 120), player.VideoSize);
        s.Shot("video");
        Assert.Null(s.Now("Viewer.Edit"));
        await s.Until(() => player.IsPlaying, "playing");
        s.Press(Key.Space);
        await s.Until(() => !player.IsPlaying, "paused");
        s.Press(Key.Space);
        await s.Until(() => player.IsPlaying, "playing again");
        (await s.Find<Slider>("Player.Position")).Value = .98;
        await s.Until(() => !player.IsPlaying, "the end");
        await s.Click("Player.Play");
        await s.Until(() => player.IsPlaying, "from the start");
        s.Press(Key.Escape);
        await s.Gone("Viewer");
    });

    [Fact]
    public Task A_video_that_cannot_be_played_shows_its_picture_also_when_the_grid_had_none() => Screen.Run(async s =>
    {
        s.Click(s.Photos.First(p => p.Asset!.mediaKind == MediaKind.Video));
        s.Services.Thumbnails.Clear();
        s.Press(Key.Enter);
        await s.Text("This video could not be played here.*");
        Assert.Null(s.Now("Viewer.Player"));
        var picture = await s.Find<PhotoView>("Viewer.Picture");
        await s.Until(() => picture.HasPicture, "the picture");
    }, slow: core => core.Original = "This is no video."u8.ToArray());

    /// <summary>
    /// Files of ffmpeg with red and green on top, blue and white below. Decoders add rows
    /// to 1080 and to 120, a phone that is held upright stores the picture lying on its side,
    /// and the points of a video can be wider than high.
    /// </summary>
    [Theory]
    [InlineData("rows.mov", 1920, 1080, "RGBW")]
    [InlineData("turned.mov", 1080, 1920, "BRWG")]
    [InlineData("wide.mov", 320, 120, "RGBW")] // stored as 160 x 120
    public Task A_video_has_its_visible_size_and_shape(string file, int width, int height, string colours) => Screen.Run(async s =>
    {
        await Open(s, s.Photos.First(p => p.Asset!.mediaKind == MediaKind.Video).Index);
        var player = await s.Find<VideoPlayer>("Viewer.Player");
        await s.Until(() => player.Frames > 3, "pictures of the video", 20);
        Assert.Equal(new PixelSize(width, height), player.VideoSize);
        s.Press(Key.Space);
        s.Frame();
        var image = player.GetVisualDescendants().OfType<Image>().First(i => i.Source is WriteableBitmap);
        Assert.Equal((double)width / height, image.Bounds.Width / image.Bounds.Height, 0.02);
        // Right at the edges and at the lines in the middle, so nothing is cut off, added or moved.
        var (l, r, t, b) = (width / 2 - 8, width / 2 + 8, height / 2 - 8, height / 2 + 8);
        foreach (var (x0, y0, x1, y1) in new[] { (1, 1, width - 2, height - 2), (l, t, r, b) })
            Assert.Equal(colours, string.Concat(new[] { (x0, y0), (x1, y0), (x0, y1), (x1, y1) }.Select(p => Colour((WriteableBitmap)image.Source!, p.Item1, p.Item2))));
    }, slow: core => core.Original = File.ReadAllBytes(Path.Combine(AppContext.BaseDirectory, "Files", file)));

    private static string Colour(WriteableBitmap bitmap, int x, int y)
    {
        using var pixels = bitmap.Lock();
        var p = new byte[4];
        System.Runtime.InteropServices.Marshal.Copy(pixels.Address + y * pixels.RowBytes + x * 4, p, 0, 4); // blue, green, red
        return (p[2] > 128, p[1] > 128, p[0] > 128) switch
        { (true, true, true) => "W", (true, false, false) => "R", (false, true, false) => "G", (false, false, true) => "B", _ => $"({p[2]},{p[1]},{p[0]})" };
    }
}

public class EditorScreen
{
    private static async Task Open(Screen s)
    {
        s.Click(s.Photos[0]);
        s.Press(Key.Enter);
        await s.Click("Viewer.Edit");
        await s.Find("Editor.Save");
    }

    [Fact]
    public Task Turns_crops_and_saves_a_new_photo() => Screen.Run(async s =>
    {
        await Open(s);
        await s.Enabled("Editor.Save", false);
        await s.Enabled("Viewer.Close", false);
        await s.Click("Editor.Right");
        await s.Enabled("Editor.Save");
        var corner = s.Every<Border>().Single(b => AutomationProperties.GetName(b) == "Upper left corner of the crop");
        s.Frame();
        var at = s.Middle(corner);
        s.Drag(at, at + new Vector(80, 60));
        Assert.True((s.Middle(corner) - at) is { X: > 60 and < 100, Y: > 40 and < 80 }, $"{at} {s.Middle(corner)}");
        corner.Focus(NavigationMethod.Tab);
        var x = s.Middle(corner).X;
        s.Press(Key.Right);
        await s.Until(() => s.Middle(corner).X > x + 1, "the arrow key moves the corner");
        s.Shot("editor");
        await s.Click("Editor.Save");
        await s.Text("Saved as a new photo in the Edited folder.*");
        await s.Gone("Editor");
        s.Press(Key.Escape);
        await s.Gone("Viewer");
        s.Press(Key.Escape); // the list changes only when nothing is selected
        await s.Text("20,001 items");
        var saved = Assert.Single(Directory.GetFiles(s.Services.Paths.Cache, "*-edited-*.jpg"));
        using var picture = new Avalonia.Media.Imaging.Bitmap(saved);
        Assert.InRange(picture.PixelSize.Width, 2_200, 2_900); // 3024 less a part
        Assert.InRange(picture.PixelSize.Height, 3_300, 3_900);
    });

    [Fact]
    public Task Escape_and_closing_the_window_ask_before_an_edit_is_lost() => Screen.Run(async s =>
    {
        await Open(s);
        await s.Click("Editor.Left");
        await s.Enabled("Editor.Save");
        s.Press(Key.Escape);
        await s.Text("Your changes to this photo are not saved*");
        s.Press(Key.Escape);
        await s.Gone("Dialog");
        await s.Find("Editor.Save");
        s.Window.Close();
        await s.Text("Your changes to this photo are not saved*");
        await s.Click("Dialog.Close");
        Assert.True(s.Window.IsVisible);
        for (var i = 0; i < 12; i++) { s.Press(Key.Tab); Assert.True(s.Now("Editor")!.IsKeyboardFocusWithin, $"Tab {i} left the editor: {s.Focused}"); }
        await s.Click("Editor.Cancel");
        await s.Click("Dialog.Action");
        await s.Gone("Editor");
        await s.Enabled("Viewer.Close");
    });

    [Fact]
    public Task Being_signed_out_while_saving_says_that_the_edit_may_be_lost() => Screen.Run(async s =>
    {
        await Open(s);
        await s.Click("Editor.Left");
        await s.Enabled("Editor.Save");
        await File.WriteAllTextAsync(Path.Combine(s.Services.Paths.Cache, "end-session"), "");
        await s.Click("Editor.Save");
        await s.Text("You were signed out while your edit was being saved*");
        await s.Text("Sign in to your NAS");
    });
}
