using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Input;
using Microsoft.UI.Xaml.Markup;
using Microsoft.UI.Xaml.Media;
using MySynologyPhotos.Library;

namespace MySynologyPhotos.Desktop;

/// <summary>The Synology recycle bin: restore, or delete for good after a clear question.</summary>
internal sealed partial class RecentlyDeletedPage : UserControl
{
    private readonly Services _services;
    private readonly MainWindow _window;
    private readonly GridView _items = new() { SelectionMode = ListViewSelectionMode.Extended, Padding = new Thickness(12, 0, 12, 12), ItemTemplate = EmptyCell() };
    private readonly TextBlock _status = new() { Style = (Style)Application.Current.Resources["SecondaryCaptionStyle"] };
    /// <summary>The NAS gives a restored photo a new id, and albums and favorites go by id.</summary>
    private readonly TextBlock _note = new()
    {
        Text = "A restored photo keeps its rating and description, but not its albums and its favorite mark.",
        Style = (Style)Application.Current.Resources["SecondaryCaptionStyle"], TextWrapping = TextWrapping.Wrap,
    };
    private readonly ProgressBar _busy = new() { IsIndeterminate = true };
    private readonly InfoBar _problem = new() { Severity = InfoBarSeverity.Error, IsClosable = false, Margin = new Thickness(16, 0, 16, 8) };
    private readonly Button _restore = new() { Content = "Restore" }, _delete = new() { Content = "Delete permanently" }, _refresh = new() { Content = "Refresh" };
    private readonly StackPanel _empty;
    private readonly CancellationTokenSource _gone = new();

    private static DataTemplate EmptyCell() => (DataTemplate)XamlReader.Load(
        """<DataTemplate xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation"><Border Width="172" /></DataTemplate>""");

    /// <summary>The bin can hold thousands: only the items on screen get a view, and it goes when they leave.</summary>
    private void OnCell(ListViewBase sender, ContainerContentChangingEventArgs e)
    {
        e.Handled = true;
        if (e.ItemContainer.ContentTemplateRoot is not Border cell) return;
        cell.Child = e.InRecycleQueue ? null : View((RecycleItem)e.Item);
        if (!e.InRecycleQueue) AutomationProperties.SetName(e.ItemContainer, AutomationProperties.GetName(cell.Child));
    }

