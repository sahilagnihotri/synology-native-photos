using MySynologyPhotos.Desktop;
using SkiaSharp;

namespace MySynologyPhotos.Editing;

/// <summary>
/// Renders an edit to a new JPEG in memory. The source file is only read. The
/// preview and the saved copy use this same code, so they cannot differ.
/// </summary>
public static class ImageEditor
{
    /// <param name="quarterTurns">Clockwise turns of 90 degrees, after the camera's own orientation.</param>
    /// <param name="crop">Part of the turned picture to keep.</param>
    /// <param name="takenAt">Date for the copy when the source has none.</param>
    /// <param name="maxSide">Scales down to this many pixels, for a preview.</param>
    public static Task<byte[]> RenderAsync(string path, int quarterTurns, Crop crop, long? takenAt = null, uint? maxSide = null) => Task.Run(async () =>
    {
        var file = await PictureFile.ReadAsync(path);
        // A JPEG has no transparency.
        using var picture = PictureFile.Render(file, quarterTurns, crop, maxSide, SKColors.White);
        using var pixels = picture.PeekPixels();
        using var jpeg = pixels.Encode(new SKJpegEncoderOptions(93)) ?? throw new InvalidDataException("The picture cannot be saved as a JPEG.");
        return maxSide is null ? Details(file, takenAt).AddTo(jpeg.AsSpan()) : jpeg.ToArray();
    });

    /// <summary>Without the date the copy would jump to today in the library.</summary>
    private static Exif Details(byte[] file, long? takenAt)
    {
        var found = Heif.Is(file) ? Exif.FromHeif(Heif.Exif(file)) : Exif.FromJpeg(file);
        // The NAS stores the clock of the camera as UTC, and EXIF has that clock without a time zone.
        return found.Taken is null && takenAt is { } seconds
            ? found with { Taken = DateTimeOffset.FromUnixTimeSeconds(seconds).UtcDateTime } : found;
    }
}
