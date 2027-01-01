using Microsoft.UI.Input;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Controls.Primitives;
using Microsoft.UI.Xaml.Input;
using Microsoft.UI.Xaml.Media;
using MySynologyPhotos.Library;
using Windows.ApplicationModel.DataTransfer;
using Windows.Foundation;
using Windows.System;
using Windows.UI.Core;

namespace MySynologyPhotos.Desktop;

/// <summary>
/// The photo grid. Only the cells in and near the window exist, placed by
/// <see cref="GridLayout"/>, so 100,000 photos cost the same as 100.
/// </summary>
public sealed partial class PhotoGrid : UserControl
{
    private readonly Canvas _canvas = new() { Background = new SolidColorBrush(Microsoft.UI.Colors.Transparent) };
    private readonly ScrollView _scroll;
    private readonly AnnotatedScrollBar _years = new() { HorizontalAlignment = HorizontalAlignment.Right, Margin = new Thickness(0, 0, 8, 0) };
    private readonly Border _marquee;
    private readonly Dictionary<int, PhotoCell> _cells = [];
    private readonly Stack<PhotoCell> _spare = [];
    private readonly Dictionary<int, TextBlock> _headers = [];
    private Services? _services;
    private PhotoSource? _source;
    private GridLayout _layout = new([], 0, 800, 160);
    private double _cellSize = 160;
    private Point? _pressed;
    /// <summary>A plain click on one of several selected photos. It selects only that one when the button comes up, so a drag can take them all.</summary>
    private int _clicked = -1;
    private readonly TextBlock _pinnedDay = new() { Style = (Style)Application.Current.Resources["BodyStrongTextBlockStyle"] };
    private readonly Border _pinned;
    private HashSet<int> _beforeMarquee = [];
    /// <summary>The last "select all" while it looks for the end of the list.</summary>
    private object? _selectingAll;
    /// <summary>The scroll to the top that the scroll view has not carried out yet, or -1.</summary>
    private int _toTop = -1;
    /// <summary>
    /// Where the view is, or is about to be after <see cref="ScrollToTop"/>. The scroll view tells its old place
    /// for some frames more, and a new list that arrives meanwhile would load its photos there.
    /// </summary>
    private double Offset => _toTop >= 0 ? 0 : _scroll.VerticalOffset;

    public Selection Selection { get; }
    /// <summary>The list the selection was made on, see <see cref="PhotoSource.Generation"/>.</summary>
    public int SelectionGeneration { get; private set; }
    public event Action<int>? Opened;
    public event Action? DeleteRequested;
    /// <summary>The end of the list could not be found, so nothing was selected.</summary>
    public event Action? SelectAllFailed;
    /// <summary>Right click or the menu key, with the place to show the menu and whether it is about the selected photos.</summary>
    public event Action<FrameworkElement, Point, bool>? MenuRequested;
    /// <summary>Fills in what a drag of the selected photos carries. False stops the drag.</summary>
    public Func<DataPackage, Task<bool>>? DragRequested { get; set; }

