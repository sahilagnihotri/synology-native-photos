using System.Globalization;
using Avalonia;
using Avalonia.Controls;
using Avalonia.Input;
using Avalonia.Layout;
using Avalonia.Media;
using Avalonia.Styling;
using MySynologyPhotos.Map;

namespace MySynologyPhotos.Desktop;

/// <summary>
/// Photos on a world map that is part of the app. Nothing is asked from a map
/// service, so the places of the photos never leave this PC.
/// </summary>
internal sealed class MapPage : UserControl
{
    private const double MaxScale = 256 * 16384;
    private readonly Surface _canvas;
    private readonly TextBlock _status = Ui.Caption("Loading...").Id("Map.Status");
    private readonly Action<string, IReadOnlyList<Asset>> _open;
    private static World? _world;
    private static StreamGeometry[]? _shapes;
    private IReadOnlyList<MapPhoto> _photos = [];
    private IReadOnlyList<MapCluster> _clusters = [];
    private double _clusterScale;
    // The world is a square of _scale pixels; _left and _top are its position in the window.
    private double _scale, _left, _top;
    private Point? _drag;
    private double _moved;
    private int _current = -1;

    private sealed class Surface(Action<DrawingContext> draw) : Control { public override void Render(DrawingContext g) => draw(g); }

    public MapPage(Services services, Space space, Action<string, IReadOnlyList<Asset>> open)
    {
        _open = open;
        (Focusable, FocusAdorner) = (true, null);
        this.Id("Map", "Map of your photos");
        _canvas = new Surface(Draw) { ClipToBounds = true };
        Button Tool(string text, string name, string id, Action run)
        {
            var b = Ui.Button(text, id, run).Tip(name);
            (b.Width, b.Height, b.HorizontalContentAlignment, b.VerticalContentAlignment) = (40, 40, HorizontalAlignment.Center, VerticalAlignment.Center);
            b.Paint(BackgroundProperty, Ui.Card);
            return b.Id(id, name);
        }
        var zoom = Ui.Column(4, Tool("+", "Zoom in", "Map.In", () => ZoomAtCenter(2)), Tool("\u2212", "Zoom out", "Map.Out", () => ZoomAtCenter(.5)));
        (zoom.Margin, zoom.HorizontalAlignment, zoom.VerticalAlignment) = (new Thickness(16), HorizontalAlignment.Right, VerticalAlignment.Bottom);
        var head = Ui.Column(0, Ui.Title(space == Space.Shared ? "Map of Shared" : "Map").Id("Title"), _status);
        head.Margin = new Thickness(16, 10, 16, 8);
        Content = new Grid { RowDefinitions = new RowDefinitions("Auto,*"), Children = { head, _canvas.At(1), zoom.At(1) } };

        _canvas.SizeChanged += (_, _) => { if (_scale == 0) ShowAll(); else { KeepInside(); _canvas.InvalidateVisual(); } };
        _canvas.PointerPressed += (_, e) =>
        {
            Focus(NavigationMethod.Pointer);
            if (!e.GetCurrentPoint(_canvas).Properties.IsLeftButtonPressed) return;
            (_drag, _moved) = (e.GetPosition(_canvas), 0);
            e.Pointer.Capture(_canvas);
        };
        _canvas.PointerMoved += OnMoved;
        _canvas.PointerReleased += OnReleased;
        _canvas.PointerCaptureLost += (_, _) => _drag = null;
        _canvas.PointerWheelChanged += (_, e) =>
        {
            if (e.Delta.Y != 0) Zoom(e.Delta.Y > 0 ? 1.4 : 1 / 1.4, e.GetPosition(_canvas));
            e.Handled = true;
        };
        KeyDown += OnKey;
        ActualThemeVariantChanged += (_, _) => _canvas.InvalidateVisual();
        void Synced() { if (_isWaiting) _ = LoadAsync(services, space); }
        services.Sync.Completed += Synced;
        services.SharedSync.Completed += Synced;
        Unloaded += (_, _) => { services.Sync.Completed -= Synced; services.SharedSync.Completed -= Synced; };
        _ = LoadAsync(services, space);
    }

    /// <summary>A sync held the index for longer than a read waits. The map loads when it ends.</summary>
    private bool _isWaiting;

