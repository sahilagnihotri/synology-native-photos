using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.Windows.Storage.Pickers;
using MySynologyPhotos.Library;
using MySynologyPhotos.Trash;
using Windows.ApplicationModel.DataTransfer;
using Windows.Storage;

namespace MySynologyPhotos.Desktop;

/// <summary>What the user can do with photos, from the grid and from the viewer.</summary>
public sealed class PhotoActions(MainWindow window, Services services)
{
    /// <summary>Photos were deleted, with their space and ids. Empty when it is not known which ones.</summary>
    public event Action<Space, IReadOnlySet<long>>? LibraryChanged;
    /// <summary>The last delete was undone, or a part of it. With the photos that are known to be back.</summary>
    public event Action<IReadOnlySet<long>>? Undone;
    /// <summary>An album was made, filled, emptied or deleted, or a part of that was done. With its id, or null when it is not known, and the photos that left it: none, or null when some may have and it is not known which.</summary>
    public event Action<long?, IReadOnlySet<long>?>? AlbumsChanged;
    /// <summary>With the photos that left Favorites: none, or null when some may have and it is not known which.</summary>
    public event Action<IReadOnlySet<long>?>? FavoritesChanged;
    /// <summary>A delete, its undo or a change to an album or to Favorites ended, whatever came of it.</summary>
    public event Action? Finished;

    private readonly OneAtATime _turns = new(() => services.Delete.Account);
    /// <summary>A delete, its undo or a change to an album or to Favorites is being prepared, asked about or carried out. Nothing else may start or close meanwhile.</summary>
    public bool IsBusy => _turns.IsBusy;

    /// <summary>Asks, then moves to the recycle bin. True when the photos are gone.</summary>
    public async Task<bool> DeleteAsync(Space space, Func<CancellationToken, Task<IReadOnlyList<Asset>?>> photos)
    {
        if (Start() is not { } turn) return false;
        var account = services.Delete.Account;
        DeleteResult result;
        try
        {
            switch (await BeforeAskingAsync(account, CheckAsync, "Preparing to delete..."))
            {
                case DeleteCheck.Refuse refuse:
                    await TellAsync(refuse.Title, refuse.Message);
                    return false;
                case DeleteCheck.Ask ask:
                    if (!await AskAsync(ask.Title, ask.Message, "Delete")) return false;
                    window.ShowWorking("Deleting...");
                    result = await services.Delete.ConfirmAsync(ask.Request);
                    if (account != services.Delete.Account) return false; // signed out meanwhile: nobody is there to tell
                    break;
                default: return false;
            }
        }
        finally { End(turn, account); }
        var (problem, gone) = result;
        window.ShowToast(problem ?? (gone.Count == 1 ? "1 item deleted" : $"{gone.Count:N0} items deleted"),
            problem is null ? InfoBarSeverity.Success : InfoBarSeverity.Error, CanUndo ? "Undo" : null, Undo);
        LibraryChanged?.Invoke(space, Ids(gone)); // also after a problem: a part may be gone
        if (result.IsUnclear) _ = services.SyncOf(space).SyncAsync();
        return problem is null;

        async Task<DeleteCheck?> CheckAsync(CancellationToken cancel)
        {
            if (await photos(cancel) is not { Count: > 0 } found || cancel.IsCancellationRequested || account != services.Delete.Account) return null;
            return await services.Delete.CheckAsync(space, found);
        }
    }

    /// <summary>The last delete can come back, also after its message is gone.</summary>
    public bool CanUndo => services.Delete.CanUndo && !IsBusy;
    public bool HasUndo => services.Delete.CanUndo;

    public async void Undo()
    {
        // Without a turn nothing was taken: the delete can still be undone later.
        if (!HasUndo || Start() is not { } turn) return;
        var account = services.Delete.Account;
        UndoResult result;
        try
        {
            window.ShowWorking("Restoring...");
            result = await services.Delete.UndoAsync();
        }
        finally { End(turn, account); }
        var (problem, restored) = result;
        if (account != services.Delete.Account) return;
        window.ShowToast(problem ?? "Restored. Your NAS needs a moment to show the photos again. Albums and favorite marks do not come back.",
            problem is null ? InfoBarSeverity.Success : InfoBarSeverity.Warning);
        Undone?.Invoke(restored);
        await services.Sync.SyncAsync();
    }

