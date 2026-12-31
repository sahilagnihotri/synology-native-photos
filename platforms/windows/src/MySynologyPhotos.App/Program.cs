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
    private static void Main(string[] args)
    {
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
            return;
        }
        Application.Start(_ =>
        {
            SynchronizationContext.SetSynchronizationContext(new DispatcherQueueSynchronizationContext(DispatcherQueue.GetForCurrentThread()));
            var app = new App(args);
            instance.Activated += (_, _) => app.BringToFront();
        });
    }
}
