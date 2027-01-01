using Avalonia;
using Avalonia.Controls;
using Avalonia.Headless;
using Avalonia.Input;
using MySynologyPhotos.Desktop;

namespace MySynologyPhotos.ScreenTests;

/// <summary>Select all in lists whose end the NAS does not tell. Album 1 has 500 photos, in pages of 200.</summary>
public partial class AlbumScreens
{
    private const string LastPage = "FetchAssetsFor 400";

    private static Library.Selection Selected(Screen s) => s.Every<PhotoGrid>().Single().Selection;

    private static async Task OpenAlbumWithKeys(Screen s)
    {
        await OpenAlbum(s, "Album 1");
        s.Every<PhotoGrid>().Single().Focus();
    }

    /// <summary>Album 1, where the last page waits for the gate.</summary>
    private static Task RunWaiting(Func<Screen, TaskCompletionSource, Task> test)
    {
        var (gate, asked) = (new TaskCompletionSource(), false);
        return RunOn(call => { if (call != LastPage) return Task.CompletedTask; asked = true; return gate.Task; }, async s =>
        {
            await OpenAlbumWithKeys(s);
            s.Press(Key.A, RawInputModifiers.Control);
            await s.Text("Finding all items...");
            await s.Until(() => asked, "the last page is on the way");
            Assert.Equal(0, Selected(s).Count);
            await test(s, gate);
        });
    }

    [Theory]
    [InlineData("click"), InlineData("enter"), InlineData("menu"), InlineData("menu with keys")]
    public Task An_opened_album_has_the_keyboard(string how) => Screen.Run(async s =>
    {
        await Albums(s);
        var tile = await Screen.Until(() => Tile(s, "Album 1"), () => "Album 1");
        if (how == "click") s.Click(tile);
        else if (how == "enter") { tile.Focus(NavigationMethod.Tab); s.Press(Key.Enter); }
        else
        {
            if (how == "menu") s.Click(tile, button: MouseButton.Right);
            else { tile.Focus(NavigationMethod.Tab); s.Press(Key.Apps); }
            await s.Menu("Open");
        }
        await s.Until(() => (s.Now("Title") as TextBlock)?.Text == "Album 1" && s.Photos.Length > 0, "photos of Album 1");
        Assert.IsType<PhotoGrid>(s.Focused);
        s.Press(Key.A, RawInputModifiers.Control);
        await s.Text("500 of 500 items selected");
    });

    [Fact]
    public Task An_album_that_comes_back_from_a_search_leaves_the_keyboard_in_the_search_box() => Screen.Run(async s =>
    {
        await OpenAlbum(s, "Album 1");
        await s.Click("Search");
        s.Window.KeyTextInput("IMG_9990");
        await s.Text("Results for \"IMG_9990\"");
        await s.Text("3 items");
        Assert.Same(s.Now("Search"), s.Focused);
        for (var i = 0; i < 8; i++) s.Press(Key.Back);
        await s.Until(() => (s.Now("Title") as TextBlock)?.Text == "Album 1" && s.Photos.Length > 0, "the album again");
        Assert.Same(s.Now("Search"), s.Focused);
        s.Window.KeyTextInput("IMG_9991"); // and the typing goes on
        await s.Text("Results for \"IMG_9991\"");
    });

    [Fact]
    public Task Select_all_takes_the_whole_album_and_no_place_without_a_photo() => Screen.Run(async s =>
    {
        await OpenAlbumWithKeys(s);
        await s.Text("201 items"); // so far
        s.Press(Key.A, RawInputModifiers.Control);
        await s.Text("500 of 500 items selected");
        s.Press(Key.Escape);
        await s.Text("500 items");
        s.Press(Key.A, RawInputModifiers.Control); // the end is known now
        Assert.Equal(500, Selected(s).Count);
        await s.Click("More");
        await s.Menu("Remove from album");
        await s.Text("500 items removed from the album, and still in your library");
        await s.Text("No photos");
        Assert.Equal(0u, await Count(s, "Album 1"));
        s.Press(Key.A, RawInputModifiers.Control);
        s.Press(Key.End, RawInputModifiers.Shift);
        Assert.Equal(0, Selected(s).Count);

        await s.Click("Nav.Library");
        await s.Text("20,000 items");
        s.Every<PhotoGrid>().Single().Focus();
        s.Press(Key.A, RawInputModifiers.Control); // with a total there is nothing to wait for
        Assert.Equal(20_000, Selected(s).Count);
    });

