using System.Buffers.Binary;
using System.Runtime.InteropServices;
using System.Text;
using MySynologyPhotos.Desktop;
using SkiaSharp;

namespace MySynologyPhotos.Tests;

/// <summary>Small pictures of 80 x 40: red, green on top and blue, white below.</summary>
internal static unsafe class Samples
{
    /// <summary>A profile in which red and green have changed places, so it cannot be overlooked.</summary>
    public static readonly SKColorSpace Swapped = SKColorSpace.CreateRgb(SKColorSpaceTransferFn.Srgb,
        new SKColorSpaceXyz(0.3851f, 0.4361f, 0.1431f, 0.7169f, 0.2225f, 0.0606f, 0.0971f, 0.0139f, 0.7141f));

    public static SKBitmap Picture(int w = 80, int h = 40, SKColorSpace? space = null)
    {
        var bitmap = new SKBitmap(new SKImageInfo(w, h, SKColorType.Rgba8888, SKAlphaType.Opaque, space ?? SKColorSpace.CreateSrgb()));
        var p = (byte*)bitmap.GetPixels();
        for (var y = 0; y < h; y++)
            for (var x = 0; x < w; x++, p += 4)
            {
                var white = y >= h / 2 && x >= w / 2;
                p[0] = (byte)(white || (y < h / 2 && x < w / 2) ? 255 : 0);
                p[1] = (byte)(white || (y < h / 2 && x >= w / 2) ? 255 : 0);
                p[2] = (byte)(y >= h / 2 ? 255 : 0);
                p[3] = 255;
            }
        return bitmap;
    }

    public static byte[] Jpeg(byte[]? tiff = null, int w = 80, int h = 40, SKColorSpace? space = null)
    {
        using var bitmap = Picture(w, h, space);
        using var data = bitmap.Encode(SKEncodedImageFormat.Jpeg, 95);
        var jpeg = data.ToArray();
        if (tiff is null) return jpeg;
        var length = tiff.Length + 8;
        return [0xFF, 0xD8, 0xFF, 0xE1, (byte)(length >> 8), (byte)length, .. "Exif\0\0"u8, .. tiff, .. jpeg[2..]];
    }

    public static byte[] Png()
    {
        using var bitmap = Picture();
        using var data = bitmap.Encode(SKEncodedImageFormat.Png, 100);
        return data.ToArray();
    }

    /// <summary>Written by hand here, so the tests do not depend on the code under test.</summary>
    public static byte[] Tiff(ushort orientation = 1, string? original = null, string? digitized = null, string? changed = null,
        string? make = null, string? model = null, bool little = true)
    {
        var b = new List<byte>();
        void U16(int v) { var t = new byte[2]; if (little) BinaryPrimitives.WriteUInt16LittleEndian(t, (ushort)v); else BinaryPrimitives.WriteUInt16BigEndian(t, (ushort)v); b.AddRange(t); }
        void U32(int v) { var t = new byte[4]; if (little) BinaryPrimitives.WriteInt32LittleEndian(t, v); else BinaryPrimitives.WriteInt32BigEndian(t, v); b.AddRange(t); }
        var texts = new List<byte>();
        const int textsAt = 8 + 2 + 5 * 12 + 4 + 2 + 2 * 12 + 4;
        void Text(int tag, string? value)
        {
            if (value is null) { U16(0xFFF0); U16(1); U32(1); U32(0); return; } // a tag nobody knows
            var bytes = Encoding.Latin1.GetBytes(value + "\0");
            U16(tag); U16(2); U32(bytes.Length);
            if (bytes.Length <= 4) { b.AddRange(bytes); b.AddRange(new byte[4 - bytes.Length]); return; }
            U32(textsAt + texts.Count); texts.AddRange(bytes);
        }
        b.AddRange(little ? "II*\0"u8.ToArray() : "MM\0*"u8.ToArray());
        U32(8);
        U16(5);
        Text(0x010F, make); Text(0x0110, model);
        U16(0x0112); U16(3); U32(1); U16(orientation); U16(0);
        Text(0x0132, changed);
        U16(0x8769); U16(4); U32(1); U32(8 + 2 + 5 * 12 + 4);
        U32(0);
        U16(2);
        Text(0x9003, original); Text(0x9004, digitized);
        U32(0);
        return [.. b, .. texts];
    }

