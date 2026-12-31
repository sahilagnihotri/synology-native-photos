using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Input;
using Microsoft.UI.Xaml.Media;
using Microsoft.UI.Xaml.Media.Imaging;
using MySynologyPhotos.Editing;
using Windows.System;

namespace MySynologyPhotos.Desktop;

/// <summary>Turn and crop. Saving uploads a new photo; the original is never changed.</summary>
internal sealed partial class EditorPage : UserControl
{
    private const double Handle = 14;
    /// <summary>What one arrow key moves, as a part of the picture.</summary>
    private const double KeyStep = 0.01;
    private readonly Services _services;
    private readonly Asset _asset;
    private readonly string _path;
    private readonly Image _image = new() { Stretch = Stretch.Fill };
    private readonly Canvas _canvas = new();
    private readonly Border[] _shades = [.. Enumerable.Range(0, 4).Select(_ => new Border { Background = new SolidColorBrush(Windows.UI.Color.FromArgb(150, 0, 0, 0)), IsHitTestVisible = false })];
    private readonly UserControl _frame = Grip("Crop area", new Border { BorderThickness = new Thickness(2), BorderBrush = new SolidColorBrush(Microsoft.UI.Colors.White), Background = new SolidColorBrush(Microsoft.UI.Colors.Transparent) });
    private readonly UserControl[] _corners;
    private readonly TextBlock _status = new() { VerticalAlignment = VerticalAlignment.Center };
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
        IsTabStop = true;
        AutomationProperties.SetAutomationId(this, "Editor");
        _corners = [.. new[] { "Upper left", "Upper right", "Lower left", "Lower right" }.Select(name => Grip($"{name} corner of the crop", new Border
        {
            CornerRadius = new CornerRadius(Handle / 2),
            Background = new SolidColorBrush(Microsoft.UI.Colors.White), BorderBrush = new SolidColorBrush(Microsoft.UI.Colors.Gray), BorderThickness = new Thickness(1),
        }))];

        _canvas.Children.Add(_image);
        foreach (var s in _shades) _canvas.Children.Add(s);
        _canvas.Children.Add(_frame);
        Draggable(_frame, true, true, true, true);
        for (var i = 0; i < 4; i++)
        {
            _canvas.Children.Add(_corners[i]);
            Draggable(_corners[i], i % 2 == 0, i < 2, i % 2 == 1, i >= 2);
        }

