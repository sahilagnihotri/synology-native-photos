using System.Diagnostics;
using Avalonia;
using Avalonia.Headless;
using MySynologyPhotos.Auth;
using MySynologyPhotos.Desktop;

namespace MySynologyPhotos.Tests;

/// <summary>Runs the tests, or plays the other process that some of them need.</summary>
public static class Program
{
    private static async Task<int> Main(string[] args)
    {
        if (args is ["child", .. var what]) return Child(what);
        // On another thread: Avalonia keeps the one it starts on for itself, and nothing runs its loop here.
        await Task.Run(() => AppBuilder.Configure<Application>().UseSkia()
            .UseHeadless(new AvaloniaHeadlessPlatformOptions { UseHeadlessDrawing = false }).SetupWithoutStarting());
        return await Xunit.Runner.InProc.SystemConsole.ConsoleRunner.Run(args);
    }

    private static int Child(string[] args)
    {
        switch (args)
        {
            case ["claim", var name]:
                using (var mine = SingleInstance.Claim(name, () => { })) Console.WriteLine(mine is null ? "second" : "first");
                break;
            case ["hold", var name]:
                using (var mine = SingleInstance.Claim(name, () => Console.WriteLine("front")))
                {
                    Console.WriteLine(mine is null ? "second" : "first");
                    Console.ReadLine();
                }
                break;
            case ["running", var name]: Console.WriteLine(SingleInstance.IsRunning(name)); break;
            case ["protect", var folder]:
                PrivateFiles.Protect();
                File.WriteAllText(Path.Combine(folder, "file"), "x");
                Directory.CreateDirectory(Path.Combine(folder, "folder"));
                PrivateFiles.CopyOut(Path.Combine(folder, "file"), Path.Combine(folder, "saved"), replace: false);
                PrivateFiles.CopyOut(Path.Combine(folder, "file"), Path.Combine(folder, "replaced"), replace: true);
                Console.WriteLine(PrivateFiles.Outside(() => Run("/bin/sh", ["-c", "umask"])) + " " + Run("/bin/sh", ["-c", "umask"]));
                break;
            case ["keyring-available"]: Console.WriteLine(KeyringStore.IsAvailable()); break;
            case ["keyring-write", var prefix]: new KeyringStore(prefix).Write("x", [1, 2, 3]); Console.WriteLine("written"); break;
            case ["keyring-use", var prefix, var name, var seconds]:
                KeyringStore.Limit = TimeSpan.FromSeconds(int.Parse(seconds));
                var store = new KeyringStore(prefix);
                Try("read", () => store.Read(name) is { } b ? $"{b.Length} bytes" : "null");
                Try("write", () => { store.Write(name, [1]); return "done"; });
                Try("delete", () => { store.Delete(name); return "done"; });
                break;
            default: return 2;
        }
        return 0;

        static void Try(string what, Func<string> act)
        {
            try { Console.WriteLine($"{what}: {act()}"); }
            catch (IOException e) { Console.WriteLine($"{what}: failed, {e.Message}"); }
        }
    }

    public static Process Start(string file, IEnumerable<string> args, params (string Name, string? Value)[] environment)
    {
        var info = new ProcessStartInfo(file, args) { RedirectStandardOutput = true, RedirectStandardInput = true };
        foreach (var (name, value) in environment) info.Environment[name] = value;
        return Process.Start(info)!;
    }

    public static Process StartChild(params string[] args) => Start(Environment.ProcessPath!, ["child", .. args]);

    /// <summary>What it printed. Fails when it does not end well.</summary>
    public static string Run(string file, IEnumerable<string> args, params (string Name, string? Value)[] environment)
    {
        using var process = Start(file, args, environment);
        var output = process.StandardOutput.ReadToEndAsync();
        if (!process.WaitForExit(60_000)) { process.Kill(true); Assert.Fail($"{file} hangs."); }
        Assert.Equal(0, process.ExitCode);
        return output.GetAwaiter().GetResult().Trim();
    }

    public static string RunChild(params string[] args) => Run(Environment.ProcessPath!, ["child", .. args]);
}
