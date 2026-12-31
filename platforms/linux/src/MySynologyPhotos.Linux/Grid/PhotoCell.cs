using Avalonia;
using Avalonia.Automation;
using Avalonia.Automation.Peers;
using Avalonia.Automation.Provider;
using Avalonia.Controls;
using Avalonia.Layout;
using Avalonia.Media;
using MySynologyPhotos.Library;

namespace MySynologyPhotos.Desktop;

/// <summary>One photo in the grid. Cells are reused while scrolling.</summary>
internal sealed class PhotoCell : Border
{
    public static readonly IBrush Shade = new SolidColorBrush(Color.FromArgb(150, 0, 0, 0)).ToImmutable();
    private readonly Image _image = new() { Stretch = Stretch.UniformToFill, HorizontalAlignment = HorizontalAlignment.Center, VerticalAlignment = VerticalAlignment.Center };
    private readonly Border _frame = new() { BorderThickness = new Thickness(3), CornerRadius = new CornerRadius(4), IsVisible = false };
    private readonly Border _check;
    private readonly Border _badge;
    private readonly TextBlock _duration = new() { FontSize = 11, Foreground = Brushes.White };
    private CancellationTokenSource? _load;
    private bool _selected;

    public int Index { get; private set; } = -1;
    public Asset? Asset { get; private set; }

    public PhotoCell()
    {
        (CornerRadius, ClipToBounds) = (new CornerRadius(4), true);
        this.Paint(BackgroundProperty, Ui.Empty);
        _badge = Badge(_duration);
        var tick = new ContentControl { Content = Ui.Icon("check", 14), Foreground = Brushes.White };
        _check = new Border
        {
            Child = tick, Width = 20, Height = 20, Padding = new Thickness(3), CornerRadius = new CornerRadius(10), Margin = new Thickness(6), IsVisible = false,
            HorizontalAlignment = HorizontalAlignment.Right, VerticalAlignment = VerticalAlignment.Top,
        }.Paint(BackgroundProperty, Ui.Accent);
        Child = new Panel { Children = { _image, _badge, _frame, _check } };
    }

    /// <summary>The dark label in the corner of a video.</summary>
    public static Border Badge(TextBlock text) => new()
    {
        Background = Shade, CornerRadius = new CornerRadius(3), Padding = new Thickness(5, 1, 5, 2), Margin = new Thickness(6),
        HorizontalAlignment = HorizontalAlignment.Left, VerticalAlignment = VerticalAlignment.Bottom, Child = text,
    };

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
        _badge.IsVisible = asset?.mediaKind == MediaKind.Video;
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
        _selected = selected;
        _check.IsVisible = selected;
        _frame.IsVisible = selected || focused;
        _frame.Paint(BorderBrushProperty, selected ? Ui.Accent : Ui.Focus);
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

    private void Describe()
    {
        var name = Asset is not { } a ? "Loading"
            : $"{(a.mediaKind == MediaKind.Video ? "Video" : "Photo")} {a.filename}, {AssetInfo.When(a)}";
        AutomationProperties.SetName(this, _selected ? $"{name}, selected" : name);
    }

    // Screen readers open and select a photo through these.
    public Action<int>? OpenRequested { get; init; }
    public Action<int, bool>? SelectRequested { get; init; }
    protected override AutomationPeer OnCreateAutomationPeer() => new Peer(this);

    private sealed class Peer(PhotoCell cell) : ControlAutomationPeer(cell), IInvokeProvider, ISelectionItemProvider
    {
        protected override AutomationControlType GetAutomationControlTypeCore() => AutomationControlType.ListItem;
        protected override bool IsContentElementCore() => true;
        protected override bool IsControlElementCore() => true;
        // Not while the viewer covers the grid.
        private void Check() { if (!cell.IsEffectivelyEnabled) throw new ElementNotEnabledException(); }
        public void Invoke() { Check(); if (cell.Asset is not null) cell.OpenRequested?.Invoke(cell.Index); }
        public bool IsSelected => cell._selected;
        public ISelectionProvider? SelectionContainer => null;
        public void AddToSelection() { Check(); if (!cell._selected) cell.SelectRequested?.Invoke(cell.Index, true); }
        public void RemoveFromSelection() { Check(); if (cell._selected) cell.SelectRequested?.Invoke(cell.Index, true); }
        public void Select() { Check(); cell.SelectRequested?.Invoke(cell.Index, false); }
    }
}
