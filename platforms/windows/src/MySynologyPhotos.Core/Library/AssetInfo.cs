using System.Globalization;

namespace MySynologyPhotos.Library;

/// <summary>The rows of the info panel. A detail the NAS did not give has no row.</summary>
public static class AssetInfo
{
    public static IReadOnlyList<(string Label, string Value)> Rows(Asset a)
    {
        var rows = new List<(string, string)>();
        void Add(string label, string? value) { if (!string.IsNullOrWhiteSpace(value)) rows.Add((label, value.Trim())); }

        Add("Name", a.filename);
        Add(a.takenAt is null && a.addedAt is not null ? "Date added" : "Date taken", When(a));
        Add("Description", a.description);
        Add("Rating", Stars(a.rating));
        Add("Dimensions", a is { width: > 0, height: > 0 } ? $"{a.width} x {a.height}" : null);
        Add("Size", FileSize(a.fileSize));
        Add("Camera", a.camera);
        Add("Lens", a.lens);
        Add("Aperture", a.aperture);
        Add("Exposure", a.exposureTime);
        Add("Focal length", a.focalLength);
        Add("ISO", a.iso);
        if (a.mediaKind == MediaKind.Video)
        {
            Add("Duration", Duration(a.duration));
            Add("Frame rate", FrameRate(a.framerate));
            Add("Codec", a.videoCodec);
            Add("Container", a.containerType);
        }
        if (a is { latitude: { } latitude, longitude: { } longitude })
            Add("Location", string.Create(CultureInfo.InvariantCulture, $"{latitude:F5}, {longitude:F5}"));
        return rows;
    }

    /// <summary>When the photo was taken, else when the NAS got it.</summary>
    public static string When(Asset a) => a.takenAt is { } taken ? Text(taken, TimeSpan.Zero) : Date(a.addedAt);

    /// <summary>A moment, in the time of this PC. Not for the time a photo was taken: see <see cref="When"/>.</summary>
    public static string Date(long? unixSeconds) => unixSeconds is { } seconds ? Text(seconds, null) : "Unknown";

    /// <summary>
    /// The NAS stores the clock of the camera as if it were UTC, so a taken time
    /// is shown in UTC on every PC. The day headings and Synology's own web page
    /// do the same.
    /// </summary>
    private static string Text(long seconds, TimeSpan? offset)
    {
        try
        {
            var at = DateTimeOffset.FromUnixTimeSeconds(seconds);
            return (offset is { } o ? at.ToOffset(o) : at.ToLocalTime()).ToString("d MMMM yyyy, HH:mm", CultureInfo.InvariantCulture);
        }
        catch (ArgumentOutOfRangeException) { return "Unknown"; }
    }

    internal static string? Stars(int rating) =>
        Math.Clamp(rating, 0, 5) is > 0 and var filled ? new string('★', filled) + new string('☆', 5 - filled) : null;

    public static string? FileSize(ulong? bytes)
    {
        if (bytes is not > 0) return null;
        double value = bytes.Value;
        string[] units = ["bytes", "KB", "MB", "GB", "TB"];
        var unit = 0;
        while (value >= 1024 && unit < units.Length - 1) { value /= 1024; unit++; }
        return string.Create(CultureInfo.InvariantCulture, $"{Math.Round(value, unit > 1 ? 1 : 0)} {units[unit]}");
    }

    /// <summary>The NAS gives milliseconds as text. Text that is not a number is shown as it is.</summary>
    public static string? Duration(string raw)
    {
        if (!double.TryParse(raw, NumberStyles.Float, CultureInfo.InvariantCulture, out var ms)) return raw;
        if (!double.IsFinite(ms) || ms is <= 0 or > 1e12) return null;
        var t = TimeSpan.FromSeconds(Math.Round(ms / 1000));
        return t.TotalHours >= 1 ? $"{(int)t.TotalHours}:{t.Minutes:00}:{t.Seconds:00}" : $"{t.Minutes}:{t.Seconds:00}";
    }

    internal static string? FrameRate(string raw) =>
        !double.TryParse(raw, NumberStyles.Float, CultureInfo.InvariantCulture, out var fps) ? raw
        : fps > 0 && double.IsFinite(fps) ? $"{Math.Round(fps)} fps" : null;
}
