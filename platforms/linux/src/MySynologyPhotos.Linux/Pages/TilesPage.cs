using Avalonia;
using Avalonia.Controls;
using Avalonia.Layout;
using Avalonia.Media;
using MySynologyPhotos.Library;

namespace MySynologyPhotos.Desktop;

/// <summary>All albums, people, places, subjects or tags.</summary>
internal sealed class TilesPage : UserControl
{
    private readonly Services _services;
    private readonly PhotoActions _actions;
    private readonly Action<Tile> _open;
    private readonly WrapPanel _tiles = new WrapPanel { Margin = new Thickness(12, 0, 12, 12) }.Id("Tiles");
    private readonly ProgressBar _busy = new() { IsIndeterminate = true, VerticalAlignment = VerticalAlignment.Top };
    private readonly TextBlock _message = new TextBlock { TextWrapping = TextWrapping.Wrap, TextAlignment = TextAlignment.Center }.Id("Tiles.Message");
    private readonly Button _retry, _new;
    private int _loads;
    private readonly CancellationTokenSource _gone = new();

    public TilesPage(Services services, PhotoActions actions, TileKind kind, Action<Tile> open)
    {
        (_services, _actions, _open) = (services, actions, open);
        var title = Ui.Title(kind.ToString()).Id("Title");
        title.VerticalAlignment = VerticalAlignment.Center;
        _new = Ui.Button("New album", "Album.New", async () => await _actions.CreateAlbumAsync());
        _new.IsVisible = kind == TileKind.Albums;
        var head = new Grid { Margin = new Thickness(16, 10, 16, 8), MinHeight = 34, ColumnDefinitions = new ColumnDefinitions("*,Auto"), Children = { title, _new.At(column: 1) } };
        _retry = Ui.Button("Try again", "Tiles.Retry", () => _ = LoadAsync(kind));
        _retry.HorizontalAlignment = HorizontalAlignment.Center;
        var note = Ui.Column(12, _message, _retry);
        (note.HorizontalAlignment, note.VerticalAlignment, note.MaxWidth) = (HorizontalAlignment.Center, VerticalAlignment.Center, 480);
        Content = new Grid { RowDefinitions = new RowDefinitions("Auto,*"), Children = { head, new ScrollViewer { Content = _tiles }.At(1), _busy.At(1), note.At(1) } };
        // Also for a change that began on another page and ends while this one is open.
        void Reload() => _ = LoadAsync(kind);
        if (kind == TileKind.Albums) actions.AlbumsChanged += Reload;
        Unloaded += (_, _) => { actions.AlbumsChanged -= Reload; _gone.Cancel(); };
        _ = LoadAsync(kind);
    }

    private async Task LoadAsync(TileKind kind)
    {
        var load = ++_loads;
        (_busy.IsVisible, _retry.IsVisible, _message.Text) = (true, false, "");
        try
        {
            var tiles = await Tile.LoadAsync(_services.Client, kind);
            if (_gone.IsCancellationRequested || load != _loads) return;
            var focused = _tiles.Children.ToList().FindIndex(t => t.IsFocused);
            _tiles.Children.Clear();
            _tiles.Children.AddRange(tiles.Select(tile => View(tile, kind)));
            // The keyboard stays at its place, also when the album there is gone.
            if (focused >= 0) (tiles.Count > 0 ? _tiles.Children[Math.Min(focused, tiles.Count - 1)] : _new).Focus();
            _message.Text = tiles.Count > 0 ? "" : kind switch
            {
                TileKind.People => "No people. Your NAS has not found any faces in your photos yet.",
                TileKind.Places => "No places. Your NAS has not found any locations in your photos yet.",
                TileKind.Subjects => "No subjects. Your NAS has not found any in your photos yet.",
                TileKind.Tags => "No tags. Tags that you make in Synology Photos appear here.",
                _ => "No albums. Albums that you make here or in Synology Photos appear here.",
            };
        }
        catch (Exception e)
        {
            if (load != _loads) return;
            if (_tiles.IsKeyboardFocusWithin) _new.Focus();
            _tiles.Children.Clear(); // what is there now is not known
            _message.Text = e.UserMessage($"Could not load {kind.ToString().ToLowerInvariant()}.");
            _retry.IsVisible = true;
        }
        finally { if (load == _loads) _busy.IsVisible = false; }
    }

    private async void Delete(Button on, Tile album)
    {
        on.Focus(); // from the menu, which goes away: the question gives the keyboard back to the album
        await _actions.DeleteAlbumAsync(album);
    }

    private Button View(Tile tile, TileKind kind)
    {
        var picture = new Image { Stretch = Stretch.UniformToFill };
        var icon = new ContentControl
        {
            Content = Ui.Icon(kind switch { TileKind.People => "person", TileKind.Places => "pin", TileKind.Tags => "tag", TileKind.Subjects => "subject", _ => "album" }, 40),
            HorizontalAlignment = HorizontalAlignment.Center, VerticalAlignment = VerticalAlignment.Center,
        }.Paint(ForegroundProperty, Ui.Text3);
        var cover = new Border
        {
            Width = 160, Height = 160, CornerRadius = new CornerRadius(kind == TileKind.People ? 80 : 8), ClipToBounds = true,
            Child = new Panel { Children = { icon, picture } },
        }.Paint(BackgroundProperty, Ui.Empty);
        var align = kind == TileKind.People ? TextAlignment.Center : TextAlignment.Left;
        var caption = tile.Caption + (tile.IsSmart ? ", smart" : "") + (tile.IsShared ? ", shared" : "");
        var below = Ui.Caption(caption);
        below.TextAlignment = align;
        var panel = Ui.Column(2, cover, new TextBlock { Text = tile.Title, TextTrimming = TextTrimming.CharacterEllipsis, TextAlignment = align, Margin = new Thickness(0, 6, 0, 0) }, below);
        panel.Width = 160;
        var button = new Button { Content = panel, Padding = new Thickness(6), CornerRadius = new CornerRadius(8) }.Id(null, $"{tile.Title}, {caption}");
        button.Classes.Add("quiet");
        button.Click += (_, _) => _open(tile);
        if (tile.CanChange) button.ContextRequested += (sender, e) =>
        {
            e.Handled = true;
            Ui.ShowMenu(button, e.TryGetPosition(button, out _), [("Open", () => _open(tile)), ("Delete album", () => Delete(button, tile))]);
        };
        if (tile.CoverUnitId is not { } unit) return button;
        // The covers load when they come into the window. There can be a thousand tags.
        var asked = false;
        cover.EffectiveViewportChanged += async (_, e) =>
        {
            if (asked || e.EffectiveViewport.Width <= 0 || !e.EffectiveViewport.Inflate(300).Intersects(new Rect(0, 0, 160, 160))) return;
            asked = true;
            picture.Source = await _services.Thumbnails.LoadAsync(Space.Personal, unit, tile.CoverCacheKey, _gone.Token);
        };
        return button;
    }
}
