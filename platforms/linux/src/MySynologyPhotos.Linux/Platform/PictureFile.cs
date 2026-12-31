using MySynologyPhotos.Editing;
using SkiaSharp;

namespace MySynologyPhotos.Desktop;

/// <summary>
/// Reads a picture and draws it upright in sRGB. The viewer and the editor use
/// this same code. The files are of unknown origin, so their size is checked
/// before any memory is taken for them.
/// </summary>
internal static class PictureFile
{
    /// <summary>The largest phone cameras have 200 megapixels, which is 800 MB once decoded.</summary>
    public const long MaxPixels = 210_000_000;
    private const long MaxFileBytes = 500_000_000;

    public static async Task<byte[]> ReadAsync(string path)
    {
        await using var file = new FileStream(path, FileMode.Open, FileAccess.Read, FileShare.Read, 1, useAsync: true);
        if (file.Length > MaxFileBytes) throw new InvalidDataException("The file is too large for a picture.");
        var bytes = new byte[file.Length];
        await file.ReadExactlyAsync(bytes);
        return bytes;
    }

    public static void CheckSize(int width, int height, long maxPixels)
    {
        if (width <= 0 || height <= 0) throw new InvalidDataException("The picture has no size.");
        if ((long)width * height > maxPixels) throw new InvalidDataException($"The picture is too large: {width} x {height}.");
    }

    /// <summary>
    /// The order is: the camera's orientation, scale down to maxSide, quarter
    /// turns clockwise, crop. The result is 8 bit BGRA, premultiplied, sRGB.
    /// </summary>
    public static SKBitmap Render(byte[] file, int quarterTurns = 0, Crop? crop = null, uint? maxSide = null,
        SKColor? background = null, long maxPixels = MaxPixels)
    {
        var (image, size, origin) = Heif.Is(file) ? FromHeif(file, maxPixels, maxSide) : FromSkia(file, maxPixels, maxSide);
        using (image)
        {
            var matrix = SKMatrix.CreateScale((float)size.Width / image.Width, (float)size.Height / image.Height);
            var sampling = image.Info.Size == size ? new SKSamplingOptions(SKFilterMode.Nearest) : new SKSamplingOptions(SKFilterMode.Linear, SKMipmapMode.Linear);
            Turn(origin);
            Turn((((quarterTurns % 4) + 4) % 4) switch
            {
                1 => SKEncodedOrigin.RightTop, 2 => SKEncodedOrigin.BottomRight, 3 => SKEncodedOrigin.LeftBottom, _ => SKEncodedOrigin.TopLeft,
            });
            var (x, y, w, h) = (crop ?? Crop.Full).Pixels((uint)size.Width, (uint)size.Height);
            matrix = SKMatrix.Concat(SKMatrix.CreateTranslation(-(float)x, -(float)y), matrix);

            var result = NewBitmap(new SKSizeI((int)w, (int)h));
            try
            {
                using var canvas = new SKCanvas(result);
                canvas.Clear(background ?? SKColors.Transparent);
                canvas.SetMatrix(matrix);
                canvas.DrawImage(image, 0, 0, sampling);
                canvas.Flush();
                return result;
            }
            catch { result.Dispose(); throw; }

            void Turn(SKEncodedOrigin how)
            {
                matrix = SKMatrix.Concat(Upright(how, size), matrix);
                if (how >= SKEncodedOrigin.LeftTop) size = new(size.Height, size.Width);
            }
        }
    }

    private static (SKImage, SKSizeI, SKEncodedOrigin) FromHeif(byte[] file, long maxPixels, uint? maxSide)
    {
        var image = Heif.Decode(file, maxPixels);
        return (image, Fit(image.Info.Size, maxSide), SKEncodedOrigin.TopLeft); // it is upright already
    }

    private static (SKImage, SKSizeI, SKEncodedOrigin) FromSkia(byte[] file, long maxPixels, uint? maxSide)
    {
        using var data = SKData.CreateCopy(file);
        using var codec = SKCodec.Create(data) ?? throw new InvalidDataException("This is no picture that can be read.");
        CheckSize(codec.Info.Width, codec.Info.Height, maxPixels);
        var size = Fit(codec.Info.Size, maxSide);
        // A JPEG can be decoded at eighths of its size: much faster and smaller.
        var read = Enumerable.Range(1, 8).Select(n => codec.GetScaledDimensions(n / 8f))
            .FirstOrDefault(s => s.Width >= size.Width && s.Height >= size.Height, codec.Info.Size);
        using var bitmap = NewBitmap(read);
        // A file that ends too early fails too. Half a picture must not be saved
        // as an edited copy, and the viewer has the preview of the NAS instead.
        var result = codec.GetPixels(bitmap.Info, bitmap.GetPixels());
        if (result != SKCodecResult.Success) throw new InvalidDataException($"The picture cannot be read: {result}.");
        bitmap.SetImmutable(); // so the image shares the pixels
        return (SKImage.FromBitmap(bitmap) ?? throw new OutOfMemoryException(), size, codec.EncodedOrigin);
    }

    private static SKBitmap NewBitmap(SKSizeI size)
    {
        var bitmap = new SKBitmap();
        if (bitmap.TryAllocPixels(new SKImageInfo(size.Width, size.Height, SKColorType.Bgra8888, SKAlphaType.Premul, SKColorSpace.CreateSrgb()))) return bitmap;
        bitmap.Dispose();
        throw new OutOfMemoryException("Not enough memory for this picture.");
    }

    private static SKSizeI Fit(SKSizeI size, uint? maxSide)
    {
        var longest = Math.Max(size.Width, size.Height);
        return maxSide is { } side && longest > side
            ? new((int)Math.Max(1, (long)size.Width * side / longest), (int)Math.Max(1, (long)size.Height * side / longest))
            : size;
    }

    /// <summary>Moves a picture of this size, stored with this EXIF orientation, to how it is looked at.</summary>
    private static SKMatrix Upright(SKEncodedOrigin origin, SKSizeI size)
    {
        float w = size.Width, h = size.Height;
        return origin switch
        {
            SKEncodedOrigin.TopRight => new(-1, 0, w, 0, 1, 0, 0, 0, 1),
            SKEncodedOrigin.BottomRight => new(-1, 0, w, 0, -1, h, 0, 0, 1),
            SKEncodedOrigin.BottomLeft => new(1, 0, 0, 0, -1, h, 0, 0, 1),
            SKEncodedOrigin.LeftTop => new(0, 1, 0, 1, 0, 0, 0, 0, 1),
            SKEncodedOrigin.RightTop => new(0, -1, h, 1, 0, 0, 0, 0, 1),
            SKEncodedOrigin.RightBottom => new(0, -1, h, -1, 0, w, 0, 0, 1),
            SKEncodedOrigin.LeftBottom => new(0, 1, 0, -1, 0, w, 0, 0, 1),
            _ => SKMatrix.Identity,
        };
    }
}
