using Avalonia;
using Avalonia.Controls;
using Avalonia.Controls.Templates;
using Avalonia.Input;
using Avalonia.Layout;
using Avalonia.Media;
using MySynologyPhotos.Library;

namespace MySynologyPhotos.Desktop;

/// <summary>The grid with its toolbar, for the library and for every album, search or map marker.</summary>
public sealed class LibraryPage : UserControl
{
    private readonly Services _services;
    private readonly PhotoSource _source;
    private readonly PhotoActions _actions;

    private readonly PhotoGrid _photos = new();
    private readonly Button _backButton, _filterButton, _syncButton, _moreButton;
    private readonly TextBlock _titleText = Ui.Title().Id("Title"), _status = Ui.Caption().Id("Status");
    private readonly StackPanel _selectionTools;
    private readonly Slider _zoom = new Slider { Width = 120, Minimum = PhotoGrid.SmallestCell, Maximum = PhotoGrid.LargestCell, SmallChange = 10, LargeChange = 40, VerticalAlignment = VerticalAlignment.Center }.Id("ThumbnailSize", "Thumbnail size");
    private readonly NoticeBar _problem = new NoticeBar(canClose: false) { Margin = new Thickness(16, 0, 16, 8) }.Id("Problem");
    private readonly ProgressBar _import = new ProgressBar { Maximum = 1, Margin = new Thickness(16, 0, 16, 8) }.Id("Import", "Import progress");
    private readonly TextBlock _emptyText = Ui.Title(), _emptyHint = Ui.Secondary();
    private readonly StackPanel _empty;

    private readonly ComboBox _kind = Choice("Filter.Kind", "Photos and videos", "Photos", "Videos"),
        _rating = Choice("Filter.Rating", "Any", "1 star or more", "2 stars or more", "3 stars or more", "4 stars or more", "5 stars"),
        _person = Choice("Filter.Person"), _place = Choice("Filter.Place");
    private readonly CalendarDatePicker _from = Date("Filter.From"), _to = Date("Filter.To");
    private readonly StackPanel _kindField, _ratingField, _personField, _placeField, _facetPanel;
    private readonly TextBlock _filterHint = Ui.Caption("Your NAS cannot combine a person or a place with type or rating.");
    private readonly TextBlock _facetText = new TextBlock { TextWrapping = TextWrapping.Wrap, MaxLines = 8, TextTrimming = TextTrimming.CharacterEllipsis, FontSize = 12 }.Id("Filter.Facets");
    private readonly Flyout _filter;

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
    /// <summary>The list has other photos by now, while the user may be working with the ones on screen.</summary>
    public event Action? Outdated;
    public Selection Selection => _photos.Selection;

