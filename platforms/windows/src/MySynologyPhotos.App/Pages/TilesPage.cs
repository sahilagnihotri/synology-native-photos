using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Input;
using Microsoft.UI.Xaml.Media;
using MySynologyPhotos.Library;

namespace MySynologyPhotos.Desktop;

/// <summary>All albums, people, places, subjects or tags. Albums can be made and deleted here.</summary>
internal sealed partial class TilesPage : UserControl
{
    private readonly Services _services;
    private readonly PhotoActions _actions;
    private readonly GridView _tiles = new() { SelectionMode = ListViewSelectionMode.None, IsItemClickEnabled = true, Padding = new Thickness(12, 0, 12, 12) };
    private readonly ProgressRing _busy = new() { HorizontalAlignment = HorizontalAlignment.Center, VerticalAlignment = VerticalAlignment.Center };
    private readonly TextBlock _message = new() { HorizontalAlignment = HorizontalAlignment.Center, VerticalAlignment = VerticalAlignment.Center, TextWrapping = TextWrapping.Wrap };
    private readonly Button _retry = new() { Content = "Try again", HorizontalAlignment = HorizontalAlignment.Center, Visibility = Visibility.Collapsed };
    private readonly CancellationTokenSource _gone = new();
    private int _load;

    public TilesPage(Services services, PhotoActions actions, TileKind kind, Action<Tile> open)
    {
        (_services, _actions) = (services, actions);
        AutomationProperties.SetAutomationId(_tiles, "Tiles");
        var title = new TextBlock { Text = kind.ToString(), Style = (Style)Application.Current.Resources["SubtitleTextBlockStyle"], VerticalAlignment = VerticalAlignment.Center };
        var head = new Microsoft.UI.Xaml.Controls.Grid
        {
            Margin = new Thickness(16, 10, 16, 8), MinHeight = 34, ColumnDefinitions = { new ColumnDefinition(), new ColumnDefinition { Width = GridLength.Auto } },
            Children = { title },
        };
        if (kind == TileKind.Albums)
        {
            var make = new Button { Content = "New album" };
            AutomationProperties.SetAutomationId(make, "Albums.New");
            Microsoft.UI.Xaml.Controls.Grid.SetColumn(make, 1);
            make.Click += async (_, _) => await _actions.NewAlbumAsync();
            head.Children.Add(make);
            _tiles.ContextRequested += OnMenu;
            // Also a change that began on another page.
            actions.AlbumsChanged += OnAlbumsChanged;
            Unloaded += (_, _) => actions.AlbumsChanged -= OnAlbumsChanged;
        }
        AutomationProperties.SetHeadingLevel(title, Microsoft.UI.Xaml.Automation.Peers.AutomationHeadingLevel.Level1);
        Microsoft.UI.Xaml.Controls.Grid.SetRow(_tiles, 1);
        Microsoft.UI.Xaml.Controls.Grid.SetRow(_busy, 1);
        var note = new StackPanel { Spacing = 12, VerticalAlignment = VerticalAlignment.Center, HorizontalAlignment = HorizontalAlignment.Center, MaxWidth = 480, Children = { _message, _retry } };
        Microsoft.UI.Xaml.Controls.Grid.SetRow(note, 1);
        _retry.Click += (_, _) => _ = LoadAsync(kind);
        Content = new Microsoft.UI.Xaml.Controls.Grid
        {
            RowDefinitions = { new RowDefinition { Height = GridLength.Auto }, new RowDefinition() },
            Children = { head, _tiles, _busy, note },
        };
        _tiles.ItemClick += (_, e) =>
        {
            if (e.ClickedItem is FrameworkElement { Tag: Tile tile }) open(tile);
        };
        Unloaded += (_, _) => _gone.Cancel();
        _ = LoadAsync(kind);
    }

    private void OnAlbumsChanged(long? album, IReadOnlySet<long>? left) => _ = LoadAsync(TileKind.Albums);

    /// <summary>Right click, the menu key and Shift+F10. A smart or shared album has no menu.</summary>
    private void OnMenu(UIElement sender, ContextRequestedEventArgs e)
    {
        GridViewItem? cell = null;
        for (var at = e.OriginalSource as DependencyObject; at is not null && cell is null; at = VisualTreeHelper.GetParent(at)) cell = at as GridViewItem;
        if (cell?.Content is not FrameworkElement { Tag: Tile { CanChange: true } album }) return;
        e.Handled = true;
        var delete = new MenuFlyoutItem { Text = "Delete album" };
        AutomationProperties.SetAutomationId(delete, "Albums.Delete");
        delete.Click += async (_, _) => await _actions.DeleteAlbumAsync(album);
        new MenuFlyout { Items = { delete } }.ShowAt(cell);
    }

    private async Task LoadAsync(TileKind kind)
    {
        var load = ++_load;
        _busy.IsActive = true;
        _retry.Visibility = Visibility.Collapsed;
        _message.Text = "";
        try
        {
            var tiles = await Tile.LoadAsync(_services.Client, kind);
            if (load != _load || _gone.IsCancellationRequested) return;
            _tiles.Items.Clear();
            foreach (var tile in tiles) _tiles.Items.Add(View(tile, kind));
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
            if (load != _load) return;
            _tiles.Items.Clear(); // an old list could still name a deleted album
            _message.Text = e.UserMessage($"Could not load {kind.ToString().ToLowerInvariant()}.");
            _retry.Visibility = Visibility.Visible;
        }
        finally { if (load == _load) _busy.IsActive = false; }
    }

    private FrameworkElement View(Tile tile, TileKind kind)
    {
        var picture = new Image { Stretch = Stretch.UniformToFill };
        var icon = new FontIcon
        {
            FontSize = 36, Style = (Style)Application.Current.Resources["PlaceholderIconStyle"],
            Glyph = kind switch { TileKind.People => "\uE77B", TileKind.Places => "\uE81D", TileKind.Tags => "\uE8EC", _ => "\uE7AA" },
        };
        var cover = new Border
        {
            Width = 160, Height = 160, CornerRadius = new CornerRadius(kind == TileKind.People ? 80 : 8),
            Style = (Style)Application.Current.Resources["PlaceholderStyle"],
            Child = new Microsoft.UI.Xaml.Controls.Grid { Children = { icon, picture } },
        };
        var align = kind == TileKind.People ? TextAlignment.Center : TextAlignment.Left;
        var caption = tile.Caption + (tile.IsSmart ? ", smart" : "") + (tile.IsShared ? ", shared" : "");
        var panel = new StackPanel
        {
            Tag = tile, Width = 160, Margin = new Thickness(6), Spacing = 2,
            Children =
            {
                cover,
                new TextBlock { Text = tile.Title, TextTrimming = TextTrimming.CharacterEllipsis, TextAlignment = align, Margin = new Thickness(0, 6, 0, 0) },
                new TextBlock
                {
                    Text = caption, TextAlignment = align,
                    Style = (Style)Application.Current.Resources["SecondaryCaptionStyle"],
                },
            },
        };
        AutomationProperties.SetName(panel, $"{tile.Title}, {caption}");
        if (tile.CoverUnitId is { } unit)
            panel.Loaded += async (_, _) => picture.Source ??= await _services.Thumbnails.LoadAsync(Space.Personal, unit, tile.CoverCacheKey, _gone.Token);
        return panel;
    }
}
