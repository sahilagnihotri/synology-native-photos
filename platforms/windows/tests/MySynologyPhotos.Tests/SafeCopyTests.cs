using MySynologyPhotos.Library;

namespace MySynologyPhotos.Tests;

public sealed class SafeCopyTests : IDisposable
{
    private readonly string _folder = Directory.CreateTempSubdirectory("msp-copy-").FullName;
    public void Dispose() => Directory.Delete(_folder, recursive: true);

    private string At(string name) => Path.Combine(_folder, name);
    private string[] Names => [.. Directory.GetFiles(_folder).Select(f => Path.GetFileName(f)).Order(StringComparer.Ordinal)];

    /// <summary>Gives half of a photo, calls back, and then gives the rest or fails as a full disk does.</summary>
    private sealed class Halfway(byte[] photo, Action? then = null, bool fails = true) : MemoryStream
    {
        public override void CopyTo(Stream target, int bufferSize)
        {
            target.Write(photo, 0, photo.Length / 2);
            target.Flush();
            then?.Invoke();
            if (fails) throw new IOException("There is not enough space on the disk.");
            target.Write(photo, photo.Length / 2, photo.Length - photo.Length / 2);
        }
    }

    [Fact]
    public void A_copy_that_fails_halfway_leaves_nothing()
    {
        File.WriteAllText(At("other.part"), "of someone else");
        Assert.Throws<IOException>(() => SafeCopy.AsNew(new Halfway(new byte[100_000]), _folder, "a.jpg"));
        Assert.Equal(["other.part"], Names);
    }

    [Fact]
    public void A_copy_that_fails_halfway_leaves_the_file_it_was_to_replace()
    {
        File.WriteAllText(At("a.jpg"), "old");
        Assert.Throws<IOException>(() => SafeCopy.Over(new Halfway(new byte[100_000]), At("a.jpg")));
        Assert.Equal(["a.jpg"], Names);
        Assert.Equal("old", File.ReadAllText(At("a.jpg")));
    }

    [Fact]
    public void A_copy_has_no_real_name_before_it_is_complete()
    {
        string[] during = [];
        var path = SafeCopy.AsNew(new Halfway([1, 2, 3, 4], () => during = Names, fails: false), _folder, "a.jpg");
        Assert.EndsWith(".part", Assert.Single(during));
        Assert.Equal(At("a.jpg"), path);
        Assert.Equal(["a.jpg"], Names);
        Assert.Equal([1, 2, 3, 4], File.ReadAllBytes(path));
    }

    [Fact]
    public void A_name_that_is_taken_while_the_copy_is_written_is_not_replaced()
    {
        var path = SafeCopy.AsNew(new Halfway([1, 2, 3, 4], () => File.WriteAllText(At("a.jpg"), "other"), fails: false), _folder, "a.jpg");
        Assert.Equal(At("a (2).jpg"), path);
        Assert.Equal("other", File.ReadAllText(At("a.jpg")));
    }

    [Fact]
    public async Task Copies_at_the_same_time_get_a_name_each()
    {
        for (var round = 0; round < 30; round++)
        {
            using var all = new Barrier(8);
            var name = $"{round}.jpg";
            var paths = await Task.WhenAll(Enumerable.Range(0, 8).Select(i => Task.Factory.StartNew(
                () => SafeCopy.AsNew(new Halfway([(byte)i, (byte)i], () => all.SignalAndWait(5000), fails: false), _folder, name), TaskCreationOptions.LongRunning)));
            Assert.Equal(8, paths.Distinct().Count());
            for (var i = 0; i < 8; i++) Assert.Equal([(byte)i, (byte)i], File.ReadAllBytes(paths[i]));
        }
        Assert.Equal(240, Names.Length);
    }

    [Fact]
    public void Only_a_file_the_user_was_asked_about_is_replaced()
    {
        File.WriteAllText(At("source"), "new");
        File.WriteAllText(At("a.jpg"), "old");
        Assert.Equal(At("a (2).jpg"), SafeCopy.To(At("source"), At("a.jpg"), replace: false));
        Assert.Equal("old", File.ReadAllText(At("a.jpg")));
        Assert.Equal(At("a.jpg"), SafeCopy.To(At("source"), At("a.jpg"), replace: true));
        Assert.Equal("new", File.ReadAllText(At("a.jpg")));
        Assert.Equal(["a (2).jpg", "a.jpg", "source"], Names);
    }

#if !WINDOWS // making a link needs special rights there
    [Fact]
    public void A_link_that_is_replaced_stays_a_link()
    {
        File.WriteAllText(At("source"), "new");
        File.WriteAllText(At("real.jpg"), "old");
        File.CreateSymbolicLink(At("link.jpg"), At("real.jpg"));
        SafeCopy.To(At("source"), At("link.jpg"), replace: true);
        Assert.NotNull(new FileInfo(At("link.jpg")).LinkTarget);
        Assert.Equal("new", File.ReadAllText(At("real.jpg")));
    }
#endif
}