    private static readonly IReadOnlySet<long> None = new HashSet<long>();
    private static IReadOnlySet<long> Ids(IReadOnlyList<Asset> assets) => assets.Select(a => a.id).ToHashSet();

    // Albums and favorites. The photos are loaded in here, so that a sign out while they load is noticed too.

    public async Task SetFavoriteAsync(Func<CancellationToken, Task<IReadOnlyList<Asset>?>> photos, bool favorite)
    {
        var left = favorite ? None : null;
        if (await ChangeAsync(async account =>
            {
                window.ShowWorking(favorite ? "Adding to Favorites..." : "Removing from Favorites...");
                if (await photos(default) is not { Count: > 0 } assets) return null;
                var change = await services.Collections.SetFavoriteAsync(account, assets, favorite);
                if (!favorite && change is { Done: true }) left = Ids(assets);
                return change;
            })) FavoritesChanged?.Invoke(left);
    }

    public async Task RemoveFromAlbumAsync(Func<CancellationToken, Task<IReadOnlyList<Asset>?>> photos, long album)
    {
        IReadOnlySet<long>? left = null;
        if (await ChangeAsync(async account =>
            {
                window.ShowWorking("Removing from the album...");
                if (await photos(default) is not { Count: > 0 } assets) return null;
                var change = await services.Collections.RemoveAsync(account, album, assets);
                if (change is { Done: true }) left = Ids(assets);
                return change;
            })) AlbumsChanged?.Invoke(album, left);
    }

    /// <summary>Asks for an album, or for the name of a new one.</summary>
    public async Task AddToAlbumAsync(Func<CancellationToken, Task<IReadOnlyList<Asset>?>> photos)
    {
        long? changed = null;
        if (await ChangeAsync(async account =>
            {
                if (await BeforeAskingAsync(account, photos, "Loading the selected photos...") is not { Count: > 0 } assets) return null;
                var ask = new AlbumDialog(window, services.Collections, assets.Count);
                if (await window.ShowDialogAsync(ask.Dialog) != ContentDialogResult.Primary) return null;
                window.ShowWorking("Adding to the album...");
                changed = (ask.Album?.Collection as DiscoveryCollection.Album)?.id;
                if (ask.Album is { } album) return await services.Collections.AddAsync(account, album, assets);
                return ask.Name is { } name ? await services.Collections.CreateAsync(account, name, assets) : null;
            })) AlbumsChanged?.Invoke(changed, None);
    }

    /// <summary>Asks for a name and makes an empty album.</summary>
    public async Task NewAlbumAsync()
    {
        if (await ChangeAsync(async account =>
            {
                var ask = new AlbumDialog(window, services.Collections, 0);
                if (await window.ShowDialogAsync(ask.Dialog) != ContentDialogResult.Primary || ask.Name is not { } name) return null;
                window.ShowWorking("Creating the album...");
                return await services.Collections.CreateAsync(account, name, []);
            })) AlbumsChanged?.Invoke(null, None);
    }

    /// <summary>Always asks first.</summary>
    public async Task DeleteAlbumAsync(Tile album)
    {
        if (await ChangeAsync(async account =>
            {
                if (!await AskAsync("Delete Album", Collections.DeleteQuestion(album), "Delete")) return null;
                window.ShowWorking("Deleting the album...");
                return await services.Collections.DeleteAsync(account, album);
            })) AlbumsChanged?.Invoke((album.Collection as DiscoveryCollection.Album)?.id, null);
    }

    /// <summary>Carries out one change and tells how it went. True when something changed, or may have: a failed one can be done in part.</summary>
    private async Task<bool> ChangeAsync(Func<int, Task<Change?>> run)
    {
        if (Start() is not { } turn) return false;
        var account = services.Collections.Account; // before anything is asked or loaded
        try
        {
            if (await run(account) is not { } change) return false;
            window.ShowToast(change.Text, change.Done ? InfoBarSeverity.Success : InfoBarSeverity.Error);
            return true;
        }
        finally { End(turn, account); }
    }

