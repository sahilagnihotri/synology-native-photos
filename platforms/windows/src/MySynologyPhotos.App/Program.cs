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

    /// <summary>The uninstaller calls this when the user also wants the sign in and the local copies gone.</summary>
    private static int Forget()
    {
        var code = 0;
        // The sign in first: it matters most, also when a file is still in use.
        try { new Auth.CredentialManagerStore().DeleteAll(); } catch (Exception) { code = 1; }
        try { AppPaths.Standard().Remove(); } catch (Exception) { code = 1; }
        return code;
    }
}
