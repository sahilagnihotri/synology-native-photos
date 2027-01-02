using System.ComponentModel;
using Avalonia;
using Avalonia.Controls;
using Avalonia.Input;
using Avalonia.Interactivity;
using Avalonia.Layout;
using Avalonia.Media;
using Avalonia.Platform.Storage;
using Avalonia.Styling;
using Avalonia.Threading;
using Avalonia.VisualTree;
using MySynologyPhotos.Auth;
using MySynologyPhotos.Library;
using MySynologyPhotos.Map;

namespace MySynologyPhotos.Desktop;

/// <summary>Sign in, navigation, the viewer on top, and the automatic sync.</summary>
public sealed class MainWindow : Window
{
    private readonly Services _services;
    private readonly PhotoSource _source;
    private readonly LibraryPage _library;
    private readonly PhotoActions _actions;
    private readonly DispatcherTimer _timer = new() { Interval = TimeSpan.FromSeconds(15) };
    private readonly DispatcherTimer _toastTimer = new() { Interval = TimeSpan.FromSeconds(12) };
    private readonly DispatcherTimer _searchTimer = new() { Interval = TimeSpan.FromMilliseconds(300) };

    // From back to front: the pages with their navigation, the viewer, the sign in, messages, a question.
    private readonly Grid _main = new() { RowDefinitions = new RowDefinitions("Auto,*"), ColumnDefinitions = new ColumnDefinitions("Auto,*") };
    private readonly ListBox _nav = new ListBox { Width = 210, Background = Brushes.Transparent, Padding = new Thickness(6, 0) }.Id("Nav", "Navigation");
    private readonly TextBox _search = new TextBox { Width = 380, PlaceholderText = "Search photos", HorizontalAlignment = HorizontalAlignment.Center, VerticalAlignment = VerticalAlignment.Center }.Id("Search", "Search photos");
    private readonly Panel _page = new(), _signIn = new(), _overlay = new Panel { IsVisible = false }.Paint(Panel.BackgroundProperty, Ui.Page), _question = new() { IsVisible = false };
    private readonly NoticeBar _toast = new NoticeBar { VerticalAlignment = VerticalAlignment.Bottom, HorizontalAlignment = HorizontalAlignment.Center, Margin = new Thickness(24), MaxWidth = 640 }.Id("Toast");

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
        (Title, Width, Height, MinWidth, MinHeight) = ("MySynology Photos", 1280, 820, 800, 560);
        Icon = new WindowIcon(System.IO.Path.Combine(AppContext.BaseDirectory, "Assets", "AppIcon.png"));
        this.Paint(BackgroundProperty, Ui.Page);
        ApplyTheme();
        BuildNavigation();

        _source = new PhotoSource(services.Client);
        _actions = new PhotoActions(this, services);
        _library = new LibraryPage(services, _source, _actions);
        _library.Opened += OpenViewer;
        _library.Outdated += () => { if (IsIdle) Reload(); else _reloadWaiting = true; };
        _library.Selection.Changed += () => { if (_reloadWaiting && IsIdle) Reload(); };
        _signIn.Children.Add(new SignInPage(services.SignIn));