    public RecentlyDeletedPage(Services services, MainWindow window)
    {
        (_services, _window) = (services, window);
        AutomationProperties.SetAutomationId(_items, "Trash.Items");
        AutomationProperties.SetAutomationId(_restore, "Trash.Restore");
        AutomationProperties.SetAutomationId(_delete, "Trash.Delete");
        AutomationProperties.SetAutomationId(_refresh, "Trash.Refresh");
        _empty = new StackPanel
        {
            Spacing = 8, MaxWidth = 440, HorizontalAlignment = HorizontalAlignment.Center, VerticalAlignment = VerticalAlignment.Center, Visibility = Visibility.Collapsed,
            Children =
            {
                new FontIcon { Glyph = "\uE74D", FontSize = 48, Style = (Style)Application.Current.Resources["PlaceholderIconStyle"] },
                new TextBlock { Text = "No recently deleted photos", Style = (Style)Application.Current.Resources["SubtitleTextBlockStyle"], HorizontalAlignment = HorizontalAlignment.Center },
                new TextBlock
                {
                    Text = "Photos that you delete go to the recycle bin of your NAS and appear here until you restore them or delete them permanently.",
                    TextWrapping = TextWrapping.Wrap, TextAlignment = TextAlignment.Center, Style = (Style)Application.Current.Resources["SecondaryTextStyle"],
                },
            },
        };
        Microsoft.UI.Xaml.Controls.Grid.SetRow(_empty, 2);
        var title = new TextBlock { Text = "Recently Deleted", Style = (Style)Application.Current.Resources["SubtitleTextBlockStyle"] };
        var buttons = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 8, Children = { _restore, _delete, _refresh } };
        Microsoft.UI.Xaml.Controls.Grid.SetColumn(buttons, 1);
        var head = new Microsoft.UI.Xaml.Controls.Grid
        {
            Margin = new Thickness(16, 10, 16, 8), ColumnDefinitions = { new ColumnDefinition(), new ColumnDefinition { Width = GridLength.Auto } },
            Children = { new StackPanel { Children = { title, _status, _note } }, buttons },
        };
        var bars = new StackPanel { Children = { _problem, _busy } };
        Microsoft.UI.Xaml.Controls.Grid.SetRow(bars, 1);
        Microsoft.UI.Xaml.Controls.Grid.SetRow(_items, 2);
        Content = new Microsoft.UI.Xaml.Controls.Grid
        {
            RowDefinitions = { new RowDefinition { Height = GridLength.Auto }, new RowDefinition { Height = GridLength.Auto }, new RowDefinition() },
            Children = { head, bars, _items, _empty },
        };
        _items.ContainerContentChanging += OnCell;
        _items.SelectionChanged += (_, _) => Update();
        _restore.Click += async (_, _) => await services.Trash.RestoreAsync(Selected);
        _delete.Click += (_, _) => Delete();
        _refresh.Click += async (_, _) => await services.Trash.LoadAsync();
        _items.ContextRequested += OnMenu;
        services.Trash.PropertyChanged += OnChanged;
        Unloaded += (_, _) => { services.Trash.PropertyChanged -= OnChanged; _gone.Cancel(); };
        Update();
        _ = services.Trash.LoadAsync();
    }

    private RecycleItem[] Selected => [.. _items.SelectedItems.OfType<RecycleItem>()];

    private void OnChanged(object? sender, System.ComponentModel.PropertyChangedEventArgs e)
    {
        if (e.PropertyName == nameof(_services.Trash.Items))
            _items.ItemsSource = _services.Trash.Items;
        Update();
    }

    private void Update()
    {
        var trash = _services.Trash;
        var selected = _items.SelectedItems.Count;
        _busy.Visibility = trash.IsBusy ? Visibility.Visible : Visibility.Collapsed;
        _restore.IsEnabled = _delete.IsEnabled = selected > 0 && !trash.IsBusy;
        _refresh.IsEnabled = !trash.IsBusy;
        _empty.Visibility = trash.Items.Count == 0 && !trash.IsBusy && trash.Error is null ? Visibility.Visible : Visibility.Collapsed;
        _note.Visibility = trash.Items.Count > 0 ? Visibility.Visible : Visibility.Collapsed;
        _problem.Message = trash.Error ?? "";
        _problem.IsOpen = trash.Error is not null;
        _status.Text = selected > 0 ? $"{selected:N0} of {trash.Items.Count:N0} selected"
            : trash.IsBusy ? "Loading..."
            : trash.IsTruncated ? $"The newest {trash.Items.Count:N0} items"
            : trash.Items.Count == 0 ? "Nothing here"
            : trash.Items.Count == 1 ? "1 item in your Synology recycle bin" : $"{trash.Items.Count:N0} items in your Synology recycle bin";
    }

    private void OnMenu(UIElement sender, ContextRequestedEventArgs e)
    {
        if (_services.Trash.IsBusy) return;
        GridViewItem? cell = null;
        for (var at = e.OriginalSource as DependencyObject; at is not null && cell is null; at = VisualTreeHelper.GetParent(at)) cell = at as GridViewItem;
        if (cell is null) return;
        e.Handled = true;
        if (!cell.IsSelected) { _items.SelectedItems.Clear(); cell.IsSelected = true; }
        var (restore, delete) = (new MenuFlyoutItem { Text = "Restore" }, new MenuFlyoutItem { Text = "Delete permanently" });
        restore.Click += async (_, _) => await _services.Trash.RestoreAsync(Selected);
        delete.Click += (_, _) => Delete();
        new MenuFlyout { Items = { restore, delete } }.ShowAt(cell);
    }

    private async void Delete()
    {
        if (_services.Trash.RequestEmpty(Selected) is not { } request) return;
        var dialog = new ContentDialog
        {
            XamlRoot = _window.XamlRoot, RequestedTheme = ActualTheme, Title = "Delete Permanently",
            Content = new TextBlock { Text = request.Message, TextWrapping = TextWrapping.Wrap },
            PrimaryButtonText = "Delete permanently", CloseButtonText = "Cancel", DefaultButton = ContentDialogButton.Close,
        };
        if (await _window.ShowDialogAsync(dialog) == ContentDialogResult.Primary) await _services.Trash.ConfirmEmptyAsync(request);
    }

    private FrameworkElement View(RecycleItem item)
    {
        var picture = new Image { Stretch = Stretch.UniformToFill };
        var video = item.mediaKind == MediaKind.Video;
        var icon = new FontIcon { Glyph = video ? "\uE714" : "\uE91B", FontSize = 32, Style = (Style)Application.Current.Resources["PlaceholderIconStyle"] };
        var badge = new Border
        {
            Background = new SolidColorBrush(Windows.UI.Color.FromArgb(150, 0, 0, 0)), CornerRadius = new CornerRadius(3), Padding = new Thickness(5, 1, 5, 2), Margin = new Thickness(6),
            HorizontalAlignment = HorizontalAlignment.Left, VerticalAlignment = VerticalAlignment.Bottom, Visibility = video ? Visibility.Visible : Visibility.Collapsed,
            Child = new TextBlock { Text = "\u25B6", FontSize = 11, Foreground = new SolidColorBrush(Microsoft.UI.Colors.White) },
        };
        var panel = new StackPanel
        {
            Width = 160, Margin = new Thickness(6), Spacing = 2,
            Children =
            {
                new Border { Width = 160, Height = 160, CornerRadius = new CornerRadius(4), Style = (Style)Application.Current.Resources["PlaceholderStyle"], Child = new Microsoft.UI.Xaml.Controls.Grid { Children = { icon, picture, badge } } },
                new TextBlock { Text = item.filename, TextTrimming = TextTrimming.CharacterEllipsis },
                new TextBlock
                {
                    Text = $"{AssetInfo.Date(item.deletedAt).Split(',')[0]}, {AssetInfo.FileSize(item.fileSize) ?? "0 bytes"}",
                    Style = (Style)Application.Current.Resources["SecondaryCaptionStyle"],
                },
            },
        };
        AutomationProperties.SetName(panel, video ? $"Video {item.filename}" : item.filename);
        panel.Loaded += async (_, _) => picture.Source ??= await _services.Thumbnails.LoadRecycledAsync(item, _gone.Token);
        return panel;
    }
}
