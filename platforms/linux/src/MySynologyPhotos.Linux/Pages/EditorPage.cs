using Avalonia;
using Avalonia.Automation;
using Avalonia.Controls;
using Avalonia.Input;
using Avalonia.Layout;
using Avalonia.Media;
using Avalonia.Media.Imaging;
using MySynologyPhotos.Editing;

namespace MySynologyPhotos.Desktop;

/// <summary>Turn and crop. Saving uploads a new photo; the original is never changed.</summary>
internal sealed class EditorPage : UserControl
{
    private const double Handle = 16;
    /// <summary>What one arrow key moves, as a part of the picture.</summary>
    private const double KeyStep = 0.01;
    private readonly Services _services;
    private readonly Asset _asset;
    private readonly string _path;
    private readonly Image _image = new() { Stretch = Stretch.Fill };
    private readonly Canvas _canvas = new() { HorizontalAlignment = HorizontalAlignment.Center, VerticalAlignment = VerticalAlignment.Center };
    private readonly Border _area = new() { Padding = new Thickness(24) };
    private readonly Border[] _shades = [.. Enumerable.Range(0, 4).Select(_ => new Border { Background = PhotoCell.Shade, IsHitTestVisible = false })];
    private readonly Border _frame = Grip("Crop area", new Border { BorderThickness = new Thickness(2), Background = Brushes.Transparent }, Brushes.White, StandardCursorType.SizeAll);
    private readonly Border[] _corners;
    private readonly TextBlock _status = new TextBlock { VerticalAlignment = VerticalAlignment.Center }.Id("Editor.Status");
    private readonly StackPanel _tools;
    private readonly Button _save;
    private Crop _crop = Crop.Full;
    private int _turns;
    private double _aspect = 1;
    private bool _busy;
    private Control? _focused;
    private readonly Func<Task<bool>> _confirmDiscard;
    internal const string DiscardQuestion = "Your changes to this photo are not saved. The original is unchanged.";

    internal bool IsChanged => _turns != 0 || _crop != Crop.Full;
    internal bool IsSaving { get; private set; }

    /// <summary>True when a copy was saved.</summary>
    public event Action<bool>? Closed;

    public EditorPage(Services services, Asset asset, string path, Func<Task<bool>> confirmDiscard)
    {
        (_services, _asset, _path, _confirmDiscard) = (services, asset, path, confirmDiscard);
        (Focusable, FocusAdorner) = (true, null);
        this.Id("Editor", "Edit photo").Paint(BackgroundProperty, Ui.Page);
        _corners = [.. new[] { "Upper left", "Upper right", "Lower left", "Lower right" }.Select((name, i) => Grip($"{name} corner of the crop",
            new Border { CornerRadius = new CornerRadius(Handle / 2), Background = Brushes.White, BorderThickness = new Thickness(2) }, Brushes.Gray,
            i is 0 or 3 ? StandardCursorType.TopLeftCorner : StandardCursorType.TopRightCorner))];

        _canvas.Children.Add(_image);
        _canvas.Children.AddRange(_shades);
        _canvas.Children.Add(_frame);
        Draggable(_frame, true, true, true, true);
        for (var i = 0; i < 4; i++)
        {
            _canvas.Children.Add(_corners[i]);
            Draggable(_corners[i], i % 2 == 0, i < 2, i % 2 == 1, i >= 2);
        }

        _save = Ui.Button("Save as new photo", "Editor.Save", Save, accent: true);
        _tools = Ui.Row(8, Ui.Button("Cancel", "Editor.Cancel", Cancel),
            Ui.Button("Turn left", "Editor.Left", () => Turn(-1)), Ui.Button("Turn right", "Editor.Right", () => Turn(1)),
            Ui.Button("Reset", "Editor.Reset", Reset), _save, _status);
        _tools.Margin = new Thickness(12, 8);
        _area.Child = _canvas;
        _area.SizeChanged += (_, _) => Arrange();
        var page = new Grid { RowDefinitions = new RowDefinitions("Auto,*"), Children = { _tools, _area.At(1) } };
        KeyboardNavigation.SetTabNavigation(this, KeyboardNavigationMode.Cycle); // Tab goes round in this page
        Content = page;
        // Arrow keys and Escape must not reach the viewer behind.
        KeyDown += (_, e) => { if (e.Key == Key.Escape) Cancel(); e.Handled = e.Key != Key.Tab; };
        Loaded += (_, _) => Focus();
    }

    /// <summary>Renders the first preview. Throws when the original cannot be decoded.</summary>
    public async Task PrepareAsync()
    {
        var bytes = await ImageEditor.RenderAsync(_path, _turns, Crop.Full, maxSide: 1800);
        var image = await Task.Run(() => Pictures.Show(bytes));
        var old = _image.Source as Bitmap;
        _image.Source = image;
        old?.Dispose();
        _aspect = (double)image.PixelSize.Width / image.PixelSize.Height;
        Arrange();
    }

    private async void Cancel()
    {
        if (_busy) return;
        if (!IsChanged || await _confirmDiscard()) Closed?.Invoke(false);
    }

