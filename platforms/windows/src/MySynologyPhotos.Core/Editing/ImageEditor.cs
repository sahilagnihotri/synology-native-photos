using Windows.Foundation;
using Windows.Graphics.Imaging;
using Windows.Storage.Streams;

namespace MySynologyPhotos.Editing;

/// <summary>
/// Renders an edit to a new JPEG in memory. The source file is only read. The
/// preview and the saved copy use this same code, so they cannot differ.
/// </summary>
public static class ImageEditor
{
    /// <param name="quarterTurns">Clockwise turns of 90 degrees, after the camera's own orientation.</param>
    /// <param name="crop">Part of the turned picture to keep.</param>
    /// <param name="maxSide">Scales down to this many pixels, for a preview.</param>
    public static async Task<byte[]> RenderAsync(string path, int quarterTurns, Crop crop, long? takenAt = null, uint? maxSide = null)
    {
        await using var file = new FileStream(path, FileMode.Open, FileAccess.Read, FileShare.Read);
        using var input = file.AsRandomAccessStream();
        var decoder = await BitmapDecoder.CreateAsync(input);

        var scale = new BitmapTransform { InterpolationMode = BitmapInterpolationMode.Fant };
        if (maxSide is { } side && Math.Max(decoder.PixelWidth, decoder.PixelHeight) is var longest && longest > side)
        {
            scale.ScaledWidth = Math.Max(1, (uint)((ulong)decoder.PixelWidth * side / longest));
            scale.ScaledHeight = Math.Max(1, (uint)((ulong)decoder.PixelHeight * side / longest));
        }
        using var upright = await decoder.GetSoftwareBitmapAsync(BitmapPixelFormat.Bgra8, BitmapAlphaMode.Premultiplied,
            scale, ExifOrientationMode.RespectExifOrientation, ColorManagementMode.ColorManageToSRgb);

        using var output = new InMemoryRandomAccessStream();
        var quality = new BitmapPropertySet { ["ImageQuality"] = new BitmapTypedValue(0.93f, PropertyType.Single) };
        var encoder = await BitmapEncoder.CreateAsync(BitmapEncoder.JpegEncoderId, output, quality);
        encoder.SetSoftwareBitmap(upright);

        var turns = ((quarterTurns % 4) + 4) % 4;
        encoder.BitmapTransform.Rotation = (BitmapRotation)turns;
        var (width, height) = turns % 2 == 0
            ? ((uint)upright.PixelWidth, (uint)upright.PixelHeight)
            : ((uint)upright.PixelHeight, (uint)upright.PixelWidth);
        var (x, y, w, h) = crop.Pixels(width, height);
        encoder.BitmapTransform.Bounds = new BitmapBounds { X = x, Y = y, Width = w, Height = h };

        if (maxSide is null) await CopyDetailsAsync(decoder, encoder, takenAt);
        await encoder.FlushAsync();

        output.Seek(0);
        var bytes = new byte[output.Size];
        await output.AsStreamForRead().ReadExactlyAsync(bytes);
        return bytes;
    }

    /// <summary>
    /// Without the date the copy would jump to today in the library. The
    /// orientation is left out on purpose: the pixels are upright now.
    /// </summary>
    private static async Task CopyDetailsAsync(BitmapDecoder decoder, BitmapEncoder encoder, long? takenAt)
    {
        const string date = "System.Photo.DateTaken";
        string[] names = [date, "System.Photo.CameraManufacturer", "System.Photo.CameraModel"];
        var values = new BitmapPropertySet();
        try { foreach (var (name, value) in await decoder.BitmapProperties.GetPropertiesAsync(names)) values[name] = value; }
        catch (Exception) { } // a format without readable properties
        if (!values.ContainsKey(date) && takenAt is { } seconds)
        {
            // EXIF has no time zone: Windows writes the local clock of this value, and it must show the clock of the camera.
            var camera = DateTime.SpecifyKind(DateTimeOffset.FromUnixTimeSeconds(seconds).UtcDateTime, DateTimeKind.Local);
            values[date] = new BitmapTypedValue(new DateTimeOffset(camera), PropertyType.DateTime);
        }
        foreach (var (name, value) in values)
        {
            try { await encoder.BitmapProperties.SetPropertiesAsync(new BitmapPropertySet { [name] = value }); }
            catch (Exception) { }
        }
    }
}
