using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Controls.Primitives;
using MySynologyPhotos.Library;

namespace MySynologyPhotos.Desktop;

/// <summary>The grid with its toolbar, for the library and for every album, search or map marker.</summary>
public sealed partial class LibraryPage : UserControl
{
    private readonly Services _services;
    private readonly PhotoSource _source;
    private readonly PhotoActions _actions;
    private Action? _back;
    private int _facets;
    private bool _settingUp, _facetsLoaded, _searchFacetsLoaded;
    private string _title = "";
    /// <summary>What the page was opened with. The filter narrows it down.</summary>
    private PhotoQuery _query = new PhotoQuery.Library(Space.Personal);

    /// <summary>The filter of the library that a search covers, as (what it narrowed, what to set).</summary>
    private (PhotoQuery Query, Action Set)? _covered;
    /// <summary>On while an emptied search box brings the view from before back, with its filter.</summary>
    public bool RestoresFilter { get; set; }

    public event Action<int>? Opened;
    public Selection Selection => Photos.Selection;

    public LibraryPage(Services services, PhotoSource source, PhotoActions actions)
    {
        (_services, _source, _actions) = (services, source, actions);
        _settingUp = true;
        InitializeComponent();
        Photos.Attach(services, source);
        Zoom.Value = Photos.CellSize;
        KindBox.SelectedIndex = RatingBox.SelectedIndex = 0;
        _settingUp = false;

        Photos.Opened += i => Opened?.Invoke(i);
        Photos.DeleteRequested += Delete;
        Photos.SelectAllFailed += () => _actions.Tell("Not all photos of this list could be loaded, so none were selected. Try again.", InfoBarSeverity.Warning);
        Photos.DragRequested = async data => _actions.CanDrag(Selection.Count) && await SelectedAsync() is { Count: > 0 } assets && _actions.Offer(data, _source.Query.Home, assets);
        Photos.MenuRequested += (element, point, onPhotos) =>
        {
            var menu = new MenuFlyout();
            void Add(string text, Action run) { var item = new MenuFlyoutItem { Text = text }; item.Click += (_, _) => run(); menu.Items.Add(item); }
            if (onPhotos)
            {
                if (Selection.Count == 1)
                {
                    // The list can load again under the open menu, and then the place means another photo.
                    var (index, generation) = (Selection.Items.Single(), Photos.SelectionGeneration);
                    Add("Open", () => { if (generation == Photos.SelectionGeneration) Opened?.Invoke(index); });
                }
                Add("Save a copy", SaveCopy);
                AddCollectionItems(menu);
                Add("Delete", Delete);
            }
            if (_actions.CanUndo) Add("Undo delete", _actions.Undo);
            if (menu.Items.Count == 0) return;
            menu.ShowAt(element, new FlyoutShowOptions { Position = point });
        };
        Photos.CellSizeChanged += () =>
        {
            Zoom.Value = Photos.CellSize;
            _services.Settings.ThumbnailSize = Photos.CellSize;
            _services.Settings.Save();
        };
        Selection.Changed += Update;
        source.LayoutChanged += Update;
        services.Sync.PropertyChanged += (_, _) => Update();
        services.SharedSync.PropertyChanged += (_, _) => Update();
        ((Flyout)FilterButton.Flyout).Opened += (_, _) => _ = LoadFacetsAsync();
        services.SignIn.PropertyChanged += (_, _) => { if (services.SignIn.Stage != Auth.SignInStage.SignedIn) Forget(); };
        Update();
    }

    public void Show(string title, PhotoQuery query, Action? back)
    {
        // The dates stay while the user types on.
        if (!(query is PhotoQuery.Search && _query is PhotoQuery.Search))
        {
            if (query is PhotoQuery.Search) _covered = CurrentFilter().IsActive ? (_query, KeepFilters()) : null;
            ResetFilters();
            if (query is not PhotoQuery.Search)
            {
                if (RestoresFilter && _covered is { } covered && covered.Query == query) covered.Set();
                _covered = null;
            }
        }
        (_title, _back, _query) = (title, back, query);
        BackButton.Visibility = Show(back is not null);
        var (library, search) = (query is PhotoQuery.Library, query is PhotoQuery.Search);
        FilterButton.Visibility = Show(library || search);
        KindBox.Visibility = RatingBox.Visibility = Show(library);
        // The NAS knows people and places for personal photos only.
        PersonBox.Visibility = PlaceBox.Visibility = FilterHint.Visibility = Show(query is PhotoQuery.Library { Space: Space.Personal });
        FacetPanel.Visibility = Show(search);
        Photos.ScrollToTop();
        _ = _source.ShowAsync(Narrowed());
        if (FilterButton.Flyout.IsOpen) _ = LoadFacetsAsync(); // a search can start just after the panel opened
        Update();
    }

