using Microsoft.UI.Xaml;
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
    private bool _isLibrary, _settingUp, _facetsLoaded;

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
        Photos.MenuRequested += (element, point) =>
        {
            var menu = new MenuFlyout();
            void Add(string text, Action run) { var item = new MenuFlyoutItem { Text = text }; item.Click += (_, _) => run(); menu.Items.Add(item); }
            if (Selection.Count == 1) Add("Open", () => Opened?.Invoke(Selection.Focus));
            Add("Save a copy", SaveCopy);
            Add("Delete", Delete);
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
        ((Flyout)FilterButton.Flyout).Opened += (_, _) => _ = LoadFacetsAsync();
        services.SignIn.PropertyChanged += (_, _) => { if (services.SignIn.Stage != Auth.SignInStage.SignedIn) Forget(); };
        Update();
    }

    public void Show(string title, PhotoQuery query, Action? back)
    {
        TitleText.Text = title;
        _back = back;
        _isLibrary = query is PhotoQuery.Library;
        ResetFilters();
        BackButton.Visibility = back is null ? Visibility.Collapsed : Visibility.Visible;
        FilterButton.Visibility = _isLibrary ? Visibility.Visible : Visibility.Collapsed;
        Photos.ScrollToTop();
        _ = _source.ShowAsync(query);
        Update();
    }

    /// <summary>The names of the people and places of the old account.</summary>
    private void Forget()
    {
        _facets++;
        _facetsLoaded = false;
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
        var sync = _services.Sync;
        var selected = Selection.Count;
        SelectionTools.Visibility = selected > 0 ? Visibility.Visible : Visibility.Collapsed;
        var count = _source.Count == 1 ? "1 item" : $"{_source.Count:N0} items";
        Status.Text = selected > 0 ? $"{selected:N0} of {count} selected"
            : sync.IsRunning ? sync.Status
            : _source.IsReady ? count : "Loading...";
        SyncButton.IsEnabled = !sync.IsRunning;
        Import.Visibility = sync.IsRunning && sync.Progress is not null ? Visibility.Visible : Visibility.Collapsed;
        Import.Value = sync.Progress ?? 0;
        var error = _source.Error ?? (_isLibrary ? sync.Error : null);
        Problem.Message = error ?? "";
        Problem.IsOpen = error is not null;
        Empty.Visibility = _source.IsReady && _source.Count == 0 && error is null ? Visibility.Visible : Visibility.Collapsed;
        EmptyText.Text = sync.IsRunning && _isLibrary ? "Importing your library..." : CurrentFilter().IsActive ? "No photos match the filter" : "No photos";
        FilterButton.Content = CurrentFilter().IsActive ? "Filter (on)" : "Filter";
    }

    private async void OnSync(object sender, RoutedEventArgs e) => await _services.Sync.SyncAsync(Space.Personal);
    private void OnBack(object sender, RoutedEventArgs e) => _back?.Invoke();
    private void OnClear(object sender, RoutedEventArgs e) => Selection.Clear();
    private void OnDelete(object sender, RoutedEventArgs e) => Delete();
    private void OnSaveCopy(object sender, RoutedEventArgs e) => SaveCopy();
    private void OnZoom(object sender, RangeBaseValueChangedEventArgs e) { if (!_settingUp) Photos.CellSize = e.NewValue; }

    // Actions work on what was selected, or on nothing when the list changed meanwhile.

    private async Task<IReadOnlyList<Asset>?> SelectedAsync()
    {
        var assets = await _source.ResolveAsync(Selection.Items.ToArray(), Photos.SelectionGeneration, Selection.Shown);
        if (assets is null) _actions.Tell("The list changed or could not be loaded completely. Nothing was done. Select again.", InfoBarSeverity.Warning);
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
        _ = _source.ShowAsync(filter.IsActive ? new PhotoQuery.Filtered(Space.Personal, filter) : new PhotoQuery.Library(Space.Personal));
        Update();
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
        if (_facetsLoaded) return;
        _facetsLoaded = true;
        var account = _facets;
        try
        {
            var (people, places) = (Tile.LoadAsync(_services.Client, TileKind.People), Tile.LoadAsync(_services.Client, TileKind.Places));
            await Task.WhenAll(people, places);
            if (account != _facets) return;
            PersonBox.ItemsSource = (await people).Where(p => p.Name.Length > 0).OrderBy(p => p.Name).ToList();
            PlaceBox.ItemsSource = (await places).OrderBy(p => p.Name).ToList();
        }
        catch (Exception) { if (account == _facets) _facetsLoaded = false; } // tried again the next time it opens
    }

    private void OnFilterChanged(object sender, SelectionChangedEventArgs e) => ApplyFilter();
    private void OnDateChanged(CalendarDatePicker sender, CalendarDatePickerDateChangedEventArgs e) => ApplyFilter();
    private void OnClearFilters(object sender, RoutedEventArgs e) { ResetFilters(); ApplyFilter(); }
}
