using Microsoft.UI;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Automation.Peers;
using Microsoft.UI.Xaml.Automation.Provider;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Media;
using MySynologyPhotos.Library;

namespace MySynologyPhotos.Desktop;

/// <summary>One photo in the grid. Cells are reused while scrolling.</summary>
internal sealed partial class PhotoCell : UserControl
{
    private static readonly Brush Shade = new SolidColorBrush(Windows.UI.Color.FromArgb(150, 0, 0, 0));
    private readonly Image _image = new() { Stretch = Stretch.UniformToFill, HorizontalAlignment = HorizontalAlignment.Center, VerticalAlignment = VerticalAlignment.Center };
    private readonly Border _frame = new() { BorderThickness = new Thickness(3), CornerRadius = new CornerRadius(4) };
    private readonly FontIcon _check = new()
    {
        Glyph = "\uEC61", FontSize = 20, HorizontalAlignment = HorizontalAlignment.Right, VerticalAlignment = VerticalAlignment.Top, Margin = new Thickness(6),
    };
    private readonly Border _badge;
    private readonly TextBlock _duration = new() { FontSize = 11, Foreground = new SolidColorBrush(Colors.White) };
    private CancellationTokenSource? _load;
    private bool _selected, _focused;

    public int Index { get; private set; } = -1;
    public Asset? Asset { get; private set; }

    public PhotoCell()
    {
        IsTabStop = false;
        _badge = new Border
        {
            Background = Shade, CornerRadius = new CornerRadius(3), Padding = new Thickness(5, 1, 5, 2), Margin = new Thickness(6),
            HorizontalAlignment = HorizontalAlignment.Left, VerticalAlignment = VerticalAlignment.Bottom, Child = _duration,
        };
        _check.Foreground = (Brush)Application.Current.Resources["AccentFillColorDefaultBrush"];
        Content = new Border
        {
            CornerRadius = new CornerRadius(4),
            Background = (Brush)Application.Current.Resources["ControlFillColorSecondaryBrush"],
            Child = new Microsoft.UI.Xaml.Controls.Grid { Children = { _image, _badge, _frame, _check } },
        };
    }

    public void Place(int index, int count, CellRect r)
    {
        Index = index;
        // Cells are reused, so their order in the tree says nothing.
        AutomationProperties.SetPositionInSet(this, index + 1);
        AutomationProperties.SetSizeOfSet(this, count);
        (Width, Height) = (r.Size, r.Size);
        Canvas.SetLeft(this, r.X);
        Canvas.SetTop(this, r.Y);
    }

    /// <summary>Shows a photo, or an empty place while it is still loading.</summary>
    public async void Show(Asset? asset, Space space, ThumbnailService thumbnails)
    {
        if (asset is not null && Asset is not null && asset.unitId == Asset.unitId && asset.cacheKey == Asset.cacheKey && _image.Source is not null)
        {
            Asset = asset;
            return;
        }
        _load?.Cancel();
        _load = null;
        Asset = asset;
        _badge.Visibility = asset?.mediaKind == MediaKind.Video ? Visibility.Visible : Visibility.Collapsed;
        _duration.Text = asset is null ? "" : $"\u25B6 {AssetInfo.Duration(asset.duration)}".TrimEnd();
        Describe();
        _image.Source = asset is null ? null : thumbnails.Cached(space, asset.unitId, asset.cacheKey);
        if (asset is null || _image.Source is not null) return;
        var load = _load = new CancellationTokenSource();
        var image = await thumbnails.LoadAsync(space, asset.unitId, asset.cacheKey, load.Token);
        if (!load.IsCancellationRequested && image is not null) _image.Source = image;
    }

    public void SetState(bool selected, bool focused)
    {
        (_selected, _focused) = (selected, focused);
        _check.Visibility = selected ? Visibility.Visible : Visibility.Collapsed;
        _frame.BorderBrush = selected ? (Brush)Application.Current.Resources["AccentFillColorDefaultBrush"]
            : focused ? (Brush)Application.Current.Resources["FocusStrokeColorOuterBrush"] : null;
        Describe();
    }

    public void Release()
    {
        _load?.Cancel();
        _load = null;
        _image.Source = null;
        Asset = null;
        Index = -1;
    }

    // Screen readers open and select a photo through these.
    public Action<int>? OpenRequested { get; init; }
    public Action<int, bool>? SelectRequested { get; init; }
    protected override AutomationPeer OnCreateAutomationPeer() => new Peer(this);

    private sealed partial class Peer(PhotoCell cell) : FrameworkElementAutomationPeer(cell), IInvokeProvider, ISelectionItemProvider
    {
        protected override AutomationControlType GetAutomationControlTypeCore() => AutomationControlType.ListItem;
        protected override object GetPatternCore(PatternInterface pattern) =>
            pattern is PatternInterface.Invoke or PatternInterface.SelectionItem ? this : base.GetPatternCore(pattern);
        // Not while the viewer covers the grid.
        private void Check() { if (!cell.IsEnabled) throw new ElementNotEnabledException(); }
        public void Invoke() { Check(); if (cell.Asset is not null) cell.OpenRequested?.Invoke(cell.Index); }
        public bool IsSelected => cell._selected;
        public IRawElementProviderSimple? SelectionContainer => null;
        public void AddToSelection() { Check(); if (!cell._selected) cell.SelectRequested?.Invoke(cell.Index, true); }
        public void RemoveFromSelection() { Check(); if (cell._selected) cell.SelectRequested?.Invoke(cell.Index, true); }
        public void Select() { Check(); cell.SelectRequested?.Invoke(cell.Index, false); }
    }

    private void Describe()
    {
        var name = Asset is not { } a ? "Loading"
            : $"{(a.mediaKind == MediaKind.Video ? "Video" : "Photo")} {a.filename}, {AssetInfo.Date(a.takenAt ?? a.addedAt)}";
        AutomationProperties.SetName(this, _selected ? $"{name}, selected" : name);
    }
}
