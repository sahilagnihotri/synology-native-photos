namespace MySynologyPhotos.Library;

/// <summary>Selected places in the grid, with the usual click, Ctrl and Shift behaviour.</summary>
public sealed class Selection
{
    private HashSet<int> _items = [];
    private Dictionary<int, long> _shown = [];
    private int _anchor = -1;

    /// <summary>The id of the photo that is on screen at a place, or null when none is.</summary>
    public Func<int, long?>? Identify { get; init; }
    /// <summary>
    /// What the user saw at each selected place when they selected it. A list
    /// can load again under the old pictures, and then another photo sits there.
    /// </summary>
    public IReadOnlyDictionary<int, long> Shown => _shown;

    /// <summary>The photo the keyboard acts on, or -1.</summary>
    public int Focus { get; private set; } = -1;
    public int Count => _items.Count;
    public IReadOnlyCollection<int> Items => _items;
    public event Action? Changed;

    public bool Contains(int index) => _items.Contains(index);

    public void Only(int index) { _items = []; Set([index], index, index); } // looks again at what is there now

    public void Toggle(int index)
    {
        var next = new HashSet<int>(_items);
        if (!next.Remove(index)) next.Add(index);
        Set(next, index, index);
    }

    public void ExtendTo(int index)
    {
        var anchor = _anchor < 0 ? index : _anchor;
        _items.Remove(index);
        Set([.. Enumerable.Range(Math.Min(anchor, index), Math.Abs(anchor - index) + 1)], anchor, index);
    }

    public void Replace(IEnumerable<int> items) { var set = items.ToHashSet(); Set(set, set.Count > 0 ? set.Min() : -1, Focus); }
    public void All(int count) { _items = []; Set([.. Enumerable.Range(0, count)], 0, count > 0 ? count - 1 : -1); }
    /// <summary>Ctrl and an arrow: the keyboard goes there and the selection stays.</summary>
    public void MoveTo(int index) => Set(_items, index, index);
    public void Clear() => Set([], -1, Focus);
    /// <summary>The list changed: places no longer mean the same photos.</summary>
    public void Reset() => Set([], -1, -1);

    private void Set(HashSet<int> items, int anchor, int focus)
    {
        if (Identify is not null)
        {
            var shown = new Dictionary<int, long>();
            foreach (var i in items)
                if ((_items.Contains(i) ? _shown.TryGetValue(i, out var id) ? id : (long?)null : Identify(i)) is { } seen) shown[i] = seen;
            _shown = shown;
        }
        (_items, _anchor, Focus) = (items, anchor, focus);
        Changed?.Invoke();
    }
}
