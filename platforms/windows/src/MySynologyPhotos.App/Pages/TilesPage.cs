using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Media;
using MySynologyPhotos.Library;

namespace MySynologyPhotos.Desktop;

/// <summary>All albums, people, places, subjects or tags.</summary>
internal sealed partial class TilesPage : UserControl
{
    private readonly Services _services;
    private readonly GridView _tiles = new() { SelectionMode = ListViewSelectionMode.None, IsItemClickEnabled = true, Padding = new Thickness(12, 0, 12, 12) };
    private readonly ProgressRing _busy = new() { HorizontalAlignment = HorizontalAlignment.Center, VerticalAlignment = VerticalAlignment.Center };
    private readonly TextBlock _message = new() { HorizontalAlignment = HorizontalAlignment.Center, VerticalAlignment = VerticalAlignment.Center, TextWrapping = TextWrapping.Wrap };
    private readonly CancellationTokenSource _gone = new();

    public TilesPage(Services services, TileKind kind, Action<Tile> open)
    {
        _services = services;
        AutomationProperties.SetAutomationId(_tiles, "Tiles");
        var title = new TextBlock { Text = kind.ToString(), Style = (Style)Application.Current.Resources["SubtitleTextBlockStyle"], Margin = new Thickness(16, 14, 16, 12) };
        AutomationProperties.SetHeadingLevel(title, Microsoft.UI.Xaml.Automation.Peers.AutomationHeadingLevel.Level1);
        Microsoft.UI.Xaml.Controls.Grid.SetRow(_tiles, 1);
        Microsoft.UI.Xaml.Controls.Grid.SetRow(_busy, 1);
        Microsoft.UI.Xaml.Controls.Grid.SetRow(_message, 1);
        Content = new Microsoft.UI.Xaml.Controls.Grid
        {
            RowDefinitions = { new RowDefinition { Height = GridLength.Auto }, new RowDefinition() },
            Children = { title, _tiles, _busy, _message },
        };
        _tiles.ItemClick += (_, e) =>
        {
            if (e.ClickedItem is not FrameworkElement { Tag: Tile tile }) return;
            if (tile.Collection is not null) open(tile);
        };
        Unloaded += (_, _) => _gone.Cancel();
        _ = LoadAsync(kind);
    }

    private async Task LoadAsync(TileKind kind)
    {
        try
        {
            var tiles = await Tile.LoadAsync(_services.Client, kind);
            if (_gone.IsCancellationRequested) return;
            foreach (var tile in tiles) _tiles.Items.Add(View(tile, kind));
            _message.Text = tiles.Count == 0 ? $"No {kind.ToString().ToLowerInvariant()}"
                : "";
            if (kind == TileKind.Subjects && tiles.Count > 0)
                ToolTipService.SetToolTip(_tiles, "Your NAS lists subjects but offers no way to show their photos.");
        }
        catch (Exception e) { _message.Text = e.UserMessage($"Could not load {kind.ToString().ToLowerInvariant()}."); }
        finally { _busy.IsActive = false; }
    }

    private FrameworkElement View(Tile tile, TileKind kind)
    {
        var picture = new Image { Stretch = Stretch.UniformToFill };
        var icon = new FontIcon
        {
            FontSize = 36, Foreground = (Brush)Application.Current.Resources["TextFillColorTertiaryBrush"],
            Glyph = kind switch { TileKind.People => "\uE77B", TileKind.Places => "\uE81D", TileKind.Tags => "\uE8EC", _ => "\uE7AA" },
        };
        var cover = new Border
        {
            Width = 160, Height = 160, CornerRadius = new CornerRadius(kind == TileKind.People ? 80 : 8),
            Background = (Brush)Application.Current.Resources["ControlFillColorSecondaryBrush"],
            Child = new Microsoft.UI.Xaml.Controls.Grid { Children = { icon, picture } },
        };
        var align = kind == TileKind.People ? TextAlignment.Center : TextAlignment.Left;
        var panel = new StackPanel
        {
            Tag = tile, Width = 160, Margin = new Thickness(6), Spacing = 2,
            Children =
            {
                cover,
                new TextBlock { Text = tile.Title, TextTrimming = TextTrimming.CharacterEllipsis, TextAlignment = align, Margin = new Thickness(0, 6, 0, 0) },
                new TextBlock
                {
                    Text = tile.Caption + (tile.IsSmart ? ", smart" : "") + (tile.IsShared ? ", shared" : ""), TextAlignment = align,
                    Style = (Style)Application.Current.Resources["CaptionTextBlockStyle"], Foreground = (Brush)Application.Current.Resources["TextFillColorSecondaryBrush"],
                },
            },
        };
        AutomationProperties.SetName(panel, $"{tile.Title}, {tile.Caption}");
        if (tile.CoverUnitId is { } unit)
            panel.Loaded += async (_, _) => picture.Source ??= await _services.Thumbnails.LoadAsync(Space.Personal, unit, tile.CoverCacheKey, _gone.Token);
        return panel;
    }
}
