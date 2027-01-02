using MySynologyPhotos.Library;

namespace MySynologyPhotos.Tests;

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
    public async Task A_copy_for_another_program_that_fails_leaves_nothing()
    {
        var tooLong = Make.Asset(1, new string('a', 300) + ".jpg"); // no disk takes this name
        await Assert.ThrowsAnyAsync<IOException>(() => _store.CopyToOpenAsync(Space.Personal, tooLong));
        Assert.Empty(Directory.GetDirectories(Path.Combine(_cache, "opened")));
    }

#if WINDOWS // elsewhere an open file can be deleted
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
#endif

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

    [Fact]
    public async Task A_download_that_is_running_neither_goes_nor_counts()
    {
        _limit = 250;
        var done = await _store.GetAsync(Space.Personal, Make.Asset(1));
        var running = Path.Combine(Path.GetDirectoryName(done)!, ".tmp-1-0123456789abcdef-0");
        File.WriteAllBytes(running, new byte[1000]);
        File.SetLastWriteTimeUtc(done, DateTime.UtcNow.AddHours(-2));
        _store.Prune();
        Assert.True(File.Exists(running) && File.Exists(done));
        File.SetLastWriteTimeUtc(running, DateTime.UtcNow.AddHours(-5));
        _store.Prune();
        Assert.True(File.Exists(running) && File.Exists(done));
    }

    [Theory]
    [InlineData("a.HEIC", MediaKind.Photo, "", "heic"), InlineData("a.exe", MediaKind.Photo, "", "jpg"), InlineData("a.jpg.lnk", MediaKind.Photo, "", "jpg")]
    [InlineData("a.heic", MediaKind.Video, "", "mov"), InlineData("a.bat", MediaKind.Video, "mp4", "mp4"), InlineData("a", MediaKind.Video, "exe", "mov")]
    [InlineData("a.MOV", MediaKind.Video, "", "mov")]
    [InlineData("a.PSD", MediaKind.Photo, "", "psd"), InlineData("a.jxl", MediaKind.Photo, "", "jxl"), InlineData("a.rwl", MediaKind.Photo, "", "rwl")]
    [InlineData("a.hif", MediaKind.Photo, "", "hif"), InlineData("a.HIF", MediaKind.Video, "", "mov"), InlineData("a.jfif", MediaKind.Video, "", "mov"), InlineData("a.flv", MediaKind.Video, "", "flv")]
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

#if WINDOWS // elsewhere an open file can be deleted
    [Fact]
    public async Task Clearing_the_cache_takes_the_copies_too_but_not_an_open_one()
    {
        var copy = await _store.CopyToOpenAsync(Space.Personal, Make.Asset(1));
        using (File.OpenRead(copy)) Assert.False(_store.Clear());
        Assert.Equal((100, 1), _store.Usage());
        Assert.True(_store.Clear());
        Assert.Equal((0, 0), _store.Usage());
    }
#endif

    /// <summary>The store forgets a download a moment after its caller has the file. That moment is not "in use".</summary>
    [Fact]
    public async Task The_cache_can_be_cleared_right_after_a_download()
    {
        for (var i = 1; i <= 300; i++)
        {
            await Task.Run(() => _store.GetAsync(Space.Personal, Make.Asset(i)));
            Assert.True(_store.Clear(), $"after download {i}");
            Assert.True(File.Exists(await _store.GetAsync(Space.Personal, Make.Asset(i))), $"again after download {i}");
        }
    }

    [Theory]
    [InlineData("NUL.jpg", "_NUL.jpg"), InlineData("con.tar.png", "_con.tar.png"), InlineData("Com1.mov.jpg", "_Com1.mov.jpg")]
    [InlineData("CONCERT.jpg", "CONCERT.jpg"), InlineData("COM.jpg", "COM.jpg"), InlineData("IMG NUL.jpg", "IMG NUL.jpg")]
    [InlineData("..\\..\\x.jpg", "x.jpg"), InlineData("a:b?.png", "a_b_.png"), InlineData("run.exe", "run.jpg"), InlineData("...", "photo.jpg")]
    public void Names_for_copies_are_plain_file_names(string name, string expected) =>
        Assert.Equal(expected, OriginalsStore.CopyName(Make.Asset(1, name)));
}
