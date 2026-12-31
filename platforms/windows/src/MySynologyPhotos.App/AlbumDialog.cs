using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Automation.Peers;
using Microsoft.UI.Xaml.Controls;
using MySynologyPhotos.Library;

namespace MySynologyPhotos.Desktop;

/// <summary>Asks for an album: one that exists or the name of a new one, or only a name.</summary>
internal sealed class AlbumDialog
{
    private readonly Collections _collections;
    private readonly TextBox _name = new() { PlaceholderText = "Name" };
    private readonly ListView _albums = new() { SelectionMode = ListViewSelectionMode.Single, MaxHeight = 260, Visibility = Visibility.Collapsed };
    private readonly ProgressRing _busy = new() { HorizontalAlignment = HorizontalAlignment.Left };
    private readonly TextBlock _message = new() { TextWrapping = TextWrapping.Wrap, Style = (Style)Application.Current.Resources["SecondaryTextStyle"] };
    private readonly Button _retry = new() { Content = "Try again", Visibility = Visibility.Collapsed };

    public ContentDialog Dialog { get; }

    /// <summary>The chosen album, or null when <see cref="Name"/> is for a new one.</summary>
    public Tile? Album => (_albums.SelectedItem as FrameworkElement)?.Tag as Tile;
    public string? Name => Collections.AlbumName(_name.Text);

    /// <param name="photos">How many photos the album is for. None asks only for a name.</param>
    public AlbumDialog(MainWindow window, Collections collections, int photos)
    {
        _collections = collections;
        var choose = photos > 0;
        var content = new StackPanel { Spacing = 12, MinWidth = 320 };
        if (choose)
        {
            _name.Header = "New album";
            content.Children.Add(new StackPanel { Spacing = 8, Children = { _busy, _message, _retry, _albums } });
        }
        else AutomationProperties.SetName(_name, "Name of the album");
        content.Children.Add(_name);
        Dialog = new ContentDialog
        {
            XamlRoot = window.XamlRoot, RequestedTheme = ((FrameworkElement)window.Content).ActualTheme, Content = content,
            Title = !choose ? "New Album" : photos == 1 ? "Add 1 item to an album" : $"Add {photos:N0} items to an album",
            PrimaryButtonText = choose ? "Add" : "Create", CloseButtonText = "Cancel", DefaultButton = ContentDialogButton.Primary, IsPrimaryButtonEnabled = false,
        };
        AutomationProperties.SetAutomationId(_name, "Album.Name");
        AutomationProperties.SetAutomationId(_albums, "Album.List");
        AutomationProperties.SetAutomationId(_message, "Album.Message");
        AutomationProperties.SetAutomationId(_retry, "Album.Retry");
        AutomationProperties.SetName(_albums, "Your albums");
        AutomationProperties.SetName(_busy, "Loading your albums");
        AutomationProperties.SetLiveSetting(_message, AutomationLiveSetting.Polite);

        // Either an album or a name, so it is always clear where the photos go.
        _name.TextChanged += (_, _) => { if (Name is not null) _albums.SelectedItem = null; Update(); };
        _albums.SelectionChanged += (_, _) => { if (Album is not null) _name.Text = ""; Update(); };
        _retry.Click += (_, _) => _ = LoadAsync();
        if (choose) _ = LoadAsync();
    }

    private void Update() => Dialog.IsPrimaryButtonEnabled = Album is not null || Name is not null;

    private async Task LoadAsync()
    {
        _busy.IsActive = true;
        _busy.Visibility = Visibility.Visible;
        _retry.Visibility = Visibility.Collapsed;
        _message.Text = "Loading your albums...";
        try
        {
            var albums = await _collections.AlbumsAsync();
            foreach (var album in albums) _albums.Items.Add(View(album));
            _albums.Visibility = albums.Count > 0 ? Visibility.Visible : Visibility.Collapsed;
            _message.Text = albums.Count > 0 ? "" : "You have no album that photos can be added to. Make a new one.";
        }
        catch (Exception e)
        {
            _message.Text = e.UserMessage("Could not load your albums.");
            _retry.Visibility = Visibility.Visible;
        }
        finally
        {
            _busy.IsActive = false;
            _busy.Visibility = Visibility.Collapsed;
            _message.Visibility = _message.Text.Length > 0 ? Visibility.Visible : Visibility.Collapsed;
        }
    }

    private static ListViewItem View(Tile album)
    {
        var count = new TextBlock { Text = album.Caption, VerticalAlignment = VerticalAlignment.Center, Style = (Style)Application.Current.Resources["SecondaryCaptionStyle"] };
        Microsoft.UI.Xaml.Controls.Grid.SetColumn(count, 1);
        var item = new ListViewItem
        {
            Tag = album, HorizontalContentAlignment = HorizontalAlignment.Stretch,
            Content = new Microsoft.UI.Xaml.Controls.Grid
            {
                ColumnSpacing = 12, ColumnDefinitions = { new ColumnDefinition(), new ColumnDefinition { Width = GridLength.Auto } },
                Children = { new TextBlock { Text = album.Title, TextTrimming = TextTrimming.CharacterEllipsis }, count },
            },
        };
        AutomationProperties.SetName(item, $"{album.Title}, {album.Caption}");
        return item;
    }
}