    private static Visibility Show(bool visible) => visible ? Visibility.Visible : Visibility.Collapsed;

    private PhotoQuery Narrowed() => (_query, CurrentFilter()) switch
    {
        (PhotoQuery.Library q, { IsActive: true } filter) => new PhotoQuery.Filtered(q.Space, filter),
        (PhotoQuery.Search q, var filter) => new PhotoQuery.Search(q.Keyword, filter.ToSearchFilters()),
        var (query, _) => query,
    };

    public void ZoomBy(double factor) => Photos.CellSize *= factor;

    /// <summary>The names of the people and places of the old account.</summary>
    private void Forget()
    {
        _facets++;
        _facetsLoaded = _searchFacetsLoaded = false;
        FacetText.Text = "";
        _query = new PhotoQuery.Library(Space.Personal);
        _covered = null;
        _settingUp = true;
        PersonBox.ItemsSource = PlaceBox.ItemsSource = null;
        _settingUp = false;
    }

    /// <summary>Back from the viewer. The keyboard goes to the grid, also when the photo is gone.</summary>
    public void FocusPhoto(int index)
    {
        if (index >= 0 && index < _source.Count) Photos.BringIntoView(index);
        Photos.Focus(FocusState.Programmatic);
    }

    private void Update()
    {
        var sync = _services.SyncOf(_query.Home);
        var filter = CurrentFilter();
        var isLibrary = _query is PhotoQuery.Library;
        TitleText.Text = isLibrary && filter.IsActive ? $"{_title}, filtered: {filter.Summary}" : _title;
        var selected = Selection.Count;
        SelectionTools.Visibility = selected > 0 ? Visibility.Visible : Visibility.Collapsed;
        MoreButton.Visibility = Show(CanCollect);
        var count = _source.Count == 1 ? "1 item" : $"{_source.Count:N0} items";
        Status.Text = selected > 0 ? $"{selected:N0} of {count} selected"
            : sync.IsRunning ? sync.Status
            : _source.IsReady ? count : "Loading...";
        SyncButton.IsEnabled = !sync.IsRunning;
        Import.Visibility = sync.IsRunning && sync.Progress is not null ? Visibility.Visible : Visibility.Collapsed;
        Import.Value = sync.Progress ?? 0;
        var error = _source.Error ?? (isLibrary ? sync.Error : null);
        Problem.Message = error ?? "";
        Problem.IsOpen = error is not null;
        Empty.Visibility = _source.IsReady && _source.Count == 0 && error is null ? Visibility.Visible : Visibility.Collapsed;
        (EmptyText.Text, EmptyHint.Text) = _query switch
        {
            PhotoQuery.Library when filter.IsActive => ("No matches", $"No photos match: {filter.Summary}."),
            PhotoQuery.Library when sync.IsRunning => ("Importing your library...", ""),
            PhotoQuery.Library { Space: Space.Shared } => ("No photos", "Photos in the Shared Space of Synology Photos appear here."),
            PhotoQuery.Library => ("No photos", "Photos that you add to Synology Photos on your NAS appear here."),
            PhotoQuery.Search q => ("No results", $"No photos found for \"{q.Keyword}\"{(filter.IsActive ? " between these dates" : "")}."),
            _ => ("No photos", ""),
        };
        FilterButton.Content = filter.IsActive ? "Filter (on)" : "Filter";
    }

