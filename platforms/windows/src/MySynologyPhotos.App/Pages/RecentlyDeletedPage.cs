using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Media;
using MySynologyPhotos.Library;

namespace MySynologyPhotos.Desktop;

/// <summary>The Synology recycle bin: restore, or delete for good after a clear question.</summary>
internal sealed partial class RecentlyDeletedPage : UserControl
{
    private readonly Services _services;
    private readonly MainWindow _window;
    private readonly GridView _items = new() { SelectionMode = ListViewSelectionMode.Extended, Padding = new Thickness(12, 0, 12, 12) };
    private readonly TextBlock _status = new() { Style = (Style)Application.Current.Resources["CaptionTextBlockStyle"], Foreground = (Brush)Application.Current.Resources["TextFillColorSecondaryBrush"] };
    private readonly ProgressBar _busy = new() { IsIndeterminate = true };
    private readonly InfoBar _problem = new() { Severity = InfoBarSeverity.Error, IsClosable = false, Margin = new Thickness(16, 0, 16, 8) };
    private readonly Button _restore = new() { Content = "Restore" }, _delete = new() { Content = "Delete permanently" };
    private readonly CancellationTokenSource _gone = new();

    public RecentlyDeletedPage(Services services, MainWindow window)
    {
        (_services, _window) = (services, window);
        AutomationProperties.SetAutomationId(_items, "Trash.Items");
        AutomationProperties.SetAutomationId(_restore, "Trash.Restore");
        AutomationProperties.SetAutomationId(_delete, "Trash.Delete");
        var title = new TextBlock { Text = "Recently Deleted", Style = (Style)Application.Current.Resources["SubtitleTextBlockStyle"] };
        var buttons = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 8, Children = { _restore, _delete } };
        Microsoft.UI.Xaml.Controls.Grid.SetColumn(buttons, 1);
        var head = new Microsoft.UI.Xaml.Controls.Grid
        {
            Margin = new Thickness(16, 10, 16, 8), ColumnDefinitions = { new ColumnDefinition(), new ColumnDefinition { Width = GridLength.Auto } },
            Children = { new StackPanel { Children = { title, _status } }, buttons },
        };
        var bars = new StackPanel { Children = { _problem, _busy } };
        Microsoft.UI.Xaml.Controls.Grid.SetRow(bars, 1);
        Microsoft.UI.Xaml.Controls.Grid.SetRow(_items, 2);
        Content = new Microsoft.UI.Xaml.Controls.Grid
        {
            RowDefinitions = { new RowDefinition { Height = GridLength.Auto }, new RowDefinition { Height = GridLength.Auto }, new RowDefinition() },
            Children = { head, bars, _items },
        };
        _items.SelectionChanged += (_, _) => Update();
        _restore.Click += async (_, _) => await services.Trash.RestoreAsync(Selected);
        _delete.Click += OnDelete;
        services.Trash.PropertyChanged += OnChanged;
        Unloaded += (_, _) => { services.Trash.PropertyChanged -= OnChanged; _gone.Cancel(); };
        Update();
        _ = services.Trash.LoadAsync();
    }

    private RecycleItem[] Selected => [.. _items.SelectedItems.OfType<FrameworkElement>().Select(f => (RecycleItem)f.Tag)];

    private void OnChanged(object? sender, System.ComponentModel.PropertyChangedEventArgs e)
    {
        if (e.PropertyName == nameof(_services.Trash.Items))
        {
            _items.Items.Clear();
            foreach (var item in _services.Trash.Items) _items.Items.Add(View(item));
        }
        Update();
    }

    private void Update()
    {
        var trash = _services.Trash;
        var selected = _items.SelectedItems.Count;
        _busy.Visibility = trash.IsBusy ? Visibility.Visible : Visibility.Collapsed;
        _restore.IsEnabled = _delete.IsEnabled = selected > 0 && !trash.IsBusy;
        _problem.Message = trash.Error ?? "";
        _problem.IsOpen = trash.Error is not null;
        _status.Text = selected > 0 ? $"{selected:N0} of {trash.Items.Count:N0} selected"
            : trash.IsBusy ? "Loading..."
            : trash.IsTruncated ? $"The newest {trash.Items.Count:N0} items"
            : trash.Items.Count == 0 ? "Nothing here"
            : trash.Items.Count == 1 ? "1 item in your Synology recycle bin" : $"{trash.Items.Count:N0} items in your Synology recycle bin";
    }

    private async void OnDelete(object sender, RoutedEventArgs e)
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
        var panel = new StackPanel
        {
            Tag = item, Width = 160, Margin = new Thickness(6), Spacing = 2,
            Children =
            {
                new Border { Width = 160, Height = 160, CornerRadius = new CornerRadius(4), Background = (Brush)Application.Current.Resources["ControlFillColorSecondaryBrush"], Child = picture },
                new TextBlock { Text = item.filename, TextTrimming = TextTrimming.CharacterEllipsis },
                new TextBlock
                {
                    Text = $"{AssetInfo.Date(item.deletedAt).Split(',')[0]}, {AssetInfo.FileSize(item.fileSize) ?? "0 bytes"}",
                    Style = (Style)Application.Current.Resources["CaptionTextBlockStyle"], Foreground = (Brush)Application.Current.Resources["TextFillColorSecondaryBrush"],
                },
            },
        };
        AutomationProperties.SetName(panel, item.filename);
        panel.Loaded += async (_, _) => picture.Source ??= await _services.Thumbnails.LoadRecycledAsync(item, _gone.Token);
        return panel;
    }
}
