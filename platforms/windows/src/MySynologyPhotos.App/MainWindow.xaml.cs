using System.ComponentModel;
using System.Runtime.InteropServices;
using Microsoft.UI;
using Microsoft.UI.Input;
using Microsoft.UI.Windowing;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Input;
using MySynologyPhotos.Auth;
using MySynologyPhotos.Library;
using MySynologyPhotos.Map;
using Windows.Graphics;
using Windows.System;
using Windows.UI.Core;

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
    private readonly DispatcherTimer _searchTimer = new() { Interval = TimeSpan.FromMilliseconds(300) };
    private bool _reloadWaiting;
    /// <summary>The space the user looked at last. The map shows the same one.</summary>
    private Space _space = Space.Personal;
    /// <summary>Opens the view again that a search covers.</summary>
    private Action _behindSearch = () => { };
    private bool _searching;
    /// <summary>Deleted from a map marker or from search results on top of one. A marker opened again must not show them.</summary>
    private readonly HashSet<(Space, long)> _gone = [];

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
        foreach (var sync in new[] { services.Sync, services.SharedSync })
            sync.Completed += () =>
            {
                if (_source.Query.Home != sync.Space && !_source.IsWaiting) return;
                if (IsIdle) Reload(); else _reloadWaiting = true;
            };
        services.Trash.Restored += () => _ = services.Sync.SyncAsync();
        _actions.Undone += restored =>
        {
            _gone.ExceptWith(restored.Select(id => (Space.Personal, id))); // there is no undo for Shared
            if (_current == "Trash") _ = services.Trash.LoadAsync();
        };
        _actions.Finished += () => { if (_reloadWaiting && IsIdle) Reload(); };
        // Compared by what is shown: the user can leave a list and open it again while a change runs.
        _actions.AlbumsChanged += (album, left) => { if (_source.Query.Album is { } open && (album ?? open) == open) ReloadChanged(left); };
        _actions.FavoritesChanged += left => { if (_source.Query.IsFavorites) ReloadChanged(left); };
        _actions.LibraryChanged += (space, deleted) =>
        {
            _gone.UnionWith(deleted.Select(id => (space, id)));
            if (_source.Query is PhotoQuery.Fixed list && list.Space == space) _ = deleted.Count > 0 ? _source.ShowAsync(list.Without(deleted)) : _source.ReloadAsync();
            else Reload(space == _source.Query.Home ? deleted : null);
        };
        AppWindow.Closing += OnClosing;
        _timer.Tick += (_, _) => AutoSync(SyncModel.AutomaticInterval);
        _searchTimer.Tick += (_, _) => { if (Overlay.Visibility == Visibility.Collapsed && !_actions.IsBusy) Search(SearchBox.Text); };
        Root.KeyDown += OnShortcut;
        // A press that nobody handled reaches the scroll viewer that WinUI puts around every window. That one
        // takes the focus, and then the arrow keys, Delete and Escape do nothing in the grid and the viewer.
        Root.PointerPressed += (_, e) => e.Handled = true;
        _toastTimer.Tick += (_, _) => EndToast();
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
    public bool IsAsking => _dialog is not null;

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
            _ = _services.Sync.SyncAsync();
            return;
        }
        // Nothing of the old account stays on screen or in memory.
        _timer.Stop();
        _searchTimer.Stop();
        _services.Sync.Forget();
        _services.SharedSync.Forget();
        (_space, _searching, _reloadWaiting) = (Space.Personal, false, false);
        _dialog?.Hide(); // counts as Cancel
        var lost = Viewer?.Editor is { IsChanged: true } editor ? editor : null;
        CloseViewer();
        _services.Trash.Forget();
        _services.Delete.Forget();
        _gone.Clear();
        _services.Thumbnails.Clear();
        _services.Originals.Forget();
        _work.Clear();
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
        if (_services.SignIn.Stage != SignInStage.SignedIn || !IsIdle) return;
        _ = _services.Sync.SyncIfDueAsync(interval);
        if (_space == Space.Shared) _ = _services.SharedSync.SyncIfDueAsync(interval);
    }

    /// <param name="left">Photos that are known to have left the list.</param>
    private void Reload(IReadOnlySet<long>? left = null)
    {
        _reloadWaiting = false;
        if (_services.SignIn.Stage != SignInStage.SignedIn) return;
        _ = _source.Query is PhotoQuery.Fixed marker ? DropGoneAsync(marker) : _source.ReloadAsync(left);
    }

    /// <summary>The photos of a map marker are a list of their own, so a sync does not take out what the library no longer has. Not remembered: the next sync can find it again.</summary>
    private async Task DropGoneAsync(PhotoQuery.Fixed marker)
    {
        var gone = await MapModel.GoneAsync(_services.Client, marker);
        if (gone.Count == 0 || !ReferenceEquals(_source.Query, marker)) return; // another list, or signed out
        if (!IsIdle) { _reloadWaiting = true; return; }
        _ = _source.ShowAsync(marker.Without(gone));
    }

    /// <summary>At once when photos left the list, which also clears the selection. New ones wait until the user is done with the selected photos.</summary>
    /// <param name="left">None, or null when some may have left and it is not known which.</param>
    private void ReloadChanged(IReadOnlySet<long>? left)
    {
        if (left is not { Count: 0 } || IsIdle) Reload(left); else _reloadWaiting = true;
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
        if ((e.IsSettingsInvoked ? "Settings" : e.InvokedItemContainer?.Tag as string) is { } tag && tag != _current) Navigate(tag);
    }

    private string _current = "";

    private void Navigate(string tag)
    {
        if (tag == _current && PageHost.Children.Count > 0) return;
        _current = tag;
        LeaveSearch(() => Navigate(tag));
        switch (tag)
        {
            case "Library":
                _space = Space.Personal;
                ShowPhotos("Library", new PhotoQuery.Library(_space));
                break;
            case "Shared":
                _space = Space.Shared;
                ShowPhotos("Shared", new PhotoQuery.Library(_space));
                _ = _services.SharedSync.SyncIfDueAsync(SyncModel.MinimumInterval);
                break;
            case "Favorites": ShowPhotos("Favorites", new PhotoQuery.Collection(new DiscoveryCollection.Favorites())); break;
            case "Map":
                var space = _space;
                _gone.Clear(); // the map reads the library now, where a restored photo can be back
                ShowPage(new MapPage(_services, space, (title, assets) => OpenFrom("Map", title, new PhotoQuery.Fixed(space, assets))));
                break;
            case "Trash": ShowPage(new RecentlyDeletedPage(_services, this)); break;
            case "Settings": ShowPage(new SettingsPage(_services, this)); break;
            default:
                ShowPage(new TilesPage(_services, _actions, Enum.Parse<TileKind>(tag), tile =>
                    OpenFrom(tag, tile.Title, tile.Query)));
                break;
        }
    }

    private void OpenFrom(string tag, string title, PhotoQuery query)
    {
        _current = ""; // so that a click on the item goes back
        LeaveSearch(() => OpenFrom(tag, title, query));
        ShowPhotos(title, query, () => Navigate(tag));
    }

    private void ShowPhotos(string title, PhotoQuery query, Action? back = null)
    {
        if (query is PhotoQuery.Fixed list) query = list.Without(_gone.Where(g => g.Item1 == list.Space).Select(g => g.Item2).ToHashSet());
        ShowPage(_library);
        _library.Show(title, query, back);
        if (query is PhotoQuery.Fixed marker) _ = DropGoneAsync(marker); // a search can have covered it for long
    }

    private void ShowPage(UIElement page)
    {
        if (PageHost.Children.Count == 1 && ReferenceEquals(PageHost.Children[0], page)) return;
        PageHost.Children.Clear();
        PageHost.Children.Add(page);
    }

    // Search. Results follow the typing after a short pause, and an empty box brings back the view from before.

    private void OnSearch(AutoSuggestBox sender, AutoSuggestBoxQuerySubmittedEventArgs e) => Search(e.QueryText);

    private void OnSearchText(AutoSuggestBox sender, AutoSuggestBoxTextChangedEventArgs e)
    {
        _searchTimer.Stop();
        if (e.Reason != AutoSuggestionBoxTextChangeReason.ProgrammaticChange) _searchTimer.Start();
    }

    private void Search(string text)
    {
        _searchTimer.Stop();
        if (_services.SignIn.Stage != SignInStage.SignedIn) return;
        text = text.Trim();
        if (text.Length == 0)
        {
            _library.RestoresFilter = true;
            if (_searching) _behindSearch();
            _library.RestoresFilter = false;
            return;
        }
        if (_searching && _source.Query is PhotoQuery.Search { Keyword: var shown } && shown == text) return;
        _searching = true;
        _current = "";
        ShowPhotos($"Results for \"{text}\"", new PhotoQuery.Search(text, new SearchFilters(null, null)));
    }

    private void LeaveSearch(Action view)
    {
        _searchTimer.Stop();
        _searching = false;
        _behindSearch = view;
        SearchBox.Text = "";
    }

    private void OnShortcut(object sender, KeyRoutedEventArgs e)
    {
        if (_services.SignIn.Stage != SignInStage.SignedIn || Overlay.Visibility == Visibility.Visible || e.OriginalSource is TextBox) return;
        if (!InputKeyboardSource.GetKeyStateForCurrentThread(VirtualKey.Control).HasFlag(CoreVirtualKeyStates.Down)) return;
        e.Handled = true;
        switch (e.Key)
        {
            case VirtualKey.Z when _actions.HasUndo: _actions.Undo(); break;
            case VirtualKey.B: Nav.IsPaneOpen = !Nav.IsPaneOpen; break;
            case VirtualKey.Add or (VirtualKey)187 when _library.IsLoaded: _library.ZoomBy(PhotoGrid.ZoomStep); break; // 187 and 189: the + and - keys above the letters
            case VirtualKey.Subtract or (VirtualKey)189 when _library.IsLoaded: _library.ZoomBy(1 / PhotoGrid.ZoomStep); break;
            default: e.Handled = false; break;
        }
    }

    // Viewer and messages

    private async void OpenViewer(int index)
    {
        var generation = _source.Generation;
        if (_source[index] is null) await _source.EnsureAsync(index, index);
        if (generation != _source.Generation || _source[index] is null || Overlay.Visibility == Visibility.Visible || _actions.TellIfBusy()) return;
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

    /// <summary>For work in the background: never in the place of an error or of an offer to undo.</summary>
    public void ShowProgress(string message, InfoBarSeverity severity = InfoBarSeverity.Informational)
    {
        if (!Toast.IsOpen || (Toast.ActionButton is null && Toast.Severity != InfoBarSeverity.Error)) ShowToast(message, severity);
    }

    /// <summary>What is going on, with what its button does. The last one is shown, and the one before it when that ends.</summary>
    private readonly List<(object Owner, string Message, string? Action, Action? Run)> _work = [];
    /// <summary>The message on screen is one of <see cref="_work"/>.</summary>
    private bool _working;

    /// <summary>For a change that runs: stays until <see cref="EndWorking"/>, and comes back after another message.</summary>
    /// <param name="owner">What can go on beside the one change that runs, such as loading photos to save them.</param>
    public void ShowWorking(string message, string? action = null, Action? run = null, object? owner = null)
    {
        _work.RemoveAll(w => w.Owner == (owner ?? this));
        _work.Add((owner ?? this, message, action, run));
        ShowWork();
    }

    private void ShowWork()
    {
        var (_, message, action, run) = _work[^1];
        ShowToast(message, action: action, run: run);
        _toastTimer.Stop();
        _working = true;
    }

    public void EndWorking(object? owner = null)
    {
        if (_work.RemoveAll(w => w.Owner == (owner ?? this)) == 0 || !_working) return;
        if (_work.Count > 0) ShowWork();
        else Toast.IsOpen = _working = false;
    }

    private void EndToast()
    {
        _toastTimer.Stop();
        if (Toast.IsOpen && _work.Count > 0) ShowWork(); // not when the user closed it
        else Toast.IsOpen = false;
    }

    public void ShowToast(string message, InfoBarSeverity severity = InfoBarSeverity.Informational, string? action = null, Action? run = null)
    {
        _working = false;
        Toast.Severity = severity;
        Toast.Message = message;
        Toast.ActionButton = null;
        if (action is not null)
        {
            var button = new Button { Content = action };
            AutomationProperties.SetAutomationId(button, "Toast.Action");
            button.Click += (_, _) => { Toast.IsOpen = false; run!(); };
            Toast.ActionButton = button;
        }
        Toast.IsOpen = true;
        _toastTimer.Stop();
        _toastTimer.Start();
    }
}
