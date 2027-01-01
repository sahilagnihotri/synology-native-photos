using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Input;
using Microsoft.UI.Xaml.Media;
using Microsoft.UI.Xaml.Media.Imaging;
using MySynologyPhotos.Library;
using Windows.Media.Core;
using Windows.Storage;
using Windows.System;

namespace MySynologyPhotos.Desktop;

/// <summary>
/// One photo or video. Shows the thumbnail at once, then a larger preview, then
/// the original. Every load checks that its photo is still the one on screen.
/// </summary>
public sealed partial class ViewerPage : UserControl
{
    private readonly Services _services;
    private readonly PhotoSource _source;
    private readonly PhotoActions _actions;
    private readonly Action<int> _close;
    private readonly int _generation;
    private int _index, _version;
    private Asset _asset;
    private bool _stopped, _editLoading;
    /// <summary>Where a drag of the enlarged photo began: the mouse, and how far it was scrolled.</summary>
    private (Windows.Foundation.Point Mouse, double Left, double Top)? _pan;

    /// <summary>The open editor. The viewer below it takes no input.</summary>
    internal EditorPage? Editor { get; private set; }

    /// <summary>False while a delete is under way: what is on screen must stay what the question is about.</summary>
    private bool IsFree => !_stopped && Editor is null && !_actions.IsBusy;
    /// <summary>For what the user asked for: says so when it has to wait.</summary>
    private bool IsFreeOrTell => IsFree || (!_stopped && Editor is null && !_actions.TellIfBusy());

    private Space Space => _source.Query.Home;

    public ViewerPage(Services services, PhotoSource source, PhotoActions actions, int index, Action<int> close)
    {
        (_services, _source, _actions, _index, _close) = (services, source, actions, index, close);
        (_generation, _asset) = (source.Generation, source[index]!);
        InitializeComponent();
        MoreButton.Visibility = CanCollect ? Visibility.Visible : Visibility.Collapsed;
        Player.SetMediaPlayer(new Windows.Media.Playback.MediaPlayer { AutoPlay = true });
        Player.MediaPlayer.MediaFailed += (_, e) => DispatcherQueue.TryEnqueue(() =>
            Tell("Windows could not play this video. Try \"Open in default app\".", InfoBarSeverity.Warning));
        Scroller.SizeChanged += (_, _) => FitPicture();
        Loaded += (_, _) => { Focus(FocusState.Programmatic); _ = ShowAsync(); };
        KeyDown += OnKey;
        Under.ContextRequested += OnMenu;
    }

    /// <summary>Stops playback and ignores what is still loading.</summary>
    public void Stop()
    {
        _version++;
        _stopped = true;
        var player = Player.MediaPlayer;
        if (player is null) return;
        player.Pause();
        (player.Source as MediaSource)?.Dispose();
        player.Source = null;
        Player.SetMediaPlayer(null);
        player.Dispose();
    }