    /// <summary>Null, and the user is told, when another change is still running.</summary>
    private IDisposable? Start()
    {
        TellIfBusy();
        return _turns.Start();
    }

    /// <summary>
    /// For what has to be known before the user can be asked. Says so only when it takes more than a moment,
    /// and can be cancelled: nothing was changed yet. Null then and after a sign out, and an answer that still comes is not used.
    /// </summary>
    private async Task<T?> BeforeAskingAsync<T>(int account, Func<CancellationToken, Task<T?>> load, string text) where T : class
    {
        var cancel = new CancellationTokenSource();
        var task = load(cancel.Token);
        if (await Task.WhenAny(task, Task.Delay(300)) != task && account == services.Delete.Account) window.ShowWorking(text, "Cancel", cancel.Cancel, owner: cancel);
        await Task.WhenAny(task, Task.Delay(Timeout.Infinite, cancel.Token));
        window.EndWorking(cancel);
        return cancel.IsCancellationRequested || account != services.Delete.Account ? null : await task;
    }

    private void End(IDisposable turn, int account)
    {
        turn.Dispose();
        if (account == services.Collections.Account) window.EndWorking(); // else it is the message of the next user
        Finished?.Invoke();
    }

    /// <summary>True when an action has to wait for another. Says so, but not while a dialog asks: that one is in plain sight.</summary>
    public bool TellIfBusy()
    {
        if (IsBusy && !window.IsAsking) window.ShowToast("Another change is still running. Try again when it is done.", InfoBarSeverity.Warning);
        return IsBusy;
    }

    public async Task SaveCopiesAsync(Space space, Func<CancellationToken, Task<IReadOnlyList<Asset>?>> photos)
    {
        var account = services.Delete.Account;
        try
        {
            if (await BeforeAskingAsync(account, photos, "Loading the selected photos...") is not { Count: > 0 } assets) return;
            string? folder = null, single = null;
            if (assets.Count == 1)
            {
                var name = OriginalsStore.CopyName(assets[0]);
                var picker = new FileSavePicker(window.AppWindow.Id)
                {
                    SuggestedFileName = Path.GetFileNameWithoutExtension(name), DefaultFileExtension = Path.GetExtension(name),
                };
                picker.FileTypeChoices.Add("Original", [Path.GetExtension(name)]);
                single = (await picker.PickSaveFileAsync())?.Path;
            }
            else folder = (await new FolderPicker(window.AppWindow.Id).PickSingleFolderAsync())?.Path;
            if (folder is null && single is null || account != services.Delete.Account) return;

            var replace = single is not null && File.Exists(single); // the picker asked about that
            for (var i = 0; i < assets.Count; i++)
            {
                window.ShowToast(assets.Count == 1 ? "Saving..." : $"Saving {i + 1} of {assets.Count}...");
                var source = await services.Originals.GetAsync(space, assets[i]);
                if (account != services.Delete.Account) return;
                if (single is not null) single = await Task.Run(() => SafeCopy.To(source, single, replace));
                else await Task.Run(() => SafeCopy.AsNew(source, folder!, OriginalsStore.CopyName(assets[i])));
                if (account != services.Delete.Account) return;
            }
            window.ShowToast(assets.Count == 1 ? $"Saved to {single}" : $"{assets.Count:N0} items saved to {folder}", InfoBarSeverity.Success);
        }
        catch (Exception) when (account != services.Delete.Account) { } // signed out: no message for the next user
        catch (Exception e) { window.ShowToast(e.UserMessage($"Could not save the file. {e.Message}"), InfoBarSeverity.Error); }
    }

    /// <summary>More would keep the other program waiting for a very long time.</summary>
    private const int DragLimit = 100;

    public bool CanDrag(int count)
    {
        if (count <= DragLimit) return true;
        window.ShowToast($"You can drag up to {DragLimit} items at a time. Use \"Save a copy\" for more.", InfoBarSeverity.Warning);
        return false;
    }

    /// <summary>The account whose originals are being loaded.</summary>
    private int? _fetching;