    private async void OnSync(object sender, RoutedEventArgs e) => await _services.SyncOf(_query.Home).SyncAsync();
    private async void OnRetry(object sender, RoutedEventArgs e)
    {
        if (_source.Error is not null) await _source.ReloadAsync();
        else await _services.SyncOf(_query.Home).SyncAsync();
    }
    private void OnBack(object sender, RoutedEventArgs e) => _back?.Invoke();
    private void OnClear(object sender, RoutedEventArgs e) => Selection.Clear();
    private void OnDelete(object sender, RoutedEventArgs e) => Delete();
    private void OnSaveCopy(object sender, RoutedEventArgs e) => SaveCopy();
    private void OnZoom(object sender, RangeBaseValueChangedEventArgs e) { if (!_settingUp) Photos.CellSize = e.NewValue; }

    // Actions work on what was selected, or on nothing when the list changed meanwhile.

    private async Task<IReadOnlyList<Asset>?> SelectedAsync()
    {
        Photos.StopSelectingAll(); // the action is about what is selected now
        var account = _services.Collections.Account;
        var assets = await _source.ResolveAsync(Selection.Items.ToArray(), Photos.SelectionGeneration, Selection.Shown);
        if (assets is null && account == _services.Collections.Account) _actions.Tell("The list changed or could not be loaded completely. Nothing was done. Select again.", InfoBarSeverity.Warning);
        return assets;
    }

    private async void Delete()
    {
        var space = _source.Query.Home;
        if (await SelectedAsync() is { Count: > 0 } assets) await _actions.DeleteAsync(space, assets);
    }

    private async void SaveCopy()
    {
        var space = _source.Query.Home;
        if (await SelectedAsync() is { Count: > 0 } assets) await _actions.SaveCopiesAsync(space, assets);
    }

    // Albums and favorites

    /// <summary>The NAS has albums and favorites for personal photos only.</summary>
    private bool CanCollect => _source.Query.Home == Space.Personal;

    private void OnMore(object? sender, object e)
    {
        MoreMenu.Items.Clear();
        AddCollectionItems(MoreMenu);
    }

    private void AddCollectionItems(MenuFlyout menu)
    {
        if (!CanCollect) return;
        void Add(string text, string id, Action run)
        {
            var item = new MenuFlyoutItem { Text = text };
            AutomationProperties.SetAutomationId(item, id);
            item.Click += (_, _) => run();
            menu.Items.Add(item);
        }
        Add(_source.Query.IsFavorites ? "Remove from Favorites" : "Add to Favorites", "Selected.Favorite", SetFavorite);
        Add("Add to album...", "Selected.AddToAlbum", AddToAlbum);
        if (_source.Query.Album is not null) Add("Remove from album", "Selected.RemoveFromAlbum", RemoveFromAlbum);
    }

    private async void SetFavorite()
    {
        var (query, account) = (_source.Query, _services.Collections.Account);
        if (await SelectedAsync() is { Count: > 0 } assets && await _actions.SetFavoriteAsync(account, assets, favorite: !query.IsFavorites) && query.IsFavorites)
            await ReloadAsync(query);
    }

    private async void AddToAlbum()
    {
        var account = _services.Collections.Account;
        if (await SelectedAsync() is { Count: > 0 } assets) await _actions.AddToAlbumAsync(account, assets);
    }

    private async void RemoveFromAlbum()
    {
        var (query, account) = (_source.Query, _services.Collections.Account);
        if (query.Album is { } album && await SelectedAsync() is { Count: > 0 } assets && await _actions.RemoveFromAlbumAsync(account, album, assets))
            await ReloadAsync(query);
    }

    /// <summary>Photos left the list, or a part of them. Also clears the selection. Not when the user went to another list meanwhile.</summary>
    private Task ReloadAsync(PhotoQuery changed) => ReferenceEquals(_source.Query, changed) ? _source.ReloadAsync() : Task.CompletedTask;

    // Filter

    private FilterQuery CurrentFilter() => new(
        KindBox.SelectedIndex switch { 1 => MediaKind.Photo, 2 => MediaKind.Video, _ => null },
        FromDate.Date is { } from ? DateOnly.FromDateTime(from.LocalDateTime) : null,
        ToDate.Date is { } to ? DateOnly.FromDateTime(to.LocalDateTime) : null,
        RatingBox.SelectedIndex > 0 ? (byte)RatingBox.SelectedIndex : null,
        ((PersonBox.SelectedItem as Tile)?.Collection as DiscoveryCollection.Person)?.id,
        ((PlaceBox.SelectedItem as Tile)?.Collection as DiscoveryCollection.Place)?.id);

