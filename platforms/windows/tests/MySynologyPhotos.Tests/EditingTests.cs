using MySynologyPhotos.Editing;
using MySynologyPhotos.Library;
using Windows.Foundation;
using Windows.Graphics.Imaging;
using Windows.Storage.Streams;

namespace MySynologyPhotos.Tests;

/// <summary>Real pictures through the real Windows codecs, checked by the colour of their corners.</summary>
public sealed class ImageEditorTests : IDisposable
{
    private readonly string _folder = Directory.CreateTempSubdirectory("msp-edit-").FullName;
    public void Dispose() => Directory.Delete(_folder, recursive: true);

    /// <summary>80 x 40: red, green on top and blue, white below.</summary>
    private async Task<string> PictureAsync(ushort orientation = 1, DateTimeOffset? date = null)
    {
        const int w = 80, h = 40;
        var pixels = new byte[w * h * 4];
        for (var y = 0; y < h; y++)
            for (var x = 0; x < w; x++)
            {
                var (r, g, b) = (y < h / 2, x < w / 2) switch
                { (true, true) => (255, 0, 0), (true, false) => (0, 255, 0), (false, true) => (0, 0, 255), _ => (255, 255, 255) };
                (pixels[(y * w + x) * 4], pixels[(y * w + x) * 4 + 1], pixels[(y * w + x) * 4 + 2], pixels[(y * w + x) * 4 + 3]) =
                    ((byte)b, (byte)g, (byte)r, 255);
            }
        using var stream = new InMemoryRandomAccessStream();
        var encoder = await BitmapEncoder.CreateAsync(BitmapEncoder.JpegEncoderId, stream);
        encoder.SetPixelData(BitmapPixelFormat.Bgra8, BitmapAlphaMode.Ignore, w, h, 96, 96, pixels);
        var properties = new BitmapPropertySet { ["System.Photo.Orientation"] = new BitmapTypedValue(orientation, PropertyType.UInt16) };
        if (date is { } d) properties["System.Photo.DateTaken"] = new BitmapTypedValue(d, PropertyType.DateTime);
        await encoder.BitmapProperties.SetPropertiesAsync(properties);
        await encoder.FlushAsync();
        stream.Seek(0);
        var bytes = new byte[stream.Size];
        await stream.AsStreamForRead().ReadExactlyAsync(bytes);
        var path = Path.Combine(_folder, $"{orientation}.jpg");
        await File.WriteAllBytesAsync(path, bytes);
        return path;
    }

    /// <summary>Size, corner colours clockwise from top left, orientation and date of a result.</summary>
    private static async Task<(uint W, uint H, string Corners, ushort Orientation, DateTimeOffset? Date)> LookAsync(byte[] jpeg)
    {
        using var stream = new MemoryStream(jpeg).AsRandomAccessStream();
        var decoder = await BitmapDecoder.CreateAsync(stream);
        var data = (await decoder.GetPixelDataAsync(BitmapPixelFormat.Bgra8, BitmapAlphaMode.Ignore, new BitmapTransform(),
            ExifOrientationMode.IgnoreExifOrientation, ColorManagementMode.DoNotColorManage)).DetachPixelData();
        var (w, h) = (decoder.PixelWidth, decoder.PixelHeight);
        char At(uint x, uint y)
        {
            var i = (y * w + x) * 4;
            return (data[i + 2] > 128, data[i + 1] > 128, data[i] > 128) switch
            { (true, true, true) => 'W', (true, false, false) => 'R', (false, true, false) => 'G', (false, false, true) => 'B', _ => '?' };
        }
        var found = await decoder.BitmapProperties.GetPropertiesAsync(["System.Photo.Orientation", "System.Photo.DateTaken"]);
        return (w, h, new string([At(4, 4), At(w - 5, 4), At(w - 5, h - 5), At(4, h - 5)]),
            found.TryGetValue("System.Photo.Orientation", out var o) ? (ushort)o.Value : (ushort)1,
            found.TryGetValue("System.Photo.DateTaken", out var d) ? (DateTimeOffset)d.Value : null);
    }

