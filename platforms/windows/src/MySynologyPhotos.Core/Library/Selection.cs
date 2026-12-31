namespace MySynologyPhotos.Library;

/// <summary>Selected places in the grid, with the usual click, Ctrl and Shift behaviour.</summary>
public sealed class Selection
{
    private HashSet<int> _items = [];
    private int _anchor = -1;

    /// <summary>The photo the keyboard acts on, or -1.</summary>
    public int Focus { get; private set; } = -1;
    public int Count => _items.Count;
    public IReadOnlyCollection<int> Items => _items;
    public event Action? Changed;

    public bool Contains(int index) => _items.Contains(index);

    public void Only(int index) => Set([index], index, index);

    public void Toggle(int index)
    {
        var next = new HashSet<int>(_items);
        if (!next.Remove(index)) next.Add(index);
        Set(next, index, index);
    }

    public void ExtendTo(int index)
    {
        var anchor = _anchor < 0 ? index : _anchor;
        Set([.. Enumerable.Range(Math.Min(anchor, index), Math.Abs(anchor - index) + 1)], anchor, index);
    }

    public void Replace(IEnumerable<int> items) { var set = items.ToHashSet(); Set(set, set.Count > 0 ? set.Min() : -1, Focus); }
    public void All(int count) => Set([.. Enumerable.Range(0, count)], 0, count > 0 ? count - 1 : -1);
    public void Clear() => Set([], -1, Focus);
    /// <summary>The list changed: places no longer mean the same photos.</summary>
    public void Reset() => Set([], -1, -1);

    private void Set(HashSet<int> items, int anchor, int focus)
    {
        (_items, _anchor, Focus) = (items, anchor, focus);
        Changed?.Invoke();
    }
}
