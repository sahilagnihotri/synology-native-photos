using System.Collections.Specialized;
using Avalonia;
using Avalonia.Controls;
using Avalonia.Input;
using Avalonia.Layout;

namespace MySynologyPhotos.Desktop;

/// <summary>Items of one size in rows, for a list box. Only the ones in and near the window exist.</summary>
internal sealed class FixedWrapPanel : VirtualizingPanel
{
    private readonly Size _item;
    private readonly SortedDictionary<int, Control> _shown = [];
    private Rect _window;
    private int _columns = 1, _wanted = -1;

    public FixedWrapPanel(Size item)
    {
        _item = item;
        EffectiveViewportChanged += (_, e) => { _window = e.EffectiveViewport; InvalidateMeasure(); };
    }

    private Rect Place(int index) => new(new Point(index % _columns * _item.Width, index / _columns * _item.Height), _item);

    protected override Size MeasureOverride(Size available)
    {
        var width = double.IsInfinity(available.Width) ? _item.Width * 4 : available.Width;
        _columns = Math.Max(1, (int)(width / _item.Width));
        var (above, below) = (_window.Y - _item.Height, _window.Bottom + _item.Height);
        var first = Math.Max(0, (int)(above / _item.Height)) * _columns;
        var last = Math.Min(Items.Count - 1, ((int)(Math.Max(0, below) / _item.Height) + 1) * _columns - 1);
        foreach (var (index, control) in _shown.Where(c => (c.Key < first || c.Key > last) && c.Key != _wanted && !c.Value.IsKeyboardFocusWithin).ToArray())
            Remove(index, control);
        for (var i = first; i <= last; i++) Show(i);
        foreach (var control in _shown.Values) control.Measure(_item);
        return new Size(width, Math.Ceiling(Items.Count / (double)_columns) * _item.Height);
    }

    protected override Size ArrangeOverride(Size size)
    {
        foreach (var (index, control) in _shown) control.Arrange(Place(index));
        return size;
    }

    private Control Show(int index)
    {
        if (_shown.TryGetValue(index, out var known)) return known;
        var (item, generator) = (Items[index], ItemContainerGenerator!);
        var control = generator.NeedsContainer(item, index, out var key) ? generator.CreateContainer(item, index, key) : (Control)item!;
        generator.PrepareItemContainer(control, item, index);
        AddInternalChild(control);
        generator.ItemContainerPrepared(control, item, index);
        return _shown[index] = control;
    }

    private void Remove(int index, Control control)
    {
        _shown.Remove(index);
        ItemContainerGenerator!.ClearItemContainer(control);
        RemoveInternalChild(control);
    }

    protected override void OnItemsChanged(IReadOnlyList<object?> items, NotifyCollectionChangedEventArgs e)
    {
        foreach (var (index, control) in _shown.ToArray()) Remove(index, control);
        InvalidateMeasure();
    }

    protected override Control? ScrollIntoView(int index)
    {
        if (index < 0 || index >= Items.Count || !IsEffectivelyVisible) return null;
        _wanted = index;
        var control = Show(index);
        control.Measure(_item);
        control.Arrange(Place(index));
        control.BringIntoView();
        UpdateLayout();
        _wanted = -1;
        return control;
    }

    protected override IInputElement? GetControl(NavigationDirection direction, IInputElement? from, bool wrap)
    {
        if (Items.Count == 0) return null;
        var at = from is Control control ? IndexFromContainer(control) : -1;
        var page = Math.Max(1, (int)(_window.Height / _item.Height)) * _columns;
        var to = direction switch
        {
            NavigationDirection.First => 0,
            NavigationDirection.Last => Items.Count - 1,
            NavigationDirection.Left or NavigationDirection.Previous => at - 1,
            NavigationDirection.Right or NavigationDirection.Next => at + 1,
            NavigationDirection.Up => at - _columns,
            NavigationDirection.Down => at + _columns,
            NavigationDirection.PageUp => Math.Max(at % _columns, at - page),
            NavigationDirection.PageDown => Math.Min(Items.Count - 1, at + page),
            _ => -1,
        };
        return to < 0 || to >= Items.Count ? from : ScrollIntoView(to);
    }

    protected override Control? ContainerFromIndex(int index) => _shown.GetValueOrDefault(index);
    protected override int IndexFromContainer(Control container) => _shown.Where(c => c.Value == container).Select(c => c.Key).DefaultIfEmpty(-1).First();
    protected override IEnumerable<Control>? GetRealizedContainers() => _shown.Values;
}
