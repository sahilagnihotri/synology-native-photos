using System.ComponentModel;
using Avalonia;
using Avalonia.Automation;
using Avalonia.Controls;
using Avalonia.Controls.Templates;
using Avalonia.Input;
using Avalonia.Layout;
using Avalonia.Media;
using Avalonia.VisualTree;
using MySynologyPhotos.Library;

namespace MySynologyPhotos.Desktop;

/// <summary>The Synology recycle bin: restore, or delete for good after a clear question.</summary>
internal sealed class RecentlyDeletedPage : UserControl
{
    private readonly Services _services;
    private readonly MainWindow _window;
    private readonly ListBox _items = new ListBox { SelectionMode = SelectionMode.Multiple, Background = Brushes.Transparent, Padding = new Thickness(12, 0, 12, 12) }.Id("Trash.Items", "Recently deleted photos");
    private readonly TextBlock _status = Ui.Caption().Id("Trash.Status");
    /// <summary>The NAS gives a restored photo a new id, and albums and favorites go by id.</summary>
    private readonly TextBlock _note = Ui.Caption("A restored photo keeps its rating and description, but not its albums and its favorite mark.");
    private readonly ProgressBar _busy = new() { IsIndeterminate = true };
    private readonly NoticeBar _problem = new NoticeBar(canClose: false) { Margin = new Thickness(16, 0, 16, 8) }.Id("Trash.Problem");
    private readonly Button _restore, _delete, _refresh;
    private readonly StackPanel _empty;
    private readonly CancellationTokenSource _gone = new();

    public RecentlyDeletedPage(Services services, MainWindow window)
    {
        (_services, _window) = (services, window);
        _restore = Ui.Button("Restore", "Trash.Restore", async () => await services.Trash.RestoreAsync(Selected));
        _delete = Ui.Button("Delete permanently", "Trash.Delete", Delete);
        _refresh = Ui.Button("Refresh", "Trash.Refresh", async () => await services.Trash.LoadAsync());
        _note.TextWrapping = TextWrapping.Wrap;

        // The bin can hold thousands: only the items on screen get a view.
        _items.ItemsPanel = new FuncTemplate<Panel?>(() => new FixedWrapPanel(new Size(176, 214)));
        _items.ItemTemplate = new FuncDataTemplate<RecycleItem>((item, _) => item is null ? null : View(item));
        _items.ContainerPrepared += (_, e) =>
        {
            if (e.Container is not ListBoxItem cell || _items.Items[e.Index] is not RecycleItem item) return;
            (cell.Padding, cell.CornerRadius) = (new Thickness(8), new CornerRadius(6));
            AutomationProperties.SetName(cell, item.mediaKind == MediaKind.Video ? $"Video {item.filename}" : item.filename);
        };
        _items.SelectionChanged += (_, _) => Update();
        _items.ContextRequested += OnMenu;
        _items.KeyDown += (_, e) => { if (e.Key == Key.Delete && _delete.IsEnabled) { e.Handled = true; Delete(); } };

        var hint = Ui.Secondary("Photos that you delete go to the recycle bin of your NAS and appear here until you restore them or delete them permanently.");
        var none = Ui.Title("No recently deleted photos");
        (hint.TextAlignment, none.HorizontalAlignment) = (TextAlignment.Center, HorizontalAlignment.Center);
        _empty = Ui.Column(8, new ContentControl { Content = Ui.Icon("trash", 56), HorizontalAlignment = HorizontalAlignment.Center }.Paint(ForegroundProperty, Ui.Text3), none, hint);
        (_empty.MaxWidth, _empty.HorizontalAlignment, _empty.VerticalAlignment) = (440, HorizontalAlignment.Center, VerticalAlignment.Center);

        var buttons = Ui.Row(8, _restore, _delete, _refresh);
        buttons.VerticalAlignment = VerticalAlignment.Top;
        var head = new Grid
        {
            Margin = new Thickness(16, 10, 16, 8), ColumnDefinitions = new ColumnDefinitions("*,Auto"),
            Children = { Ui.Column(0, Ui.Title("Recently Deleted").Id("Title"), _status, _note), buttons.At(column: 1) },
        };
        Content = new Grid { RowDefinitions = new RowDefinitions("Auto,Auto,*"), Children = { head, Ui.Column(0, _problem, _busy).At(1), _items.At(2), _empty.At(2) } };

        services.Trash.PropertyChanged += OnChanged;
        Unloaded += (_, _) => { services.Trash.PropertyChanged -= OnChanged; _gone.Cancel(); };
        Update();
        _ = services.Trash.LoadAsync();
    }

