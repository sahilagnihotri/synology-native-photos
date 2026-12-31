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
    /// <summary>A delete or a change of an album or a favorite is being prepared, asked about or carried out. Nothing else may start or close meanwhile.</summary>
    public bool IsBusy { get; private set; }

    /// <summary>Asks, then moves to the recycle bin. True when the photos are gone.</summary>
    public async Task<bool> DeleteAsync(Space space, IReadOnlyList<Asset> assets)
    {
        if (IsBusy) return false;
        IsBusy = true;
        var account = services.Delete.Account;
        try
        {
            switch (await services.Delete.CheckAsync(space, assets))
            {
                case DeleteCheck.Refuse refuse:
                    await TellAsync(refuse.Title, refuse.Message);
                    return false;
                case DeleteCheck.Ask ask:
                    if (!await AskAsync(ask.Title, ask.Message, "Delete")) return false;
                    var error = await services.Delete.ConfirmAsync(ask.Request);
                    if (account != services.Delete.Account) return false; // signed out meanwhile: nobody is there to tell
                    if (error is not null)
                    {
                        window.ShowToast(error, InfoBarSeverity.Error);
                        LibraryChanged?.Invoke(space, new HashSet<long>()); // a part may be gone
                        return false;
                    }
                    break;
                default: return false;
            }
        }
        finally { IsBusy = false; }
        window.ShowToast(assets.Count == 1 ? "1 item deleted" : $"{assets.Count:N0} items deleted", InfoBarSeverity.Success,
            CanUndo ? "Undo" : null, Undo);
        LibraryChanged?.Invoke(space, assets.Select(a => a.id).ToHashSet());
        return true;
    }

    /// <summary>The last delete can come back, also after its message is gone.</summary>
    public bool CanUndo => services.Delete.CanUndo && !IsBusy;

    public async void Undo()
    {
        if (!CanUndo) return;
        var account = services.Delete.Account;
        window.ShowToast("Restoring...");
        var (problem, restored) = await services.Delete.UndoAsync();
        if (account != services.Delete.Account) return;
        window.ShowToast(problem ?? "Restored. Your NAS needs a moment to show the photos again. Albums and favorite marks do not come back.",
            problem is null ? InfoBarSeverity.Success : InfoBarSeverity.Warning);
        Undone?.Invoke(restored);
        await services.Sync.SyncAsync();
    }

    // Albums and favorites. The account is the one from before anything was asked or loaded. True when a
    // list may have changed, also after a failure: a part may be done. False after Cancel and a sign out.

    public Task<bool> SetFavoriteAsync(int account, IReadOnlyList<Asset> assets, bool favorite) =>
        ChangeAsync(() => services.Collections.SetFavoriteAsync(account, assets, favorite));

    public Task<bool> AddToAlbumAsync(int account, IReadOnlyList<Asset> assets) => ChangeAsync(async () =>
    {
        var ask = new AlbumDialog(window, services.Collections, assets.Count);
        if (await window.ShowDialogAsync(ask.Dialog) != ContentDialogResult.Primary) return null;
        if (ask.Album is { } album) return await services.Collections.AddAsync(account, album, assets);
        return ask.Name is { } name ? await services.Collections.CreateAsync(account, name, assets) : null;
    });

    public Task<bool> RemoveFromAlbumAsync(int account, long album, IReadOnlyList<Asset> assets) =>
        ChangeAsync(() => services.Collections.RemoveAsync(account, album, assets));

    public Task<bool> NewAlbumAsync() => ChangeAsync(async () =>
    {
        var account = services.Collections.Account;
        var ask = new AlbumDialog(window, services.Collections, 0);
        return await window.ShowDialogAsync(ask.Dialog) == ContentDialogResult.Primary && ask.Name is { } name
            ? await services.Collections.CreateAsync(account, name, []) : null;
    });

    public Task<bool> DeleteAlbumAsync(Tile album) => ChangeAsync(async () =>
    {
        var account = services.Collections.Account;
        return await AskAsync("Delete Album", Collections.DeleteQuestion(album), "Delete") ? await services.Collections.DeleteAsync(account, album) : null;
    });

    private async Task<bool> ChangeAsync(Func<Task<Change?>> change)
    {
        if (IsBusy) return false;
        IsBusy = true;
        try
        {
            if (await change() is not { } result) return false;
            window.ShowToast(result.Text, result.Done ? InfoBarSeverity.Success : InfoBarSeverity.Error);
            return true;
        }
        finally { IsBusy = false; }
    }

    public async Task SaveCopiesAsync(Space space, IReadOnlyList<Asset> assets)
    {
        if (assets.Count == 0) return;
        try
        {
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
            if (folder is null && single is null) return;

            for (var i = 0; i < assets.Count; i++)
            {
                window.ShowToast(assets.Count == 1 ? "Saving..." : $"Saving {i + 1} of {assets.Count}...");
                var source = await services.Originals.GetAsync(space, assets[i]);
                if (single is not null) await Task.Run(() => File.Copy(source, single, overwrite: true)); // the picker asked about replacing
                else await Task.Run(() => OriginalsStore.CopyAsNew(source, folder!, OriginalsStore.CopyName(assets[i])));
            }
            window.ShowToast(assets.Count == 1 ? $"Saved to {single}" : $"{assets.Count:N0} items saved to {folder}", InfoBarSeverity.Success);
        }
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
        Task<IStorageItem[]>? files = null; // some programs ask more than once
        data.SetDataProvider(StandardDataFormats.StorageItems, async request =>
        {
            var deferral = request.GetDeferral();
            try
            {
                request.SetData(await (files ??= Files()));
            }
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
