using System.Buffers.Binary;
using System.Diagnostics;
using System.Runtime.InteropServices;
using Avalonia;
using Avalonia.Media.Imaging;
using MySynologyPhotos.Desktop;
using MySynologyPhotos.Editing;
using SkiaSharp;

namespace MySynologyPhotos.Tests;

public sealed class PicturesTests : IDisposable
{
    private readonly string _folder = Directory.CreateTempSubdirectory("msp-pictures-").FullName;
    public void Dispose() => Directory.Delete(_folder, recursive: true);

    private string Save(byte[] bytes, string name = "picture")
    {
        var path = Path.Combine(_folder, name);
        File.WriteAllBytes(path, bytes);
        return path;
    }

    /// <summary>What Avalonia will draw.</summary>
    private static unsafe (int W, int H, string Corners) Look(Bitmap bitmap)
    {
        using (bitmap)
        using (var copy = new SKBitmap(new SKImageInfo(bitmap.PixelSize.Width, bitmap.PixelSize.Height, SKColorType.Bgra8888, SKAlphaType.Premul)))
        {
            bitmap.CopyPixels(new PixelRect(bitmap.PixelSize), copy.GetPixels(), copy.ByteCount, copy.RowBytes);
            return Samples.Look(copy);
        }
    }

    [Theory] // The corners of the source clockwise: R G W B.
    [InlineData(1, "RGWB"), InlineData(2, "GRBW"), InlineData(3, "WBRG"), InlineData(4, "BWGR")]
    [InlineData(5, "RBWG"), InlineData(6, "BRGW"), InlineData(7, "WGRB"), InlineData(8, "GWBR")]
    public void Shows_every_camera_orientation_upright(ushort orientation, string corners)
    {
        var jpeg = Samples.Jpeg(Samples.Tiff(orientation));
        var (w, h) = orientation < 5 ? (80, 40) : (40, 80);
        Assert.Equal((w, h, corners), Look(Pictures.Show(jpeg)));
        Assert.Equal((w / 4, h / 4, corners), Look(Pictures.ShowFile(Save(jpeg), 20)));
        // The same as another program makes of it.
        var other = Path.Combine(_folder, "other.png");
        Program.Run("convert", [Save(jpeg, "in.jpg"), "-auto-orient", other]);
        using var bitmap = SKBitmap.Decode(other);
        Assert.Equal((w, h, corners), Samples.Look(bitmap));
    }

    [Fact]
    public void Scales_down_to_the_longest_side_and_never_up()
    {
        var path = Save(Samples.Jpeg(w: 1601, h: 799));
        Assert.Equal((500, 249, "RGWB"), Look(Pictures.ShowFile(path, 500)));
        Assert.Equal((1601, 799, "RGWB"), Look(Pictures.ShowFile(path, 5000)));
        Assert.Equal((1, 1), Look(Pictures.ShowFile(path, 1)) is var tiny ? (tiny.W, tiny.H) : default);
        Assert.Equal((40, 20, "RGWB"), Look(Pictures.ShowFile(Save(Samples.Png()), 40)));
        Assert.Equal((40, 20, "RGWB"), Look(Pictures.ShowFile(Save(Samples.Heic()), 40)));
        Assert.Throws<ArgumentOutOfRangeException>(() => Pictures.ShowFile(path, 0));
    }

    [Fact]
    public void Colours_are_converted_from_the_profile_of_the_picture()
    {
        Assert.Equal("GRWB", Look(Pictures.Show(Samples.Jpeg(space: Samples.Swapped))).Corners);
        Assert.Equal("GRWB", Look(Pictures.Show(Samples.Heic(icc: Samples.Icc(Samples.Swapped)))).Corners);
        Assert.Equal("RGWB", Look(Pictures.Show(Samples.Heic(icc: [1, 2, 3]))).Corners); // no usable profile
    }

