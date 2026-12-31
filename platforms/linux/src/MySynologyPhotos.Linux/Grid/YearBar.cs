using System.Globalization;
using Avalonia;
using Avalonia.Controls;
using Avalonia.Input;
using Avalonia.Media;

namespace MySynologyPhotos.Desktop;

/// <summary>The scroll bar of the photo grid: years along the edge, and the month while the pointer is on it.</summary>
internal sealed class YearBar : Control
{
    private double _height, _viewport, _offset;
    private IReadOnlyList<(string Year, double Y)> _years = [];
    private double? _pointer;
    private bool _drag;

    public event Action<double>? ScrollRequested;
    public Func<double, string>? MonthAt { get; init; }

    public YearBar()
    {
        Width = 60;
        ClipToBounds = false; // the month is drawn next to the bar
        ActualThemeVariantChanged += (_, _) => InvalidateVisual();
    }

    public void Set(double height, double viewport, double offset, IReadOnlyList<(string, double)>? years = null)
    {
        if (years is not null) _years = years;
        (_height, _viewport, _offset) = (height, viewport, offset);
        IsVisible = height > viewport + 1;
        InvalidateVisual();
    }

    // A place in the list to a place on the bar, and back.
    private double Usable => Math.Max(1, Bounds.Height - 24);
    private double Range => Math.Max(1, _height - _viewport);
    private double ToBar(double y) => 12 + Math.Clamp(y / Range, 0, 1) * Usable;
    private double ToList(double bar) => Math.Clamp((bar - 12) / Usable, 0, 1) * Range;

    public override void Render(DrawingContext g)
    {
        g.FillRectangle(Brushes.Transparent, new Rect(Bounds.Size)); // takes the pointer
        var text = Find(Ui.Text2);
        var last = double.NegativeInfinity;
        foreach (var (year, y) in _years)
        {
            var at = ToBar(y);
            if (at - last < 18) continue;
            last = at;
            var label = Text(year, 11, text);
            g.DrawText(label, new Point(Bounds.Width - 16 - label.Width, at - label.Height / 2));
        }
        g.DrawRectangle(Find(Ui.Accent), null, new Rect(Bounds.Width - 10, ToBar(_offset) - 12, 5, 24), 2.5, 2.5);
        if (_pointer is not { } p || MonthAt?.Invoke(ToList(p)) is not { Length: > 0 } month) return;
        var bubble = Text(month, 13, Find(Ui.Focus));
        var top = Math.Clamp(p - 14, 0, Math.Max(0, Bounds.Height - 28));
        g.DrawRectangle(Find(Ui.Card), new Pen(Find(Ui.Line)), new Rect(-bubble.Width - 22, top, bubble.Width + 20, 28), 6, 6);
        g.DrawText(bubble, new Point(-bubble.Width - 12, top + 14 - bubble.Height / 2));
    }

    private IBrush Find(string key) => this.TryFindResource(key, ActualThemeVariant, out var brush) && brush is IBrush b ? b : Brushes.Gray;

    private static FormattedText Text(string text, double size, IBrush brush) =>
        new(text, CultureInfo.CurrentCulture, FlowDirection.LeftToRight, Typeface.Default, size, brush);

    protected override void OnPointerPressed(PointerPressedEventArgs e)
    {
        if (!e.GetCurrentPoint(this).Properties.IsLeftButtonPressed) return;
        e.Pointer.Capture(this);
        _drag = e.Handled = true;
        Follow(e);
    }

    protected override void OnPointerMoved(PointerEventArgs e) => Follow(e);

    private void Follow(PointerEventArgs e)
    {
        _pointer = e.GetPosition(this).Y;
        if (_drag) ScrollRequested?.Invoke(ToList(_pointer.Value));
        InvalidateVisual();
    }

    protected override void OnPointerReleased(PointerReleasedEventArgs e) { _drag = false; e.Pointer.Capture(null); e.Handled = true; }
    protected override void OnPointerCaptureLost(PointerCaptureLostEventArgs e) => _drag = false;
    protected override void OnPointerExited(PointerEventArgs e) { if (!_drag) _pointer = null; InvalidateVisual(); }
}
