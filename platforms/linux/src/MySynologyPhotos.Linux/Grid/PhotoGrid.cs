using Avalonia;
using Avalonia.Automation;
using Avalonia.Automation.Peers;
using Avalonia.Controls;
using Avalonia.Controls.Primitives;
using Avalonia.Input;
using Avalonia.Layout;
using Avalonia.Media;
using Avalonia.Threading;
using MySynologyPhotos.Library;

namespace MySynologyPhotos.Desktop;

/// <summary>
/// The photo grid. Only the cells in and near the window exist, placed by
/// <see cref="GridLayout"/>, so 100,000 photos cost the same as 100.
/// </summary>
public sealed class PhotoGrid : UserControl
{
    private readonly Canvas _canvas = new() { Background = Brushes.Transparent };
    private readonly ScrollViewer _scroll;
    private readonly YearBar _years;
    private readonly Border _marquee;
    private readonly Dictionary<int, PhotoCell> _cells = [];
    private readonly Stack<PhotoCell> _spare = [];
    private readonly Dictionary<int, TextBlock> _headers = [];
    private Services? _services;
    private PhotoSource? _source;
    private GridLayout _layout = new([], 0, 800, 160);
    private double _cellSize = 160;
    /// <summary>Where a selection rectangle began.</summary>
    private Point? _pressed;
    /// <summary>A press on a selected photo, which can become a drag to another program.</summary>
    private PointerPressedEventArgs? _dragStart;
    /// <summary>A plain click on one of several selected photos. It selects only that one when the button comes up, so a drag can take them all.</summary>
    private int _clicked = -1;
    private bool _isFocusShown;
    private readonly TextBlock _pinnedDay = Ui.Strong();
    private readonly Border _pinned;
    private HashSet<int> _beforeMarquee = [];
    /// <summary>The wait for the end of the list, for a selection up to it. Null when there is none, or something else came first.</summary>
    private object? _findingEnd;

    public Selection Selection { get; }
    /// <summary>The list the selection was made on, see <see cref="PhotoSource.Generation"/>.</summary>
    public int SelectionGeneration { get; private set; }
    public event Action<int>? Opened;
    public event Action? DeleteRequested;
    /// <summary>The user wants everything up to the end selected, and the end is not known yet.</summary>
    public bool IsFindingEnd => _findingEnd is not null;
    public event Action? FindingEndChanged;
    /// <summary>The end could not be found, so nothing was selected.</summary>
    public event Action? EndNotFound;
    /// <summary>Right click or the menu key: where to show the menu, whether at the pointer, and whether it is about the selected photos.</summary>
    public event Action<Control, bool, bool>? MenuRequested;
    /// <summary>What a drag of the selected photos carries. Null when there is nothing to drag yet.</summary>
    public Func<Task<DataTransfer?>>? DragRequested { get; set; }

