using Avalonia;
using Avalonia.Controls;
using Avalonia.Controls.Primitives;
using Avalonia.Input;
using Avalonia.Interactivity;
using Avalonia.Layout;
using Avalonia.Media;
using Avalonia.Platform.Storage;
using MySynologyPhotos.Library;

namespace MySynologyPhotos.Desktop;

/// <summary>
/// One photo or video. Shows the thumbnail at once, then a larger preview, then
/// the original. Every load checks that its photo is still the one on screen.
/// </summary>
public sealed class ViewerPage : UserControl
{
    /// <summary>More than a screen shows, also enlarged. Graphics cards refuse larger pictures.</summary>
    private const int MaxSide = 8192;

    private readonly Services _services;
    private readonly PhotoSource _source;
    private readonly PhotoActions _actions;
    private readonly Action<int> _close;
    private readonly int _generation;
    private int _index, _version;
    private Asset _asset;
    private bool _stopped, _editLoading;

    private readonly Panel _layers = new();
    private readonly Grid _under;
    private readonly TextBlock _nameText = Ui.Strong().Id("Viewer.Name"), _dateText = Ui.Caption();
    private readonly PhotoView _picture = new PhotoView().Id("Viewer.Picture", "Photo");
    private readonly VideoPlayer _player = new();
    private readonly Slider _zoom = new Slider { Width = 140, Minimum = 1, Maximum = PhotoView.Largest, SmallChange = .1, LargeChange = 1, VerticalAlignment = VerticalAlignment.Center }.Id("Viewer.Zoom", "Zoom").Tip("Zoom (Ctrl and the mouse wheel)");
    private readonly Button _editButton, _moreButton, _previousButton, _nextButton;
    private readonly ToggleButton _infoButton = new ToggleButton { Content = "Info" }.Id("Viewer.Info").Tip("Details (I)");
    private readonly Border _infoPanel;
    private readonly StackPanel _infoRows = Ui.Column(12);
    private readonly ProgressBar _busy = new() { IsIndeterminate = true, VerticalAlignment = VerticalAlignment.Bottom, IsVisible = false };
    private readonly NoticeBar _notice = new NoticeBar { VerticalAlignment = VerticalAlignment.Top, HorizontalAlignment = HorizontalAlignment.Center, MaxWidth = 600 }.Id("Viewer.Notice");

    /// <summary>The open editor. The viewer below it takes no input.</summary>
    internal EditorPage? Editor { get; private set; }

    /// <summary>False while a delete is under way: what is on screen must stay what the question is about.</summary>
    private bool IsFree => !_stopped && Editor is null && !_actions.IsBusy;

    /// <summary>For something the user asks for. When a change that is still running is in the way, that is said.</summary>
    private bool CanStart()
    {
        if (!_stopped && Editor is null && _actions.IsBusy) _actions.TellBusy();
        return IsFree;
    }

    private Space Space => _source.Query.Home;