    /// <summary>
    /// Windows stops the other program, also Explorer, until it has the files of
    /// a drag. So only originals that are on this PC can be dragged, and the
    /// others are fetched first.
    /// </summary>
    private async void FetchForDrag(Space space, IReadOnlyList<Asset> assets)
    {
        var account = services.Delete.Account;
        if (_fetching == account) { window.ShowToast("Still loading the originals. Drag them when they are ready."); return; }
        _fetching = account;
        window.ShowToast(assets.Count == 1 ? "Loading the original. Drag it again when it is ready." : $"Loading {assets.Count} originals. Drag them again when they are ready.");
        try
        {
            for (var i = 0; i < assets.Count; i++)
            {
                if (i > 0) window.ShowProgress($"Loading original {i + 1} of {assets.Count}. Drag them again when they are ready.");
                await services.Originals.GetAsync(space, assets[i]);
                if (account != services.Delete.Account) return;
            }
            if (services.Originals.AreHere(space, assets)) window.ShowProgress(assets.Count == 1 ? "Ready to drag" : $"{assets.Count} originals are ready to drag", InfoBarSeverity.Success);
            else window.ShowToast("These originals need more space than Settings allows for downloads. Use \"Save a copy\" instead.", InfoBarSeverity.Warning);
        }
        catch (Exception e) { if (account == services.Delete.Account) window.ShowToast(e.UserMessage("Could not load the originals."), InfoBarSeverity.Error); }
        finally { if (_fetching == account) _fetching = null; }
    }

    /// <summary>Offers the originals to another program. False when they have to be loaded first.</summary>
    public bool Offer(DataPackage data, Space space, IReadOnlyList<Asset> assets)
    {
        if (!CanDrag(assets.Count)) return false;
        if (!services.Originals.AreHere(space, assets)) { FetchForDrag(space, assets); return false; }
        data.RequestedOperation = DataPackageOperation.Copy;
        var account = services.Delete.Account;
        Task<IStorageItem[]>? files = null; // some programs ask more than once
        data.SetDataProvider(StandardDataFormats.StorageItems, async request =>
        {
            var deferral = request.GetDeferral();
            try
            {
                // Asked for only at the drop. The ids mean other photos to the next account.
                if (account != services.Delete.Account) return;
                request.SetData(await (files ??= Files()));
            }
            catch (Exception) when (account != services.Delete.Account) { } // signed out: no message for the next user
            catch (Exception e)
            {
                files = null;
                window.DispatcherQueue.TryEnqueue(() => window.ShowToast(e.UserMessage("Could not hand over the originals."), InfoBarSeverity.Error));
            }
            finally { deferral.Complete(); }
        });
        return true;

        async Task<IStorageItem[]> Files()
        {
            var items = new List<IStorageItem>();
            foreach (var path in await services.Originals.CopyToDragAsync(space, assets)) items.Add(await StorageFile.GetFileFromPathAsync(path));
            return [.. items];
        }
    }

    /// <summary>The edited copy is on the NAS.</summary>
    public async Task CopySavedAsync()
    {
        window.ShowToast("Saved as a new photo in the Edited folder. The original is unchanged.", InfoBarSeverity.Success);
        await services.Sync.SyncAsync();
    }

    public async Task<bool> AskAsync(string title, string message, string action) =>
        await window.ShowDialogAsync(new ContentDialog
        {
            XamlRoot = window.XamlRoot, Title = title, Content = new TextBlock { Text = message, TextWrapping = TextWrapping.Wrap },
            PrimaryButtonText = action, CloseButtonText = "Cancel", DefaultButton = ContentDialogButton.Close,
            RequestedTheme = ((FrameworkElement)window.Content).ActualTheme,
        }) == ContentDialogResult.Primary;

    private async Task TellAsync(string title, string message)
    {
        var shown = await window.ShowDialogAsync(new ContentDialog
        {
            XamlRoot = window.XamlRoot, Title = title, Content = new TextBlock { Text = message, TextWrapping = TextWrapping.Wrap },
            CloseButtonText = "OK", RequestedTheme = ((FrameworkElement)window.Content).ActualTheme,
        });
        if (shown is null) window.ShowToast(message, InfoBarSeverity.Warning);
    }

    public void Tell(string message, InfoBarSeverity severity) => window.ShowToast(message, severity);
}