    public LibraryPage(Services services, PhotoSource source, PhotoActions actions)
    {
        (_services, _source, _actions) = (services, source, actions);
        _settingUp = true;

        // The panel with the filters
        _person.ItemTemplate = _place.ItemTemplate = new FuncDataTemplate<Tile>((tile, _) => new TextBlock { Text = tile?.Label, TextTrimming = TextTrimming.CharacterEllipsis });
        (_person.PlaceholderText, _place.PlaceholderText) = ("Anyone", "Anywhere");
        (_kindField, _ratingField, _personField, _placeField) = (Ui.Field("Type", _kind), Ui.Field("Rating", _rating), Ui.Field("Person", _person), Ui.Field("Place", _place));
        _filterHint.TextWrapping = TextWrapping.Wrap;
        var facetHint = Ui.Caption("For your information only: your NAS cannot limit a search to a camera or a place. You can type the name of one as the search.");
        facetHint.TextWrapping = TextWrapping.Wrap;
        _facetPanel = Ui.Column(4, Ui.Strong("Cameras and places in your library"), _facetText, facetHint);
        var clearFilters = Ui.Button("Clear filters", "Filter.Clear", () => { ResetFilters(); ApplyFilter(); });
        clearFilters.HorizontalAlignment = HorizontalAlignment.Right;
        var filters = Ui.Column(12, _kindField, _ratingField, _personField, _placeField, _filterHint, Ui.Field("From", _from), Ui.Field("To", _to), _facetPanel, clearFilters);
        filters.Width = 300;
        _filter = new Flyout { Placement = PlacementMode.BottomEdgeAlignedRight, Content = filters };
        foreach (var box in new[] { _kind, _rating, _person, _place }) box.SelectionChanged += (_, _) => ApplyFilter();
        _from.SelectedDateChanged += (_, _) => ApplyFilter();
        _to.SelectedDateChanged += (_, _) => ApplyFilter();
        _filter.Opened += (_, _) => _ = LoadFacetsAsync();

        // The bar at the top
        _backButton = Ui.IconButton("back", "Back", "Back", () => _back?.Invoke());
        _backButton.Margin = new Thickness(0, 0, 8, 0);
        _moreButton = Ui.IconButton("more", "More for the selected photos", "More", () => Ui.ShowMenu(_moreButton!, false, CollectionItems()));
        _selectionTools = Ui.Row(8, _moreButton, Ui.Button("Save a copy", "SaveCopy", FromPhotos(SaveCopy)), Ui.Button("Delete", "Delete", FromPhotos(Delete)),
            Ui.Button("Clear selection", "ClearSelection", FromPhotos(Selection.Clear)));
        _filterButton = new Button { Content = "Filter", Flyout = _filter }.Id("Filter");
        _syncButton = Ui.IconButton("sync", "Sync", "Sync", async () => await _services.SyncOf(_query.Home).SyncAsync()).Tip("Check your NAS for changes");
        var tools = Ui.Row(8, _selectionTools, _filterButton, _zoom, _syncButton);
        (tools.Margin, tools.VerticalAlignment) = (new Thickness(8, 0, 0, 0), VerticalAlignment.Center);
        var names = Ui.Column(0, _titleText, _status);
        names.VerticalAlignment = VerticalAlignment.Center;
        _status.TextTrimming = TextTrimming.CharacterEllipsis;
        var bar = new Grid { Margin = new Thickness(16, 10, 16, 8), ColumnDefinitions = new ColumnDefinitions("Auto,*,Auto"), Children = { _backButton, names.At(column: 1), tools.At(column: 2) } };

        var icon = new ContentControl { Content = Ui.Icon("photo", 56), HorizontalAlignment = HorizontalAlignment.Center }.Paint(ForegroundProperty, Ui.Text3);
        _empty = Ui.Column(8, icon, _emptyText, _emptyHint);
        (_empty.IsHitTestVisible, _empty.MaxWidth, _empty.HorizontalAlignment, _empty.VerticalAlignment) = (false, 420, HorizontalAlignment.Center, VerticalAlignment.Center);
        (_emptyText.HorizontalAlignment, _emptyHint.TextAlignment) = (HorizontalAlignment.Center, TextAlignment.Center);
        Content = new Grid
        {
            RowDefinitions = new RowDefinitions("Auto,Auto,*"),
            Children = { bar, Ui.Column(0, _problem, _import).At(1), _photos.At(2), _empty.At(2) },
        };

        _photos.Attach(services, source);
        _zoom.Value = _photos.CellSize;
        _zoom.ValueChanged += (_, e) => { if (!_settingUp) _photos.CellSize = e.NewValue; };
        _settingUp = false;

        _photos.Opened += i => Opened?.Invoke(i);
        _photos.DeleteRequested += Delete;
        _photos.FindingEndChanged += Update;
        _photos.EndNotFound += () => _actions.Tell("The whole list could not be loaded, so nothing was selected. Try again.", Severity.Warning);
        _photos.DragRequested = async () =>
        {
            var space = _source.Query.Home;
            return await SelectedAsync() is { Count: > 0 } assets ? await _actions.OfferAsync(space, assets) : null;
        };
        _photos.MenuRequested += OnMenu;
        _photos.CellSizeChanged += () =>
        {
            _zoom.Value = _photos.CellSize;
            _services.Settings.ThumbnailSize = _photos.CellSize;
            _services.Settings.Save();
        };
        Selection.Changed += Update;
        SizeChanged += (_, _) => Update();
        source.LayoutChanged += Update;
        services.Sync.PropertyChanged += (_, _) => Update();
        services.SharedSync.PropertyChanged += (_, _) => Update();
        services.SignIn.PropertyChanged += (_, _) => { if (services.SignIn.Stage != Auth.SignInStage.SignedIn) Forget(); };
        Update();
    }