    public PhotoGrid()
    {
        // What the cell shows, not what the list holds at that place by now.
        Selection = new Selection { Identify = i => _cells.GetValueOrDefault(i)?.Asset?.id };
        _marquee = new Border
        {
            BorderThickness = new Thickness(1), IsVisible = false, IsHitTestVisible = false, ZIndex = 10,
            Background = new SolidColorBrush(Color.FromArgb(50, 90, 140, 220)),
        }.Paint(BorderBrushProperty, Ui.Accent);
        _canvas.Children.Add(_marquee);
        _scroll = new ScrollViewer { Content = _canvas, VerticalScrollBarVisibility = ScrollBarVisibility.Hidden, HorizontalScrollBarVisibility = ScrollBarVisibility.Disabled };
        _years = new YearBar { MonthAt = MonthAt, HorizontalAlignment = HorizontalAlignment.Right };
        _years.ScrollRequested += ScrollTo;
        _pinned = new Border
        {
            Child = _pinnedDay, IsHitTestVisible = false, IsVisible = false, HorizontalAlignment = HorizontalAlignment.Left, VerticalAlignment = VerticalAlignment.Top,
            BorderThickness = new Thickness(1), CornerRadius = new CornerRadius(6), Padding = new Thickness(10, 4, 10, 5), Margin = new Thickness(12, 6, 0, 0),
        }.Paint(BackgroundProperty, Ui.Card).Paint(BorderBrushProperty, Ui.Line);
        AutomationProperties.SetAccessibilityView(_pinnedDay, AccessibilityView.Raw); // the heading in the list says it already
        Content = new Panel { Children = { _scroll, _years, _pinned } };
        (Focusable, FocusAdorner) = (true, null);
        this.Id("PhotoGrid", "Photos");

        _scroll.ScrollChanged += (_, _) => Realize();
        // Later, because the size of the canvas cannot change in the middle of a layout.
        _scroll.SizeChanged += (_, _) => Dispatcher.UIThread.Post(() => Relayout(keepPlace: true), DispatcherPriority.Render);
        Selection.Changed += () => { StopFindingEnd(); UpdateStates(); }; // also when the list starts again
        GotFocus += (_, e) => { _isFocusShown = e.NavigationMethod != NavigationMethod.Pointer; UpdateStates(); };
        LostFocus += (_, _) => { _isFocusShown = false; UpdateStates(); };
        _canvas.PointerPressed += OnPressed;
        _canvas.PointerMoved += OnMoved;
        _canvas.PointerReleased += OnReleased;
        _canvas.PointerCaptureLost += (_, _) => { _clicked = -1; _dragStart = null; EndMarquee(); };
        _canvas.DoubleTapped += (_, e) => { if (HitTest(e.GetPosition(_canvas)) is >= 0 and var i) Open(i); };
        AddHandler(PointerWheelChangedEvent, OnWheel, Avalonia.Interactivity.RoutingStrategies.Tunnel); // before the scroll viewer takes it
        KeyDown += OnKey;
        ContextRequested += OnContext;
    }

    public void Attach(Services services, PhotoSource source)
    {
        (_services, _source) = (services, source);
        _cellSize = services.Settings.ThumbnailSize;
        source.Restarted += () => { SelectionGeneration = source.Generation; Selection.Reset(); };
        source.LayoutChanged += () => Relayout(keepPlace: true);
        source.ItemsLoaded += (first, count) =>
        {
            foreach (var (index, cell) in _cells) if (index >= first && index < first + count) Fill(cell);
        };
    }

    /// <summary>The wanted cell size. Raised by Ctrl and the mouse wheel too.</summary>
    public double CellSize
    {
        get => _cellSize;
        set
        {
            value = Math.Clamp(value, SmallestCell, LargestCell);
            if (Math.Abs(value - _cellSize) < 1) return;
            _cellSize = value;
            Relayout(keepPlace: true);
            CellSizeChanged?.Invoke();
        }
    }
    public event Action? CellSizeChanged;
    public const double SmallestCell = 60, LargestCell = 400, ZoomStep = 1.15;

    public void ScrollToTop() => ScrollTo(0);

    public void BringIntoView(int index)
    {
        if (index < 0 || index >= _layout.Count) return;
        var r = _layout.RectOf(index);
        var (top, height) = (_scroll.Offset.Y, _scroll.Viewport.Height);
        if (r.Y - GridLayout.HeaderHeight < top) ScrollTo(r.Y - GridLayout.HeaderHeight);
        else if (r.Y + r.Size > top + height) ScrollTo(r.Y + r.Size + GridLayout.Gap - height);
    }

    private void ScrollTo(double y) => _scroll.Offset = new Vector(0, Math.Max(0, y));