    private async Task ShowAsync()
    {
        var (version, asset) = (++_version, _asset);
        var isVideo = asset.mediaKind == MediaKind.Video;
        NameText.Text = asset.filename;
        DateText.Text = AssetInfo.When(asset);
        Notice.IsOpen = false;
        Zoom.Visibility = isVideo ? Visibility.Collapsed : Visibility.Visible;
        EditButton.Visibility = isVideo ? Visibility.Collapsed : Visibility.Visible;
        Player.Visibility = Visibility.Collapsed;
        (Player.MediaPlayer.Source as MediaSource)?.Dispose();
        Player.MediaPlayer.Source = null;
        Scroller.ChangeView(0, 0, 1, true);
        PreviousButton.IsEnabled = _index > 0;
        NextButton.IsEnabled = _index < _source.Count - 1;
        ShowInfo();
        Busy.IsActive = true;
        Picture.Source = _services.Thumbnails.Cached(Space, asset.unitId, asset.cacheKey);
        FitPicture();
        _ = _source.EnsureAsync(_index - 2, _index + 2);

        if (!isVideo)
        {
            try
            {
                var preview = await _services.Client.Remote(c => c.Thumbnail(Space, asset.unitId, asset.cacheKey, ThumbnailSize.Xl));
                var image = await ThumbnailService.DecodeAsync(preview.bytes);
                if (version != _version) return;
                Picture.Source = image;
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
                var file = await StorageFile.GetFileFromPathAsync(path);
                if (version != _version) return;
                Player.MediaPlayer.Source = MediaSource.CreateFromStorageFile(file);
                Player.Visibility = Visibility.Visible;
            }
            else
            {
                BitmapImage image;
                try { image = await ThumbnailService.DecodeAsync(await File.ReadAllBytesAsync(path)); }
                catch (Exception)
                {
                    if (version == _version)
                        Tell("Windows cannot open the original of this photo, so you see the preview from your NAS. "
                            + "For HEIC photos install \"HEIF Image Extensions\" and \"HEVC Video Extensions\" from the Microsoft Store.", InfoBarSeverity.Informational);
                    return;
                }
                if (version != _version) return;
                Picture.Source = image;
            }
        }
        catch (Exception e)
        {
            if (version == _version) Tell(e.UserMessage("Could not load the original."), InfoBarSeverity.Warning, retry: true);
        }
        finally { if (version == _version) Busy.IsActive = false; }
    }

    private void FitPicture() => (Stage.Width, Stage.Height) = (Math.Max(0, Scroller.ActualWidth), Math.Max(0, Scroller.ActualHeight));

    private void Tell(string message, InfoBarSeverity severity, bool retry = false)
    {
        RetryButton.Visibility = retry ? Visibility.Visible : Visibility.Collapsed;
        (Notice.Message, Notice.Severity, Notice.IsOpen) = (message, severity, true);
        Busy.IsActive = false;
    }

    private async void Go(int step)
    {
        var to = _index + step;
        if (to < 0 || to >= _source.Count || !IsFreeOrTell) return;
        if (_generation != _source.Generation) { _close(-1); return; } // places mean other photos now
        if (await _source.LoadAtAsync(to, () => IsFree) is not { } asset) return;
        (_index, _asset) = (to, asset);
        await ShowAsync();
    }

    private void ShowInfo()
    {
        InfoRows.Children.Clear();
        foreach (var (label, value) in AssetInfo.Rows(_asset))
        {
            InfoRows.Children.Add(new StackPanel
            {
                Children =
                {
                    new TextBlock { Text = label, Style = (Style)Application.Current.Resources["SecondaryCaptionStyle"] },
                    new TextBlock { Text = value, TextWrapping = TextWrapping.Wrap, IsTextSelectionEnabled = true },
                },
            });
        }
    }

    private void Close() { if (IsFreeOrTell) _close(_index); }

    private void OnKey(object sender, KeyRoutedEventArgs e)
    {
        e.Handled = IsFree || e.Key != VirtualKey.Tab; // Tab has to move on in the open editor
        if (!IsFree)
        {
            if (e.Key is VirtualKey.Left or VirtualKey.Right or VirtualKey.Escape or VirtualKey.Space or VirtualKey.Delete) _ = IsFreeOrTell;
            return;
        }
        switch (e.Key)
        {
            case VirtualKey.Left: Go(-1); break;
            case VirtualKey.Right: Go(1); break;
            case VirtualKey.Space when e.KeyStatus.WasKeyDown: break; // still held from opening the photo
            case VirtualKey.Space when Player.Visibility == Visibility.Visible: PlayOrPause(); break;
            case VirtualKey.Escape or VirtualKey.Space: Close(); break;
            case VirtualKey.Add or (VirtualKey)187: ZoomTo(Scroller.ZoomFactor * 1.25); break; // 187 and 189: the + and - keys above the letters
            case VirtualKey.Subtract or (VirtualKey)189: ZoomTo(Scroller.ZoomFactor / 1.25); break;
            case VirtualKey.Delete: Delete(); break;
            case VirtualKey.I: InfoButton.IsChecked = InfoButton.IsChecked != true; OnInfo(this, e); break;
            default: e.Handled = false; break;
        }
    }

