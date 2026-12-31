using System.ComponentModel;
using System.Runtime.InteropServices;
using Microsoft.UI;
using Microsoft.UI.Windowing;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using MySynologyPhotos.Auth;
using MySynologyPhotos.Library;
using Windows.Graphics;

namespace MySynologyPhotos.Desktop;

/// <summary>Sign in, navigation, the viewer on top, and the automatic sync.</summary>
public sealed partial class MainWindow : Window
{
    private readonly Services _services;
    private readonly PhotoSource _source;
    private readonly LibraryPage _library;
    private readonly PhotoActions _actions;
    private readonly DispatcherTimer _timer = new() { Interval = TimeSpan.FromSeconds(15) };
    private readonly DispatcherTimer _toastTimer = new() { Interval = TimeSpan.FromSeconds(12) };
    private bool _reloadWaiting;

    public MainWindow(Services services)
    {
        _services = services;
        InitializeComponent();
        ExtendsContentIntoTitleBar = true;
        SetTitleBar(AppTitleBar);
        AppWindow.SetIcon(Path.Combine(AppContext.BaseDirectory, "Assets", "AppIcon.ico"));
        // Resize takes screen pixels, so a scaled display needs more of them.
        var scale = GetDpiForWindow(Win32Interop.GetWindowFromWindowId(AppWindow.Id)) / 96.0;
        var area = DisplayArea.GetFromWindowId(AppWindow.Id, DisplayAreaFallback.Nearest).WorkArea;
        AppWindow.Resize(new SizeInt32((int)Math.Min(1280 * scale, area.Width), (int)Math.Min(820 * scale, area.Height)));
        if (AppWindow.Presenter is OverlappedPresenter presenter)
            (presenter.PreferredMinimumWidth, presenter.PreferredMinimumHeight) = ((int)Math.Min(800 * scale, area.Width), (int)Math.Min(560 * scale, area.Height));
        ApplyTheme();

        _source = new PhotoSource(services.Client);
        _actions = new PhotoActions(this, services);
        _library = new LibraryPage(services, _source, _actions);
        _library.Opened += index => OpenViewer(index);
        _library.Selection.Changed += () => { if (_reloadWaiting && IsIdle) Reload(); };
        SignInHost.Children.Add(new SignInPage(services.SignIn));

        services.SignIn.PropertyChanged += OnSignInChanged;
        services.Client.SessionLost += () => DispatcherQueue.TryEnqueue(services.SignIn.SessionLost);
        services.Sync.Completed += () => { if (IsIdle) Reload(); else _reloadWaiting = true; };
        services.Trash.Restored += () => _ = services.Sync.SyncAsync(Space.Personal);
        _actions.LibraryChanged += deleted =>
        {
            if (_source.Query is PhotoQuery.Fixed list && deleted.Count > 0) _ = _source.ShowAsync(list.Without(deleted));
            else Reload();
        };
        AppWindow.Closing += OnClosing;
        _timer.Tick += (_, _) => AutoSync(SyncModel.AutomaticInterval);
        _toastTimer.Tick += (_, _) => { Toast.IsOpen = false; _toastTimer.Stop(); };
        Activated += (_, e) => { if (e.WindowActivationState != WindowActivationState.Deactivated) AutoSync(SyncModel.MinimumInterval); };
        ShowStage();
        _ = services.SignIn.RestoreAsync();
    }

    public XamlRoot XamlRoot => Root.XamlRoot;

    public void BringToFront()
    {
        if (AppWindow.Presenter is Microsoft.UI.Windowing.OverlappedPresenter { State: Microsoft.UI.Windowing.OverlappedPresenterState.Minimized } p) p.Restore();
        AppWindow.MoveInZOrderAtTop();
        Activate();
    }

    // Closing the window would throw an edit away without a word.

    private bool _discard;
    private ViewerPage? Viewer => Overlay.Children.OfType<ViewerPage>().FirstOrDefault();