    private void Relayout(bool keepPlace)
    {
        var (width, height) = (_scroll.Bounds.Width, _scroll.Bounds.Height);
        if (_source is null || width <= 0) return;
        // Keep the first visible photo where it is when the window or the zoom changes.
        var top = _scroll.Offset.Y;
        var anchor = keepPlace && top > 0 && _layout.Count > 0 ? _layout.Visible(top, top + 1).First : -1;
        var offset = anchor >= 0 ? _layout.RectOf(anchor).Y - top : 0;

        var old = _layout;
        _layout = new GridLayout(_source.Days, _source.Count, width - 56, _cellSize);
        foreach (var cell in _cells.Values) Recycle(cell);
        _cells.Clear();
        foreach (var header in _headers.Values) _canvas.Children.Remove(header);
        _headers.Clear();
        (_canvas.Width, _canvas.Height) = (width, Math.Max(_layout.Height, height));
        _scroll.UpdateLayout(); // before this the scroll viewer refuses places below the old end
        if (anchor >= 0 && anchor < _layout.Count && (old.CellSize != _layout.CellSize || old.Columns != _layout.Columns))
            ScrollTo(_layout.RectOf(anchor).Y - offset);
        _years.Set(_layout.Height, height, _scroll.Offset.Y, Years());
        Realize();
    }

    /// <summary>Makes the cells near the window and gives the others back.</summary>
    private void Realize()
    {
        if (_source is null) return;
        var height = _scroll.Bounds.Height;
        var (top, bottom) = (_scroll.Offset.Y - height / 2, _scroll.Offset.Y + height * 1.5);
        var (first, last) = _layout.Count == 0 ? (0, -1) : _layout.Visible(Math.Max(0, top), bottom);

        foreach (var (index, cell) in _cells.Where(c => c.Key < first || c.Key > last).ToArray())
        {
            _cells.Remove(index);
            Recycle(cell);
        }
        for (var i = first; i <= last; i++)
        {
            if (_cells.ContainsKey(i)) continue;
            if (!_spare.TryPop(out var cell)) _canvas.Children.Add(cell = NewCell());
            cell.IsVisible = true;
            cell.Place(i, _layout.Count, _layout.RectOf(i));
            _cells[i] = cell;
            Fill(cell);
            cell.SetState(Selection.Contains(i), _isFocusShown && Selection.Focus == i);
        }

        var wanted = _layout.Headers(Math.Max(0, top), bottom).ToDictionary(h => h.Section, h => h.Y);
        foreach (var (section, header) in _headers.Where(h => !wanted.ContainsKey(h.Key)).ToArray())
        {
            _headers.Remove(section);
            _canvas.Children.Remove(header);
        }
        foreach (var (section, y) in wanted)
        {
            if (_headers.ContainsKey(section)) continue;
            var header = Ui.Strong(GridLayout.DayTitle(_layout.Days[section].dayStart));
            header.IsHitTestVisible = false;
            AutomationProperties.SetHeadingLevel(header, 2);
            Canvas.SetLeft(header, GridLayout.Margin);
            Canvas.SetTop(header, y + 16);
            _headers[section] = header;
            _canvas.Children.Add(header);
        }
        PinDay();
        _years.Set(_layout.Height, height, _scroll.Offset.Y);
        _ = _source.EnsureAsync(first, last);
    }

    /// <summary>The day of the first row stays readable after its heading scrolled away, until the next heading arrives.</summary>
    private void PinDay()
    {
        var top = _scroll.Offset.Y;
        var show = false;
        if (_layout.Days.Count > 0 && _layout.Count > 0)
        {
            var day = Math.Min(_layout.SectionAt(top), _layout.Days.Count - 1);
            show = top > _layout.HeaderTop(day) + 12 && (day == _layout.Days.Count - 1 || _layout.HeaderTop(day + 1) - top > 40);
            if (show) _pinnedDay.Text = GridLayout.DayTitle(_layout.Days[day].dayStart);
        }
        _pinned.IsVisible = show;
    }

    private PhotoCell NewCell() => new()
    {
        OpenRequested = Open,
        SelectRequested = (i, add) => { if (add) Selection.Toggle(i); else Selection.Only(i); },
    };

    private void Open(int index)
    {
        StopFindingEnd();
        Opened?.Invoke(index);
    }

