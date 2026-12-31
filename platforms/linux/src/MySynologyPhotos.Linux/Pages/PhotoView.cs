using Avalonia;
using Avalonia.Controls;
using Avalonia.Input;
using Avalonia.Media;
using Avalonia.Media.Imaging;

namespace MySynologyPhotos.Desktop;

/// <summary>One picture, as large as fits, or enlarged up to 8 times and moved with the mouse or a finger.</summary>
internal sealed class PhotoView : Control
{
    public const double Largest = 8;
    private Bitmap? _picture;
    private bool _owned;
    private double _zoom = 1, _pinchFrom;
    /// <summary>How far the middle of the picture is from the middle of the window.</summary>
    private Vector _shift;
    private (Point At, Vector Shift)? _drag;

    public event Action? ZoomChanged;

    public PhotoView()
    {
        ClipToBounds = true;
        RenderOptions.SetBitmapInterpolationMode(this, BitmapInterpolationMode.HighQuality);
        GestureRecognizers.Add(new PinchGestureRecognizer());
        AddHandler(PinchEvent, (_, e) =>
        {
            _drag = null;
            if (_pinchFrom == 0) _pinchFrom = _zoom;
            ZoomTo(_pinchFrom * e.Scale, new Point(e.ScaleOrigin.X * Bounds.Width, e.ScaleOrigin.Y * Bounds.Height));
            e.Handled = true;
        });
        AddHandler(PinchEndedEvent, (_, _) => _pinchFrom = 0);
        SizeChanged += (_, _) => Move(_shift);
        DoubleTapped += (_, e) => ZoomTo(_zoom > 1.01 ? 1 : 3, e.GetPosition(this));
    }

    public bool HasPicture => _picture is not null;
    public PixelSize PictureSize => _picture?.PixelSize ?? default;

    /// <summary>Zoom and place stay, because a better version of the same photo can follow.</summary>
    /// <param name="owned">True when nobody else uses the picture: its memory is given back at once.</param>
    public void Show(Bitmap? picture, bool owned)
    {
        if (_owned) _picture?.Dispose();
        (_picture, _owned) = (picture, owned);
        Move(_shift);
    }

    public void Reset() { _pinchFrom = 0; _drag = null; _shift = default; Zoom = 1; }

    /// <summary>1 is the whole picture.</summary>
    public double Zoom { get => _zoom; set => ZoomTo(value, new Point(Bounds.Width / 2, Bounds.Height / 2)); }

    private Size Fit(double zoom)
    {
        if (_picture is null || Bounds.Width <= 0 || Bounds.Height <= 0) return default;
        var size = _picture.PixelSize;
        return new Size(size.Width, size.Height) * (Math.Min(Bounds.Width / size.Width, Bounds.Height / size.Height) * zoom);
    }

    /// <summary>What is at this point stays there.</summary>
    private void ZoomTo(double zoom, Point at)
    {
        zoom = Math.Clamp(zoom, 1, Largest);
        var fromMiddle = at - new Point(Bounds.Width / 2, Bounds.Height / 2);
        var shift = new Vector(fromMiddle.X - (fromMiddle.X - _shift.X) * zoom / _zoom, fromMiddle.Y - (fromMiddle.Y - _shift.Y) * zoom / _zoom);
        var changed = zoom != _zoom;
        _zoom = zoom;
        Move(shift);
        if (changed) ZoomChanged?.Invoke();
    }

    private void Move(Vector shift)
    {
        var size = Fit(_zoom);
        var (x, y) = (Math.Max(0, (size.Width - Bounds.Width) / 2), Math.Max(0, (size.Height - Bounds.Height) / 2));
        _shift = new Vector(Math.Clamp(shift.X, -x, x), Math.Clamp(shift.Y, -y, y));
        InvalidateVisual();
    }

    public override void Render(DrawingContext g)
    {
        g.FillRectangle(Brushes.Transparent, new Rect(Bounds.Size)); // takes the pointer
        if (_picture is null) return;
        var size = Fit(_zoom);
        g.DrawImage(_picture, new Rect(new Point((Bounds.Width - size.Width) / 2 + _shift.X, (Bounds.Height - size.Height) / 2 + _shift.Y), size));
    }

    protected override void OnPointerPressed(PointerPressedEventArgs e)
    {
        base.OnPointerPressed(e);
        if (_zoom <= 1.01 || !e.GetCurrentPoint(this).Properties.IsLeftButtonPressed) return;
        _drag = (e.GetPosition(this), _shift);
        if (e.Pointer.Type == PointerType.Mouse) e.Pointer.Capture(this);
    }

    protected override void OnPointerMoved(PointerEventArgs e)
    {
        base.OnPointerMoved(e);
        if (_drag is { } from) Move(from.Shift + (e.GetPosition(this) - from.At));
    }

    protected override void OnPointerReleased(PointerReleasedEventArgs e) { base.OnPointerReleased(e); _drag = null; }
    protected override void OnPointerCaptureLost(PointerCaptureLostEventArgs e) { base.OnPointerCaptureLost(e); _drag = null; }

    /// <summary>The wheel moves an enlarged picture. With Ctrl it zooms.</summary>
    protected override void OnPointerWheelChanged(PointerWheelEventArgs e)
    {
        base.OnPointerWheelChanged(e);
        e.Handled = true;
        if (e.KeyModifiers.HasFlag(KeyModifiers.Control)) { if (e.Delta.Y != 0) ZoomTo(_zoom * (e.Delta.Y > 0 ? 1.25 : 1 / 1.25), e.GetPosition(this)); }
        else Move(_shift + (e.KeyModifiers.HasFlag(KeyModifiers.Shift) ? new Vector(e.Delta.Y, e.Delta.X) : e.Delta) * 60);
    }
}
