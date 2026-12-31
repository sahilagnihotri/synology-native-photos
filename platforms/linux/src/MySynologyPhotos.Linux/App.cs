using Avalonia;
using Avalonia.Controls;
using Avalonia.Controls.ApplicationLifetimes;
using Avalonia.Controls.Presenters;
using Avalonia.Media;
using Avalonia.Styling;
using Avalonia.Themes.Fluent;
using Avalonia.Threading;
using MySynologyPhotos.Auth;

namespace MySynologyPhotos.Desktop;

public sealed class App(string[] args) : Application
{
    private readonly string[] _args = args; // read in Debug only, for the made up library
    private MainWindow? _window;

    /// <summary>False when this desktop has no keyring. The user then signs in at every start.</summary>
    public static bool RemembersSignIn { get; private set; } = true;

    public override void Initialize()
    {
        Name = "MySynology Photos";
        Styles.Add(new FluentTheme());
        Ui.AddColours(Resources);
        // Buttons without a frame, for icons and tiles.
        Styles.Add(new Style(x => x.OfType<Button>().Class("quiet").Template().OfType<ContentPresenter>())
        { Setters = { new Setter(ContentPresenter.BackgroundProperty, Brushes.Transparent) } });
    }

    public override void OnFrameworkInitializationCompleted()
    {
        Dispatcher.UIThread.UnhandledException += (_, e) => Log(e.Exception);
        TaskScheduler.UnobservedTaskException += (_, e) => { Log(e.Exception); e.SetObserved(); };
        if (ApplicationLifetime is IClassicDesktopStyleApplicationLifetime desktop) desktop.MainWindow = CreateWindow();
        base.OnFrameworkInitializationCompleted();
    }

    private Window CreateWindow()
    {
        try { return _window = new MainWindow(CreateServices()); }
        catch (Exception e)
        {
            Log(e);
            // Instead of closing without a word.
            return new Window
            {
                Title = "MySynology Photos", Width = 700, Height = 320,
                Content = new TextBlock
                {
                    Text = $"MySynology Photos could not start.\n\n{e.UserMessage("The local library could not be opened.")}",
                    Margin = new Thickness(32), TextWrapping = TextWrapping.Wrap,
                },
            };
        }
    }

    /// <summary>Kept so a crash can be explained. Holds errors only, and one run at most.</summary>
    private void Log(Exception e)
    {
        try
        {
            var folder = System.IO.Path.GetDirectoryName(AppPaths.Standard().Settings)!;
#if DEBUG
            if (_args.Contains("demo")) folder = Demo.DemoLibrary.Folder;
#endif
            Directory.CreateDirectory(folder);
            File.WriteAllText(System.IO.Path.Combine(folder, "last-error.txt"), $"{DateTime.Now:s}\n{e}");
        }
        catch (Exception) { }
    }

    private Services CreateServices()
    {
#if DEBUG
        if (_args.Contains("demo")) return Demo.DemoLibrary.Services(_args.Contains("away"), _args.Contains("full-bin"));
#endif
        var paths = AppPaths.Standard();
        paths.Create();
        RemembersSignIn = KeyringStore.IsAvailable();
        return new Services(new PhotosCore(paths.Database, paths.Cache), RemembersSignIn ? new KeyringStore() : new MemoryStore(), paths);
    }

    public void BringToFront() => Dispatcher.UIThread.Post(() => _window?.BringToFront());

    /// <summary>Until the app ends. An approved certificate has to be somewhere between the question and the sign in.</summary>
    private sealed class MemoryStore : ISecretStore
    {
        private readonly Dictionary<string, byte[]> _values = [];
        public byte[]? Read(string name) => _values.GetValueOrDefault(name);
        public void Write(string name, byte[] value) => _values[name] = value;
        public void Delete(string name) => _values.Remove(name);
    }
}