    public ViewerPage(Services services, PhotoSource source, PhotoActions actions, int index, Action<int> close)
    {
        (_services, _source, _actions, _index, _close) = (services, source, actions, index, close);
        (_generation, _asset) = (source.Generation, source[index]!);
        (Focusable, FocusAdorner) = (true, null);
        this.Id("Viewer", "Photo viewer");

        _nameText.TextTrimming = _dateText.TextTrimming = TextTrimming.CharacterEllipsis;
        _editButton = Ui.Button("Edit", "Viewer.Edit", Edit);
        _moreButton = Ui.IconButton("more", "More for this photo", "Viewer.More", () => Ui.ShowMenu(_moreButton!, false, CollectionItems()));
        _moreButton.IsVisible = CollectionItems().Any();
        _infoButton.IsCheckedChanged += (_, _) => _infoPanel!.IsVisible = _infoButton.IsChecked == true;
        var names = Ui.Column(0, _nameText, _dateText);
        names.VerticalAlignment = VerticalAlignment.Center;
        var bar = new Grid
        {
            Margin = new Thickness(12, 8), ColumnSpacing = 12, ColumnDefinitions = new ColumnDefinitions("Auto,*,Auto"),
            Children =
            {
                Ui.IconButton("back", "Close", "Viewer.Close", Close).Tip("Close (Esc)"), names.At(column: 1),
                Ui.Row(8, _zoom, _editButton, Ui.Button("Save a copy", "Viewer.SaveCopy", SaveCopy), Ui.Button("Open in default app", "Viewer.Open", OpenExternal),
                    Ui.Button("Delete", "Viewer.Delete", Delete).Tip("Delete (Del)"), _infoButton, _moreButton).At(column: 2),
            },
        };
        Grid.SetColumnSpan(bar, 2);
        _previousButton = Ui.IconButton("back", "Previous", "Viewer.Previous", () => Go(-1));
        _nextButton = Ui.IconButton("next", "Next", "Viewer.Next", () => Go(1));
        (_previousButton.HorizontalAlignment, _nextButton.HorizontalAlignment) = (HorizontalAlignment.Left, HorizontalAlignment.Right);
        foreach (var b in new[] { _previousButton, _nextButton })
        {
            (b.Margin, b.VerticalAlignment) = (new Thickness(16), VerticalAlignment.Center);
            b.Paint(BackgroundProperty, Ui.Card);
        }
        _infoPanel = new Border { Width = 300, IsVisible = false, BorderThickness = new Thickness(1, 0, 0, 0), Child = new ScrollViewer { Content = _infoRows, Padding = new Thickness(20, 8) } }.Paint(BorderBrushProperty, Ui.Line);
        _under = new Grid
        {
            RowDefinitions = new RowDefinitions("Auto,*"), ColumnDefinitions = new ColumnDefinitions("*,Auto"),
            Children = { bar, _picture.At(1), _player.At(1), _previousButton.At(1), _nextButton.At(1), _busy.At(1), _notice.At(1), _infoPanel.At(1, 1) },
        }.Paint(Panel.BackgroundProperty, Ui.Page);
        _layers.Children.Add(_under);
        Content = _layers;

        _picture.ZoomChanged += () => _zoom.Value = _picture.Zoom;
        _zoom.ValueChanged += (_, e) => { if (Math.Abs(e.NewValue - _picture.Zoom) > .001) _picture.Zoom = e.NewValue; };
        _player.Failed += format =>
        {
            (_picture.IsVisible, _player.IsVisible) = (true, false); // the small picture of it is better than nothing
            if (!_picture.HasPicture) _ = ShowSmallAsync();
            Tell(format is null ? "This video could not be played here. Try \"Open in default app\". If VLC is not installed, install the package vlc."
                : $"This video cannot be played here, because your system has no decoder for its format: {format}. Install one, or try \"Open in default app\".", Severity.Warning);
        };
        // After a click on the picture the keys go on working. The buttons and sliders keep what they need.
        _picture.PointerPressed += (_, _) => Focus();
        _player.PointerPressed += (_, _) => Focus();
        Loaded += (_, _) => { Focus(); _ = ShowAsync(); };
        KeyDown += OnKey;
        _under.ContextRequested += OnMenu;
        // From the keyboard it comes from what has the focus, which is mostly the page.
        ContextRequested += (sender, e) => { if (!e.TryGetPosition(this, out _)) OnMenu(sender, e); };
    }

    /// <summary>Stops playback and ignores what is still loading.</summary>
    public void Stop()
    {
        _version++;
        _stopped = true;
        _player.Stop();
        _picture.Show(null, false);
    }

    /// <summary>For one that the grid had not loaded yet.</summary>
    private async Task ShowSmallAsync()
    {
        var (version, asset) = (_version, _asset);
        var image = await _services.Thumbnails.LoadAsync(Space, asset.unitId, asset.cacheKey, default);
        if (version == _version) _picture.Show(image, false);
    }