    /// <summary>HEVC like an iPhone writes it. turn: quarter turns to the left, in the file format itself.</summary>
    public static byte[] Heic(byte[]? tiff = null, byte[]? icc = null, int? turn = null, int w = 80, int h = 40, bool transparent = false)
    {
        var path = Path.GetTempFileName();
        IntPtr context = heif_context_alloc(), options = heif_encoding_options_alloc(), image = 0, encoder = 0, handle = 0;
        try
        {
            Heif.Check(heif_image_create(w, h, 1, 11, out image));
            Heif.Check(heif_image_add_plane(image, 10, w, h, 8));
            var to = heif_image_get_plane(image, 10, out var stride);
            using (var picture = Picture(w, h))
                for (var y = 0; y < h; y++) new ReadOnlySpan<byte>((byte*)picture.GetPixels() + y * w * 4, w * 4).CopyTo(new Span<byte>(to + y * stride, w * 4));
            if (transparent) for (var y = 0; y < h; y++) for (var x = 0; x < w; x++) to[y * stride + x * 4 + 3] = 0;
            if (icc is not null) fixed (byte* p = icc) Heif.Check(heif_image_set_raw_color_profile(image, "prof", p, (nuint)icc.Length));
            Heif.Check(heif_context_get_encoder_for_format(context, 1, out encoder));
            Heif.Check(heif_encoder_set_lossy_quality(encoder, 90));
            ((byte*)options)[2] = 0; // no workaround for old Macs: an odd size gets a clap box
            Heif.Check(heif_context_encode_image(context, image, encoder, options, out handle));
            if (tiff is not null) fixed (byte* p = tiff) Heif.Check(heif_context_add_exif_metadata(context, handle, p, tiff.Length));
            Heif.Check(heif_context_write_to_file(context, path));
            var file = File.ReadAllBytes(path);
            if (turn is { } t)
            {
                // The box with the bit depth has the same place and size that a rotation box may have.
                var at = Find(file, "pixi");
                "irot"u8.CopyTo(file.AsSpan(at));
                file.AsSpan(at + 4, 8).Clear();
                file[at + 4] = (byte)t;
            }
            return file;
        }
        finally
        {
            if (handle != 0) heif_image_handle_release(handle);
            if (encoder != 0) heif_encoder_release(encoder);
            if (image != 0) heif_image_release(image);
            heif_encoding_options_free(options);
            heif_context_free(context);
            File.Delete(path);
        }
    }

    public static int Find(byte[] file, string box)
    {
        var at = file.AsSpan().IndexOf(Encoding.ASCII.GetBytes(box));
        Assert.True(at > 0, $"no {box} in the sample");
        return at;
    }

    /// <summary>The ICC profile that Skia writes into a JPEG.</summary>
    public static byte[] Icc(SKColorSpace space)
    {
        var jpeg = Jpeg(space: space);
        var at = Find(jpeg, "ICC_PROFILE");
        return jpeg[(at + 14)..(at - 2 + BinaryPrimitives.ReadUInt16BigEndian(jpeg.AsSpan(at - 2)))];
    }

    /// <summary>The colours of the corners clockwise from top left, and the size.</summary>
    public static (int W, int H, string Corners) Look(SKBitmap b)
    {
        char At(int x, int y)
        {
            var c = b.GetPixel(x, y);
            return (c.Red > 128, c.Green > 128, c.Blue > 128) switch
            { (true, true, true) => 'W', (true, false, false) => 'R', (false, true, false) => 'G', (false, false, true) => 'B', _ => '?' };
        }
        int w = b.Width, h = b.Height, m = Math.Min(4, Math.Min(w, h) / 4);
        return (w, h, new string([At(m, m), At(w - 1 - m, m), At(w - 1 - m, h - 1 - m), At(m, h - 1 - m)]));
    }

    private const string Lib = "libheif.so.1";
    [DllImport(Lib)] private static extern IntPtr heif_context_alloc();
    [DllImport(Lib)] private static extern void heif_context_free(IntPtr c);
    [DllImport(Lib)] private static extern IntPtr heif_encoding_options_alloc();
    [DllImport(Lib)] private static extern void heif_encoding_options_free(IntPtr o);
    [DllImport(Lib)] private static extern void heif_image_release(IntPtr i);
    [DllImport(Lib)] private static extern void heif_image_handle_release(IntPtr h);
    [DllImport(Lib)] private static extern void heif_encoder_release(IntPtr e);
    [DllImport(Lib)] private static extern Heif.Error heif_image_create(int w, int h, int colorspace, int chroma, out IntPtr image);
    [DllImport(Lib)] private static extern Heif.Error heif_image_add_plane(IntPtr image, int channel, int w, int h, int bits);
    [DllImport(Lib)] private static extern byte* heif_image_get_plane(IntPtr image, int channel, out int stride);
    [DllImport(Lib)] private static extern Heif.Error heif_image_set_raw_color_profile(IntPtr image, string type, byte* data, nuint size);
    [DllImport(Lib)] private static extern Heif.Error heif_context_get_encoder_for_format(IntPtr c, int format, out IntPtr encoder);
    [DllImport(Lib)] private static extern Heif.Error heif_encoder_set_lossy_quality(IntPtr e, int quality);
    [DllImport(Lib)] private static extern Heif.Error heif_context_encode_image(IntPtr c, IntPtr image, IntPtr encoder, IntPtr options, out IntPtr handle);
    [DllImport(Lib)] private static extern Heif.Error heif_context_add_exif_metadata(IntPtr c, IntPtr handle, byte* data, int size);
    [DllImport(Lib)] private static extern Heif.Error heif_context_write_to_file(IntPtr c, string path);
}
