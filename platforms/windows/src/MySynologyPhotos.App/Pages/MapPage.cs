using System.Numerics;
using Microsoft.Graphics.Canvas;
using Microsoft.Graphics.Canvas.Geometry;
using Microsoft.Graphics.Canvas.Text;
using Microsoft.Graphics.Canvas.UI.Xaml;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Input;
using Microsoft.UI.Xaml.Media;
using MySynologyPhotos.Map;
using Windows.Foundation;
using Windows.System;
using Windows.UI;

namespace MySynologyPhotos.Desktop;

/// <summary>
/// Photos on a world map that is part of the app. Nothing is asked from a map
/// service, so the places of the photos never leave this PC.
/// </summary>
internal sealed partial class MapPage : UserControl
{
    private const double MaxScale = 256 * 16384;
    private readonly CanvasControl _canvas = new();
    private readonly TextBlock _status = new() { Text = "Loading...", Style = (Style)Application.Current.Resources["SecondaryCaptionStyle"] };
    private readonly Action<string, IReadOnlyList<Asset>> _open;
    private static World? _world;
    private CanvasGeometry? _land, _lakes, _borders;
    private IReadOnlyList<MapPhoto> _photos = [];
    private IReadOnlyList<MapCluster> _clusters = [];
    private double _clusterScale;
    // The world is a square of _scale pixels; _left and _top are its position in the window.
    private double _scale, _left, _top;
    private Point? _drag;
    private double _moved;
    private int _current = -1;