    // Primaries and white as x and y, from table 2 of ITU-T H.273.
    private static readonly double[] P3 = [.680, .320, .265, .690, .150, .060], Bt2020 = [.708, .292, .170, .797, .131, .046], Bt709 = [.640, .330, .300, .600, .150, .060];
    private static readonly double[] D65 = [.3127, .3290];

    /// <summary>
    /// A file with only the numbers, primaries and transfer. Saved ones, because older
    /// versions of libheif do not write the numbers into a HEIC. Made from five squares
    /// of 64 x 64 with heif-enc 1.23.7: -L -p chroma=444 --matrix_coefficients 0
    /// --colour_primaries 9 --transfer_characteristic 13, so the colours are stored without loss.
    /// </summary>
    [Theory]
    [InlineData(12, 13), InlineData(12, 2), InlineData(12, 1), InlineData(9, 13), InlineData(9, 1), InlineData(9, 6), InlineData(9, 14), InlineData(9, 15)]
    [InlineData(1, 13), InlineData(1, 1), InlineData(2, 2)] // shown as sRGB
    [InlineData(9, 16), InlineData(9, 18), InlineData(12, 16)] // HDR: left as it is
    public void Colours_given_as_numbers_are_converted_as_the_standard_says(int primaries, int transfer)
    {
        foreach (var name in new[] { "numbers.heic", "numbers.avif" })
        {
            var file = Samples.Saved(name);
            var at = Samples.Find(file, "colrnclx") + 8;
            Assert.Equal([0, 9, 0, 13, 0, 0], file[at..(at + 6)]);
            (file[at + 1], file[at + 3]) = ((byte)primaries, (byte)transfer);
            using var shown = PictureFile.Render(file);
            var x = 32;
            foreach (var (r, g, b) in new (byte, byte, byte)[] { (200, 110, 90), (90, 160, 100), (100, 110, 190), (128, 128, 128), (255, 255, 255) })
            {
                var (got, expected) = (shown.GetPixel(x, 32), Expected(primaries, transfer, r, g, b));
                var far = new[] { got.Red - expected[0], got.Green - expected[1], got.Blue - expected[2] }.Max(Math.Abs);
                Assert.True(far <= 1.5, $"{name} {r},{g},{b}: {got.Red},{got.Green},{got.Blue}, and it should be {string.Join(", ", expected.Select(e => e.ToString("0.0")))}");
                x += 64;
            }
        }
    }

    private static double[] Expected(int primaries, int transfer, params byte[] rgb)
    {
        if (primaries is not (9 or 12) || transfer is 16 or 18) return [.. rgb.Select(v => (double)v)];
        // The two curves of the standard, the other way round.
        double Bt709Curve(double v) => v < 4.5 * .018053968510807 ? v / 4.5 : Math.Pow((v + .09929682680944) / 1.09929682680944, 1 / .45);
        double SrgbCurve(double v) => v <= .04045 ? v / 12.92 : Math.Pow((v + .055) / 1.055, 2.4);
        Func<double, double> curve = transfer is 2 or 13 ? SrgbCurve : Bt709Curve;
        var light = rgb.Select(v => curve(v / 255.0)).ToArray();
        // All three have the white of D65, so it stays as it is.
        var linear = Solve(ToXyz(Bt709), Times(ToXyz(primaries == 9 ? Bt2020 : P3), light));
        return [.. linear.Select(v => 255 * Math.Clamp(v <= .0031308 ? 12.92 * v : 1.055 * Math.Pow(v, 1 / 2.4) - .055, 0, 1))];
    }

    private static double[] Xyz(double x, double y) => [x / y, 1, (1 - x - y) / y];
    private static double[] Times(double[][] columns, double[] v) => [.. Enumerable.Range(0, 3).Select(i => columns[0][i] * v[0] + columns[1][i] * v[1] + columns[2][i] * v[2])];
    private static double Det(double[] a, double[] b, double[] c) => a[0] * (b[1] * c[2] - b[2] * c[1]) - b[0] * (a[1] * c[2] - a[2] * c[1]) + c[0] * (a[1] * b[2] - a[2] * b[1]);
    private static double[] Solve(double[][] m, double[] v) => [Det(v, m[1], m[2]) / Det(m[0], m[1], m[2]), Det(m[0], v, m[2]) / Det(m[0], m[1], m[2]), Det(m[0], m[1], v) / Det(m[0], m[1], m[2])];

