using System.Diagnostics;
using MySynologyPhotos.Auth;

namespace MySynologyPhotos.Tests;

/// <summary>A real GNOME Keyring that scripts/linux/with-keyring.sh starts for the tests. Never the one of the user.</summary>
public sealed class KeyringTests
{
    private readonly string _prefix = $"MySynologyPhotos.Tests.{Guid.NewGuid():N}";

    public KeyringTests()
    {
        var bus = Environment.GetEnvironmentVariable("DBUS_SESSION_BUS_ADDRESS");
        if (string.IsNullOrEmpty(bus) || bus != Environment.GetEnvironmentVariable("MYSYNOLOGYPHOTOS_TEST_BUS"))
            throw new InvalidOperationException("Start these tests with scripts/linux/with-keyring.sh.");
    }

    [Fact]
    public void Keeps_small_and_large_values()
    {
        Assert.True(KeyringStore.IsAvailable());
        var (store, other) = (new KeyringStore(_prefix), new KeyringStore(_prefix + "2"));
        Assert.Null(store.Read("x"));
        store.Delete("x"); // nothing there is no error
        foreach (var size in new[] { 0, 1, 2, 3, 10, 2560, 9000, 50_000 })
        {
            var value = new byte[size];
            Random.Shared.NextBytes(value);
            store.Write("x", value);
            Assert.Equal(value, store.Read("x"));
        }
        store.Write("x", [1]);
        Assert.Equal([1], store.Read("x")!);
        store.Write("xy", [3]);
        store.Delete("x");
        Assert.Null(store.Read("x"));
        Assert.Equal([3], store.Read("xy")!); // a longer name is another value

        store.Write("session:us\u00e9r@nas", new byte[6000]);
        other.Write("x", [2]);
        store.DeleteAll();
        Assert.Null(store.Read("xy"));
        Assert.Null(store.Read("session:us\u00e9r@nas"));
        Assert.Equal([2], other.Read("x")!);
        other.DeleteAll();
        Assert.Null(other.Read("x"));
    }

    [Fact]
    public void Another_process_finds_the_value()
    {
        Assert.Equal("written", Program.RunChild("keyring-write", _prefix));
        Assert.Equal([1, 2, 3], new KeyringStore(_prefix).Read("x")!);
        new KeyringStore(_prefix).DeleteAll();
        Assert.Equal("read: null\nwrite: done\ndelete: done", Program.RunChild("keyring-use", _prefix, "x", "20"));
    }

    [Fact]
    public void Works_on_many_threads_at_once()
    {
        var store = new KeyringStore(_prefix);
        Parallel.For(0, 40, new ParallelOptions { MaxDegreeOfParallelism = 8 }, i =>
        {
            store.Write($"n{i}", [(byte)i]);
            Assert.Equal([(byte)i], store.Read($"n{i}")!);
        });
        store.DeleteAll();
        Assert.All(Enumerable.Range(0, 40), i => Assert.Null(store.Read($"n{i}")));
    }

    [Fact]
    public void Without_a_keyring_every_call_fails_clearly()
    {
        (string, string?)[] nowhere = [("DBUS_SESSION_BUS_ADDRESS", "unix:path=/nonexistent/bus")];
        Assert.Equal("False", Program.Run(Environment.ProcessPath!, ["child", "keyring-available"], nowhere));
        var lines = Program.Run(Environment.ProcessPath!, ["child", "keyring-use", _prefix, "x", "20"], nowhere).Split('\n');
        Assert.Equal(3, lines.Length);
        Assert.All(lines, l => Assert.Contains("failed, The keyring cannot be used: ", l));
    }