    [Theory] // corners of the source clockwise: R G W B
    [InlineData(0, 80, 40, "RGWB"), InlineData(1, 40, 80, "BRGW"), InlineData(2, 80, 40, "WBRG"), InlineData(3, 40, 80, "GWBR"), InlineData(-1, 40, 80, "GWBR")]
    public async Task Turns_clockwise(int turns, uint w, uint h, string corners)
    {
        var r = await LookAsync(await ImageEditor.RenderAsync(await PictureAsync(), turns, Crop.Full));
        Assert.Equal((w, h, corners), (r.W, r.H, r.Corners));
    }

    [Theory] // 6: the camera was turned, show it a quarter clockwise. 3: upside down.
    [InlineData(6, 0, 40, 80, "BRGW"), InlineData(6, 1, 80, 40, "WBRG"), InlineData(3, 0, 80, 40, "WBRG")]
    public async Task Respects_the_camera_orientation_and_does_not_apply_it_twice(ushort orientation, int turns, uint w, uint h, string corners)
    {
        var r = await LookAsync(await ImageEditor.RenderAsync(await PictureAsync(orientation), turns, Crop.Full));
        Assert.Equal((w, h, corners, (ushort)1), (r.W, r.H, r.Corners, r.Orientation));
    }

    [Fact]
    public async Task Crops_the_turned_picture()
    {
        // A quarter turn gives 40 x 80 with B R on top; its upper right part is red only.
        var r = await LookAsync(await ImageEditor.RenderAsync(await PictureAsync(), 1, new Crop(.5, 0, 1, .5)));
        Assert.Equal((20u, 40u, "RRRR"), (r.W, r.H, r.Corners));
    }

    [Fact]
    public async Task Keeps_the_date_and_takes_the_one_from_the_NAS_when_there_is_none()
    {
        var date = new DateTimeOffset(2020, 5, 6, 7, 8, 9, TimeSpan.Zero);
        var kept = await LookAsync(await ImageEditor.RenderAsync(await PictureAsync(1, date), 1, Crop.Full, 5));
        Assert.Equal(date, kept.Date);
        // The NAS stores the clock of the camera as UTC, and that clock belongs in the file, in every time zone.
        var given = await ImageEditor.RenderAsync(await PictureAsync(), 1, Crop.Full, date.ToUnixTimeSeconds());
        Assert.Contains("2020:05:06 07:08:09", System.Text.Encoding.Latin1.GetString(given));
    }

    [Fact]
    public async Task A_preview_is_small_and_the_source_stays_as_it_was()
    {
        var path = await PictureAsync(6);
        var before = await File.ReadAllBytesAsync(path);
        var r = await LookAsync(await ImageEditor.RenderAsync(path, 0, Crop.Full, maxSide: 40));
        Assert.Equal((20u, 40u), (r.W, r.H));
        await ImageEditor.RenderAsync(path, 1, Crop.Full);
        Assert.Equal(before, await File.ReadAllBytesAsync(path));
    }

    [Fact]
    public async Task A_file_that_is_no_picture_fails()
    {
        var path = Path.Combine(_folder, "x.heic");
        await File.WriteAllTextAsync(path, "not a picture");
        await Assert.ThrowsAnyAsync<Exception>(() => ImageEditor.RenderAsync(path, 0, Crop.Full));
    }
}

public sealed class OriginalsStoreTests : IDisposable
{
    private readonly string _cache = Directory.CreateTempSubdirectory("msp-orig-").FullName;
    private readonly FakeCore _fake;
    private readonly OriginalsStore _store;
    private long _limit = 1000;

    public OriginalsStoreTests()
    {
        (var core, _fake) = FakeCore.Create();
        _store = new(Make.Client(core), _cache, () => _limit);
        Directory.CreateDirectory(Path.Combine(_cache, "originals"));
        _fake.On("DownloadOriginal", a =>
        {
            var path = Path.Combine(_cache, "originals", $"syno-orig-{a[1]}");
            File.WriteAllBytes(path, new byte[100]);
            return path;
        });
    }