    private static ComboBox Choice(string id, params string[] items) => new ComboBox
    { HorizontalAlignment = HorizontalAlignment.Stretch, ItemsSource = items.Length > 0 ? items : null, SelectedIndex = items.Length > 0 ? 0 : -1 }.Id(id);

    private static CalendarDatePicker Date(string id) => new CalendarDatePicker { PlaceholderText = "Any date", HorizontalAlignment = HorizontalAlignment.Stretch }.Id(id);

    private void OnMenu(Control at, bool atPointer, bool onPhotos)
    {
        var items = new List<(string, Action?)>();
        if (onPhotos)
        {
            if (Selection.Count == 1)
            {
                // The list can load again under the open menu, and then the place means another photo.
                var (index, generation) = (Selection.Items.Single(), _photos.SelectionGeneration);
                items.Add(("Open", () => { if (generation == _photos.SelectionGeneration) Opened?.Invoke(index); }));
            }
            items.Add(("Save a copy", SaveCopy));
            items.AddRange(CollectionItems());
            items.Add(("Delete", Delete));
        }
        if (_actions.CanUndo) items.Add(("Undo delete", _actions.Undo));
        Ui.ShowMenu(at, atPointer, items);
    }

    /// <summary>For buttons and menus that go away with the selection: the keys go back to the photos.</summary>
    private Action FromPhotos(Action action) => () => { _photos.Focus(); action(); };

    /// <summary>What can be done with the selected photos in albums and Favorites. The NAS has both for personal photos only.</summary>
    private IEnumerable<(string, Action?)> CollectionItems()
    {
        var query = _source.Query;
        if (query.Home != Space.Personal) yield break;
        if (query.IsFavorites) yield return ("Remove from Favorites", FromPhotos(() => SetFavorite(false)));
        else yield return ("Add to Favorites", FromPhotos(() => SetFavorite(true)));
        yield return ("Add to album...", FromPhotos(AddToAlbum));
        if (query.Album is { } album) yield return ("Remove from album", FromPhotos(() => RemoveFromAlbum(album)));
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
        _backButton.IsVisible = back is not null;
        var (library, search) = (query is PhotoQuery.Library, query is PhotoQuery.Search);
        _filterButton.IsVisible = library || search;
        _kindField.IsVisible = _ratingField.IsVisible = library;
        // The NAS knows people and places for personal photos only.
        _personField.IsVisible = _placeField.IsVisible = _filterHint.IsVisible = query is PhotoQuery.Library { Space: Space.Personal };
        _facetPanel.IsVisible = search;
        _photos.ScrollToTop();
        _ = _source.ShowAsync(Narrowed());
        if (_filter.IsOpen) _ = LoadFacetsAsync(); // a search can start just after the panel opened
        Update();
    }

    private PhotoQuery Narrowed() => (_query, CurrentFilter()) switch
    {
        (PhotoQuery.Library q, { IsActive: true } filter) => new PhotoQuery.Filtered(q.Space, filter),
        (PhotoQuery.Search q, var filter) => new PhotoQuery.Search(q.Keyword, filter.ToSearchFilters()),
        var (query, _) => query,
    };

    public void ZoomBy(double factor) => _photos.CellSize *= factor;