    private RecycleItem[] Selected => [.. _items.SelectedItems!.OfType<RecycleItem>()];

    private void OnChanged(object? sender, PropertyChangedEventArgs e)
    {
        if (e.PropertyName == nameof(_services.Trash.Items)) _items.ItemsSource = _services.Trash.Items;
        Update();
    }

    private void Update()
    {
        var trash = _services.Trash;
        var selected = _items.SelectedItems!.Count;
        _busy.IsVisible = trash.IsBusy;
        _restore.IsEnabled = _delete.IsEnabled = selected > 0 && !trash.IsBusy;
        _refresh.IsEnabled = !trash.IsBusy;
        _empty.IsVisible = trash.Items.Count == 0 && !trash.IsBusy && trash.Error is null;
        _note.IsVisible = trash.Items.Count > 0;
        if (trash.Error is { } error) _problem.Show(error, Severity.Error); else _problem.IsVisible = false;
        _status.Text = selected > 0 ? $"{selected:N0} of {trash.Items.Count:N0} selected"
            : trash.IsBusy ? "Loading..."
            : trash.IsTruncated ? $"The newest {trash.Items.Count:N0} items"
            : trash.Items.Count == 0 ? "Nothing here"
            : trash.Items.Count == 1 ? "1 item in your Synology recycle bin" : $"{trash.Items.Count:N0} items in your Synology recycle bin";
    }

    private void OnMenu(object? sender, ContextRequestedEventArgs e)
    {
        if (_services.Trash.IsBusy || (e.Source as Visual)?.FindAncestorOfType<ListBoxItem>(includeSelf: true) is not { } cell) return;
        e.Handled = true;
        if (!cell.IsSelected) _items.SelectedItem = cell.DataContext;
        Ui.ShowMenu(cell, e.TryGetPosition(cell, out _),
            [("Restore", async () => await _services.Trash.RestoreAsync(Selected)), ("Delete permanently", Delete)]);
    }

    private async void Delete()
    {
        if (_services.Trash.RequestEmpty(Selected) is not { } request) return;
        if (await _window.ShowDialogAsync("Delete Permanently", request.Message, "Delete permanently", "Cancel") == true)
            await _services.Trash.ConfirmEmptyAsync(request);
    }

    private StackPanel View(RecycleItem item)
    {
        var picture = new Image { Stretch = Stretch.UniformToFill };
        var icon = new ContentControl { Content = Ui.Icon(item.mediaKind == MediaKind.Video ? "play" : "photo", 36), HorizontalAlignment = HorizontalAlignment.Center, VerticalAlignment = VerticalAlignment.Center }
            .Paint(ForegroundProperty, Ui.Text3);
        var badge = PhotoCell.Badge(new TextBlock { Text = "\u25B6", FontSize = 11, Foreground = Brushes.White });
        badge.IsVisible = item.mediaKind == MediaKind.Video;
        var view = Ui.Column(2,
            new Border { Width = 160, Height = 160, CornerRadius = new CornerRadius(4), ClipToBounds = true, Child = new Panel { Children = { icon, picture, badge } } }.Paint(BackgroundProperty, Ui.Empty),
            new TextBlock { Text = item.filename, TextTrimming = TextTrimming.CharacterEllipsis },
            Ui.Caption($"{AssetInfo.Date(item.deletedAt).Split(',')[0]}, {AssetInfo.FileSize(item.fileSize) ?? "0 bytes"}"));
        view.Width = 160;
        view.Loaded += async (_, _) => picture.Source ??= await _services.Thumbnails.LoadRecycledAsync(item, _gone.Token);
        return view;
    }
}
