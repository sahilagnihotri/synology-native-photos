using Avalonia;
using Avalonia.Media.Imaging;
using Avalonia.Platform;
using SkiaSharp;

namespace MySynologyPhotos.Desktop;

/// <summary>
/// Pictures for the screen: upright and in sRGB. Safe on any thread. Everything
/// here throws when the picture cannot be read.
/// </summary>
public static class Pictures
{
    /// <summary>For thumbnails and previews of the NAS. Several load at once, so less is allowed than for a file.</summary>
    private const long MaxPreviewPixels = 64_000_000;

    public static Bitmap Show(byte[] bytes) => ToAvalonia(PictureFile.Render(bytes, maxPixels: MaxPreviewPixels));

    /// <summary>The longest side of the result is at most maxSide pixels. A small picture keeps its size.</summary>
    public static Bitmap ShowFile(string path, int maxSide)
    {
        ArgumentOutOfRangeException.ThrowIfNegativeOrZero(maxSide);
        return ToAvalonia(PictureFile.Render(Task.Run(() => PictureFile.ReadAsync(path)).GetAwaiter().GetResult(), maxSide: (uint)maxSide));
    }

    private static Bitmap ToAvalonia(SKBitmap picture)
    {
        using (picture)
            return new Bitmap(PixelFormat.Bgra8888, AlphaFormat.Premul, picture.GetPixels(),
                new PixelSize(picture.Width, picture.Height), new Vector(96, 96), picture.RowBytes);
    }
}