    private void ApplyFilter()
    {
        if (_settingUp) return;
        var filter = CurrentFilter();
        if (filter.UsesServer && (filter.Kind is not null || filter.MinRating is not null))
        {
            _settingUp = true;
            KindBox.SelectedIndex = RatingBox.SelectedIndex = 0;
            _settingUp = false;
            filter = CurrentFilter();
        }
        KindBox.IsEnabled = RatingBox.IsEnabled = !filter.UsesServer;
        Photos.ScrollToTop();
        _ = _source.ShowAsync(Narrowed());
        Update();
    }

    private Action KeepFilters()
    {
        var (kind, rating, person, place, from, to) = (KindBox.SelectedIndex, RatingBox.SelectedIndex, PersonBox.SelectedItem, PlaceBox.SelectedItem, FromDate.Date, ToDate.Date);
        return () =>
        {
            _settingUp = true;
            (KindBox.SelectedIndex, RatingBox.SelectedIndex, PersonBox.SelectedItem, PlaceBox.SelectedItem) = (kind, rating, person, place);
            (FromDate.Date, ToDate.Date) = (from, to);
            KindBox.IsEnabled = RatingBox.IsEnabled = !CurrentFilter().UsesServer;
            _settingUp = false;
        };
    }

    private void ResetFilters()
    {
        _settingUp = true;
        KindBox.SelectedIndex = RatingBox.SelectedIndex = 0;
        PersonBox.SelectedItem = PlaceBox.SelectedItem = null;
        FromDate.Date = ToDate.Date = null;
        KindBox.IsEnabled = RatingBox.IsEnabled = true;
        _settingUp = false;
    }

    private async Task LoadFacetsAsync()
    {
        if (_query is PhotoQuery.Search) { await LoadSearchFacetsAsync(); return; }
        if (_facetsLoaded || _query is not PhotoQuery.Library { Space: Space.Personal }) return;
        _facetsLoaded = true;
        var account = _facets;
        try
        {
            var (people, places) = (Tile.LoadAsync(_services.Client, TileKind.People), Tile.LoadAsync(_services.Client, TileKind.Places));
            await Task.WhenAll(people, places);
            if (account != _facets) return;
            PersonBox.ItemsSource = (await people).OrderBy(p => p.Name.Length == 0).ThenBy(p => p.Name).ToList();
            PlaceBox.ItemsSource = (await places).OrderBy(p => p.Name.Length == 0).ThenBy(p => p.Name).ToList();
            PersonBox.PlaceholderText = (await people).Count > 0 ? "Anyone" : "Your NAS found no people yet";
            PlaceBox.PlaceholderText = (await places).Count > 0 ? "Anywhere" : "Your NAS found no places yet";
        }
        catch (Exception) { if (account == _facets) _facetsLoaded = false; } // tried again the next time it opens
    }

    private async Task LoadSearchFacetsAsync()
    {
        if (_searchFacetsLoaded) return;
        _searchFacetsLoaded = true;
        var account = _facets;
        FacetText.Text = "Loading...";
        string text;
        try
        {
            var facets = await _services.Client.Remote(c => c.FetchSearchFacets());
            text = string.Join("\n", new[] { ("Cameras", facets.cameras), ("Places", facets.geocodings) }
                .Where(f => f.Item2.Length > 0).Select(f => $"{f.Item1}: {string.Join(", ", f.Item2.Select(x => x.name))}"));
            if (text.Length == 0) text = "Your NAS has no camera or place details yet.";
        }
        catch (Exception e)
        {
            if (account != _facets) return;
            _searchFacetsLoaded = false; // tried again the next time it opens
            text = e.UserMessage("Could not load the cameras and places.");
        }
        if (account == _facets) FacetText.Text = text;
    }

    private void OnFilterChanged(object sender, SelectionChangedEventArgs e) => ApplyFilter();
    private void OnDateChanged(CalendarDatePicker sender, CalendarDatePickerDateChangedEventArgs e) => ApplyFilter();
    private void OnClearFilters(object sender, RoutedEventArgs e) { ResetFilters(); ApplyFilter(); }
}
