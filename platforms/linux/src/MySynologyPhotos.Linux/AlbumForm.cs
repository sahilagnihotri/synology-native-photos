using Avalonia;
using Avalonia.Automation;
using Avalonia.Controls;
using Avalonia.Controls.Templates;
using Avalonia.Layout;
using MySynologyPhotos.Library;

namespace MySynologyPhotos.Desktop;

/// <summary>What a dialog shows when the user has to fill something in. See <see cref="MainWindow.ShowFormAsync"/>.</summary>
public abstract class DialogForm : Decorator
{
    /// <summary>What accepting the dialog now would act on. Null while something is missing.</summary>
    public abstract object? Choice { get; }
    public event Action? Changed;
    /// <summary>Where the keyboard starts.</summary>
    public abstract Control First { get; }
    protected void Update() => Changed?.Invoke();
}

/// <summary>A name for a new album or, for photos that go into one, an album that is there already.</summary>
internal sealed class AlbumForm : DialogForm
{
    private readonly Services _services;
    private readonly TextBox _name = new TextBox { PlaceholderText = "Name" }.Id("Album.Name");
    private readonly ListBox _albums = new ListBox { MaxHeight = 220, IsVisible = false }.Id("Album.List", "Your albums");
    private readonly ProgressBar _busy = new ProgressBar { IsIndeterminate = true }.Id("Album.Loading", "Loading your albums");
    private readonly TextBlock _message = Ui.Secondary().Id("Album.Message");
    private readonly Button _retry;

    public AlbumForm(Services services, bool choose)
    {
        _services = services;
        _retry = Ui.Button("Try again", "Album.Retry", () => { _name.Focus(); _ = LoadAsync(); }); // the button goes away
        AutomationProperties.SetLiveSetting(_message, AutomationLiveSetting.Polite);
        _albums.ItemTemplate = new FuncDataTemplate<Tile>((tile, _) => tile is null ? null : new Grid
        {
            ColumnDefinitions = new ColumnDefinitions("*,Auto"), ColumnSpacing = 12,
            Children = { new TextBlock { Text = tile.Title, TextTrimming = Avalonia.Media.TextTrimming.CharacterEllipsis }, Ui.Caption(tile.Caption).At(column: 1) },
        });
        _albums.ContainerPrepared += (_, e) =>
        {
            if (_albums.Items[e.Index] is not Tile tile) return;
            AutomationProperties.SetName(e.Container, $"{tile.Title}, {tile.Caption}");
            ((ListBoxItem)e.Container).Padding = new Thickness(10, 6);
        };
        // Either an album or a name, so that it is always clear where the photos go.
        _albums.SelectionChanged += (_, _) => { if (_albums.SelectedItem is not null) _name.Text = ""; Update(); };
        _name.TextChanged += (_, _) => { if (NewName is not null) _albums.SelectedItem = null; Update(); };
        var name = Ui.Field(choose ? "New album" : "Name", _name);
        Child = choose ? Ui.Column(12, name, Ui.Column(4, new TextBlock { Text = "Or one of your albums" }, _busy, _message, _retry, _albums)) : name;
        if (choose) _ = LoadAsync();
    }

    public Tile? Album => _albums.SelectedItem as Tile;
    public string? NewName => Collections.AlbumName(_name.Text);
    public override object? Choice => (object?)Album ?? NewName;
    public override Control First => _name;

    private async Task LoadAsync()
    {
        (_busy.IsVisible, _message.IsVisible, _retry.IsVisible) = (true, false, false);
        try
        {
            var albums = await _services.Collections.AlbumsAsync();
            _albums.ItemsSource = albums;
            _albums.IsVisible = albums.Count > 0;
            _message.Text = albums.Count > 0 ? "" : "You have no album yet that photos can be added to. Type a name to make one.";
        }
        catch (Exception e)
        {
            _message.Text = e.UserMessage("Could not load your albums.");
            _retry.IsVisible = true;
        }
        _busy.IsVisible = false;
        _message.IsVisible = _message.Text.Length > 0;
    }
}