    private void PlayOrPause()
    {
        var player = Player.MediaPlayer;
        if (player.PlaybackSession.PlaybackState == Windows.Media.Playback.MediaPlaybackState.Playing) player.Pause(); else player.Play();
    }

    private void OnDoubleTapped(object sender, DoubleTappedRoutedEventArgs e)
    {
        if (Scroller.ZoomFactor > 1.01) { Scroller.ChangeView(0, 0, 1); return; }
        var p = e.GetPosition(Stage);
        Scroller.ChangeView(p.X * 3 - Scroller.ViewportWidth / 2, p.Y * 3 - Scroller.ViewportHeight / 2, 3);
    }

    /// <summary>Zooms around the middle of the window.</summary>
    private void ZoomTo(double factor)
    {
        if (Zoom.Visibility == Visibility.Collapsed) return;
        var (old, next) = (Scroller.ZoomFactor, Math.Clamp(factor, 1, 8));
        double Offset(double offset, double size) => (offset + size / 2) / old * next - size / 2;
        Scroller.ChangeView(Offset(Scroller.HorizontalOffset, Scroller.ViewportWidth), Offset(Scroller.VerticalOffset, Scroller.ViewportHeight), (float)next, true);
    }

    private void OnZoom(object sender, Microsoft.UI.Xaml.Controls.Primitives.RangeBaseValueChangedEventArgs e)
    {
        if (Scroller is not null && Math.Abs(e.NewValue - Scroller.ZoomFactor) > .06) ZoomTo(e.NewValue); // else the slider only follows the picture
    }

    private void OnViewChanged(object? sender, ScrollViewerViewChangedEventArgs e) => Zoom.Value = Scroller.ZoomFactor;

    // A mouse drags the enlarged photo. Touch does that by itself.

    private void OnPanStart(object sender, PointerRoutedEventArgs e)
    {
        var point = e.GetCurrentPoint(Scroller);
        if (e.Pointer.PointerDeviceType != Microsoft.UI.Input.PointerDeviceType.Mouse || !point.Properties.IsLeftButtonPressed || Scroller.ZoomFactor <= 1.01) return;
        if (Stage.CapturePointer(e.Pointer)) _pan = (point.Position, Scroller.HorizontalOffset, Scroller.VerticalOffset);
    }

    private void OnPan(object sender, PointerRoutedEventArgs e)
    {
        if (_pan is not { } from) return;
        var to = e.GetCurrentPoint(Scroller).Position;
        // From the start, because the view moves later than this and a step in between would get lost.
        Scroller.ChangeView(from.Left + from.Mouse.X - to.X, from.Top + from.Mouse.Y - to.Y, null, true);
    }

    private void OnPanEnd(object sender, PointerRoutedEventArgs e)
    {
        if (_pan is null) return;
        _pan = null;
        Stage.ReleasePointerCapture(e.Pointer);
    }

    private void OnMenu(UIElement sender, ContextRequestedEventArgs e)
    {
        if (!IsFree) return;
        e.Handled = true;
        var menu = new MenuFlyout();
        void Add(string text, Action run) { var item = new MenuFlyoutItem { Text = text }; item.Click += (_, _) => run(); menu.Items.Add(item); }
        Add("Back", Close);
        Add(InfoButton.IsChecked == true ? "Hide info" : "Show info", () => { InfoButton.IsChecked = InfoButton.IsChecked != true; OnInfo(this, e: new RoutedEventArgs()); });
        Add("Save a copy", () => OnSaveCopy(this, new RoutedEventArgs()));
        Add("Open in default app", () => OnOpenExternal(this, new RoutedEventArgs()));
        AddCollectionItems(menu);
        menu.Items.Add(new MenuFlyoutSeparator());
        Add("Delete", Delete);
        if (e.TryGetPosition(Under, out var point)) menu.ShowAt(Under, new Microsoft.UI.Xaml.Controls.Primitives.FlyoutShowOptions { Position = point });
        else menu.ShowAt(NameText);
    }

