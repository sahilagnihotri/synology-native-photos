using Microsoft.UI.Xaml;
using MySynologyPhotos.Auth;

namespace MySynologyPhotos.Desktop;

public partial class App : Application
{
    private readonly string[] _args;
    private MainWindow? _window;

    public App(string[] args)
    {
        _args = args;
        InitializeComponent();
        UnhandledException += (_, e) => Log(e.Exception);
        TaskScheduler.UnobservedTaskException += (_, e) => { Log(e.Exception); e.SetObserved(); };
    }

    /// <summary>Kept so a crash can be explained. Holds errors only, and one run at most.</summary>
    private void Log(Exception e)
    {
        try
        {
            var folder = Path.GetDirectoryName(AppPaths.Standard().Settings)!;
#if DEBUG
            if (_args.Contains("demo")) folder = Demo.DemoLibrary.Folder;
#endif
            Directory.CreateDirectory(folder);
            File.WriteAllText(Path.Combine(folder, "last-error.txt"), $"{DateTime.Now:s}\n{e}");
        }
        catch (Exception) { }
    }

    protected override void OnLaunched(LaunchActivatedEventArgs args)
    {
        Services services;
        try { services = CreateServices(); }
        catch (Exception e)
        {
            Log(e);
            new StartErrorWindow(e.UserMessage("The local library could not be opened.")).Activate();
            return;
        }
        _window = new MainWindow(services);
        _window.Activate();
    }

    private Services CreateServices()
    {
#if DEBUG
        if (_args.Contains("demo")) return Demo.DemoLibrary.Services(_args.Contains("away"), _args.Contains("full-bin"));
#endif
        var paths = AppPaths.Standard();
        paths.Create();
        return new Services(new PhotosCore(paths.Database, paths.Cache), new CredentialManagerStore(), paths);
    }

    public void BringToFront() => _window?.DispatcherQueue.TryEnqueue(_window.BringToFront);
}