    /// <summary>The names of the people and places of the old account.</summary>
    private void Forget()
    {
        _facets++;
        _facetsLoaded = _searchFacetsLoaded = false;
        _facetText.Text = "";
        _query = new PhotoQuery.Library(Space.Personal);
        _covered = null;
        _settingUp = true;
        _person.ItemsSource = _place.ItemsSource = null;
        _settingUp = false;
        _filter.Hide();
    }

    /// <summary>Back from the viewer. The keyboard goes to the grid, also when the photo is gone.</summary>
    public void FocusPhoto(int index)
    {
        if (index >= 0 && index < _source.Count) _photos.BringIntoView(index);
        FocusPhotos();
    }

    public void FocusPhotos() => _photos.Focus();

    private void Update()
    {
        var sync = _services.SyncOf(_query.Home);
        var filter = CurrentFilter();
        var isLibrary = _query is PhotoQuery.Library;
        _titleText.Text = isLibrary && filter.IsActive ? $"{_title}, filtered: {filter.Summary}" : _title;
        var selected = Selection.Count;
        _selectionTools.IsVisible = selected > 0;
        _moreButton.IsVisible = _query.Home == Space.Personal;
        _zoom.IsVisible = selected == 0 || Bounds.Width is 0 or > 720; // a narrow window has no room for both
        var count = _source.CountText;
        _status.Text = _photos.IsFindingEnd ? "Finding all items..."
            : selected > 0 ? $"{selected:N0} of {count} selected"
            : sync.IsRunning ? sync.Status
            : _source.IsReady ? char.ToUpper(count[0]) + count[1..] : "Loading...";
        _syncButton.IsEnabled = !sync.IsRunning;
        _import.IsVisible = sync.IsRunning && sync.Progress is not null;
        _import.Value = sync.Progress ?? 0;
        var error = _source.Error ?? (isLibrary ? sync.Error : null);
        if (error is null) _problem.IsVisible = false;
        else if (!_problem.IsVisible || _problem.Message != error) _problem.Show(error, Severity.Error, "Try again", Retry);
        _empty.IsVisible = _source.IsReady && _source.Count == 0 && error is null;
        (_emptyText.Text, _emptyHint.Text) = _query switch
        {
            PhotoQuery.Library when filter.IsActive => ("No matches", $"No photos match: {filter.Summary}."),
            PhotoQuery.Library when sync.IsRunning => ("Importing your library...", ""),
            PhotoQuery.Library { Space: Space.Shared } => ("No photos", "Photos in the Shared Space of Synology Photos appear here."),
            PhotoQuery.Library => ("No photos", "Photos that you add to Synology Photos on your NAS appear here."),
            PhotoQuery.Search q => ("No results", $"No photos found for \"{q.Keyword}\"{(filter.IsActive ? " between these dates" : "")}."),
            { Album: not null } => ("No photos", "To put photos here, select them in your library and choose \"Add to album...\"."),
            _ => ("No photos", ""),
        };
        _filterButton.Content = filter.IsActive ? "Filter (on)" : "Filter";
    }

    private async void Retry()
    {
        if (_source.Error is not null) await _source.ReloadAsync();
        else await _services.SyncOf(_query.Home).SyncAsync();
    }

    // Actions work on what was selected, or on nothing when the list changed meanwhile.