    private async void OnClosing(AppWindow sender, AppWindowClosingEventArgs e)
    {
        if (_discard || Viewer?.Editor is not { IsChanged: true } editor) return;
        e.Cancel = true;
        if (editor.IsSaving) { ShowToast("Your edit is being saved. Close the window when it is done.", InfoBarSeverity.Warning); return; }
        if (!await _actions.AskAsync("Discard Edit", EditorPage.DiscardQuestion, "Discard")) return;
        _discard = true;
        Close();
    }

    // Dialogs. WinUI throws when a second one opens.

    private ContentDialog? _dialog;

    /// <summary>Null when it could not be shown, because another one is open or the window is closing.</summary>
    public async Task<ContentDialogResult?> ShowDialogAsync(ContentDialog dialog)
    {
        if (_dialog is not null) return null;
        _dialog = dialog;
        try { return await dialog.ShowAsync(); }
        catch (COMException) { return null; }
        finally { _dialog = null; }
    }

    [LibraryImport("user32.dll")]
    private static partial uint GetDpiForWindow(nint window);

    public void ApplyTheme()
    {
        Root.RequestedTheme = Enum.TryParse<ElementTheme>(_services.Settings.Theme, out var t) ? t : ElementTheme.Default;
        // Windows draws the minimize, maximize and close buttons.
        AppWindow.TitleBar.PreferredTheme = Root.RequestedTheme switch
        {
            ElementTheme.Light => TitleBarTheme.Light,
            ElementTheme.Dark => TitleBarTheme.Dark,
            _ => TitleBarTheme.UseDefaultAppMode,
        };
    }

    // Sign in

    private bool _wasSignedIn;

    private void OnSignInChanged(object? sender, PropertyChangedEventArgs e)
    {
        if (e.PropertyName == nameof(SignInModel.Stage)) ShowStage();
    }

    private void ShowStage()
    {
        var signedIn = _services.SignIn.Stage == SignInStage.SignedIn;
        SignInHost.Visibility = signedIn ? Visibility.Collapsed : Visibility.Visible;
        Nav.Visibility = SearchBox.Visibility = signedIn ? Visibility.Visible : Visibility.Collapsed;
        if (signedIn == _wasSignedIn) return;
        _wasSignedIn = signedIn;
        if (signedIn)
        {
            Nav.SelectedItem = Nav.MenuItems[0];
            Navigate("Library");
            _timer.Start();
            _ = _services.Sync.SyncAsync(Space.Personal);
            return;
        }
        // Nothing of the old account stays on screen or in memory.
        _timer.Stop();
        _dialog?.Hide(); // counts as Cancel
        var lost = Viewer?.Editor is { IsChanged: true } editor ? editor : null;
        CloseViewer();
        _services.Trash.Forget();
        _services.Delete.ForgetUndo();
        _services.Thumbnails.Clear();
        _services.Originals.Forget();
        Toast.IsOpen = false;
        Nav.SelectedItem = null;
        PageHost.Children.Clear();
        SearchBox.Text = "";
        _ = _source.ShowAsync(new PhotoQuery.Fixed(Space.Personal, []));
        if (lost is not null)
            ShowToast(lost.IsSaving ? "You were signed out while your edit was being saved. Look in the Edited folder to see if it arrived."
                : "You were signed out before you saved your edit, so it is gone. The original is unchanged.", InfoBarSeverity.Warning);
    }

    // Sync

    /// <summary>A reload moves photos to other places, so never while the user works with some.</summary>
    private bool IsIdle => _library.Selection.Count == 0 && Overlay.Visibility == Visibility.Collapsed && !_actions.IsBusy;

    private void AutoSync(TimeSpan interval)
    {
        if (_services.SignIn.Stage == SignInStage.SignedIn && IsIdle) _ = _services.Sync.SyncIfDueAsync(Space.Personal, interval);
    }

    private void Reload()
    {
        _reloadWaiting = false;
        if (_services.SignIn.Stage != SignInStage.SignedIn) return;
        if (_source.Query is not PhotoQuery.Fixed) _ = _source.ReloadAsync();
    }

    // Navigation

    private void OnNavigate(NavigationView sender, NavigationViewSelectionChangedEventArgs e)
    {
        if (_services.SignIn.Stage != SignInStage.SignedIn) return;
        if (e.IsSettingsSelected) Navigate("Settings");
        else if (e.SelectedItem is NavigationViewItem { Tag: string tag }) Navigate(tag);
    }