    public PhotoGrid()
    {
        // What the cell shows, not what the list holds at that place by now.
        Selection = new Selection { Identify = i => _cells.GetValueOrDefault(i)?.Asset?.id };
        _marquee = new Border
        {
            BorderThickness = new Thickness(1), Visibility = Visibility.Collapsed, IsHitTestVisible = false,
            Style = (Style)Application.Current.Resources["AccentFrameStyle"],
            Background = new SolidColorBrush(Windows.UI.Color.FromArgb(50, 90, 140, 220)),
        };
        Canvas.SetZIndex(_marquee, 10);
        _canvas.Children.Add(_marquee);
        _scroll = new ScrollView
        {
            Content = _canvas, ContentOrientation = ScrollingContentOrientation.Vertical,
            VerticalScrollBarVisibility = ScrollingScrollBarVisibility.Hidden, IsTabStop = false,
        };
        _pinned = new Border
        {
            Child = _pinnedDay, Style = (Style)Application.Current.Resources["PinnedStyle"], IsHitTestVisible = false, Visibility = Visibility.Collapsed,
            HorizontalAlignment = HorizontalAlignment.Left, VerticalAlignment = VerticalAlignment.Top,
        };
        AutomationProperties.SetAccessibilityView(_pinnedDay, Microsoft.UI.Xaml.Automation.Peers.AccessibilityView.Raw); // the heading in the list says it already
        Content = new Microsoft.UI.Xaml.Controls.Grid { Children = { _scroll, _years, _pinned } };
        IsTabStop = true;
        UseSystemFocusVisuals = false;
        AutomationProperties.SetName(this, "Photos");
        AutomationProperties.SetAutomationId(this, "PhotoGrid");

        _scroll.ViewChanged += (_, _) => Realize();
        _scroll.ScrollCompleted += (_, e) => { if (e.CorrelationId == _toTop) { _toTop = -1; Realize(); } }; // also when the user scrolled meanwhile
        _scroll.SizeChanged += (_, _) => Relayout(keepPlace: true);
        // The scroll view has a template that must exist before the bar can drive it.
        _scroll.Loaded += (_, _) => { if (_scroll.ScrollPresenter is { } p) p.VerticalScrollController = _years.ScrollController; };
        _years.DetailLabelRequested += (_, e) => e.Content = MonthAt(e.ScrollOffset);
        Selection.Changed += UpdateStates;
        Selection.Changed += StopSelectingAll;
        GotFocus += (_, _) => UpdateStates();
        LostFocus += (_, _) => UpdateStates();
        _canvas.PointerPressed += OnPressed;
        _canvas.PointerMoved += OnMoved;
        _canvas.PointerReleased += OnReleased;
        _canvas.PointerCaptureLost += (_, _) => EndMarquee();
        _canvas.PointerCanceled += (_, _) => _clicked = -1;
        _canvas.DoubleTapped += (_, e) => { if (HitTest(e.GetPosition(_canvas)) is >= 0 and var i) Opened?.Invoke(i); };
        _canvas.RightTapped += OnRightTapped;
        _canvas.PointerWheelChanged += OnWheel;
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

    public void ScrollToTop() => _toTop = ScrollTo(0);

    public void BringIntoView(int index)
    {
        if (index < 0 || index >= _layout.Count) return;
        var r = _layout.RectOf(index);
        var (top, height) = (Offset, _scroll.ViewportHeight);
        if (r.Y - GridLayout.HeaderHeight < top) ScrollTo(r.Y - GridLayout.HeaderHeight);
        else if (r.Y + r.Size > top + height) ScrollTo(r.Y + r.Size + GridLayout.Gap - height);
    }

    private int ScrollTo(double y)
    {
        _toTop = -1;
        return _scroll.ScrollTo(0, Math.Max(0, y), new ScrollingScrollOptions(ScrollingAnimationMode.Disabled));
    }

    private void Relayout(bool keepPlace)
    {
        if (_source is null || _scroll.ViewportWidth <= 0) return;
        // Keep the first visible photo where it is when the window or the zoom changes.
        var top = Offset;
        var anchor = keepPlace && top > 0 && _layout.Count > 0 ? _layout.Visible(top, top + 1).First : -1;
        var offset = anchor >= 0 ? _layout.RectOf(anchor).Y - top : 0;

        var old = _layout;
        _layout = new GridLayout(_source.Days, _source.Count, _scroll.ViewportWidth - 40, _cellSize);
        _canvas.Height = Math.Max(_layout.Height, _scroll.ViewportHeight);
        _canvas.Width = _scroll.ViewportWidth;
        foreach (var cell in _cells.Values) Recycle(cell);
        _cells.Clear();
        foreach (var header in _headers.Values) _canvas.Children.Remove(header);
        _headers.Clear();
        LabelYears();
        if (anchor >= 0 && anchor < _layout.Count && (old.CellSize != _layout.CellSize || old.Columns != _layout.Columns))
        {
            _canvas.UpdateLayout();
            ScrollTo(_layout.RectOf(anchor).Y - offset);
        }
        Realize();
    }

    /// <summary>Makes the cells near the window and gives the others back.</summary>
    private void Realize()
    {
        if (_source is null) return;
        var height = _scroll.ViewportHeight;
        var (top, bottom) = (Offset - height / 2, Offset + height * 1.5);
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
            cell.Visibility = Visibility.Visible;
            cell.Place(i, _layout.Count, _layout.RectOf(i));
            _cells[i] = cell;
            Fill(cell);
            cell.SetState(Selection.Contains(i), IsFocusShown && Selection.Focus == i);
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
            var header = new TextBlock
            {
                Text = GridLayout.DayTitle(_layout.Days[section].dayStart), IsHitTestVisible = false,
                Style = (Style)Application.Current.Resources["BodyStrongTextBlockStyle"],
            };
            AutomationProperties.SetHeadingLevel(header, Microsoft.UI.Xaml.Automation.Peers.AutomationHeadingLevel.Level2);
            Canvas.SetLeft(header, GridLayout.Margin);
            Canvas.SetTop(header, y + 16);
            _headers[section] = header;
            _canvas.Children.Add(header);
        }
        PinDay();
        _ = _source.EnsureAsync(first, last);
    }

