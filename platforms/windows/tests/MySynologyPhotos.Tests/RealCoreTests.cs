namespace MySynologyPhotos.Tests;

/// <summary>
/// The real photoscore.dll across the language boundary, with an empty index in
/// a temporary folder and no NAS. Run in Debug and Release: mistakes in unsafe
/// code often show in only one of them.
/// </summary>
public sealed class RealCoreTests : IDisposable
{
    private readonly string _root = Directory.CreateTempSubdirectory("msp-core-").FullName;
    private readonly PhotosCore _core;

    public RealCoreTests()
    {
        var paths = AppPaths.Under(_root);
        paths.Create();
        _core = new PhotosCore(paths.Database, paths.Cache);
    }

    public void Dispose()
    {
        _core.Dispose();
        Directory.Delete(_root, recursive: true); // the folder made above
    }

    [Fact]
    public void Reads_an_empty_index()
    {
        Assert.Equal(0UL, _core.AssetCount(Space.Personal));
        Assert.Empty(_core.FetchAssets(Space.Personal, 0, 10));
        Assert.Empty(_core.DateHistogram(Space.Personal));
        Assert.Empty(_core.FilterAssets(Space.Personal, MediaKind.Video, 1, null, 3, 0, 10));
        Assert.False(_core.CrawlProgress(Space.Personal).complete);
    }

    [Fact]
    public async Task Async_errors_arrive_as_typed_exceptions()
    {
        await Assert.ThrowsAsync<CoreException.Auth>(() => _core.FetchPeople(0, 10));
        await Assert.ThrowsAsync<CoreException.Auth>(() => _core.DeleteAssets(Space.Personal, [1, 2]));
        // Nothing listens on this port of this machine.
        var error = await Assert.ThrowsAsync<CoreException.Network>(() => _core.FetchCertificate("https://127.0.0.1:1"));
        Assert.StartsWith("Network problem. ", error.UserMessage());
    }

    [Fact]
    public async Task Many_calls_at_once()
    {
        var client = Make.Client(_core);
        var results = await Task.WhenAll(Enumerable.Range(0, 200).Select(_ => client.Local(c => c.AssetCount(Space.Personal))));
        Assert.All(results, r => Assert.Equal(0UL, r));
        GC.Collect();
        GC.WaitForPendingFinalizers();
        Assert.Equal(0UL, _core.AssetCount(Space.Shared));
    }
}