    private void OnRetry(object sender, RoutedEventArgs e) { if (IsFree) _ = ShowAsync(); }
    private void OnInfo(object sender, RoutedEventArgs e) => InfoPanel.Visibility = InfoButton.IsChecked == true ? Visibility.Visible : Visibility.Collapsed;
    private void OnClose(object sender, RoutedEventArgs e) => Close();
    private void OnPrevious(object sender, RoutedEventArgs e) => Go(-1);
    private void OnNext(object sender, RoutedEventArgs e) => Go(1);
    private void OnDelete(object sender, RoutedEventArgs e) => Delete();
    /// <summary>The photo on screen now, whatever the viewer shows when it is asked for.</summary>
    private Func<CancellationToken, Task<IReadOnlyList<Asset>?>> ThisOne() { Asset[] photo = [_asset]; return _ => Task.FromResult<IReadOnlyList<Asset>?>(photo); }
    private async void OnSaveCopy(object sender, RoutedEventArgs e) => await _actions.SaveCopiesAsync(Space, ThisOne());

    private async void Delete()
    {
        if (!IsFreeOrTell) return;
        Player.MediaPlayer?.Pause();
        // The photo on screen, not whatever is at its place in the list.
        var deleted = await _actions.DeleteAsync(Space, ThisOne());
        if (_stopped) return;
        if (deleted) _close(-1);
        else Focus(FocusState.Programmatic);
    }

    // Albums and favorites. Nothing here takes the photo out of the list that the viewer goes through.

    private bool CanCollect => Space == Space.Personal;

    private void OnMore(object? sender, object e)
    {
        MoreMenu.Items.Clear();
        AddCollectionItems(MoreMenu);
    }

    private void AddCollectionItems(MenuFlyout menu)
    {
        if (!CanCollect) return;
        void Add(string text, string id, Func<Func<CancellationToken, Task<IReadOnlyList<Asset>?>>, Task> run)
        {
            var item = new MenuFlyoutItem { Text = text };
            AutomationProperties.SetAutomationId(item, id);
            item.Click += async (_, _) =>
            {
                if (!IsFreeOrTell) return;
                Asset[] photo = [_asset];
                await run(_ => Task.FromResult<IReadOnlyList<Asset>?>(photo));
                if (!_stopped) Focus(FocusState.Programmatic);
            };
            menu.Items.Add(item);
        }
        if (!_source.Query.IsFavorites) Add("Add to Favorites", "Viewer.Favorite", photo => _actions.SetFavoriteAsync(photo, favorite: true));
        Add("Add to album...", "Viewer.AddToAlbum", _actions.AddToAlbumAsync);
    }

    private async void OnOpenExternal(object sender, RoutedEventArgs e)
    {
        try
        {
            var copy = await _services.Originals.CopyToOpenAsync(Space, _asset);
            if (!await Launcher.LaunchFileAsync(await StorageFile.GetFileFromPathAsync(copy)))
                Tell("Windows has no app for this file.", InfoBarSeverity.Warning);
        }
        catch (Exception error) { Tell(error.UserMessage("Could not open the file."), InfoBarSeverity.Warning); }
    }

    private async void OnEdit(object sender, RoutedEventArgs e)
    {
        if (_editLoading || !IsFreeOrTell) return;
        var asset = _asset;
        _editLoading = Busy.IsActive = true;
        EditButton.IsEnabled = false;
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
            if (!_stopped && asset == _asset) Tell(error is CoreException ? error.UserMessage() : "Windows cannot open the original of this photo, so it cannot be edited here.", InfoBarSeverity.Warning);
            return;
        }
        finally
        {
            _editLoading = false;
            if (!_stopped) EditButton.IsEnabled = true;
        }
        if (!IsFree || asset != _asset) return;
        Busy.IsActive = false;
        editor.Closed += async saved =>
        {
            if (_stopped) return;
            Editor = null;
            Layers.Children.Remove(editor);
            Under.IsEnabled = true;
            Focus(FocusState.Programmatic);
            if (saved) await _actions.CopySavedAsync();
        };
        Editor = editor;
        Under.IsEnabled = false;
        Layers.Children.Add(editor);
    }
}