    public MapPage(Services services, Space space, Action<string, IReadOnlyList<Asset>> open)
    {
        _open = open;
        AutomationProperties.SetAutomationId(this, "Map");
        AutomationProperties.SetName(this, "Map of your photos");
        IsTabStop = true;
        Button Tool(string text, string name, Action run)
        {
            var b = new Button { Content = text, Width = 40, Height = 40 };
            AutomationProperties.SetName(b, name);
            b.Click += (_, _) => run();
            return b;
        }
        var zoom = new StackPanel
        {
            Spacing = 4, Margin = new Thickness(16), HorizontalAlignment = HorizontalAlignment.Right, VerticalAlignment = VerticalAlignment.Bottom,
            Children = { Tool("+", "Zoom in", () => ZoomAtCenter(2)), Tool("\u2212", "Zoom out", () => ZoomAtCenter(.5)) },
        };
        var head = new StackPanel
        {
            Margin = new Thickness(16, 10, 16, 8),
            Children = { new TextBlock { Text = space == Space.Shared ? "Map of Shared" : "Map", Style = (Style)Application.Current.Resources["SubtitleTextBlockStyle"] }, _status },
        };
        Microsoft.UI.Xaml.Controls.Grid.SetRow(_canvas, 1);
        Microsoft.UI.Xaml.Controls.Grid.SetRow(zoom, 1);
        Content = new Microsoft.UI.Xaml.Controls.Grid
        {
            RowDefinitions = { new RowDefinition { Height = GridLength.Auto }, new RowDefinition() },
            Children = { head, _canvas, zoom },
        };
        _canvas.CreateResources += (_, _) => CreateShapes();
        _canvas.Draw += OnDraw;
        _canvas.SizeChanged += (_, e) => { if (_scale == 0) ShowAll(); else { KeepInside(); _canvas.Invalidate(); } };
        _canvas.PointerPressed += (_, e) => { Focus(FocusState.Pointer); _drag = e.GetCurrentPoint(_canvas).Position; _moved = 0; _canvas.CapturePointer(e.Pointer); };
        _canvas.PointerMoved += OnMoved;
        _canvas.PointerReleased += OnReleased;
        _canvas.PointerCaptureLost += (_, _) => _drag = null;
        _canvas.PointerWheelChanged += (_, e) =>
        {
            var p = e.GetCurrentPoint(_canvas);
            Zoom(p.Properties.MouseWheelDelta > 0 ? 1.4 : 1 / 1.4, p.Position);
            e.Handled = true;
        };
        KeyDown += OnKey;
        ActualThemeChanged += (_, _) => _canvas.Invalidate();
        // Win2D holds graphics memory until it is told to let go.
        Unloaded += (_, _) => { _canvas.RemoveFromVisualTree(); _land?.Dispose(); _lakes?.Dispose(); _borders?.Dispose(); };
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
            _world ??= await Task.Run(() => World.Load(Path.Combine(AppContext.BaseDirectory, "Assets", "world.bin")));
            if (_canvas.ReadyToDraw) CreateShapes();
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

    // Position

    private double MinScale => Math.Max(256, Math.Max(_canvas.ActualWidth, _canvas.ActualHeight));

    /// <summary>Starts with all photos in the window.</summary>
    private void ShowAll()
    {
        var (w, h) = (_canvas.ActualWidth, _canvas.ActualHeight);
        if (w <= 0 || h <= 0) return;
        var (x0, x1, y0, y1) = _photos.Count == 0 ? (0.0, 1.0, .2, .7)
            : (_photos.Min(p => p.X), _photos.Max(p => p.X), _photos.Min(p => p.Y), _photos.Max(p => p.Y));
        _scale = Math.Clamp(Math.Min(w * .8 / Math.Max(x1 - x0, 1e-4), h * .8 / Math.Max(y1 - y0, 1e-4)), MinScale, 256 * 1024);
        (_left, _top) = (w / 2 - (x0 + x1) / 2 * _scale, h / 2 - (y0 + y1) / 2 * _scale);
        KeepInside();
        _canvas.Invalidate();
    }

    private void KeepInside()
    {
        _scale = Math.Clamp(_scale, MinScale, MaxScale);
        _left = Math.Clamp(_left, _canvas.ActualWidth - _scale, 0);
        _top = Math.Clamp(_top, _canvas.ActualHeight - _scale, 0);
    }

    private void Zoom(double factor, Point at)
    {
        var next = Math.Clamp(_scale * factor, MinScale, MaxScale);
        var f = next / _scale;
        (_scale, _left, _top) = (next, at.X - (at.X - _left) * f, at.Y - (at.Y - _top) * f);
        _current = -1;
        KeepInside();
        _canvas.Invalidate();
    }

    private void ZoomAtCenter(double factor) => Zoom(factor, new Point(_canvas.ActualWidth / 2, _canvas.ActualHeight / 2));

    // Drawing

    private void CreateShapes()
    {
        if (_world is not { } world) return;
        CanvasGeometry Shape(int kind)
        {
            using var path = new CanvasPathBuilder(_canvas);
            path.SetFilledRegionDetermination(CanvasFilledRegionDetermination.Alternate);
            foreach (var line in world.Lines.Where(l => l.Kind == kind))
            {
                path.BeginFigure(line.Points[0]);
                foreach (var p in line.Points.AsSpan(1)) path.AddLine(p);
                path.EndFigure(kind == 2 ? CanvasFigureLoop.Open : CanvasFigureLoop.Closed);
            }
            return CanvasGeometry.CreatePath(path);
        }
        (_land, _lakes, _borders) = (Shape(0), Shape(1), Shape(2));
        _canvas.Invalidate();
    }

    private void OnDraw(CanvasControl sender, CanvasDrawEventArgs e)
    {
        var dark = ActualTheme == ElementTheme.Dark;
        var (sea, land, line, text) = dark
            ? (Color.FromArgb(255, 24, 34, 46), Color.FromArgb(255, 58, 68, 72), Color.FromArgb(255, 104, 114, 120), Color.FromArgb(255, 205, 210, 214))
            : (Color.FromArgb(255, 190, 218, 236), Color.FromArgb(255, 243, 240, 230), Color.FromArgb(255, 176, 170, 158), Color.FromArgb(255, 70, 74, 80));
        var g = e.DrawingSession;
        g.Clear(sea);
        if (_land is null || _world is null || _scale == 0) return;
        var pixel = (float)(65535 / _scale); // one screen pixel in map units
        g.Transform = Matrix3x2.CreateScale(1 / pixel) * Matrix3x2.CreateTranslation((float)_left, (float)_top);
        g.FillGeometry(_land, land);
        g.FillGeometry(_lakes, sea);
        g.DrawGeometry(_borders, line, pixel);
        g.Transform = Matrix3x2.Identity;

        using var small = new CanvasTextFormat { FontSize = 11, FontFamily = "Segoe UI", WordWrapping = CanvasWordWrapping.NoWrap };
        var used = new List<Rect>();
        var zoom = Math.Log2(_scale / 256);
        foreach (var city in _world.Cities)
        {
            if (city.Rank > zoom - 1) break; // sorted by rank
            var p = new Vector2((float)(city.X / 65535 * _scale + _left), (float)(city.Y / 65535 * _scale + _top));
            if (p.X < 0 || p.Y < 0 || p.X > sender.ActualWidth || p.Y > sender.ActualHeight) continue;
            var box = new Rect(p.X - 3, p.Y - 8, city.Name.Length * 6.5 + 14, 17);
            if (used.Any(r => r.X < box.Right && box.X < r.Right && r.Y < box.Bottom && box.Y < r.Bottom)) continue;
            used.Add(box);
            g.FillCircle(p, 2, text);
            g.DrawText(city.Name, p + new Vector2(5, -8), text, small);
        }

        using var count = new CanvasTextFormat
        { FontSize = 13, FontFamily = "Segoe UI Semibold", HorizontalAlignment = CanvasHorizontalAlignment.Center, VerticalAlignment = CanvasVerticalAlignment.Center };
        var accent = (Color)Application.Current.Resources["SystemAccentColor"];
        for (var i = 0; i < Clusters.Count; i++)
        {
            var (p, r) = Marker(Clusters[i]);
            if (p.X < -r || p.Y < -r || p.X > sender.ActualWidth + r || p.Y > sender.ActualHeight + r) continue;
            g.FillCircle(p, r, accent);
            g.DrawCircle(p, r, i == _current ? Microsoft.UI.Colors.Orange : Microsoft.UI.Colors.White, i == _current ? 4 : 2);
            if (Clusters[i].Assets.Count > 1) g.DrawText($"{Clusters[i].Assets.Count:N0}", p, Microsoft.UI.Colors.White, count);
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

    private (Vector2 Center, float Radius) Marker(MapCluster c) =>
        (new((float)(c.X * _scale + _left), (float)(c.Y * _scale + _top)), c.Assets.Count == 1 ? 8 : 13 + 3 * MathF.Log10(c.Assets.Count));

    // Input

    private void OnMoved(object sender, PointerRoutedEventArgs e)
    {
        if (_drag is not { } from) return;
        var to = e.GetCurrentPoint(_canvas).Position;
        _moved += Math.Abs(to.X - from.X) + Math.Abs(to.Y - from.Y);
        (_left, _top, _drag) = (_left + to.X - from.X, _top + to.Y - from.Y, to);
        KeepInside();
        _canvas.Invalidate();
    }

    private void OnReleased(object sender, PointerRoutedEventArgs e)
    {
        var click = _drag is not null && _moved < 6;
        _drag = null;
        _canvas.ReleasePointerCapture(e.Pointer);
        if (!click) return;
        var p = e.GetCurrentPoint(_canvas).Position.ToVector2();
        var hit = Clusters.Where(c => Marker(c) is var m && Vector2.Distance(m.Center, p) <= m.Radius + 3)
            .OrderBy(c => Vector2.Distance(Marker(c).Center, p)).FirstOrDefault();
        if (hit is not null) Open(hit);
    }

    private void Open(MapCluster c) =>
        _open(c.Assets.Count == 1 ? "1 photo on the map" : $"{c.Assets.Count:N0} photos on the map", c.Assets.OrderByDescending(a => a.takenAt ?? 0).ToArray());

    /// <summary>Arrows move the map, + and - zoom, N goes from marker to marker, Enter opens it.</summary>
    private void OnKey(object sender, KeyRoutedEventArgs e)
    {
        e.Handled = true;
        switch (e.Key)
        {
            case VirtualKey.Left: _left += 80; break;
            case VirtualKey.Right: _left -= 80; break;
            case VirtualKey.Up: _top += 80; break;
            case VirtualKey.Down: _top -= 80; break;
            case VirtualKey.Add or (VirtualKey)187: ZoomAtCenter(2); return;
            case VirtualKey.Subtract or (VirtualKey)189: ZoomAtCenter(.5); return;
            case VirtualKey.N when Clusters.Count > 0:
                _current = (_current + 1) % Clusters.Count;
                (_left, _top) = (_canvas.ActualWidth / 2 - Clusters[_current].X * _scale, _canvas.ActualHeight / 2 - Clusters[_current].Y * _scale);
                break;
            case VirtualKey.Enter when ReferenceEquals(e.OriginalSource, this) && _current >= 0 && _current < Clusters.Count: Open(Clusters[_current]); return;
            default: e.Handled = false; return;
        }
        KeepInside();
        _canvas.Invalidate();
    }

    /// <summary>The file made by scripts/windows/build-map-data.mjs, which describes the format.</summary>
    private sealed record World(IReadOnlyList<(int Kind, Vector2[] Points)> Lines, IReadOnlyList<(string Name, double X, double Y, int Rank)> Cities)
    {
        public static World Load(string path)
        {
            using var r = new BinaryReader(File.OpenRead(path));
            var lines = new (int, Vector2[])[r.ReadInt32()];
            for (var i = 0; i < lines.Length; i++)
            {
                var kind = r.ReadByte();
                var points = new Vector2[r.ReadInt32()];
                for (var j = 0; j < points.Length; j++) points[j] = new Vector2(r.ReadUInt16(), r.ReadUInt16());
                lines[i] = (kind, points);
            }
            var cities = new (string Name, double X, double Y, int Rank)[r.ReadInt32()];
            for (var i = 0; i < cities.Length; i++)
            {
                var (x, y, rank) = (r.ReadUInt16(), r.ReadUInt16(), r.ReadByte());
                cities[i] = (System.Text.Encoding.UTF8.GetString(r.ReadBytes(r.ReadByte())), x, y, rank);
            }
            return new World(lines, cities.OrderBy(c => c.Rank).ToArray());
        }
    }
}