    /// <summary>
    /// In a keyring of its own, because the others need theirs unlocked. Locked
    /// by the user, and locked since the start of the keyring, as after signing
    /// in without a password. There is nobody to type one.
    /// </summary>
    [Theory]
    [InlineData(Lock), InlineData("kill $(" + KeyringPid + "); sleep 1")]
    public void A_locked_keyring_is_not_the_same_as_an_empty_one(string @lock)
    {
        var output = Program.Run(Script, ["bash", "-c", $"""
            set -e
            "$1" child keyring-write "$2"
            {@lock}
            "$1" child keyring-available
            "$1" child keyring-use "$2" x 5
            "$1" child keyring-use "$2" never-saved 5
            """, "bash", Environment.ProcessPath!, _prefix]).Split('\n');
        Assert.Equal(["written", "True"], output[..2]);
        Assert.StartsWith("read: failed, ", output[2]);
        Assert.StartsWith("write: failed, ", output[3]);
        Assert.StartsWith("delete: failed, ", output[4]);
        Assert.Equal("read: null", output[5]);
    }

    /// <summary>With a screen the real question for the password shows up. First nobody answers it, then somebody does.</summary>
    [Fact]
    public void A_question_that_nobody_answers_ends_the_call_but_not_the_keyring()
    {
        var output = Program.Run("bash", ["-c", $$"""
            set -e
            exec 3< <(exec Xvfb -displayfd 1 -screen 0 800x600x24 2>/dev/null); xvfb=$!
            trap 'kill $xvfb' EXIT
            read -r number <&3
            export DISPLAY=":$number"
            "$1" bash -c '
              set -e
              "$1" child keyring-write "$2"
              {{Lock}}
              before=$({{KeyringPid}})
              "$1" child keyring-use "$2" x 3
              (for i in $(seq 100); do
                 xdotool search --onlyvisible --class gcr-prompter >/dev/null && break; sleep 0.1
               done; sleep 1; xdotool type test; xdotool key Return) &
              "$1" child keyring-use "$2" x 30
              [ "$before" = "$({{KeyringPid}})" ] && echo the same keyring
            ' bash "$2" "$3"
            """, "bash", Script, Environment.ProcessPath!, _prefix]).Split('\n');
        Assert.Equal("read: failed, The keyring did not answer in time.", output[1]);
        Assert.All(output[1..4], l => Assert.Contains(": failed, ", l));
        Assert.Equal(["read: 3 bytes", "write: done", "delete: done", "the same keyring"], output[4..]);
    }

    private const string Lock = "dbus-send --session --print-reply --dest=org.freedesktop.secrets /org/freedesktop/secrets " +
        "org.freedesktop.Secret.Service.Lock array:objpath:/org/freedesktop/secrets/collection/login >/dev/null";
    private const string KeyringPid = "dbus-send --session --print-reply=literal --dest=org.freedesktop.DBus / " +
        "org.freedesktop.DBus.GetConnectionUnixProcessID string:org.freedesktop.secrets | grep -o \"[0-9]*$\"";

    [Fact]
    public void A_keyring_that_hangs_does_not_hang_the_app()
    {
        var clock = Stopwatch.StartNew();
        var output = Program.Run(Script, ["bash", "-c", $$"""
            set -e
            pid=$({{KeyringPid}})
            kill -STOP "$pid"
            trap 'kill -CONT "$pid"' EXIT
            "$1" child keyring-available
            "$1" child keyring-use "$2" x 2
            """, "bash", Environment.ProcessPath!, _prefix]).Split('\n');
        // It is there. Without it an approved certificate would be forgotten, and a changed one would look new.
        Assert.Equal("True", output[0]);
        Assert.All(output[1..], l => Assert.Contains(": failed, ", l));
        Assert.Equal(4, output.Length);
        Assert.InRange(clock.Elapsed.TotalSeconds, 5, 40);
    }

    /// <summary>The script of this repo. The program is in build/linux/dotnet/bin/...</summary>
    private static string Script
    {
        get
        {
            for (var folder = new DirectoryInfo(AppContext.BaseDirectory); folder is not null; folder = folder.Parent)
                if (Path.Combine(folder.FullName, "scripts/linux/with-keyring.sh") is var script && File.Exists(script)) return script;
            throw new FileNotFoundException("scripts/linux/with-keyring.sh");
        }
    }
}