    /// <summary>A click on the open item goes back to its start, for example from an album to all albums.</summary>
    private void OnInvoked(NavigationView sender, NavigationViewItemInvokedEventArgs e)
    {
        if (!e.IsSettingsInvoked && e.InvokedItemContainer?.Tag is string tag && tag != _current) Navigate(tag);
    }

    private string _current = "";

    private void Navigate(string tag)
    {
        if (tag == _current && PageHost.Children.Count > 0) return;
        _current = tag;
        SearchBox.Text = "";
        switch (tag)
        {
            case "Library": ShowPhotos("Library", new PhotoQuery.Library(Space.Personal)); break;
            case "Map": ShowPage(new MapPage(_services, (title, assets) => OpenFrom("Map", title, new PhotoQuery.Fixed(Space.Personal, assets)))); break;
            case "Trash": ShowPage(new RecentlyDeletedPage(_services, this)); break;
            case "Settings": ShowPage(new SettingsPage(_services, this)); break;
            default:
                ShowPage(new TilesPage(_services, Enum.Parse<TileKind>(tag), tile =>
                    OpenFrom(tag, tile.Title, new PhotoQuery.Collection(tile.Collection!))));
                break;
        }
    }

    private void OpenFrom(string tag, string title, PhotoQuery query)
    {
        _current = ""; // so that a click on the item goes back
        ShowPhotos(title, query, () => Navigate(tag));
    }

    private void ShowPhotos(string title, PhotoQuery query, Action? back = null)
    {
        ShowPage(_library);
        _library.Show(title, query, back);
    }

    private void ShowPage(UIElement page)
    {
        if (PageHost.Children.Count == 1 && ReferenceEquals(PageHost.Children[0], page)) return;
        PageHost.Children.Clear();
        PageHost.Children.Add(page);
    }

    private void OnSearch(AutoSuggestBox sender, AutoSuggestBoxQuerySubmittedEventArgs e)
    {
        var text = e.QueryText.Trim();
        if (text.Length == 0) { _current = ""; Nav.SelectedItem = Nav.MenuItems[0]; Navigate("Library"); return; }
        _current = "";
        Nav.SelectedItem = null;
        ShowPhotos($"Results for \"{text}\"", new PhotoQuery.Search(text, new SearchFilters(null, null)));
        SearchBox.Text = text;
    }

    // Viewer and messages

    private async void OpenViewer(int index)
    {
        if (_source[index] is null) await _source.EnsureAsync(index, index);
        if (_source[index] is null || Overlay.Visibility == Visibility.Visible || _actions.IsBusy) return;
        ShowOverlay(new ViewerPage(_services, _source, _actions, index, last =>
        {
            CloseViewer();
            _library.FocusPhoto(last);
        }));
    }

    public void ShowOverlay(UIElement page)
    {
        Overlay.Children.Clear();
        Overlay.Children.Add(page);
        Overlay.Visibility = Visibility.Visible;
        // Covered is not enough: the keyboard and screen readers would still reach the grid and its Delete button.
        Nav.IsEnabled = false;
        AppTitleBar.Content = null;
    }

    public void CloseViewer()
    {
        if (Overlay.Visibility == Visibility.Collapsed) return;
        foreach (var page in Overlay.Children.OfType<ViewerPage>()) page.Stop();
        Overlay.Children.Clear();
        Overlay.Visibility = Visibility.Collapsed;
        Nav.IsEnabled = true;
        AppTitleBar.Content = SearchBox;
        if (_reloadWaiting && IsIdle) Reload();
    }

    public void ShowToast(string message, InfoBarSeverity severity = InfoBarSeverity.Informational, string? action = null, Action? run = null)
    {
        Toast.Severity = severity;
        Toast.Message = message;
        Toast.ActionButton = null;
        if (action is not null)
        {
            var button = new Button { Content = action };
            button.Click += (_, _) => { Toast.IsOpen = false; run!(); };
            Toast.ActionButton = button;
        }
        Toast.IsOpen = true;
        _toastTimer.Stop();
        _toastTimer.Start();
    }
}