    /// <summary>The day of the first row stays readable after its heading scrolled away, until the next heading arrives.</summary>
    private void PinDay()
    {
        var top = Offset;
        var show = false;
        if (_layout.Days.Count > 0 && _layout.Count > 0)
        {
            var day = Math.Min(_layout.SectionAt(top), _layout.Days.Count - 1);
            show = top > _layout.HeaderTop(day) + 12 && (day == _layout.Days.Count - 1 || _layout.HeaderTop(day + 1) - top > 40);
            if (show) _pinnedDay.Text = GridLayout.DayTitle(_layout.Days[day].dayStart);
        }
        _pinned.Visibility = show ? Visibility.Visible : Visibility.Collapsed;
    }

    private PhotoCell NewCell()
    {
        var cell = new PhotoCell
        {
            CanDrag = true,
            OpenRequested = i => Opened?.Invoke(i),
            SelectRequested = (i, add) => { if (add) Selection.Toggle(i); else Selection.Only(i); },
        };
        cell.DragStarting += OnDragStarting;
        return cell;
    }

    private async void OnDragStarting(UIElement sender, DragStartingEventArgs e)
    {
        _clicked = -1;
        e.AllowedOperations = DataPackageOperation.Copy;
        if (DragRequested is null || !Selection.Contains(((PhotoCell)sender).Index)) { e.Cancel = true; return; }
        var deferral = e.GetDeferral();
        try { e.Cancel = !await DragRequested(e.Data); }
        finally { deferral.Complete(); }
    }

    private void Fill(PhotoCell cell) => cell.Show(_source![cell.Index], _source.Query.Home, _services!.Thumbnails);

    private void Recycle(PhotoCell cell)
    {
        cell.Release();
        cell.Visibility = Visibility.Collapsed;
        _spare.Push(cell);
    }

    private bool IsFocusShown => FocusState is FocusState.Keyboard or FocusState.Programmatic;

    private void UpdateStates()
    {
        foreach (var (index, cell) in _cells) cell.SetState(Selection.Contains(index), IsFocusShown && Selection.Focus == index);
    }

    private void LabelYears()
    {
        _years.Labels.Clear();
        _years.Visibility = _layout.Height > _scroll.ViewportHeight ? Visibility.Visible : Visibility.Collapsed;
        var last = "";
        for (var s = 0; s < _layout.Days.Count; s++)
        {
            var year = GridLayout.MonthTitle(_layout.Days[s].dayStart).Split(' ')[^1];
            if (year == last || year == "Date") continue;
            last = year;
            _years.Labels.Add(new AnnotatedScrollBarLabel(year, _layout.HeaderTop(s)));
        }
    }

    private string MonthAt(double y)
    {
        if (_layout.Days.Count == 0) return "";
        var first = _layout.Visible(y, y + 1).First;
        return GridLayout.MonthTitle(_layout.Days[_layout.SectionOf(first)].dayStart);
    }

    // Mouse and touch

    private int HitTest(Point p) => _layout.IndexAt(p.X, p.Y);
    private static bool IsDown(VirtualKey key) =>
        InputKeyboardSource.GetKeyStateForCurrentThread(key).HasFlag(CoreVirtualKeyStates.Down);

    private void OnPressed(object sender, PointerRoutedEventArgs e)
    {
        var point = e.GetCurrentPoint(_canvas);
        if (!point.Properties.IsLeftButtonPressed) return;
        Focus(FocusState.Pointer);
        var index = HitTest(point.Position);
        if (index >= 0)
        {
            if (IsDown(VirtualKey.Shift)) Selection.ExtendTo(index);
            else if (IsDown(VirtualKey.Control)) Selection.Toggle(index);
            else if (Selection.Count > 1 && Selection.Contains(index)) _clicked = index;
            else Selection.Only(index);
            return;
        }
        // From an empty place a mouse draws a selection rectangle. Touch scrolls.
        if (e.Pointer.PointerDeviceType != PointerDeviceType.Mouse) return;
        _beforeMarquee = IsDown(VirtualKey.Control) ? [.. Selection.Items] : [];
        if (_beforeMarquee.Count == 0) Selection.Clear();
        _pressed = point.Position;
        _canvas.CapturePointer(e.Pointer);
    }