        Button Tool(string text, string id, Action run)
        {
            var button = new Button { Content = text };
            AutomationProperties.SetAutomationId(button, id);
            button.Click += (_, _) => run();
            return button;
        }
        _save = Tool("Save as new photo", "Editor.Save", Save);
        _save.Style = (Style)Application.Current.Resources["AccentButtonStyle"];
        _tools = new StackPanel
        {
            Orientation = Orientation.Horizontal, Spacing = 8, Margin = new Thickness(12, 8, 12, 8),
            Children =
            {
                Tool("Cancel", "Editor.Cancel", Cancel),
                Tool("Turn left", "Editor.Left", () => Turn(-1)), Tool("Turn right", "Editor.Right", () => Turn(1)),
                Tool("Reset", "Editor.Reset", Reset), _save, _status,
            },
        };
        var area = new Microsoft.UI.Xaml.Controls.Grid { Padding = new Thickness(24) };
        _canvas.HorizontalAlignment = HorizontalAlignment.Center;
        _canvas.VerticalAlignment = VerticalAlignment.Center;
        area.Children.Add(_canvas);
        area.SizeChanged += (_, _) => Arrange(area);
        Microsoft.UI.Xaml.Controls.Grid.SetRow(area, 1);
        Content = new Microsoft.UI.Xaml.Controls.Grid
        {
            Style = (Style)Application.Current.Resources["PageStyle"],
            RowDefinitions = { new RowDefinition { Height = GridLength.Auto }, new RowDefinition() },
            Children = { _tools, area },
            TabFocusNavigation = KeyboardNavigationMode.Cycle, // Tab goes round in this page
        };
        _area = area;
        // Arrow keys and Escape must not reach the viewer behind.
        KeyDown += (_, e) => { if (e.Key == VirtualKey.Escape) Cancel(); e.Handled = e.Key != VirtualKey.Tab; };
        Loaded += (_, _) => Focus(FocusState.Programmatic);
    }

    private readonly Microsoft.UI.Xaml.Controls.Grid _area;

    /// <summary>Renders the first preview. Throws when Windows cannot decode the original.</summary>
    public async Task PrepareAsync()
    {
        var bytes = await ImageEditor.RenderAsync(_path, _turns, Crop.Full, maxSide: 1800);
        var image = new BitmapImage();
        using var stream = new MemoryStream(bytes).AsRandomAccessStream();
        await image.SetSourceAsync(stream);
        _image.Source = image;
        _aspect = (double)image.PixelWidth / image.PixelHeight;
        Arrange(_area);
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
            var bytes = await Task.Run(() => ImageEditor.RenderAsync(_path, _turns, _crop, _asset.takenAt));
            await _services.Client.Remote(c => c.SaveEditedPhoto(EditedCopy.FileName(_asset.filename, DateTime.Now), bytes));
            Closed?.Invoke(true);
        }
        catch (Exception e) { SetBusy(false, e.UserMessage("Could not save the edited photo.")); }
        finally { IsSaving = false; }
    }

    private void SetBusy(bool busy, string status)
    {
        _busy = busy;
        if (busy)
        {
            // Disabled buttons lose the keyboard, so the page keeps it for them.
            _focused = XamlRoot is null ? null : FocusManager.GetFocusedElement(XamlRoot) as Control;
            Focus(FocusState.Programmatic);
        }
        _status.Text = status;
        foreach (var b in _tools.Children.OfType<Button>()) b.IsEnabled = !busy;
        UpdateSave();
        if (!busy && XamlRoot is not null) (_focused is { IsEnabled: true } ? _focused : this).Focus(FocusState.Programmatic);
    }

    private void UpdateSave() => _save.IsEnabled = !_busy && IsChanged;

    private static UserControl Grip(string name, Border look)
    {
        var grip = new UserControl { Content = look, IsTabStop = true, UseSystemFocusVisuals = true };
        AutomationProperties.SetName(grip, name);
        AutomationProperties.SetHelpText(grip, "Move it with the arrow keys.");
        return grip;
    }

    private void Draggable(UIElement element, bool left, bool top, bool right, bool bottom)
    {
        element.ManipulationMode = ManipulationModes.TranslateX | ManipulationModes.TranslateY;
        element.ManipulationDelta += (_, e) => Move(e.Delta.Translation.X / _canvas.Width, e.Delta.Translation.Y / _canvas.Height);
        element.KeyDown += (_, e) =>
        {
            var (x, y) = e.Key switch { VirtualKey.Left => (-1, 0), VirtualKey.Right => (1, 0), VirtualKey.Up => (0, -1), VirtualKey.Down => (0, 1), _ => (0, 0) };
            if ((x, y) == (0, 0)) return;
            e.Handled = true;
            Move(x * KeyStep, y * KeyStep);
        };

        void Move(double dx, double dy)
        {
            if (_busy || _canvas.Width <= 0) return;
            _crop = _crop.Drag(dx, dy, left, top, right, bottom);
            Arrange(_area);
        }
    }

    private void Arrange(FrameworkElement area)
    {
        var (maxW, maxH) = (Math.Max(50, area.ActualWidth - 48), Math.Max(50, area.ActualHeight - 48));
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

    private static void Place(FrameworkElement e, double x, double y, double w, double h)
    {
        Canvas.SetLeft(e, x);
        Canvas.SetTop(e, y);
        (e.Width, e.Height) = (Math.Max(0, w), Math.Max(0, h));
    }
}
