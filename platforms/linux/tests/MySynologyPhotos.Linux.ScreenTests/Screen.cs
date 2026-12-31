using System.Text.RegularExpressions;
using Avalonia;
using Avalonia.Automation;
using Avalonia.Controls;
using Avalonia.Headless;
using Avalonia.Input;
using Avalonia.Threading;
using Avalonia.VisualTree;
using MySynologyPhotos.Desktop;
using MySynologyPhotos.Desktop.Demo;

[assembly: Xunit.v3.Parallelization(Mode = Xunit.Sdk.ParallelMode.None)]

namespace MySynologyPhotos.ScreenTests;

/// <summary>
/// The main window with a made up library and a real mouse and keyboard path:
/// a click goes to whatever lies on top at that place. Every wait ends when the
/// thing is there, or fails after ten seconds and says what was on screen.
/// </summary>
internal sealed class Screen
{
    private static readonly HeadlessUnitTestSession Session = HeadlessUnitTestSession.StartNew(typeof(Screen));
    public static AppBuilder BuildAvaloniaApp() => AppBuilder.Configure(() => new App([])).UseSkia().WithInterFont()
        .UseHeadless(new AvaloniaHeadlessPlatformOptions { UseHeadlessDrawing = false });

    public required MainWindow Window { get; init; }
    public required Services Services { get; init; }

    public static Task Run(Func<Screen, Task> test, bool away = false, bool fullBin = false, bool signIn = true, Action<SlowCore>? slow = null) => Session.Dispatch(async () =>
    {
        await EmptyAsync(DemoLibrary.Folder);
        var services = DemoLibrary.Services(away, fullBin);
        if (slow is not null)
        {
            var (core, handle) = SlowCore.Around(new DemoCore(services.Paths.Cache, away, fullBin));
            slow(handle);
            services = new Services(core, new SlowCore.Secrets(), services.Paths);
        }
        var screen = new Screen { Services = services, Window = new MainWindow(services) };
        Exception? thrown = null;
        DispatcherUnhandledExceptionEventHandler catcher = (_, e) => { thrown ??= e.Exception; e.Handled = true; };
        Dispatcher.UIThread.UnhandledException += catcher;
        screen.Window.Show();
        try
        {
            if (signIn && !away) await screen.SignIn(fullBin ? "17,000 items" : "20,000 items");
            await test(screen);
        }
        finally
        {
            Dispatcher.UIThread.UnhandledException -= catcher;
            screen.Window.CloseViewer();
            screen.Window.Close();
        }
        if (thrown is not null) throw new InvalidOperationException("An error reached the event loop.", thrown);
        return true;
    }, CancellationToken.None);

    /// <summary>Made by the demo, in the folder for temporary files. A download of the test before can still put a file there.</summary>
    private static async Task EmptyAsync(string folder)
    {
        for (var attempt = 1; Directory.Exists(folder); attempt++)
        {
            try { Directory.Delete(folder, recursive: true); }
            catch (IOException) when (attempt < 50) { await Task.Delay(100); }
        }
    }

    public async Task SignIn(string count = "20,000 items")
    {
        await Enter("Host", "https://demo-nas");
        await Enter("Username", "demo");
        await Enter("Password", "secret");
        await Click("SignIn");
        await Click("ApproveCertificate");
        await Enter("Otp", "123456");
        Press(Key.Enter);
        await Text(count);
        await Until(() => Photos.Length > 10 && !Services.Sync.IsRunning, "photos");
        Frame();
    }

    // Looking

    public static async Task<T> Until<T>(Func<T?> look, Func<string> what, double seconds = 10)
    {
        for (var end = DateTime.UtcNow.AddSeconds(seconds); ; await Task.Delay(15))
        {
            if (look() is { } found && found is not false) return found;
            if (DateTime.UtcNow > end) throw new TimeoutException($"Not seen: {what()}");
        }
    }

    public Task Until(Func<bool> look, string what, double seconds = 10) => Until<object>(() => look() ? this : null, () => $"{what}. On screen: {string.Join(" | ", Texts)}", seconds);