    private async Task<IReadOnlyList<Asset>?> SelectedAsync(CancellationToken cancel = default)
    {
        var account = _services.Collections.Account;
        var assets = await _source.ResolveAsync(Selection.Items.ToArray(), _photos.SelectionGeneration, Selection.Shown, cancel);
        if (assets is null && !cancel.IsCancellationRequested && account == _services.Collections.Account) _actions.Tell("The list changed or could not be loaded completely. Nothing was done. Select again.", Severity.Warning);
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

    private async void SetFavorite(bool favorite)
    {
        var (changed, left) = await _actions.SetFavoriteAsync(SelectedAsync, favorite);
        if (changed && _source.Query.IsFavorites) Reload(left);
    }

    private async void AddToAlbum()
    {
        var list = _source.Generation;
        // The user can have opened the album by now, before the photos were in it.
        if (await _actions.AddToAlbumAsync(SelectedAsync) && _source.Query.Album is not null && list != _source.Generation) Outdated?.Invoke();
    }

    private async void RemoveFromAlbum(long album)
    {
        var (changed, left) = await _actions.RemoveFromAlbumAsync(SelectedAsync, album);
        if (changed && _source.Query.Album == album) Reload(left); // the user can be somewhere else by now
    }

    /// <summary>The photos on screen are other ones now, also after a failure, which can come after a part was done.</summary>
    private void Reload(IReadOnlySet<long>? left)
    {
        Selection.Clear();
        _ = _source.ReloadAsync(left);
    }

    // Filter

    private static DateOnly? Day(CalendarDatePicker picker) => picker.SelectedDate is { } date ? DateOnly.FromDateTime(date) : null;

    private FilterQuery CurrentFilter() => new(
        _kind.SelectedIndex switch { 1 => MediaKind.Photo, 2 => MediaKind.Video, _ => null },
        Day(_from), Day(_to),
        _rating.SelectedIndex > 0 ? (byte)_rating.SelectedIndex : null,
        ((_person.SelectedItem as Tile)?.Collection as DiscoveryCollection.Person)?.id,
        ((_place.SelectedItem as Tile)?.Collection as DiscoveryCollection.Place)?.id);

    private void ApplyFilter()
    {
        if (_settingUp) return;
        var filter = CurrentFilter();
        if (filter.UsesServer && (filter.Kind is not null || filter.MinRating is not null))
        {
            _settingUp = true;
            _kind.SelectedIndex = _rating.SelectedIndex = 0;
            _settingUp = false;
            filter = CurrentFilter();
        }
        _kind.IsEnabled = _rating.IsEnabled = !filter.UsesServer;
        _photos.ScrollToTop();
        _ = _source.ShowAsync(Narrowed());
        Update();
    }

    private Action KeepFilters()
    {
        var (kind, rating, person, place, from, to) = (_kind.SelectedIndex, _rating.SelectedIndex, _person.SelectedItem, _place.SelectedItem, _from.SelectedDate, _to.SelectedDate);
        return () =>
        {
            _settingUp = true;
            (_kind.SelectedIndex, _rating.SelectedIndex, _person.SelectedItem, _place.SelectedItem) = (kind, rating, person, place);
            (_from.SelectedDate, _to.SelectedDate) = (from, to);
            _kind.IsEnabled = _rating.IsEnabled = !CurrentFilter().UsesServer;
            _settingUp = false;
        };
    }

    private void ResetFilters()
    {
        _settingUp = true;
        _kind.SelectedIndex = _rating.SelectedIndex = 0;
        _person.SelectedItem = _place.SelectedItem = null;
        _from.SelectedDate = _to.SelectedDate = null;
        _kind.IsEnabled = _rating.IsEnabled = true;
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
            _person.ItemsSource = (await people).OrderBy(p => p.Name.Length == 0).ThenBy(p => p.Name).ToList();
            _place.ItemsSource = (await places).OrderBy(p => p.Name.Length == 0).ThenBy(p => p.Name).ToList();
            _person.PlaceholderText = (await people).Count > 0 ? "Anyone" : "Your NAS found no people yet";
            _place.PlaceholderText = (await places).Count > 0 ? "Anywhere" : "Your NAS found no places yet";
        }
        catch (Exception) { if (account == _facets) _facetsLoaded = false; } // tried again the next time it opens
    }

    private async Task LoadSearchFacetsAsync()
    {
        if (_searchFacetsLoaded) return;
        _searchFacetsLoaded = true;
        var account = _facets;
        _facetText.Text = "Loading...";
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
        if (account == _facets) _facetText.Text = text;
    }
}