    private async Task ShowAsync()
    {
        var (version, asset) = (++_version, _asset);
        var isVideo = asset.mediaKind == MediaKind.Video;
        _nameText.Text = asset.filename;
        _dateText.Text = AssetInfo.When(asset);
        _notice.IsVisible = false;
        _zoom.IsVisible = _editButton.IsVisible = !isVideo;
        _player.IsVisible = false;
        _player.Stop();
        _picture.Reset();
        _picture.IsVisible = true;
        _previousButton.IsEnabled = _index > 0;
        _nextButton.IsEnabled = _index < _source.Count - 1;
        ShowInfo();
        _busy.IsVisible = true;
        _picture.Show(_services.Thumbnails.Cached(Space, asset.unitId, asset.cacheKey), false);
        _ = _source.EnsureAsync(_index - 2, _index + 2);

        if (!isVideo)
        {
            try
            {
                var preview = await _services.Client.Remote(c => c.Thumbnail(Space, asset.unitId, asset.cacheKey, ThumbnailSize.Xl));
                var image = await ThumbnailService.DecodeAsync(preview.bytes);
                if (version != _version) { image.Dispose(); return; }
                _picture.Show(image, true);
            }
            catch (Exception) { } // the original follows
            if (version != _version) return;
        }
        // Keys held down fly past many photos. Do not download each one.
        await Task.Delay(250);
        if (version != _version) return;

        try
        {
            var path = await _services.Originals.GetAsync(Space, asset);
            if (version != _version) return;
            if (isVideo)
            {
                (_picture.IsVisible, _player.IsVisible) = (false, true);
                _player.Play(path);
                return;
            }
            try
            {
                var image = await Task.Run(() => Pictures.ShowFile(path, MaxSide));
                if (version != _version) { image.Dispose(); return; }
                _picture.Show(image, true);
            }
            catch (Exception)
            {
                if (version == _version) Tell("The original of this photo cannot be opened here, so you see the preview from your NAS. Try \"Open in default app\".", Severity.Info);
            }
        }
        catch (Exception e)
        {
            if (version == _version) Tell(e.UserMessage("Could not load the original."), Severity.Warning, retry: true);
        }
        finally { if (version == _version) _busy.IsVisible = false; }
    }

    private void Tell(string message, Severity severity, bool retry = false)
    {
        _notice.Show(message, severity, retry ? "Try again" : null, () => { if (IsFree) _ = ShowAsync(); });
        _busy.IsVisible = false;
    }

    private async void Go(int step)
    {
        var to = _index + step;
        if (to < 0 || to >= _source.Count || !CanStart()) return;
        if (_generation != _source.Generation) { _close(-1); return; } // places mean other photos now
        if (await _source.LoadAtAsync(to, () => IsFree) is not { } asset) return;
        (_index, _asset) = (to, asset);
        await ShowAsync();
        FocusIfLost(); // at the first and the last photo
    }

    /// <summary>A button that is turned off loses the keyboard.</summary>
    private void FocusIfLost()
    {
        if (!_stopped && Editor is null && TopLevel.GetTopLevel(this)?.FocusManager?.GetFocusedElement() is null) Focus();
    }

    private void ShowInfo()
    {
        _infoRows.Children.Clear();
        foreach (var (label, value) in AssetInfo.Rows(_asset))
            _infoRows.Children.Add(Ui.Column(0, Ui.Caption(label), new SelectableTextBlock { Text = value, TextWrapping = TextWrapping.Wrap }));
    }

    private void Close() { if (CanStart()) _close(_index); }

    private void ToggleInfo() => _infoButton.IsChecked = _infoButton.IsChecked != true;

    private void OnKey(object? sender, KeyEventArgs e)
    {
        e.Handled = IsFree || e.Key != Key.Tab; // Tab has to move on in the open editor
        if (!IsFree && e.Key is not (Key.Left or Key.Right or Key.Escape or Key.Space or Key.Delete)) return;
        switch (e.Key)
        {
            case Key.Left: Go(-1); break;
            case Key.Right: Go(1); break;
            case Key.Space when Ui.IsHeld: break; // still held from opening the photo
            case Key.Space when _player.IsVisible && IsFree: _player.PlayOrPause(); break;
            case Key.Escape or Key.Space: Close(); break;
            case var _ when e.IsPlus(): if (_zoom.IsVisible) _picture.Zoom *= 1.25; break;
            case var _ when e.IsMinus(): if (_zoom.IsVisible) _picture.Zoom /= 1.25; break;
            case Key.Delete: Delete(); break;
            case Key.I: ToggleInfo(); break;
            default: e.Handled = false; break;
        }
    }