    public void Dispose() => Directory.Delete(_cache, recursive: true);

    [Fact]
    public async Task Downloads_once()
    {
        var both = await Task.WhenAll(_store.GetAsync(Space.Personal, Make.Asset(1)), _store.GetAsync(Space.Personal, Make.Asset(1)));
        Assert.Equal(both[0], await _store.GetAsync(Space.Personal, Make.Asset(1)));
        Assert.Equal(both[0], both[1]);
        Assert.Equal(1, _fake.Count("DownloadOriginal"));
        Assert.Equal(".jpg", Path.GetExtension(both[0]));
    }

    [Fact]
    public async Task A_download_that_ends_after_sign_out_leaves_no_file()
    {
        await _store.GetAsync(Space.Personal, Make.Asset(1));
        using var gate = new ManualResetEventSlim();
        _fake.On("DownloadOriginal", _ =>
        {
            gate.Wait(5000);
            var path = Path.Combine(_cache, "originals", "syno-orig-late");
            File.WriteAllBytes(path, new byte[100]);
            return path;
        });
        var late = _store.GetAsync(Space.Personal, Make.Asset(2));
        _store.Forget();
        gate.Set();
        await Assert.ThrowsAsync<OperationCanceledException>(() => late);
        Assert.Empty(Directory.GetFiles(Path.Combine(_cache, "originals")));
    }

    [Fact]
    public async Task Another_program_gets_a_copy_that_sign_out_removes()
    {
        var copy = await _store.CopyToOpenAsync(Space.Personal, Make.Asset(1, "Beach.exe"));
        Assert.Equal("Beach.jpg", Path.GetFileName(copy));
        // It is removed later, so nobody may save work into it.
        Assert.Throws<UnauthorizedAccessException>(() => File.WriteAllText(copy, "changed"));
        _store.Forget();
        Assert.False(File.Exists(copy));
    }

    [Fact]
    public async Task A_copy_that_is_still_open_does_not_keep_the_others()
    {
        var copies = new List<string>();
        for (var i = 1; i <= 3; i++) copies.Add(await _store.CopyToOpenAsync(Space.Personal, Make.Asset(i)));
        copies.Sort(); // the first folder is the one in use
        using (File.Open(copies[0], FileMode.Open, FileAccess.Read, FileShare.Read)) _store.RemoveOpened();
        Assert.Equal([true, false, false], copies.Select(File.Exists));
        _store.RemoveOpened();
        Assert.False(File.Exists(copies[0]));
    }

    [Fact]
    public async Task Drops_the_oldest_but_never_the_one_just_asked_for()
    {
        _limit = 250;
        var paths = new List<string>();
        for (var i = 1; i <= 4; i++)
        {
            paths.Add(await _store.GetAsync(Space.Personal, Make.Asset(i)));
            File.SetLastWriteTimeUtc(paths[^1], DateTime.UtcNow.AddHours(i - 10));
        }
        Assert.Equal([false, false, true, true], paths.Select(File.Exists));
        _limit = 1;
        Assert.True(File.Exists(await _store.GetAsync(Space.Personal, Make.Asset(9))));
    }

    [Theory]
    [InlineData("a.HEIC", MediaKind.Photo, "", "heic"), InlineData("a.exe", MediaKind.Photo, "", "jpg"), InlineData("a.jpg.lnk", MediaKind.Photo, "", "jpg")]
    [InlineData("a.heic", MediaKind.Video, "", "mov"), InlineData("a.bat", MediaKind.Video, "mp4", "mp4"), InlineData("a", MediaKind.Video, "exe", "mov")]
    [InlineData("a.MOV", MediaKind.Video, "", "mov")]
    public void Only_media_extensions(string name, MediaKind kind, string container, string expected) =>
        Assert.Equal(expected, OriginalsStore.Extension(Make.Asset(1, name, kind: kind) with { containerType = container }));

