using MySynologyPhotos.Editing;

namespace MySynologyPhotos.Tests;

public sealed class ExifTests
{
    [Fact]
    public void Reads_values_and_writes_them_back()
    {
        var exif = Exif.FromTiff(Samples.Tiff(6, "2020:05:06 07:08:09", make: "Acm\u00e9", model: "Q7", little: false));
        Assert.Equal(new Exif("Acm\u00e9", "Q7", new DateTime(2020, 5, 6, 7, 8, 9)), exif);
        Assert.Equal(exif, Exif.FromJpeg(exif.AddTo(Samples.Jpeg())));
        var plain = Samples.Jpeg();
        Assert.Equal(plain, new Exif(null, null, null).AddTo(plain));
        // Only the second date, and the date of the last change is no date of the photo.
        Assert.Equal(new DateTime(2021, 1, 1, 1, 1, 1), Exif.FromTiff(Samples.Tiff(digitized: "2021:01:01 01:01:01", changed: "2022:01:01 01:01:01")).Taken);
        Assert.Null(Exif.FromTiff(Samples.Tiff(changed: "2022:01:01 01:01:01")).Taken);
    }

    [Fact]
    public void Broken_blocks_never_throw()
    {
        var whole = Samples.Tiff(6, "2020:05:06 07:08:09", "2021:01:01 01:01:01", "2022:01:01 01:01:01", "Acme Cameras", "Q7000");
        byte[] heif = [0, 0, 0, 0, .. whole], jpeg = Samples.Jpeg(whole);
        for (var n = 0; n <= heif.Length; n++) { Exif.FromTiff(whole.AsSpan(0, Math.Min(n, whole.Length))); Exif.FromHeif(heif.AsSpan(0, n)); }
        for (var n = 0; n <= jpeg.Length; n++) Exif.FromJpeg(jpeg.AsSpan(0, n));
        // The numbers that matter at the edges, at every place.
        foreach (var value in new uint[] { 0, 1, 7, 0x7FFFFFFF, 0x80000000, 0xFFFFFFF7, 0xFFFFFFFC, 0xFFFFFFFF, (uint)whole.Length, (uint)whole.Length - 1, (uint)whole.Length - 2 })
            for (var at = 0; at + 4 <= whole.Length; at++)
            {
                var broken = whole.ToArray();
                BitConverter.TryWriteBytes(broken.AsSpan(at), value);
                Exif.FromTiff(broken);
                Exif.FromHeif([.. BitConverter.GetBytes(System.Buffers.Binary.BinaryPrimitives.ReverseEndianness(value)), .. broken]);
            }
        var random = new Random(2);
        for (var i = 0; i < 200_000; i++)
        {
            var broken = whole.ToArray();
            for (var n = random.Next(1, 6); n > 0; n--) broken[random.Next(broken.Length)] = (byte)random.Next(256);
            Exif.FromTiff(broken);
        }
        for (var i = 0; i < 20_000; i++)
        {
            var broken = jpeg.ToArray();
            for (var n = random.Next(1, 6); n > 0; n--) broken[random.Next(Math.Min(400, broken.Length))] = (byte)random.Next(256);
            Exif.FromJpeg(broken);
        }
    }
}