    private async Task LoadAsync(Services services, Space space)
    {
        _isWaiting = false;
        try
        {
            _world ??= await Task.Run(() => World.Load(System.IO.Path.Combine(AppContext.BaseDirectory, "Assets", "world.bin")));
            _shapes ??= [.. Enumerable.Range(0, 3).Select(kind => Shape(_world, kind))];
            _photos = await Task.Run(async () => MapModel.Locate(await services.Client.Local(c => c.LocatedAssets(space))));
            _status.Text = _photos.Count == 0 ? "No photos with a location" : $"{_photos.Count:N0} photos with a location";
            _scale = 0;
            ShowAll();
        }
        catch (Exception e) when (PhotosClient.IsBusy(e) && (services.Sync.IsRunning || services.SharedSync.IsRunning))
        {
            _isWaiting = true;
            _status.Text = "The map appears when the sync is done.";
        }
        catch (Exception e) { _status.Text = e.UserMessage("Could not load the map."); }
    }

    /// <summary>Kinds: 0 land, 1 lakes, 2 borders.</summary>
    private static StreamGeometry Shape(World world, int kind)
    {
        var shape = new StreamGeometry();
        using var path = shape.Open();
        path.SetFillRule(FillRule.EvenOdd);
        foreach (var line in world.Lines.Where(l => l.Kind == kind))
        {
            path.BeginFigure(new Point(line.Points[0].X, line.Points[0].Y), isFilled: kind != 2);
            foreach (var p in line.Points.AsSpan(1)) path.LineTo(new Point(p.X, p.Y));
            path.EndFigure(isClosed: kind != 2);
        }
        return shape;
    }

    // Position

    private double MinScale => Math.Max(256, Math.Max(_canvas.Bounds.Width, _canvas.Bounds.Height));

    /// <summary>Starts with all photos in the window.</summary>
    private void ShowAll()
    {
        var (w, h) = (_canvas.Bounds.Width, _canvas.Bounds.Height);
        if (w <= 0 || h <= 0) return;
        var (x0, x1, y0, y1) = _photos.Count == 0 ? (0.0, 1.0, .2, .7)
            : (_photos.Min(p => p.X), _photos.Max(p => p.X), _photos.Min(p => p.Y), _photos.Max(p => p.Y));
        _scale = Math.Clamp(Math.Min(w * .8 / Math.Max(x1 - x0, 1e-4), h * .8 / Math.Max(y1 - y0, 1e-4)), MinScale, 256 * 1024);
        (_left, _top) = (w / 2 - (x0 + x1) / 2 * _scale, h / 2 - (y0 + y1) / 2 * _scale);
        KeepInside();
        _canvas.InvalidateVisual();
    }

    private void KeepInside()
    {
        _scale = Math.Clamp(_scale, MinScale, MaxScale);
        _left = Math.Clamp(_left, _canvas.Bounds.Width - _scale, 0);
        _top = Math.Clamp(_top, _canvas.Bounds.Height - _scale, 0);
    }

    private void Zoom(double factor, Point at)
    {
        if (_scale == 0) return;
        var next = Math.Clamp(_scale * factor, MinScale, MaxScale);
        var f = next / _scale;
        (_scale, _left, _top) = (next, at.X - (at.X - _left) * f, at.Y - (at.Y - _top) * f);
        _current = -1;
        KeepInside();
        _canvas.InvalidateVisual();
    }

    private void ZoomAtCenter(double factor) => Zoom(factor, new Point(_canvas.Bounds.Width / 2, _canvas.Bounds.Height / 2));

    // Drawing

