using MySynologyPhotos.Editing;
using SkiaSharp;

namespace MySynologyPhotos.Tests;

/// <summary>The same expectations as for the Windows editor, and HEIC.</summary>
public sealed class ImageEditorTests : IDisposable
{
    private readonly string _folder = Directory.CreateTempSubdirectory("msp-edit-").FullName;
    public void Dispose() => Directory.Delete(_folder, recursive: true);

    private string Save(byte[] bytes)
    {
        var path = Path.Combine(_folder, Guid.NewGuid().ToString("N"));
        File.WriteAllBytes(path, bytes);
        return path;
    }

    private string Picture(ushort orientation = 1, string? date = null) => Save(Samples.Jpeg(Samples.Tiff(orientation, date)));

    private static (int W, int H, string Corners) Look(byte[] jpeg)
    {
        Assert.True(jpeg is [0xFF, 0xD8, ..]);
        using var bitmap = SKBitmap.Decode(jpeg);
        return Samples.Look(bitmap);
    }

    /// <summary>The EXIF values as another program reads them, "name=value" on lines.</summary>
    private string Details(byte[] jpeg) => Program.Run("identify", ["-format", "%[EXIF:*]", "jpeg:" + Save(jpeg)]);

    [Theory] // corners of the source clockwise: R G W B
    [InlineData(0, 80, 40, "RGWB"), InlineData(1, 40, 80, "BRGW"), InlineData(2, 80, 40, "WBRG"), InlineData(3, 40, 80, "GWBR"), InlineData(-1, 40, 80, "GWBR"), InlineData(5, 40, 80, "BRGW")]
    public async Task Turns_clockwise(int turns, int w, int h, string corners) =>
        Assert.Equal((w, h, corners), Look(await ImageEditor.RenderAsync(Picture(), turns, Crop.Full)));

    [Theory] // 6: the camera was turned, show it a quarter clockwise. 3: upside down. 5: mirrored too.
    [InlineData(6, 0, 40, 80, "BRGW"), InlineData(6, 1, 80, 40, "WBRG"), InlineData(3, 0, 80, 40, "WBRG"), InlineData(5, 1, 80, 40, "GRBW")]
    public async Task Respects_the_camera_orientation_and_does_not_apply_it_twice(ushort orientation, int turns, int w, int h, string corners)
    {
        var result = await ImageEditor.RenderAsync(Picture(orientation, "2020:05:06 07:08:09"), turns, Crop.Full);
        Assert.Equal((w, h, corners), Look(result));
        using var codec = SKCodec.Create(new MemoryStream(result));
        Assert.Equal(SKEncodedOrigin.TopLeft, codec.EncodedOrigin);
        Assert.DoesNotContain("Orientation", Details(result));
    }

    [Fact]
    public async Task Crops_the_turned_picture()
    {
        // A quarter turn gives 40 x 80 with B R on top; its upper right part is red only.
        Assert.Equal((20, 40, "RRRR"), Look(await ImageEditor.RenderAsync(Picture(), 1, new Crop(.5, 0, 1, .5))));
    }

    [Theory]
    [InlineData(true), InlineData(false)]
    public async Task Keeps_date_and_camera(bool little)
    {
        var tiff = Samples.Tiff(6, "2020:05:06 07:08:09", "2021:01:01 01:01:01", "2022:02:02 02:02:02", "Acme", "Q7", little);
        foreach (var source in new[] { Samples.Jpeg(tiff), Samples.Heic(tiff) })
        {
            var details = Details(await ImageEditor.RenderAsync(Save(source), 1, Crop.Full, 5)).Split('\n').Select(l => l.Trim()).ToArray();
            foreach (var expected in new[] { "DateTimeOriginal=2020:05:06 07:08:09", "DateTimeDigitized=2020:05:06 07:08:09", "DateTime=2020:05:06 07:08:09", "Make=Acme", "Model=Q7" })
                Assert.Contains(details, d => d.EndsWith(expected, StringComparison.OrdinalIgnoreCase));
        }
    }

    [Theory]
    [InlineData(null), InlineData("0000:00:00 00:00:00"), InlineData("    :  :     :  :  ")]
    public async Task Takes_the_date_from_the_NAS_when_there_is_none(string? empty)
    {
        // The NAS stores the clock of the camera as UTC, and that clock belongs in the file, in every time zone.
        var seconds = new DateTimeOffset(2020, 5, 6, 7, 8, 9, TimeSpan.Zero).ToUnixTimeSeconds();
        Assert.Contains("DateTimeOriginal=2020:05:06 07:08:09", Details(await ImageEditor.RenderAsync(Picture(1, empty), 1, Crop.Full, seconds)));
        Assert.DoesNotContain("DateTime", Details(await ImageEditor.RenderAsync(Picture(1, empty), 1, Crop.Full)));
    }

    [Fact]
    public async Task A_preview_is_small_and_has_no_details_and_the_source_stays_as_it_was()
    {
        var path = Picture(6, "2020:05:06 07:08:09");
        var before = await File.ReadAllBytesAsync(path);
        var preview = await ImageEditor.RenderAsync(path, 0, Crop.Full, 5, maxSide: 40);
        Assert.Equal((20, 40, "BRGW"), Look(preview));
        Assert.Equal("", Details(preview));
        await ImageEditor.RenderAsync(path, 1, Crop.Full);
        Assert.Equal(before, await File.ReadAllBytesAsync(path));
    }

    [Fact]
    public async Task Writes_sRGB_and_white_behind_transparency()
    {
        var result = await ImageEditor.RenderAsync(Save(Samples.Jpeg(space: Samples.Swapped)), 0, Crop.Full);
        Assert.Equal("GRWB", Look(result).Corners);
        using (var codec = SKCodec.Create(new MemoryStream(result))) Assert.True(codec.Info.ColorSpace.IsSrgb);

        using var clear = new SKBitmap(new SKImageInfo(40, 40, SKColorType.Rgba8888, SKAlphaType.Unpremul));
        clear.Erase(SKColors.Transparent);
        using var png = clear.Encode(SKEncodedImageFormat.Png, 100);
        Assert.Equal("WWWW", Look(await ImageEditor.RenderAsync(Save(png.ToArray()), 0, Crop.Full)).Corners);
        Assert.Equal("WWWW", Look(await ImageEditor.RenderAsync(Save(Samples.Heic(transparent: true)), 0, Crop.Full)).Corners);
    }

    [Fact]
    public async Task A_file_that_is_no_picture_or_was_cut_off_fails()
    {
        var jpeg = Samples.Jpeg(w: 400, h: 300);
        foreach (var bad in new[] { "not a picture"u8.ToArray(), [], jpeg[..(jpeg.Length / 2)], Samples.Heic()[..600] })
            await Assert.ThrowsAnyAsync<Exception>(() => ImageEditor.RenderAsync(Save(bad), 0, Crop.Full));
        await Assert.ThrowsAsync<FileNotFoundException>(() => ImageEditor.RenderAsync(Path.Combine(_folder, "none"), 0, Crop.Full));
    }
}
