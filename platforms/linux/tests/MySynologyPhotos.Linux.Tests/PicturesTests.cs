using System.Buffers.Binary;
using System.Diagnostics;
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

    [Theory] // An iPhone writes the rotation twice: for the format, and in EXIF. It counts once.
    [InlineData(null, 1, 80, 40, "RGWB"), InlineData(3, 6, 40, 80, "BRGW"), InlineData(2, 3, 80, 40, "WBRG"), InlineData(1, 8, 40, 80, "GWBR")]
    public void Heic_is_turned_once(int? turn, ushort orientation, int w, int h, string corners) =>
        Assert.Equal((w, h, corners), Look(Pictures.Show(Samples.Heic(Samples.Tiff(orientation), turn: turn))));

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
        // An odd size gets a box with the visible part (clap, 40 bytes) and one with the stored
        // size (ispe, 20 bytes). Changed here to 8 x 8 visible, and in the order of a camera: ispe first.
        var heic = Samples.Heic(w: 79, h: 39);
        var at = Samples.Find(heic, "clap") - 4;
        Assert.Equal(at + 44, Samples.Find(heic, "ispe"));
        byte[] clap = heic[at..(at + 40)], ispe = heic[(at + 40)..(at + 60)];
        foreach (var (place, value) in new[] { (8, 8), (12, 1), (16, 8), (20, 1), (24, 0), (28, 1), (32, 0), (36, 1) })
            BinaryPrimitives.WriteInt32BigEndian(clap.AsSpan(place), value);
        ispe.CopyTo(heic, at);
        clap.CopyTo(heic, at + 20);
        using (var image = Heif.Decode(heic, 10_000)) Assert.Equal((8, 8), (image.Width, image.Height));
        Assert.Contains("too large", Assert.Throws<InvalidDataException>(() => Heif.Decode(heic, 1000).Dispose()).Message);
        // Smaller than one side: libheif itself refuses, before there is a picture to ask about.
        Assert.StartsWith("libheif: ", Assert.Throws<InvalidDataException>(() => Heif.Decode(Samples.Heic(), 50).Dispose()).Message);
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
