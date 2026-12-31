using MySynologyPhotos.Desktop;

namespace MySynologyPhotos.Tests;

public sealed class SingleInstanceTests
{
    private readonly string _name = "test-" + Guid.NewGuid().ToString("N");

    [Fact]
    public async Task A_second_process_brings_the_first_to_the_front()
    {
        var calls = 0;
        Assert.Equal("False", Program.RunChild("running", _name));
        using (var mine = SingleInstance.Claim(_name, () => { Interlocked.Increment(ref calls); throw new InvalidOperationException("the window is not there yet"); }))
        {
            Assert.NotNull(mine);
            Assert.Equal("True", Program.RunChild("running", _name));
            Assert.Equal(0, calls); // a look is no start
            for (var n = 1; n <= 3; n++) // also after the callback failed
            {
                Assert.Equal("second", Program.RunChild("claim", _name));
                for (var i = 0; i < 100 && Volatile.Read(ref calls) < n; i++) await Task.Delay(20);
                Assert.Equal(n, calls);
            }
            Assert.Equal("first", Program.RunChild("claim", _name + "-other"));
        }
        Assert.False(SingleInstance.IsRunning(_name));
        Assert.Equal("first", Program.RunChild("claim", _name));
    }

    [Fact]
    public void A_crash_does_not_block_the_next_start()
    {
        using var first = Program.StartChild("hold", _name);
        Assert.Equal("first", first.StandardOutput.ReadLine());
        Assert.True(SingleInstance.IsRunning(_name));
        Assert.Null(SingleInstance.Claim(_name, () => { }));
        Assert.Equal("front", first.StandardOutput.ReadLine());
        first.Kill(); // SIGKILL: it cannot tidy up
        first.WaitForExit();
        Assert.False(SingleInstance.IsRunning(_name));
        var called = new ManualResetEventSlim();
        using var next = SingleInstance.Claim(_name, called.Set);
        Assert.NotNull(next);
        Assert.Equal("second", Program.RunChild("claim", _name)); // through a new socket
        Assert.True(called.Wait(5000));
    }

    [Fact]
    public void Of_many_starts_at_once_exactly_one_wins()
    {
        var all = Enumerable.Range(0, 8).Select(_ => Program.StartChild("hold", _name)).ToArray();
        try { Assert.Single(all.Select(p => p.StandardOutput.ReadLine()).ToArray(), "first"); }
        finally { foreach (var p in all) { p.Kill(); p.Dispose(); } }
    }

    [Fact]
    public void Works_without_a_socket_when_the_path_is_too_long()
    {
        var home = Directory.CreateTempSubdirectory("msp-long-").FullName;
        try
        {
            var runtime = Directory.CreateDirectory(Path.Combine(home, new string('x', 120))).FullName;
            Assert.Equal("first", Program.Run(Environment.ProcessPath!, ["child", "claim", _name], ("XDG_RUNTIME_DIR", runtime)));
            Assert.Equal("first", Program.Run(Environment.ProcessPath!, ["child", "claim", _name], ("XDG_RUNTIME_DIR", null), ("HOME", home)));
            Assert.True(File.Exists(Path.Combine(home, ".cache/mysynologyphotos", _name + ".lock")));
        }
        finally { Directory.Delete(home, true); }
    }

    [Fact]
    public void The_folder_is_for_this_user_only()
    {
        const UnixFileMode mine = UnixFileMode.UserRead | UnixFileMode.UserWrite | UnixFileMode.UserExecute;
        var temp = Directory.CreateTempSubdirectory("msp-single-").FullName;
        try
        {
            var (runtime, home) = (Path.Combine(temp, "run"), Path.Combine(temp, "home"));
            Directory.CreateDirectory(runtime);
            var folder = SingleInstance.Folder(runtime, home);
            Assert.Equal(Path.Combine(runtime, "mysynologyphotos"), folder);
            Assert.Equal(mine, File.GetUnixFileMode(folder));
            File.SetUnixFileMode(folder, mine | UnixFileMode.OtherRead | UnixFileMode.OtherWrite | UnixFileMode.OtherExecute);
            SingleInstance.Folder(runtime, home);
            Assert.Equal(mine, File.GetUnixFileMode(folder));

            var fallback = Path.Combine(home, ".cache", "mysynologyphotos");
            Assert.Equal(fallback, SingleInstance.Folder(null, home));
            Assert.Equal(fallback, SingleInstance.Folder("relative", home));
            Assert.Equal(fallback, SingleInstance.Folder(Path.Combine(temp, "missing", "deep"), home) is var f && f.StartsWith(home) ? f : fallback);

            // Belongs to root, and a link to it.
            Assert.False(SingleInstance.IsMine("/usr"));
            Assert.True(SingleInstance.IsMine(folder));
            Directory.Delete(folder);
            var target = Directory.CreateDirectory(Path.Combine(temp, "target")).FullName;
            Directory.CreateSymbolicLink(folder, target);
            Assert.Equal(fallback, SingleInstance.Folder(runtime, home));
            Assert.Throws<ArgumentException>(() => SingleInstance.IsRunning("../x"));
        }
        finally { Directory.Delete(temp, true); }
    }
}

public sealed class PrivateFilesTests
{
    [Fact]
    public void New_files_and_folders_are_for_the_user_only_but_not_what_the_user_saves()
    {
        var temp = Directory.CreateTempSubdirectory("msp-private-").FullName;
        try
        {
            var usual = Program.Run("/bin/sh", ["-c", "umask"]);
            var (replaced, own) = (Path.Combine(temp, "replaced"), (UnixFileMode)0b110_110_000);
            File.WriteAllText(replaced, "a longer text from before");
            File.SetUnixFileMode(replaced, own);
            Assert.Equal($"{usual} 0077", Program.RunChild("protect", temp)); // another program that the app starts, and the app
            Assert.Equal((UnixFileMode)(0b110_110_110 & ~Convert.ToInt32(usual, 8)), File.GetUnixFileMode(Path.Combine(temp, "saved")));
            Assert.Equal(("x", own), (File.ReadAllText(replaced), File.GetUnixFileMode(replaced)));
            Assert.Equal(UnixFileMode.UserRead | UnixFileMode.UserWrite, File.GetUnixFileMode(Path.Combine(temp, "file")));
            Assert.Equal(UnixFileMode.UserRead | UnixFileMode.UserWrite | UnixFileMode.UserExecute, File.GetUnixFileMode(Path.Combine(temp, "folder")));
        }
        finally { Directory.Delete(temp, true); }
    }
}