    /// <summary>Each primary as bright as it has to be for all three together to be the white.</summary>
    private static double[][] ToXyz(double[] p)
    {
        double[][] m = [Xyz(p[0], p[1]), Xyz(p[2], p[3]), Xyz(p[4], p[5])];
        var bright = Solve(m, Xyz(D65[0], D65[1]));
        return [.. m.Select((column, i) => column.Select(v => v * bright[i]).ToArray())];
    }

    [Theory] // An iPhone writes the rotation twice: for the format, and in EXIF. It counts once.
    [InlineData(0, 1, 160, 80, "RGWB"), InlineData(3, 6, 80, 160, "BRGW"), InlineData(2, 3, 160, 80, "WBRG"), InlineData(1, 8, 80, 160, "GWBR")]
    public void Heic_is_turned_once(byte turn, ushort orientation, int w, int h, string corners) =>
        Assert.Equal((w, h, corners), Look(Pictures.Show(Samples.Turned(turn, orientation))));

    [Theory]
    [InlineData("-b", "10"), InlineData("-A"), InlineData("-A", "-b", "10")]
    public void Reads_ten_bit_and_avif(params string[] options)
    {
        var (png, deep, heif) = (Save(Samples.Png(), "a.png"), Path.Combine(_folder, "b.png"), Path.Combine(_folder, "c.heif"));
        Program.Run("convert", [png, "-depth", "16", "PNG48:" + deep]);
        Program.Run("heif-enc", [deep, .. options, "-o", heif]);
        Assert.Equal((80, 40, "RGWB"), Look(Pictures.ShowFile(heif, 100)));
    }

    [Fact]
    public void Works_on_many_threads_at_once()
    {
        byte[] jpeg = Samples.Jpeg(Samples.Tiff(6)), heic = Samples.Heic();
        Parallel.For(0, 200, new ParallelOptions { MaxDegreeOfParallelism = 16 }, i =>
            Assert.Equal(i % 2 == 0 ? "BRGW" : "RGWB", Look(Pictures.Show(i % 2 == 0 ? jpeg : heic)).Corners));
    }

    [Fact]
    public async Task A_picture_that_is_far_too_large_fails_before_it_takes_memory()
    {
        var png = Samples.Png();
        BinaryPrimitives.WriteInt32BigEndian(png.AsSpan(16), 60_000);
        BinaryPrimitives.WriteInt32BigEndian(png.AsSpan(20), 60_000);
        BinaryPrimitives.WriteUInt32BigEndian(png.AsSpan(29), Crc(png.AsSpan(12, 17)));
        var heic = Samples.Heic();
        var size = Samples.Find(heic, "ispe") + 8;
        BinaryPrimitives.WriteInt32BigEndian(heic.AsSpan(size), 30_000);
        BinaryPrimitives.WriteInt32BigEndian(heic.AsSpan(size + 4), 30_000);
        foreach (var bomb in new[] { png, heic })
        {
            var path = Save(bomb);
            Assert.Matches("too large|exceeds the maximum", Assert.Throws<InvalidDataException>(() => Pictures.Show(bomb)).Message);
            Assert.Matches("too large|exceeds the maximum", Assert.Throws<InvalidDataException>(() => Pictures.ShowFile(path, 100)).Message);
            Assert.Matches("too large|exceeds the maximum", (await Assert.ThrowsAsync<InvalidDataException>(() => ImageEditor.RenderAsync(path, 0, Crop.Full))).Message);
        }
    }