    private void Draw(DrawingContext g)
    {
        static IBrush Brush(string light, string dark, bool isDark) => new SolidColorBrush(Color.Parse(isDark ? dark : light)).ToImmutable();
        var dark = ActualThemeVariant == ThemeVariant.Dark;
        var (sea, land, line, text) = (Brush("#BEDAEC", "#18222E", dark), Brush("#F3F0E6", "#3A4448", dark), Brush("#B0AA9E", "#687278", dark), Brush("#464A50", "#CDD2D6", dark));
        var (width, height) = (_canvas.Bounds.Width, _canvas.Bounds.Height);
        g.FillRectangle(sea, new Rect(0, 0, width, height));
        if (_shapes is not { } shapes || _world is null || _scale == 0) return;
        var pixel = 65535 / _scale; // one screen pixel in map units
        using (g.PushTransform(Matrix.CreateScale(1 / pixel, 1 / pixel) * Matrix.CreateTranslation(_left, _top)))
        {
            g.DrawGeometry(land, null, shapes[0]);
            g.DrawGeometry(sea, null, shapes[1]);
            g.DrawGeometry(null, new Pen(line, pixel), shapes[2]);
        }

        FormattedText Label(string s, double size, IBrush brush, FontWeight weight = FontWeight.Normal) =>
            new(s, CultureInfo.InvariantCulture, FlowDirection.LeftToRight, new Typeface(FontFamily, weight: weight), size, brush);
        var used = new List<Rect>();
        var zoom = Math.Log2(_scale / 256);
        foreach (var city in _world.Cities)
        {
            if (city.Rank > zoom - 1) break; // sorted by rank
            var p = new Point(city.X / 65535 * _scale + _left, city.Y / 65535 * _scale + _top);
            if (p.X < 0 || p.Y < 0 || p.X > width || p.Y > height) continue;
            var name = Label(city.Name, 11, text);
            var box = new Rect(p.X - 3, p.Y - 8, name.Width + 12, 17);
            if (used.Any(box.Intersects)) continue;
            used.Add(box);
            g.DrawEllipse(text, null, p, 2, 2);
            g.DrawText(name, new Point(p.X + 5, p.Y - name.Height / 2));
        }

        var accent = new SolidColorBrush(this.TryFindResource("SystemAccentColor", ActualThemeVariant, out var found) && found is Color c ? c : Colors.RoyalBlue).ToImmutable();
        for (var i = 0; i < Clusters.Count; i++)
        {
            var (p, r) = Marker(Clusters[i]);
            if (p.X < -r || p.Y < -r || p.X > width + r || p.Y > height + r) continue;
            g.DrawEllipse(accent, i == _current ? new Pen(Brushes.Orange, 4) : new Pen(Brushes.White, 2), p, r, r);
            if (Clusters[i].Assets.Count == 1) continue;
            var count = Label($"{Clusters[i].Assets.Count:N0}", 13, Brushes.White, FontWeight.SemiBold);
            g.DrawText(count, new Point(p.X - count.Width / 2, p.Y - count.Height / 2));
        }
    }

    private IReadOnlyList<MapCluster> Clusters
    {
        get
        {
            if (_clusterScale != _scale || _clusters.Count == 0) (_clusters, _clusterScale) = (MapModel.Group(_photos, _scale), _scale);
            return _clusters;
        }
    }

    private (Point Center, double Radius) Marker(MapCluster c) =>
        (new(c.X * _scale + _left, c.Y * _scale + _top), c.Assets.Count == 1 ? 8 : 13 + 3 * Math.Log10(c.Assets.Count));

    // Input

    private void OnMoved(object? sender, PointerEventArgs e)
    {
        if (_drag is not { } from) return;
        var to = e.GetPosition(_canvas);
        _moved += Math.Abs(to.X - from.X) + Math.Abs(to.Y - from.Y);
        (_left, _top, _drag) = (_left + to.X - from.X, _top + to.Y - from.Y, to);
        KeepInside();
        _canvas.InvalidateVisual();
    }

    private void OnReleased(object? sender, PointerReleasedEventArgs e)
    {
        var click = _drag is not null && _moved < 6;
        _drag = null;
        e.Pointer.Capture(null);
        if (!click) return;
        var p = e.GetPosition(_canvas);
        var hit = Clusters.Where(c => Marker(c) is var m && Point.Distance(m.Center, p) <= m.Radius + 3)
            .OrderBy(c => Point.Distance(Marker(c).Center, p)).FirstOrDefault();
        if (hit is not null) Open(hit);
    }

    private void Open(MapCluster c) =>
        _open(c.Assets.Count == 1 ? "1 photo on the map" : $"{c.Assets.Count:N0} photos on the map", c.Assets.OrderByDescending(a => a.takenAt ?? 0).ToArray());

    /// <summary>Arrows move the map, + and - zoom, N goes from marker to marker, Enter opens it.</summary>
    private void OnKey(object? sender, KeyEventArgs e)
    {
        e.Handled = true;
        switch (e.Key)
        {
            case Key.Left: _left += 80; break;
            case Key.Right: _left -= 80; break;
            case Key.Up: _top += 80; break;
            case Key.Down: _top -= 80; break;
            case var _ when e.IsPlus(): ZoomAtCenter(2); return;
            case var _ when e.IsMinus(): ZoomAtCenter(.5); return;
            case Key.N when Clusters.Count > 0:
                _current = (_current + 1) % Clusters.Count;
                (_left, _top) = (_canvas.Bounds.Width / 2 - Clusters[_current].X * _scale, _canvas.Bounds.Height / 2 - Clusters[_current].Y * _scale);
                break;
            case Key.Enter when ReferenceEquals(e.Source, this) && _current >= 0 && _current < Clusters.Count: Open(Clusters[_current]); return;
            default: e.Handled = false; return;
        }
        KeepInside();
        _canvas.InvalidateVisual();
    }
}