    /// <summary>
    /// Selects up to the end. The NAS gives no total for albums, Favorites and
    /// searches, so the end has to be found first, and the user can go on meanwhile.
    /// </summary>
    private async void SelectToEnd(Action select)
    {
        var mine = _findingEnd = new object();
        var end = _source!.LoadToEndAsync();
        if (!end.IsCompleted) FindingEndChanged?.Invoke();
        var found = await end;
        if (_findingEnd != mine) return;
        StopFindingEnd();
        if (found) select(); else EndNotFound?.Invoke();
    }

    private void StopFindingEnd()
    {
        if (!IsFindingEnd) return;
        _findingEnd = null;
        FindingEndChanged?.Invoke();
    }

    private void Fill(PhotoCell cell) => cell.Show(_source![cell.Index], _source.Query.Home, _services!.Thumbnails);

    private void Recycle(PhotoCell cell)
    {
        cell.Release();
        cell.IsVisible = false;
        _spare.Push(cell);
    }

    private void UpdateStates()
    {
        foreach (var (index, cell) in _cells) cell.SetState(Selection.Contains(index), _isFocusShown && Selection.Focus == index);
    }

    private List<(string, double)> Years()
    {
        var years = new List<(string, double)>();
        var last = "";
        for (var s = 0; s < _layout.Days.Count; s++)
        {
            var year = GridLayout.MonthTitle(_layout.Days[s].dayStart).Split(' ')[^1];
            if (year == last || year == "Date") continue;
            years.Add((last = year, _layout.HeaderTop(s)));
        }
        return years;
    }

    private string MonthAt(double y)
    {
        if (_layout.Days.Count == 0) return "";
        var first = _layout.Visible(y, y + 1).First;
        return GridLayout.MonthTitle(_layout.Days[_layout.SectionOf(first)].dayStart);
    }

    // Mouse and touch

    private int HitTest(Point p) => _layout.IndexAt(p.X, p.Y);

    private void OnPressed(object? sender, PointerPressedEventArgs e)
    {
        var point = e.GetCurrentPoint(_canvas);
        if (!point.Properties.IsLeftButtonPressed) return;
        Focus(NavigationMethod.Pointer);
        StopFindingEnd();
        var (shift, control) = (e.KeyModifiers.HasFlag(KeyModifiers.Shift), e.KeyModifiers.HasFlag(KeyModifiers.Control));
        var index = HitTest(point.Position);
        if (index >= 0)
        {
            if (shift) Selection.ExtendTo(index);
            else if (control) Selection.Toggle(index);
            else if (Selection.Count > 1 && Selection.Contains(index)) _clicked = index;
            else Selection.Only(index);
            if (e.Pointer.Type == PointerType.Mouse && Selection.Contains(index)) _dragStart = e;
            return;
        }
        // From an empty place a mouse draws a selection rectangle. Touch scrolls.
        if (e.Pointer.Type != PointerType.Mouse) return;
        _beforeMarquee = control ? [.. Selection.Items] : [];
        if (_beforeMarquee.Count == 0) Selection.Clear();
        _pressed = point.Position;
        e.Pointer.Capture(_canvas);
    }

    private void OnMoved(object? sender, PointerEventArgs e)
    {
        var to = e.GetPosition(_canvas);
        if (_dragStart is { } press)
        {
            var moved = to - press.GetPosition(_canvas);
            if (Math.Abs(moved.X) + Math.Abs(moved.Y) > 8) { _dragStart = null; _clicked = -1; DragAsync(press); }
            return;
        }
        if (_pressed is not { } from) return;
        var (left, top) = (Math.Min(from.X, to.X), Math.Min(from.Y, to.Y));
        var (width, height) = (Math.Abs(from.X - to.X), Math.Abs(from.Y - to.Y));
        if (width + height < 6) return;
        _marquee.IsVisible = true;
        (_marquee.Width, _marquee.Height) = (width, height);
        Canvas.SetLeft(_marquee, left);
        Canvas.SetTop(_marquee, top);
        Selection.Replace(_beforeMarquee.Concat(_layout.Count == 0 ? [] : _layout.Inside(left, top, left + width, top + height)));
        var y = to.Y - _scroll.Offset.Y;
        if (y > _scroll.Viewport.Height - 24) ScrollTo(_scroll.Offset.Y + 24);
        else if (y < 24) ScrollTo(_scroll.Offset.Y - 24);
    }