    [Fact]
    public void A_small_part_of_a_picture_that_is_too_large_fails_too()
    {
        // 160 x 80 stored, of which a clap box shows 8 x 8. The box takes the place of
        // the one with this profile, which has the same length.
        var heic = Samples.Heic(icc: new byte[28], w: 160, h: 80);
        var at = Samples.Find(heic, "colr");
        Assert.Equal(40, heic[at - 1]);
        "clap"u8.CopyTo(heic.AsSpan(at));
        foreach (var value in new[] { 8, 1, 8, 1, 0, 1, 0, 1 }) // width, height and offsets as fractions
            BinaryPrimitives.WriteInt32BigEndian(heic.AsSpan(at += 4), value);
        using (var image = Heif.Decode(heic, 20_000)) Assert.Equal((8, 8), (image.Width, image.Height));
        Assert.Contains("too large", Assert.Throws<InvalidDataException>(() => Heif.Decode(heic, 1000).Dispose()).Message);
        // A limit below one side. Until 1.18 libheif refuses while it reads the file. Newer ones do so when
        // they decode, after the check of this app.
        var newer = NativeLibrary.TryGetExport(NativeLibrary.Load("libheif.so.1"), "heif_context_get_security_limits", out _);
        Assert.StartsWith(newer ? "The picture is too large" : "libheif: ", Assert.Throws<InvalidDataException>(() => Heif.Decode(Samples.Heic(), 50).Dispose()).Message);
    }

    private static uint Crc(ReadOnlySpan<byte> data)
    {
        var crc = uint.MaxValue;
        foreach (var b in data)
        {
            crc ^= b;
            for (var i = 0; i < 8; i++) crc = (crc & 1) != 0 ? crc >> 1 ^ 0xEDB88320 : crc >> 1;
        }
        return ~crc;
    }

    [Fact]
    public void A_file_that_was_cut_off_fails()
    {
        foreach (var whole in new[] { Samples.Jpeg(w: 400, h: 300), Samples.Png(), Samples.Heic() })
            foreach (var part in new[] { 0, 1, 13, whole.Length / 4, whole.Length / 2, whole.Length * 3 / 4 })
            {
                Assert.ThrowsAny<Exception>(() => Pictures.Show(whole[..part]));
                Assert.ThrowsAny<Exception>(() => Pictures.ShowFile(Save(whole[..part]), 50));
            }
    }

    [Fact]
    public void Random_damage_never_ends_the_app()
    {
        var random = new Random(1);
        var read = 0;
        foreach (var whole in new[] { Samples.Jpeg(Samples.Tiff(6)), Samples.Png(), Samples.Heic(Samples.Tiff(6), Samples.Icc(Samples.Swapped)) })
            for (var i = 0; i < 400; i++)
            {
                var broken = whole.ToArray();
                for (var n = random.Next(1, 8); n > 0; n--) broken[random.Next(broken.Length)] = (byte)random.Next(256);
                try { Pictures.Show(broken).Dispose(); read++; }
                catch (Exception e) when (e is InvalidDataException or OutOfMemoryException) { }
            }
        Assert.InRange(read, 1, 1199);
    }

    [Fact]
    public void Gives_all_memory_back()
    {
        byte[] heic = Samples.Heic(w: 1600, h: 1200), jpeg = Samples.Jpeg(w: 1600, h: 1200);
        void Round() { Pictures.Show(heic).Dispose(); Pictures.Show(jpeg).Dispose(); Assert.ThrowsAny<Exception>(() => Pictures.Show(jpeg[..(jpeg.Length / 2)])); }
        for (var i = 0; i < 10; i++) Round();
        var before = Used();
        for (var i = 0; i < 60; i++) Round(); // one lost picture a round would be 460 MB
        Assert.InRange(Used() - before, long.MinValue, 200_000_000);

        static long Used() { GC.Collect(); GC.WaitForPendingFinalizers(); using var me = Process.GetCurrentProcess(); return me.PrivateMemorySize64; }
    }
}