        services.SignIn.PropertyChanged += OnSignInChanged;
        services.Client.SessionLost += () => Dispatcher.UIThread.Post(services.SignIn.SessionLost);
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
        _actions.LibraryChanged += (space, deleted) =>
        {
            _gone.UnionWith(deleted.Select(id => (space, id)));
            if (_source.Query is PhotoQuery.Fixed list && list.Space == space) _ = deleted.Count > 0 ? _source.ShowAsync(list.Without(deleted)) : _source.ReloadAsync();
            else Reload(space == _source.Query.Home ? deleted : null);
        };
        Closing += OnClosing;
        _timer.Tick += (_, _) => AutoSync(SyncModel.AutomaticInterval);
        _searchTimer.Tick += (_, _) => { if (!_overlay.IsVisible && !_actions.IsBusy) Search(_search.Text ?? ""); };
        _toastTimer.Tick += (_, _) => OnToastEnded();
        Activated += (_, _) => AutoSync(SyncModel.MinimumInterval);
        WatchHeldKeys();
        KeyDown += OnMenuKeys;
        KeyDown += OnShortcut;
        ShowStage();
        _ = services.SignIn.RestoreAsync();
    }

    public void BringToFront()
    {
        if (WindowState == WindowState.Minimized) WindowState = WindowState.Normal;
        Activate();
    }

    /// <summary>A key that is held down repeats. Pages ask <see cref="Ui.IsHeld"/>.</summary>
    private void WatchHeldKeys()
    {
        var down = new HashSet<Key>();
        AddHandler(KeyDownEvent, (_, e) => Ui.IsHeld = !down.Add(e.Key), RoutingStrategies.Tunnel, handledEventsToo: true);
        AddHandler(KeyUpEvent, (_, e) => down.Remove(e.Key), RoutingStrategies.Tunnel, handledEventsToo: true);
        Deactivated += (_, _) => down.Clear();
    }

    /// <summary>Shift+F10 opens the menu, as on every desktop. Avalonia knows only the menu key on Linux.</summary>
    private static void OnMenuKeys(object? sender, KeyEventArgs e)
    {
        if (e.Key != Key.F10 || e.KeyModifiers != KeyModifiers.Shift || Ui.IsHeld || e.Source is not Control at) return;
        e.Handled = true;
        at.RaiseEvent(new ContextRequestedEventArgs { RoutedEvent = ContextRequestedEvent, Source = at });
    }

    // Closing the window would throw an edit away without a word.

    private bool _discard;
    private ViewerPage? Viewer => _overlay.Children.OfType<ViewerPage>().FirstOrDefault();

    private async void OnClosing(object? sender, WindowClosingEventArgs e)
    {
        if (_discard || Viewer?.Editor is not { IsChanged: true } editor) { Viewer?.Stop(); return; }
        e.Cancel = true;
        if (editor.IsSaving) { ShowToast("Your edit is being saved. Close the window when it is done.", Severity.Warning); return; }
        if (!await _actions.AskAsync("Discard Edit", EditorPage.DiscardQuestion, "Discard")) return;
        _discard = true;
        Close();
    }

    // Questions. They are part of the window, so they work the same on every desktop.

    private TaskCompletionSource<bool?>? _answer;
    public bool IsAsking => _answer is not null;

    /// <summary>
    /// True when the user chose the action, false when not. Null when it could not be
    /// shown because another one is open. The keyboard starts on the harmless button.
    /// </summary>
    public Task<bool?> ShowDialogAsync(string title, string message, string? action, string close) =>
        ShowDialogAsync(title, new TextBlock { Text = message, TextWrapping = TextWrapping.Wrap }.Id("Dialog.Message"), action, close);

    /// <summary>The same with something to fill in. The keyboard starts there, and the action is off until the form is complete.</summary>
    public Task<bool?> ShowFormAsync(string title, DialogForm form, string action) => ShowDialogAsync(title, form, action, "Cancel");

    private async Task<bool?> ShowDialogAsync(string title, Control content, string? action, string close)
    {
        var form = content as DialogForm;
        if (_answer is not null) return null;
        var answer = _answer = new TaskCompletionSource<bool?>();
        var before = FocusManager?.GetFocusedElement() as Control;
        var closeButton = Ui.Button(close, "Dialog.Close", () => answer.TrySetResult(false), accent: form is null);
        var buttons = Ui.Row(8);
        buttons.HorizontalAlignment = HorizontalAlignment.Right;
        if (action is not null)
        {
            var actionButton = Ui.Button(action, "Dialog.Action", () => answer.TrySetResult(true), accent: form is not null);
            if (form is not null)
            {
                actionButton.IsEnabled = form.Choice is not null;
                form.Changed += () => actionButton.IsEnabled = form.Choice is not null;
            }
            buttons.Children.Add(actionButton);
        }
        buttons.Children.Add(closeButton);
        var card = new Border
        {
            MaxWidth = 460, MinWidth = 320, Margin = new Thickness(24), Padding = new Thickness(24), CornerRadius = new CornerRadius(8), BorderThickness = new Thickness(1),
            HorizontalAlignment = HorizontalAlignment.Center, VerticalAlignment = VerticalAlignment.Center,
            BoxShadow = BoxShadows.Parse("0 8 32 0 #60000000"),
            Child = Ui.Column(16, Ui.Title(title).Id("Dialog.Title"), content, buttons),
        }.Paint(Border.BackgroundProperty, Ui.Card).Paint(Border.BorderBrushProperty, Ui.Line).Id("Dialog", title);
        KeyboardNavigation.SetTabNavigation(card, KeyboardNavigationMode.Cycle);
        // Enter also chooses the item of a list. It accepts only what was chosen before, so that the user has seen what it will be.
        object? shown = null;
        card.AddHandler(KeyDownEvent, (_, _) => shown = form?.Choice, RoutingStrategies.Tunnel, handledEventsToo: true);
        // Also what a control took already, as the list does with Enter. On a button it means that button.
        card.AddHandler(KeyDownEvent, (_, e) =>
        {
            if (e.Key == Key.Escape) answer.TrySetResult(false);
            else if (e.Key == Key.Enter && e.Source is not Button && !Ui.IsHeld && shown is not null && shown.Equals(form?.Choice)) answer.TrySetResult(true);
            // A key that counts as handled writes nothing into a text box.
            else if (e.Key == Key.Tab || e.Source is TextBox) return;
            e.Handled = true;
        }, RoutingStrategies.Bubble, handledEventsToo: true);
        _question.Children.Add(new Border { Background = new SolidColorBrush(Color.FromArgb(110, 0, 0, 0)) });
        _question.Children.Add(card);
        _question.IsVisible = true;
        // Covered is not enough: the keyboard and screen readers would still reach what is below.
        _main.IsEnabled = _overlay.IsEnabled = _signIn.IsEnabled = _toast.IsEnabled = false;
        (form?.First ?? closeButton).Focus(NavigationMethod.Tab);
        var result = await answer.Task;
        _question.IsVisible = false;
        _question.Children.Clear();
        _main.IsEnabled = !_overlay.IsVisible;
        _overlay.IsEnabled = _signIn.IsEnabled = _toast.IsEnabled = true;
        _answer = null;
        if (before is { IsEffectivelyVisible: true, IsEffectivelyEnabled: true }) before.Focus();
        return result;
    }

    public void ApplyTheme() => Application.Current!.RequestedThemeVariant = _services.Settings.Theme switch
    { "Light" => ThemeVariant.Light, "Dark" => ThemeVariant.Dark, _ => ThemeVariant.Default };

    // Sign in

    private bool _wasSignedIn;

    private void OnSignInChanged(object? sender, PropertyChangedEventArgs e)
    {
        if (e.PropertyName == nameof(SignInModel.Stage)) ShowStage();
    }

    private void ShowStage()
    {
        var signedIn = _services.SignIn.Stage == SignInStage.SignedIn;
        _signIn.IsVisible = !signedIn;
        _main.IsVisible = signedIn;
        if (signedIn == _wasSignedIn) return;
        _wasSignedIn = signedIn;
        if (signedIn)
        {
            _nav.SelectedIndex = 0;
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
        _answer?.TrySetResult(false); // counts as Cancel
        var lost = Viewer?.Editor is { IsChanged: true } editor ? editor : null;
        CloseViewer();
        _services.Trash.Forget();
        _services.Delete.Forget();
        _gone.Clear();
        _services.Thumbnails.Clear();
        _services.Originals.Forget();
        _toast.IsVisible = false;
        _running.Clear();
        _nav.SelectedItem = null;
        _page.Children.Clear();
        _current = "";
        SetSearchText("");
        _ = _source.ShowAsync(new PhotoQuery.Fixed(Space.Personal, []));
        if (lost is not null)
            ShowToast(lost.IsSaving ? "You were signed out while your edit was being saved. Look in the Edited folder to see if it arrived."
                : "You were signed out before you saved your edit, so it is gone. The original is unchanged.", Severity.Warning);
    }

    // Sync

    /// <summary>A reload moves photos to other places, so never while the user works with some.</summary>
    private bool IsIdle => _library.Selection.Count == 0 && !_overlay.IsVisible && !_actions.IsBusy;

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

    // Navigation

    private static readonly (string Tag, string Text, string Icon)[] Places =
    [
        ("Library", "Library", "photo"), ("Shared", "Shared", "shared"), ("Map", "Map", "map"), ("", "Collections", ""),
        ("Albums", "Albums", "album"), ("People", "People", "person"), ("Places", "Places", "pin"), ("Subjects", "Subjects", "subject"),
        ("Tags", "Tags", "tag"), ("Favorites", "Favorites", "heart"), ("", "", ""), ("Trash", "Recently Deleted", "trash"), ("Settings", "Settings", "settings"),
    ];

    private readonly List<Control> _navTexts = [];

    private void BuildNavigation()
    {
        foreach (var (tag, text, icon) in Places)
        {
            var label = tag.Length > 0 ? new TextBlock { Text = text, VerticalAlignment = VerticalAlignment.Center } : Ui.Caption(text);
            _navTexts.Add(label);
            _nav.Items.Add(tag.Length > 0
                ? new ListBoxItem { Tag = tag, Padding = new Thickness(10, 8), CornerRadius = new CornerRadius(6), Content = Ui.Row(12, Ui.Icon(icon), label) }.Id($"Nav.{tag}", text)
                : new ListBoxItem { IsEnabled = false, Focusable = false, Padding = new Thickness(10, text.Length > 0 ? 12 : 4, 10, 4), Content = label });
        }
        _nav.SelectionChanged += (_, _) => { if (_nav.SelectedItem is ListBoxItem { Tag: string tag }) Navigate(tag); };
        // A click on the open item goes back to its start, for example from an album to all albums.
        _nav.Tapped += (_, e) => { if (_nav.SelectedItem is ListBoxItem { Tag: string tag } item && e.Source is Visual on && (on == item || item.IsVisualAncestorOf(on))) Navigate(tag); };
        _nav.KeyDown += (_, e) => { if (e.Key == Key.Enter && _nav.SelectedItem is ListBoxItem { Tag: string tag }) { Navigate(tag); e.Handled = true; } };

        _search.Classes.Add("clearButton");
        _search.KeyDown += (_, e) => { if (e.Key == Key.Enter) { Search(_search.Text ?? ""); e.Handled = true; } };
        _search.TextChanged += (_, _) => { _searchTimer.Stop(); if (!_settingText) _searchTimer.Start(); };

        var menu = Ui.IconButton("menu", "Show or hide the names (Ctrl+B)", "Nav.Toggle", ToggleNavigation);
        menu.Classes.Add("quiet");
        menu.Margin = new Thickness(10, 8);
        var top = new Grid { ColumnDefinitions = new ColumnDefinitions("Auto,*,Auto"), Children = { menu, _search.At(column: 1), new Border { Width = 52 }.At(column: 2) } };
        Grid.SetColumnSpan(top, 2);
        var pane = new Border { Child = _nav }.Paint(Border.BackgroundProperty, Ui.Pane).At(1);
        _main.Paint(Panel.BackgroundProperty, Ui.Page);
        _main.Children.AddRange([new Border { Child = top }.Paint(Border.BackgroundProperty, Ui.Pane), pane, _page.At(1, 1)]);
        Grid.SetColumnSpan(_main.Children[0], 2);
        Content = new Panel { Children = { _main, _overlay, _signIn, _toast, _question } };
    }

    private void ToggleNavigation()
    {
        var open = _nav.Width < 100;
        _nav.Width = open ? 210 : 56;
        foreach (var text in _navTexts) text.IsVisible = open;
        foreach (var item in _nav.Items.OfType<ListBoxItem>()) ToolTip.SetTip(item, open ? null : Avalonia.Automation.AutomationProperties.GetName(item));
    }

    private string _current = "";

    private void Navigate(string tag)
    {
        if (_services.SignIn.Stage != SignInStage.SignedIn || tag == _current && _page.Children.Count > 0) return;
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
                ShowPage(new MapPage(_services, space, (title, assets) => OpenByHand("Map", title, new PhotoQuery.Fixed(space, assets))));
                break;
            case "Trash": ShowPage(new RecentlyDeletedPage(_services, this)); break;
            case "Settings": ShowPage(new SettingsPage(_services, this)); break;
            default:
                ShowPage(new TilesPage(_services, _actions, Enum.Parse<TileKind>(tag), tile =>
                    OpenByHand(tag, tile.Title, tile.Query)));
                break;
        }
    }

    /// <summary>
    /// After a click or Enter, on something that goes away: the keyboard goes to the photos. Not in
    /// OpenFrom, which also runs when the user empties the search box and types on there.
    /// </summary>
    private void OpenByHand(string tag, string title, PhotoQuery query)
    {
        OpenFrom(tag, title, query);
        _library.FocusPhotos();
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

    private void ShowPage(Control page)
    {
        if (_page.Children.Count == 1 && ReferenceEquals(_page.Children[0], page)) return;
        _page.Children.Clear();
        _page.Children.Add(page);
    }

    // Search. Results follow the typing after a short pause, and an empty box brings back the view from before.

    private bool _settingText;

    private void SetSearchText(string text)
    {
        _settingText = true;
        _search.Text = text;
        _settingText = false;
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
        SetSearchText("");
    }

    private void OnShortcut(object? sender, KeyEventArgs e)
    {
        if (_services.SignIn.Stage != SignInStage.SignedIn || _overlay.IsVisible || _question.IsVisible || e.Source is TextBox || !e.Has(KeyModifiers.Control)) return;
        e.Handled = true;
        if (e.Key == Key.Z) _actions.Undo();
        else if (e.Key == Key.B) ToggleNavigation();
        else if (e.Key == Key.F) _search.Focus(NavigationMethod.Tab);
        else if (e.IsPlus() && _library.IsLoaded) _library.ZoomBy(PhotoGrid.ZoomStep);
        else if (e.IsMinus() && _library.IsLoaded) _library.ZoomBy(1 / PhotoGrid.ZoomStep);
        else e.Handled = false;
    }

    // Viewer and messages

    private async void OpenViewer(int index)
    {
        var generation = _source.Generation;
        if (_source[index] is null) await _source.EnsureAsync(index, index);
        if (generation != _source.Generation || _source[index] is null || _overlay.IsVisible) return;
        if (_actions.IsBusy) { _actions.TellBusy(); return; }
        _overlay.Children.Add(new ViewerPage(_services, _source, _actions, index, last =>
        {
            CloseViewer();
            _library.FocusPhoto(last);
        }));
        _overlay.IsVisible = true;
        // Covered is not enough: the keyboard and screen readers would still reach the grid and its Delete button.
        _main.IsEnabled = false;
    }

    public void CloseViewer()
    {
        if (!_overlay.IsVisible) return;
        Viewer?.Stop();
        _overlay.Children.Clear();
        _overlay.IsVisible = false;
        _main.IsEnabled = _answer is null;
        if (_reloadWaiting && IsIdle) Reload();
    }

    /// <summary>For work in the background: never in the place of an error or of an offer to undo.</summary>
    public void ShowProgress(string message, Severity severity = Severity.Info)
    {
        if (!_toast.IsVisible || (!_toast.HasAction && _toast.Severity != Severity.Error)) ShowToast(message, severity);
    }

    /// <summary>What is going on, with what its button does. The last one is shown, and the one before it when that ends.</summary>
    private readonly List<(object Owner, string Message, string? Action, Action? Run)> _running = [];
    /// <summary>No other message came after the one of the last of <see cref="_running"/>.</summary>
    private bool _showsRunning;

    /// <summary>For something that is going on: it stays until <see cref="EndRunning"/>, and comes back after another message.</summary>
    /// <param name="owner">Whose message it is: photos can load to be saved beside the one change that runs.</param>
    public void ShowRunning(object owner, string text, string? action = null, Action? run = null)
    {
        _running.RemoveAll(r => r.Owner == owner);
        _running.Add((owner, text, action, run));
        ShowLastRunning();
    }

    /// <summary>Takes away only the message of this owner.</summary>
    public void EndRunning(object owner)
    {
        var wasLast = _running.Count > 0 && _running[^1].Owner == owner;
        _running.RemoveAll(r => r.Owner == owner);
        if (!wasLast || !_showsRunning) return;
        if (_running.Count > 0) ShowLastRunning(); else _toast.IsVisible = false;
    }

    private void ShowLastRunning()
    {
        var (_, text, action, run) = _running[^1];
        ShowToast(text, action: action, run: run);
        _showsRunning = true;
    }

    /// <summary>Where the questions for a file or folder come from. A test puts its own here.</summary>
    internal IStorageProvider Pickers { get => field ?? StorageProvider; set; }

    /// <summary>A test calls it, to not wait for the timer.</summary>
    internal void OnToastEnded()
    {
        _toastTimer.Stop();
        if (!_toast.IsVisible) return; // the user closed it
        if (_running.Count > 0) ShowLastRunning(); else _toast.IsVisible = false;
    }

    public void ShowToast(string message, Severity severity = Severity.Info, string? action = null, Action? run = null)
    {
        _toast.Show(message, severity, action, () =>
        {
            _toast.IsVisible = false;
            // The button had the keyboard and is gone.
            if (FocusManager?.GetFocusedElement() is null) { if (Viewer is { } viewer) viewer.Focus(); else _library.FocusPhotos(); }
            run!();
        });
        _showsRunning = false;
        _toastTimer.Stop();
        _toastTimer.Start();
    }
}