    private async void Turn(int step)
    {
        if (_busy) return;
        SetBusy(true, "");
        _turns = (_turns + step + 4) % 4;
        // The crop turns with the picture.
        _crop = step > 0 ? new(1 - _crop.Bottom, _crop.Left, 1 - _crop.Top, _crop.Right) : new(_crop.Top, 1 - _crop.Right, _crop.Bottom, 1 - _crop.Left);
        try { await PrepareAsync(); SetBusy(false, ""); }
        catch (Exception) { SetBusy(false, "Could not turn the photo."); }
    }

    private async void Reset()
    {
        if (_busy) return;
        SetBusy(true, "");
        (_turns, _crop) = (0, Crop.Full);
        try { await PrepareAsync(); SetBusy(false, ""); }
        catch (Exception) { SetBusy(false, "Could not show the photo."); }
    }

    private async void Save()
    {
        if (_busy) return;
        SetBusy(true, "Saving...");
        IsSaving = true;
        try
        {
            var bytes = await ImageEditor.RenderAsync(_path, _turns, _crop, _asset.takenAt);
            await _services.Client.Remote(c => c.SaveEditedPhoto(EditedCopy.FileName(_asset.filename, DateTime.Now), bytes));
            IsSaving = false;
            Closed?.Invoke(true);
        }
        catch (Exception e)
        {
            // The window hears of a lost session at any time after this, and then says that the edit was being saved.
            IsSaving = e is CoreException.Auth;
            SetBusy(false, e.UserMessage("Could not save the edited photo."));
        }
    }

    private void SetBusy(bool busy, string status)
    {
        _busy = busy;
        if (busy)
        {
            // Disabled buttons lose the keyboard, so the page keeps it for them.
            _focused = TopLevel.GetTopLevel(this)?.FocusManager?.GetFocusedElement() as Control;
            Focus();
        }
        _status.Text = status;
        foreach (var b in _tools.Children.OfType<Button>()) b.IsEnabled = !busy;
        UpdateSave();
        if (!busy) (_focused is { IsEffectivelyEnabled: true } ? _focused : this).Focus();
    }

    private void UpdateSave() => _save.IsEnabled = !_busy && IsChanged;

    private static Border Grip(string name, Border look, IBrush edge, StandardCursorType cursor)
    {
        (look.Focusable, look.FocusAdorner, look.Cursor, look.BorderBrush) = (true, null, new Cursor(cursor), edge);
        AutomationProperties.SetHelpText(look, "Move it with the arrow keys.");
        look.GotFocus += (_, e) => { if (e.NavigationMethod != NavigationMethod.Pointer) { look.BorderBrush = Brushes.Orange; look.BorderThickness = new Thickness(4); } };
        look.LostFocus += (_, _) => (look.BorderBrush, look.BorderThickness) = (edge, new Thickness(2));
        return look.Id(null, name);
    }

    private void Draggable(Control element, bool left, bool top, bool right, bool bottom)
    {
        Point? last = null;
        element.PointerPressed += (_, e) =>
        {
            if (!e.GetCurrentPoint(_canvas).Properties.IsLeftButtonPressed) return;
            e.Pointer.Capture(element);
            last = e.GetPosition(_canvas);
        };
        element.PointerMoved += (_, e) =>
        {
            if (last is not { } from) return;
            var to = e.GetPosition(_canvas);
            last = to;
            Move((to.X - from.X) / _canvas.Width, (to.Y - from.Y) / _canvas.Height);
        };
        element.PointerReleased += (_, _) => last = null;
        element.PointerCaptureLost += (_, _) => last = null;
        element.KeyDown += (_, e) =>
        {
            var (x, y) = e.Key switch { Key.Left => (-1, 0), Key.Right => (1, 0), Key.Up => (0, -1), Key.Down => (0, 1), _ => (0, 0) };
            if ((x, y) == (0, 0)) return;
            e.Handled = true;
            Move(x * KeyStep, y * KeyStep);
        };

        void Move(double dx, double dy)
        {
            if (_busy || !(_canvas.Width > 0)) return;
            _crop = _crop.Drag(dx, dy, left, top, right, bottom);
            Arrange();
        }
    }

    private void Arrange()
    {
        var (maxW, maxH) = (Math.Max(50, _area.Bounds.Width - 48), Math.Max(50, _area.Bounds.Height - 48));
        var (w, h) = maxW / maxH > _aspect ? (maxH * _aspect, maxH) : (maxW, maxW / _aspect);
        (_canvas.Width, _canvas.Height, _image.Width, _image.Height) = (w, h, w, h);
        var (l, t, r, b) = (_crop.Left * w, _crop.Top * h, _crop.Right * w, _crop.Bottom * h);
        Place(_shades[0], 0, 0, w, t);
        Place(_shades[1], 0, b, w, h - b);
        Place(_shades[2], 0, t, l, b - t);
        Place(_shades[3], r, t, w - r, b - t);
        Place(_frame, l, t, r - l, b - t);
        for (var i = 0; i < 4; i++) Place(_corners[i], (i % 2 == 0 ? l : r) - Handle / 2, (i < 2 ? t : b) - Handle / 2, Handle, Handle);
        UpdateSave();
    }

    private static void Place(Control e, double x, double y, double w, double h)
    {
        Canvas.SetLeft(e, x);
        Canvas.SetTop(e, y);
        (e.Width, e.Height) = (Math.Max(0, w), Math.Max(0, h));
    }
}