    private IEnumerable<Control> All => Window.GetVisualDescendants().OfType<Control>().Where(c => c.IsEffectivelyVisible);
    public IEnumerable<string> Texts => All.OfType<TextBlock>().Select(t => t.Text ?? "").Where(t => t.Length > 0);
    public Control? Now(string id) => All.FirstOrDefault(c => AutomationProperties.GetAutomationId(c) == id);
    public Task<Control> Find(string id) => Until(() => Now(id), () => $"{id}. On screen: {string.Join(" | ", Texts)}");
    public async Task<T> Find<T>(string id) where T : Control => (T)await Find(id);
    public IEnumerable<T> Every<T>() where T : Control => All.OfType<T>();
    public Task Gone(string id) => Until(() => Now(id) is null, $"{id} gone");
    public Task Enabled(string id, bool enabled = true) => Until(() => Now(id)?.IsEffectivelyEnabled == enabled, $"{id} {(enabled ? "on" : "off")}");
    /// <summary>Waits for a text. A star stands for any text.</summary>
    public Task Text(string pattern)
    {
        var regex = new Regex("^" + Regex.Escape(pattern).Replace("\\*", ".*") + "$", RegexOptions.Singleline);
        return Until(() => Texts.Any(regex.IsMatch), $"\"{pattern}\"");
    }
    public Control? Focused => Window.FocusManager?.GetFocusedElement() as Control;
    /// <summary>The photos in the window, in their order.</summary>
    public PhotoCell[] Photos => [.. All.OfType<PhotoCell>().Where(c => c.Asset is not null).OrderBy(c => c.Index)];

    // Mouse

    public Point Middle(Control c) => c.TranslatePoint(new Point(c.Bounds.Width / 2, c.Bounds.Height / 2), Window)!.Value;

    public async Task Click(string id)
    {
        await Enabled(id);
        Click(await Find(id));
    }

    /// <summary>What lies where is known only after the next frame.</summary>
    public void Frame()
    {
        for (var i = 0; i < 2; i++) // one hands the changes over, the next one draws them
        {
            Dispatcher.UIThread.RunJobs();
            Window.UpdateLayout();
            AvaloniaHeadlessPlatform.ForceRenderTimerTick();
        }
    }

    public void Click(Control c, RawInputModifiers keys = 0, MouseButton button = MouseButton.Left)
    {
        var place = (c as PhotoCell)?.Index;
        c.BringIntoView();
        Frame();
        // The grid uses its cells again for other places when the list was loaded again meanwhile, for example after a sync.
        if (place is not null && Photos.FirstOrDefault(p => p.Index == place) is { } now) c = now;
        var at = Middle(c);
        var top = Window.InputHitTest(at) as Visual;
        Assert.True(top is not null && (c == top || c.IsVisualAncestorOf(top)), $"{AutomationProperties.GetAutomationId(c) ?? c.GetType().Name} is covered by {top}");
        Click(at, keys, button);
    }

    public void Click(Point at, RawInputModifiers keys = 0, MouseButton button = MouseButton.Left)
    {
        Window.MouseMove(at, keys);
        Window.MouseDown(at, button, keys);
        Window.MouseUp(at, button, keys);
    }

    public void Drag(Point from, Point to, RawInputModifiers keys = 0)
    {
        Window.MouseMove(from, keys);
        Window.MouseDown(from, MouseButton.Left, keys);
        for (var i = 1; i <= 8; i++) Window.MouseMove(from + (to - from) * (i / 8.0), keys | RawInputModifiers.LeftMouseButton);
        Window.MouseUp(to, MouseButton.Left, keys);
    }

    // Keyboard

    public void Press(Key key, RawInputModifiers keys = 0) { Down(key, keys); Up(key, keys); }
    public void Down(Key key, RawInputModifiers keys = 0) => Window.KeyPress(key, keys, PhysicalKey.None, null);
    public void Up(Key key, RawInputModifiers keys = 0) => Window.KeyRelease(key, keys, PhysicalKey.None, null);

    public async Task Enter(string id, string text)
    {
        await Click(id);
        Press(Key.A, RawInputModifiers.Control);
        if (text.Length == 0) Press(Key.Back); else Window.KeyTextInput(text);
    }

    /// <summary>An item of the menu that is open.</summary>
    public async Task Menu(string text) => Click(await Until(() => All.OfType<MenuItem>().FirstOrDefault(m => m.Header as string == text), () => $"menu {text}"));

    /// <summary>For looking at it: build/linux/out/screens.</summary>
    public void Shot(string name)
    {
        if (Environment.GetEnvironmentVariable("SCREENS") is not { } folder) return;
        Directory.CreateDirectory(folder);
        using var frame = Window.CaptureRenderedFrame();
        frame?.Save(Path.Combine(folder, name + ".png"), new Avalonia.Media.Imaging.PngBitmapEncoderOptions());
    }
}