    [Fact]
    public async Task A_drag_gets_copies_with_their_names_and_never_the_cache()
    {
        var paths = await _store.CopyToDragAsync(Space.Personal, [Make.Asset(1, "IMG_1.jpg"), Make.Asset(2, "IMG_1.jpg")]);
        Assert.Equal(["IMG_1.jpg", "IMG_1 (2).jpg"], paths.Select(Path.GetFileName));
        // The folder goes at the next start, so work saved into a copy would be lost.
        Assert.All(paths, p => Assert.True(File.GetAttributes(p).HasFlag(FileAttributes.ReadOnly)));
        Assert.Equal((400, 4), _store.Usage()); // they take space too
        Assert.True(_store.RemoveOpened());
        Assert.All(paths, p => Assert.False(File.Exists(p)));
        Assert.Equal((200, 2), _store.Usage());
    }

    [Fact]
    public async Task Only_originals_on_this_pc_can_be_dragged_at_once()
    {
        Asset[] both = [Make.Asset(1), Make.Asset(2)];
        await _store.GetAsync(Space.Personal, both[0]);
        Assert.False(_store.AreHere(Space.Personal, both));
        await _store.GetAsync(Space.Personal, both[1]);
        Assert.True(_store.AreHere(Space.Personal, both));
        Assert.False(_store.AreHere(Space.Shared, both));
    }

    [Fact]
    public async Task A_drag_that_fails_leaves_no_copies()
    {
        _fake.On("DownloadOriginal", a => (long)a[1]! == 1002 ? throw new CoreException.Network("gone") : Original());
        await Assert.ThrowsAsync<CoreException.Network>(() => _store.CopyToDragAsync(Space.Personal, [Make.Asset(1), Make.Asset(2)]));
        Assert.Empty(Directory.GetDirectories(Path.Combine(_cache, "opened")));

        string Original() { var path = Path.Combine(_cache, "originals", "syno-orig-1"); File.WriteAllBytes(path, new byte[100]); return path; }
    }

    [Fact]
    public async Task The_cache_can_be_emptied_but_not_under_a_download()
    {
        var download = new TaskCompletionSource<string>(TaskCreationOptions.RunContinuationsAsynchronously);
        await _store.GetAsync(Space.Personal, Make.Asset(1));
        _fake.On("DownloadOriginal", _ => download.Task);
        var loading = _store.GetAsync(Space.Personal, Make.Asset(2));
        Assert.False(_store.Clear());
        Assert.Equal((100, 1), _store.Usage());
        var part = Path.Combine(_cache, "originals", "syno-orig-2");
        File.WriteAllBytes(part, new byte[100]);
        download.SetResult(part);
        await loading;
        for (var i = 0; i < 200 && !_store.Clear(); i++) await Task.Delay(5); // the store forgets a finished download a moment later
        Assert.Equal((0, 0), _store.Usage());
    }

    [Fact]
    public async Task Clearing_the_cache_takes_the_copies_too_but_not_an_open_one()
    {
        var copy = await _store.CopyToOpenAsync(Space.Personal, Make.Asset(1));
        using (File.OpenRead(copy)) Assert.False(_store.Clear());
        Assert.Equal((100, 1), _store.Usage());
        Assert.True(_store.Clear());
        Assert.Equal((0, 0), _store.Usage());
    }

    [Theory]
    [InlineData("NUL.jpg", "_NUL.jpg"), InlineData("con.tar.png", "_con.tar.png"), InlineData("Com1.mov.jpg", "_Com1.mov.jpg")]
    [InlineData("CONCERT.jpg", "CONCERT.jpg"), InlineData("COM.jpg", "COM.jpg"), InlineData("IMG NUL.jpg", "IMG NUL.jpg")]
    [InlineData("..\\..\\x.jpg", "x.jpg"), InlineData("a:b?.png", "a_b_.png"), InlineData("run.exe", "run.jpg"), InlineData("...", "photo.jpg")]
    public void Names_for_copies_are_plain_file_names(string name, string expected) =>
        Assert.Equal(expected, OriginalsStore.CopyName(Make.Asset(1, name)));
}
