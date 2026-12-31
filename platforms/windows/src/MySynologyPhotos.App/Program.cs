using Microsoft.UI.Dispatching;
using Microsoft.UI.Xaml;
using Microsoft.Windows.AppLifecycle;

namespace MySynologyPhotos.Desktop;

public static class Program
{
    /// <summary>
    /// One running app per user: two would write to the same index, cache and
    /// credentials. A second start brings the first window to the front.
    /// </summary>
    [STAThread]
    private static int Main(string[] args)
    {
        if (args is ["forget"]) return Forget();
        WinRT.ComWrappersSupport.InitializeComWrappers();
        var key = "main";
#if DEBUG
        if (args.Contains("demo")) key = "demo";
#endif
        // The uninstaller looks for this name: files in use would stay behind.
        if (key == "main") _running = new Mutex(false, RunningName);
        var instance = AppInstance.FindOrRegisterForKey(key);
        if (!instance.IsCurrent)
        {
            var activation = AppInstance.GetCurrent().GetActivatedEventArgs();
            Task.Run(() => instance.RedirectActivationToAsync(activation).AsTask()).Wait(TimeSpan.FromSeconds(10));
            return 0;
        }
        Application.Start(_ =>
        {
            SynchronizationContext.SetSynchronizationContext(new DispatcherQueueSynchronizationContext(DispatcherQueue.GetForCurrentThread()));
            var app = new App(args);
            instance.Activated += (_, _) => app.BringToFront();
        });
        return 0;
    }

    private const string RunningName = "MySynologyPhotos.Running"; // also in installer/setup.iss
    private static Mutex? _running;

    /// <summary>The uninstaller calls this when the user also wants the sign in and the local copies gone.</summary>
    private static int Forget()
    {
        // A running app would write its files again.
        if (Mutex.TryOpenExisting(RunningName, out var running)) { running.Dispose(); return 1; }
        var code = 0;
        // The sign in first: it matters most, also when a file is still in use.
        try { new Auth.CredentialManagerStore().DeleteAll(); } catch (Exception) { code = 1; }
        try { AppPaths.Standard().Remove(); } catch (Exception) { code = 1; }
        return code;
    }
}
