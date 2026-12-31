using System.Runtime.Versioning;
using Avalonia;
using MySynologyPhotos.Auth;

[assembly: SupportedOSPlatform("linux")]

namespace MySynologyPhotos.Desktop;

public static class Program
{
    private static App? _app;

    /// <summary>
    /// One running app per user: two would write to the same index, cache and
    /// keyring. A second start brings the first window to the front.
    /// </summary>
    [STAThread]
    private static int Main(string[] args)
    {
        PrivateFiles.Protect();
        if (args is ["forget"]) return Forget();
        var name = "main";
#if DEBUG
        if (args.Contains("demo")) name = "demo";
#endif
        using var instance = SingleInstance.Claim(name, () => _app?.BringToFront());
        if (instance is null) return 0;
        return AppBuilder.Configure(() => _app = new App(args)).UsePlatformDetect().WithInterFont()
            .With(new X11PlatformOptions { WmClass = "MySynologyPhotos" })
            .StartWithClassicDesktopLifetime([]);
    }

    /// <summary>For a user who also wants the sign in and the local copies gone. Removing the package leaves them.</summary>
    private static int Forget()
    {
        // A running app would write its files again.
        if (SingleInstance.IsRunning("main")) { Console.Error.WriteLine("Close MySynology Photos first."); return 1; }
        var code = 0;
        // The sign in first: it matters most, also when a file cannot be removed.
        try { if (KeyringStore.IsAvailable()) new KeyringStore().DeleteAll(); }
        catch (Exception e) { Console.Error.WriteLine($"The sign in could not be removed: {e.Message}"); code = 1; }
        try { AppPaths.Standard().Remove(); }
        catch (Exception e) { Console.Error.WriteLine($"The local files could not be removed: {e.Message}"); code = 1; }
        return code;
    }
}
