using System.Globalization;

namespace MySynologyPhotos.Library;

public readonly record struct CellRect(double X, double Y, double Size);
public readonly record struct Header(int Section, double Y);
public enum GridMove { Left, Right, Up, Down, PageUp, PageDown, Start, End }

/// <summary>
/// The arithmetic of the photo grid: square cells in rows, with one header per
/// day. Pure, so the view only has to place what this says is visible.
/// </summary>
public sealed class GridLayout
{
    public const double HeaderHeight = 44, Gap = 4, Margin = 12;

    private readonly int[] _firstItem; // of each section, plus the total at the end
    private readonly double[] _top;    // of each section, plus the end at the end
    private readonly double _header;

    public int Count { get; }
    public int Columns { get; }
    public double CellSize { get; }
    public double Height { get; }
    public IReadOnlyList<DayCount> Days { get; }

    /// <param name="days">Photos per day in list order, or empty for one section without a header.</param>
    public GridLayout(IReadOnlyList<DayCount> days, int count, double width, double wantedSize)
    {
        // Days that do not add up to the list would put photos under the wrong date.
        Days = days.Sum(d => (long)d.count) == count ? days : [];
        Count = count;
        _header = Days.Count > 0 ? HeaderHeight : 0;
        var usable = Math.Max(1, width - 2 * Margin);
        Columns = Math.Max(1, (int)((usable + Gap) / (wantedSize + Gap)));
        CellSize = Math.Max(1, (usable - (Columns - 1) * Gap) / Columns);

        var sections = Math.Max(1, Days.Count);
        _firstItem = new int[sections + 1];
        _top = new double[sections + 1];
        _top[0] = Days.Count > 0 ? 0 : Margin;
        for (var s = 0; s < sections; s++)
        {
            var items = Days.Count > 0 ? (int)Days[s].count : count;
            _firstItem[s + 1] = _firstItem[s] + items;
            _top[s + 1] = _top[s] + _header + Rows(items) * (CellSize + Gap);
        }
        Height = count == 0 ? 0 : _top[sections] + Margin;
    }

    private int Rows(int items) => (items + Columns - 1) / Columns;

    /// <summary>The last index whose value is at most <paramref name="value"/>.</summary>
    private static int Find<T>(T[] sorted, T value) where T : IComparable<T>
    {
        int low = 0, high = sorted.Length - 2;
        while (low < high)
        {
            var mid = (low + high + 1) / 2;
            if (sorted[mid].CompareTo(value) <= 0) low = mid; else high = mid - 1;
        }
        return low;
    }

    public int SectionOf(int index) => Find(_firstItem, index);

    public CellRect RectOf(int index)
    {
        var section = SectionOf(index);
        var item = index - _firstItem[section];
        return new(Margin + item % Columns * (CellSize + Gap),
            _top[section] + _header + item / Columns * (CellSize + Gap), CellSize);
    }

    /// <summary>First and last (inclusive) index in the band, or (0, -1) for none.</summary>
    public (int First, int Last) Visible(double top, double bottom)
    {
        if (Count == 0) return (0, -1);
        var last = bottom >= Height ? Count - 1 : Math.Max(0, IndexAtOrAfter(bottom + CellSize + Gap) - 1);
        return (Math.Min(Count - 1, IndexAtOrAfter(top)), last);
    }

    /// <summary>The first item of the row that ends below <paramref name="y"/>.</summary>
    private int IndexAtOrAfter(double y)
    {
        var section = Find(_top, y);
        var row = Math.Max(0, (int)((y - _top[section] - _header) / (CellSize + Gap)));
        return Math.Min(_firstItem[section + 1], _firstItem[section] + row * Columns);
    }

    public IEnumerable<Header> Headers(double top, double bottom)
    {
        for (var s = Find(_top, top); s < Days.Count && _top[s] <= bottom; s++) yield return new(s, _top[s]);
    }

    public double HeaderTop(int section) => _top[section];
    /// <summary>The day at a height, for the heading that stays in view.</summary>
    public int SectionAt(double y) => Find(_top, y);

    /// <summary>The photo at a point, or -1 between photos.</summary>
    public int IndexAt(double x, double y)
    {
        if (Count == 0 || y < 0) return -1;
        var section = Find(_top, y);
        var (dx, dy) = (x - Margin, y - _top[section] - _header);
        if (dx < 0 || dy < 0) return -1;
        var step = CellSize + Gap;
        var (column, row) = ((int)(dx / step), (int)(dy / step));
        if (column >= Columns || dx % step > CellSize || dy % step > CellSize) return -1;
        var index = _firstItem[section] + row * Columns + column;
        return index < _firstItem[section + 1] ? index : -1;
    }

    /// <summary>Photos touched by a selection rectangle.</summary>
    public IEnumerable<int> Inside(double left, double top, double right, double bottom)
    {
        var (first, last) = Visible(top, bottom);
        for (var i = first; i <= last; i++)
        {
            var r = RectOf(i);
            if (r.X < right && r.X + r.Size > left && r.Y < bottom && r.Y + r.Size > top) yield return i;
        }
    }

    public int Move(int from, GridMove move, double viewportHeight)
    {
        if (Count == 0) return -1;
        if (from < 0) return 0;
        var page = Math.Max(1, (int)(viewportHeight / (CellSize + Gap)));
        return move switch
        {
            GridMove.Left => Math.Max(0, from - 1),
            GridMove.Right => Math.Min(Count - 1, from + 1),
            GridMove.Start => 0,
            GridMove.End => Count - 1,
            GridMove.Up => Vertical(from, -1),
            GridMove.Down => Vertical(from, 1),
            GridMove.PageUp => Repeat(from, -1, page),
            _ => Repeat(from, 1, page),
        };
    }

    private int Repeat(int from, int direction, int times)
    {
        for (var i = 0; i < times; i++) from = Vertical(from, direction);
        return from;
    }

    private int Vertical(int from, int direction)
    {
        var section = SectionOf(from);
        var item = from - _firstItem[section];
        var (row, column) = (item / Columns + direction, item % Columns);
        if (row < 0)
        {
            if (section == 0) return from;
            section--;
            row = Rows(_firstItem[section + 1] - _firstItem[section]) - 1;
        }
        else if (row >= Rows(_firstItem[section + 1] - _firstItem[section]))
        {
            if (section == _firstItem.Length - 2) return from;
            section++;
            row = 0;
        }
        return Math.Min(_firstItem[section + 1] - 1, _firstItem[section] + row * Columns + column);
    }

    // The core groups by UTC day, so format in UTC too.
    public static string DayTitle(long dayStart) => Format(dayStart, "d MMMM yyyy");
    public static string MonthTitle(long dayStart) => Format(dayStart, "MMMM yyyy");

    private static string Format(long dayStart, string format)
    {
        try { return DateTimeOffset.FromUnixTimeSeconds(dayStart).ToString(format, CultureInfo.InvariantCulture); }
        catch (ArgumentOutOfRangeException) { return "Unknown Date"; } // long.MinValue marks photos without a date
    }
}