    [Fact]
    public Task Shift_and_End_select_to_the_real_end() => Screen.Run(async s =>
    {
        await OpenAlbumWithKeys(s);
        s.Click(s.Photos[2]);
        s.Press(Key.End, RawInputModifiers.Shift);
        await s.Text("498 of 500 items selected");
        await s.Until(() => s.Photos.Any(p => p.Index == 499), "the last photo");
    });

    [Fact]
    public Task The_last_of_two_wishes_counts() => RunWaiting(async (s, gate) =>
    {
        s.Press(Key.End, RawInputModifiers.Shift);
        await s.Text("Finding all items...");
        gate.SetResult();
        await s.Text("1 of 500 items selected"); // nothing was selected to start from
        Assert.True(Selected(s).Contains(499));
    });

    [Theory]
    [InlineData("Escape")]
    [InlineData("click")]
    [InlineData("menu")]
    [InlineData("open")]
    [InlineData("other list")]
    public Task Select_all_does_nothing_when_the_user_went_on(string what) => RunWaiting(async (s, gate) =>
    {
        var expected = 0;
        switch (what)
        {
            case "Escape": s.Press(Key.Escape); break;
            case "click": s.Click(s.Photos[1]); expected = 1; break;
            case "menu": await OfferedByRightClick(s); expected = 1; break;
            case "open": s.Every<PhotoCell>().First().OpenRequested!(0); await s.Find("Viewer.Close"); break;
            default: await s.Click("Nav.Library"); await s.Text("20,000 items"); break;
        }
        await s.Until(() => !s.Texts.Contains("Finding all items..."), "not looking for the end");
        gate.SetResult();
        await Task.Delay(300);
        Assert.Equal(expected, Selected(s).Count);
        Assert.Null(s.Now("Toast"));
    });

    [Theory]
    [InlineData("delete")]
    [InlineData("menu")]
    [InlineData("empty place")]
    public Task What_starts_during_select_all_is_about_what_was_selected(string what)
    {
        var gate = new TaskCompletionSource();
        return RunOn(call => call == LastPage ? gate.Task : Task.CompletedTask, async s =>
        {
            await OpenAlbumWithKeys(s);
            s.Click(s.Photos[1]);
            s.Press(Key.A, RawInputModifiers.Control);
            await s.Text("Finding all items...");
            if (what == "delete") { s.Press(Key.Delete); await s.Find("Dialog"); }
            else if (what == "empty place") s.Click(s.Middle(s.Photos[0]) + new Vector(-s.Photos[0].Bounds.Width / 2 - 4, 0), RawInputModifiers.Control);
            else { s.Click(s.Photos[1], button: MouseButton.Right); await s.Until(() => s.Every<Avalonia.Controls.MenuItem>().Any(), "a menu"); }
            gate.SetResult();
            await Task.Delay(300);
            Assert.Equal(1, Selected(s).Count);
        });
    }

    [Fact]
    public Task When_the_end_cannot_be_found_nothing_is_selected_and_the_user_is_told()
    {
        var broken = true;
        return RunOn(call => broken && call == LastPage ? Task.FromException(new CoreException.Network("The made up NAS is away.")) : Task.CompletedTask, async s =>
        {
            await OpenAlbumWithKeys(s);
            s.Press(Key.A, RawInputModifiers.Control);
            await s.Text("The whole list could not be loaded, so nothing was selected. Try again.");
            await s.Text("401 items"); // and no longer "Finding all items..."
            Assert.Equal(0, Selected(s).Count);
            broken = false;
            s.Press(Key.A, RawInputModifiers.Control);
            await s.Text("500 of 500 items selected");
        });
    }
}