    private bool _isDown;

    private async void DragAsync(PointerPressedEventArgs press)
    {
        if (DragRequested is null) return;
        _isDown = true;
        var data = await DragRequested();
        if (data is null || !_isDown) return; // the button came up while the copies were made
        await DragDrop.DoDragDropAsync(press, data, DragDropEffects.Copy);
    }

    private void OnReleased(object? sender, PointerReleasedEventArgs e)
    {
        if (_clicked >= 0 && HitTest(e.GetPosition(_canvas)) == _clicked && Selection.Contains(_clicked)) Selection.Only(_clicked);
        (_clicked, _dragStart, _isDown) = (-1, null, false);
        EndMarquee();
        e.Pointer.Capture(null);
    }

    private void EndMarquee()
    {
        _pressed = null;
        _marquee.IsVisible = false;
    }

    private void OnWheel(object? sender, PointerWheelEventArgs e)
    {
        if (!e.KeyModifiers.HasFlag(KeyModifiers.Control) || e.Delta.Y == 0) return;
        CellSize *= e.Delta.Y > 0 ? ZoomStep : 1 / ZoomStep;
        e.Handled = true;
    }

    private void OnKey(object? sender, KeyEventArgs e)
    {
        var (control, shift) = (e.Has(KeyModifiers.Control), e.Has(KeyModifiers.Shift));
        GridMove? move = e.Key switch
        {
            Key.Left => GridMove.Left, Key.Right => GridMove.Right, Key.Up => GridMove.Up, Key.Down => GridMove.Down,
            Key.PageUp => GridMove.PageUp, Key.PageDown => GridMove.PageDown, Key.Home => GridMove.Start, Key.End => GridMove.End,
            _ => null,
        };
        e.Handled = true;
        if (move == GridMove.End && shift) SelectToEnd(() =>
        {
            if (_source!.Count == 0) return;
            Selection.ExtendTo(_source.Count - 1);
            BringIntoView(_source.Count - 1);
        });
        else if (move is { } m)
        {
            var to = _layout.Move(Selection.Focus, m, _scroll.Viewport.Height);
            if (to < 0) return;
            _isFocusShown = true;
            if (shift) Selection.ExtendTo(to); else if (control) Selection.MoveTo(to); else Selection.Only(to);
            BringIntoView(to);
        }
        else if (e.Key is Key.Enter or Key.Space && Selection.Focus >= 0)
        {
            if (Ui.IsHeld) return; // held down: it opened already, or it just closed the viewer
            if (control) Selection.Toggle(Selection.Focus); else Open(Selection.Focus);
        }
        else if (e.Key == Key.Delete && Selection.Count > 0)
        {
            if (Ui.IsHeld) return;
            StopFindingEnd();
            DeleteRequested?.Invoke();
        }
        else if (e.Key == Key.A && control) SelectToEnd(() => Selection.All(_source!.Count));
        else if (e.Key == Key.Escape && (Selection.Count > 0 || IsFindingEnd)) Selection.Clear();
        else e.Handled = false;
    }

    /// <summary>The right mouse button, a long touch, the menu key and Shift+F10.</summary>
    private void OnContext(object? sender, ContextRequestedEventArgs e)
    {
        e.Handled = true;
        StopFindingEnd(); // the menu is about what is selected now
        if (e.TryGetPosition(_canvas, out var p))
        {
            var index = HitTest(p);
            if (index >= 0 && !Selection.Contains(index)) Selection.Only(index);
            MenuRequested?.Invoke(_canvas, true, index >= 0);
        }
        else if (_cells.TryGetValue(Selection.Focus, out var cell))
        {
            if (!Selection.Contains(Selection.Focus)) Selection.Only(Selection.Focus); // the menu is about the photo it opens on
            MenuRequested?.Invoke(cell, false, Selection.Count > 0);
        }
    }
}
