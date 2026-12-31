using System.Globalization;

namespace MySynologyPhotos.Editing;

/// <summary>A crop as fractions of the (already rotated) picture.</summary>
public readonly record struct Crop(double Left, double Top, double Right, double Bottom)
{
    public static readonly Crop Full = new(0, 0, 1, 1);
    public const double Smallest = 0.02;

    /// <summary>Moves edges by a fraction, keeping the crop inside the picture and not too small.</summary>
    public Crop Drag(double dx, double dy, bool left, bool top, bool right, bool bottom)
    {
        var c = this;
        if (left && right && top && bottom)
        {
            dx = Math.Clamp(dx, -Left, 1 - Right);
            dy = Math.Clamp(dy, -Top, 1 - Bottom);
            return new(Left + dx, Top + dy, Right + dx, Bottom + dy);
        }
        if (left) c = c with { Left = Math.Clamp(Left + dx, 0, Right - Smallest) };
        if (right) c = c with { Right = Math.Clamp(Right + dx, Left + Smallest, 1) };
        if (top) c = c with { Top = Math.Clamp(Top + dy, 0, Bottom - Smallest) };
        if (bottom) c = c with { Bottom = Math.Clamp(Bottom + dy, Top + Smallest, 1) };
        return c;
    }

    /// <summary>The crop in whole pixels, never empty and never outside the picture.</summary>
    public (uint X, uint Y, uint Width, uint Height) Pixels(uint width, uint height)
    {
        var x = Math.Min((uint)Math.Floor(Math.Clamp(Left, 0, 1) * width), width - 1);
        var y = Math.Min((uint)Math.Floor(Math.Clamp(Top, 0, 1) * height), height - 1);
        var w = (uint)Math.Clamp(Math.Round((Right - Left) * width), 1, width - x);
        var h = (uint)Math.Clamp(Math.Round((Bottom - Top) * height), 1, height - y);
        return (x, y, w, h);
    }
}

public static class EditedCopy
{
    /// <summary>A new name, so the upload can never replace the original.</summary>
    public static string FileName(string original, DateTime now)
    {
        var name = Path.GetFileNameWithoutExtension(original.Replace('\\', '/').Split('/')[^1])
            .Replace("..", "_").Trim();
        return $"{(name.Length == 0 ? "photo" : name)}-edited-{now.ToString("yyyyMMdd-HHmmss", CultureInfo.InvariantCulture)}.jpg";
    }
}