    private void OnMoved(object sender, PointerRoutedEventArgs e)
    {
        if (_pressed is not { } from) return;
        var to = e.GetCurrentPoint(_canvas).Position;
        var (left, top) = (Math.Min(from.X, to.X), Math.Min(from.Y, to.Y));
        var (width, height) = (Math.Abs(from.X - to.X), Math.Abs(from.Y - to.Y));
        if (width + height < 6) return;
        _marquee.Visibility = Visibility.Visible;
        (_marquee.Width, _marquee.Height) = (width, height);
        Canvas.SetLeft(_marquee, left);
        Canvas.SetTop(_marquee, top);
        Selection.Replace(_beforeMarquee.Concat(_layout.Count == 0 ? [] : _layout.Inside(left, top, left + width, top + height)));
        var y = to.Y - Offset;
        if (y > _scroll.ViewportHeight - 24) ScrollTo(Offset + 24);
        else if (y < 24) ScrollTo(Offset - 24);
    }

    private void OnReleased(object sender, PointerRoutedEventArgs e)
    {
        if (_clicked >= 0 && HitTest(e.GetCurrentPoint(_canvas).Position) == _clicked && Selection.Contains(_clicked)) Selection.Only(_clicked);
        _clicked = -1;
        EndMarquee();
        _canvas.ReleasePointerCapture(e.Pointer);
    }

    private void EndMarquee()
    {
        _pressed = null;
        _marquee.Visibility = Visibility.Collapsed;
    }

    private void OnRightTapped(object sender, RightTappedRoutedEventArgs e)
    {
        var p = e.GetPosition(_canvas);
        var index = HitTest(p);
        if (index >= 0 && !Selection.Contains(index)) Selection.Only(index);
        MenuRequested?.Invoke(_canvas, p, index >= 0);
    }

    private void OnWheel(object sender, PointerRoutedEventArgs e)
    {
        if (!e.KeyModifiers.HasFlag(VirtualKeyModifiers.Control)) return;
        CellSize *= e.GetCurrentPoint(_canvas).Properties.MouseWheelDelta > 0 ? ZoomStep : 1 / ZoomStep;
        e.Handled = true;
    }

    private void OnKey(object sender, KeyRoutedEventArgs e)
    {
        var (control, shift) = (IsDown(VirtualKey.Control), IsDown(VirtualKey.Shift));
        GridMove? move = e.Key switch
        {
            VirtualKey.Left => GridMove.Left, VirtualKey.Right => GridMove.Right, VirtualKey.Up => GridMove.Up, VirtualKey.Down => GridMove.Down,
            VirtualKey.PageUp => GridMove.PageUp, VirtualKey.PageDown => GridMove.PageDown, VirtualKey.Home => GridMove.Start, VirtualKey.End => GridMove.End,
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
            var to = _layout.Move(Selection.Focus, m, _scroll.ViewportHeight);
            if (to < 0) return;
            if (shift) Selection.ExtendTo(to); else if (control) Selection.MoveTo(to); else Selection.Only(to);
            BringIntoView(to);
        }
        else if (e.Key is VirtualKey.Enter or VirtualKey.Space && Selection.Focus >= 0)
        {
            if (e.KeyStatus.WasKeyDown) return; // held down: it opened already, or it just closed the viewer
            if (control) Selection.Toggle(Selection.Focus); else Opened?.Invoke(Selection.Focus);
        }
        else if (e.Key == VirtualKey.Delete && Selection.Count > 0) DeleteRequested?.Invoke();
        else if (e.Key == VirtualKey.A && control) SelectToEnd(() => Selection.All(_source!.Count));
        else if (e.Key == VirtualKey.Escape && (Selection.Count > 0 || _selectingAll is not null)) { StopSelectingAll(); Selection.Clear(); }
        else e.Handled = false;
    }

    /// <summary>A list without a total loads to its end first. Whatever the user does with the photos meanwhile wins.</summary>
    private async void SelectToEnd(Action select)
    {
        if (_source is null) return;
        var (mine, generation) = (new object(), _source.Generation);
        _selectingAll = mine;
        var complete = await _source.LoadToEndAsync(); // at once for a list with a total
        if (_selectingAll != mine) return;
        _selectingAll = null;
        if (generation != _source.Generation || !IsLoaded || !IsEnabled) return; // another list, another page, or the viewer is open
        if (complete) select(); else SelectAllFailed?.Invoke();
    }

    public void StopSelectingAll() => _selectingAll = null;

    /// <summary>The menu key and Shift+F10. The mouse and touch come through <see cref="OnRightTapped"/>.</summary>
    private void OnContext(UIElement sender, ContextRequestedEventArgs e)
    {
        if (e.TryGetPosition(this, out _) || !_cells.TryGetValue(Selection.Focus, out var cell)) return;
        e.Handled = true;
        if (!Selection.Contains(Selection.Focus)) Selection.Only(Selection.Focus); // the menu is about the photo it opens on
        MenuRequested?.Invoke(cell, new Point(cell.Width / 2, cell.Height / 2), Selection.Count > 0);
    }
}