    private void OnMenu(object? sender, ContextRequestedEventArgs e)
    {
        if (!CanStart()) return;
        e.Handled = true;
        var atPointer = e.TryGetPosition(_under, out _);
        Ui.ShowMenu(atPointer ? _under : _nameText, atPointer,
        [
            ("Back", Close), (_infoButton.IsChecked == true ? "Hide info" : "Show info", ToggleInfo),
            ("Save a copy", SaveCopy), ("Open in default app", OpenExternal), .. CollectionItems(), ("", null), ("Delete", Delete),
        ]);
    }

    /// <summary>For personal photos only. Nothing here takes the photo out of the list that the viewer goes through.</summary>
    private IEnumerable<(string, Action?)> CollectionItems()
    {
        if (Space != Space.Personal) yield break;
        if (!_source.Query.IsFavorites) yield return ("Add to Favorites", () => Change(photo => _actions.SetFavoriteAsync(photo, true)));
        yield return ("Add to album...", () => { _player.Pause(); Change(_actions.AddToAlbumAsync); });
    }

    private async void Change(Func<Func<CancellationToken, Task<IReadOnlyList<Asset>?>>, Task> change)
    {
        if (!CanStart()) return;
        var photo = ThisOne();
        Focus(); // from the button or the menu: the keys go on with the photos, also after a dialog
        await change(photo);
    }

    /// <summary>The photo on screen now, whatever the viewer shows when it is asked for.</summary>
    private Func<CancellationToken, Task<IReadOnlyList<Asset>?>> ThisOne() { Asset[] photo = [_asset]; return _ => Task.FromResult<IReadOnlyList<Asset>?>(photo); }

    private async void SaveCopy() => await _actions.SaveCopiesAsync(Space, ThisOne());

    private async void Delete()
    {
        if (!CanStart()) return;
        _player.Pause();
        // The photo on screen, not whatever is at its place in the list.
        var deleted = await _actions.DeleteAsync(Space, ThisOne());
        if (_stopped) return;
        if (deleted) _close(-1);
        else Focus();
    }

    private async void OpenExternal()
    {
        try
        {
            var copy = await _services.Originals.CopyToOpenAsync(Space, _asset);
            if (TopLevel.GetTopLevel(this) is { } window && !await PrivateFiles.Outside(() => window.Launcher.LaunchFileInfoAsync(new FileInfo(copy))))
                Tell("This desktop has no app for this file.", Severity.Warning);
        }
        catch (Exception error) { Tell(error.UserMessage("Could not open the file."), Severity.Warning); }
    }

    private async void Edit()
    {
        if (_editLoading || !CanStart()) return;
        var asset = _asset;
        _editLoading = _busy.IsVisible = true;
        _editButton.IsEnabled = false;
        EditorPage editor;
        try
        {
            var path = await _services.Originals.GetAsync(Space, asset);
            if (!IsFree || asset != _asset) return;
            editor = new EditorPage(_services, asset, path, () => _actions.AskAsync("Discard Edit", EditorPage.DiscardQuestion, "Discard"));
            await editor.PrepareAsync();
        }
        catch (Exception error)
        {
            if (!_stopped && asset == _asset) Tell(error is CoreException ? error.UserMessage() : "The original of this photo cannot be opened here, so it cannot be edited.", Severity.Warning);
            return;
        }
        finally
        {
            _editLoading = false;
            if (!_stopped) _editButton.IsEnabled = true;
            FocusIfLost(); // the button was off
        }
        if (!IsFree || asset != _asset) return;
        _busy.IsVisible = false;
        editor.Closed += async saved =>
        {
            if (_stopped) return;
            Editor = null;
            _layers.Children.Remove(editor);
            _under.IsEnabled = true;
            Focus();
            if (saved) await _actions.CopySavedAsync();
        };
        Editor = editor;
        _under.IsEnabled = false;
        _layers.Children.Add(editor);
    }
}
