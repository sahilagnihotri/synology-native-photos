using Avalonia.Controls;
using Avalonia.Input;
using Avalonia.Platform.Storage;
using MySynologyPhotos.Library;
using MySynologyPhotos.Trash;

namespace MySynologyPhotos.Desktop;

/// <summary>What the user can do with photos, from the grid and from the viewer.</summary>
public sealed class PhotoActions(MainWindow window, Services services)
{
    /// <summary>Photos were deleted, with their space and ids. Empty when it is not known which ones.</summary>
    public event Action<Space, IReadOnlySet<long>>? LibraryChanged;
    /// <summary>The last delete was undone, or a part of it. With the photos that are known to be back.</summary>
    public event Action<IReadOnlySet<long>>? Undone;
    /// <summary>An album was made, filled, emptied or deleted, or a part of that was done.</summary>
    public event Action? AlbumsChanged;
    /// <summary>A delete, its undo or a change to an album or to Favorites ended, whatever came of it.</summary>
    public event Action? Finished;
    /// <summary>A delete, its undo or a change to an album or to Favorites is being prepared, asked about or carried out. Nothing else may start or close meanwhile.</summary>
    public bool IsBusy => _turns.IsBusy;
    private readonly OneAtATime _turns = new(() => services.Delete.Account);

    /// <summary>The turn for one delete, undo or change. Null when another one is running, which the user is told.</summary>
    private IDisposable? Start()
    {
        var turn = _turns.Start();
        if (turn is null) TellBusy();
        return turn;
    }

    /// <summary>For something the user asked for that cannot start now. A question that is open says enough.</summary>
    public void TellBusy()
    {
        if (!window.IsAsking) window.ShowToast("Another change is still running, so nothing was done. Try again when it has ended.");
    }

    private void End(IDisposable turn, int account)
    {
        turn.Dispose();
        ShowRunning(account, null);
        Finished?.Invoke();
    }

    /// <summary>What is going on, or null when it is over. Not for an account that has signed out.</summary>
    private void ShowRunning(int account, string? text)
    {
        if (account != services.Delete.Account) return;
        if (text is null) window.EndRunning(this); else window.ShowRunning(this, text);
    }

    /// <summary>
    /// For what has to be known before the user can be asked. Says so only when it takes more than a moment,
    /// and can be cancelled: nothing was changed yet. Null then and after a sign out, and an answer that still comes is not used.
    /// </summary>
    private async Task<T?> BeforeAskingAsync<T>(int account, Func<CancellationToken, Task<T?>> load, string text) where T : class
    {
        var cancel = new CancellationTokenSource();
        var task = load(cancel.Token);
        if (await Task.WhenAny(task, Task.Delay(300)) != task && account == services.Delete.Account) window.ShowRunning(cancel, text, "Cancel", cancel.Cancel);
        await Task.WhenAny(task, Task.Delay(Timeout.Infinite, cancel.Token));
        window.EndRunning(cancel);
        if (cancel.IsCancellationRequested) return null;
        var answer = await task;
        return account == services.Delete.Account ? answer : null;
    }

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
                    if (await window.ShowDialogAsync(refuse.Title, refuse.Message, null, "OK") is null) window.ShowToast(refuse.Message, Severity.Warning);
                    return false;
                case DeleteCheck.Ask ask:
                    if (!await AskAsync(ask.Title, ask.Message, "Delete")) return false;
                    ShowRunning(account, "Deleting...");
                    result = await services.Delete.ConfirmAsync(ask.Request);
                    if (account != services.Delete.Account) return false; // signed out meanwhile: nobody is there to tell
                    break;
                default: return false;
            }
        }
        finally { End(turn, account); }
        var (problem, gone) = result;
        window.ShowToast(problem ?? (gone.Count == 1 ? "1 item deleted" : $"{gone.Count:N0} items deleted"),
            problem is null ? Severity.Success : Severity.Error, CanUndo ? "Undo" : null, Undo);
        LibraryChanged?.Invoke(space, Ids(gone)); // also after a problem: a part may be gone
        if (result.IsUnclear) _ = services.SyncOf(space).SyncAsync();
        return problem is null;

        async Task<DeleteCheck?> CheckAsync(CancellationToken cancel)
        {
            if (await photos(cancel) is not { Count: > 0 } found || cancel.IsCancellationRequested || account != services.Delete.Account) return null;
            return await services.Delete.CheckAsync(space, found);
        }
    }

    // Albums and favorites. The photos are loaded in here, so that a sign out while they load is noticed too.

    /// <returns>Whether something changed, or may have, and the photos that left Favorites: none, or null when some may have and it is not known which.</returns>
    public async Task<(bool Changed, IReadOnlySet<long>? Left)> SetFavoriteAsync(Func<CancellationToken, Task<IReadOnlyList<Asset>?>> photos, bool favorite)
    {
        var left = favorite ? new HashSet<long>() : null;
        return (await ChangeAsync(async account =>
        {
            ShowRunning(account, favorite ? "Adding..." : "Removing...");
            if (await photos(default) is not { Count: > 0 } assets) return null;
            var change = await services.Collections.SetFavoriteAsync(account, assets, favorite);
            if (!favorite && change is { Done: true }) left = Ids(assets);
            return change;
        }), left);
    }

    /// <returns>Whether something changed, or may have, and the photos that left the album, or null when it is not known which.</returns>
    public async Task<(bool Changed, IReadOnlySet<long>? Left)> RemoveFromAlbumAsync(Func<CancellationToken, Task<IReadOnlyList<Asset>?>> photos, long album)
    {
        HashSet<long>? left = null;
        return (await ChangeAlbumAsync(async account =>
        {
            ShowRunning(account, "Removing...");
            if (await photos(default) is not { Count: > 0 } assets) return null;
            var change = await services.Collections.RemoveAsync(account, album, assets);
            if (change is { Done: true }) left = Ids(assets);
            return change;
        }), left);
    }

    private static HashSet<long> Ids(IReadOnlyList<Asset> assets) => [.. assets.Select(a => a.id)];

    /// <summary>Asks for an album, or for the name of a new one.</summary>
    public Task<bool> AddToAlbumAsync(Func<CancellationToken, Task<IReadOnlyList<Asset>?>> photos) => ChangeAlbumAsync(async account =>
    {
        if (await BeforeAskingAsync(account, photos, "Loading the selected photos...") is not { Count: > 0 } assets) return null;
        var form = new AlbumForm(services, choose: true);
        if (await window.ShowFormAsync("Add to Album", form, "Add") != true) return null;
        ShowRunning(account, "Adding...");
        if (form.Album is { } album) return await services.Collections.AddAsync(account, album, assets);
        return form.NewName is { } name ? await services.Collections.CreateAsync(account, name, assets) : null;
    });

    /// <summary>Asks for a name and makes an empty album.</summary>
    public Task<bool> CreateAlbumAsync() => ChangeAlbumAsync(async account =>
    {
        var form = new AlbumForm(services, choose: false);
        if (await window.ShowFormAsync("New Album", form, "Create") != true || form.NewName is not { } name) return null;
        ShowRunning(account, "Creating the album...");
        return await services.Collections.CreateAsync(account, name, []);
    });

    /// <summary>Always asks first.</summary>
    public Task<bool> DeleteAlbumAsync(Tile album) => ChangeAlbumAsync(async account =>
    {
        if (!await AskAsync("Delete Album", Collections.DeleteQuestion(album), "Delete album")) return null;
        ShowRunning(account, "Deleting the album...");
        return await services.Collections.DeleteAsync(account, album);
    });

    private async Task<bool> ChangeAlbumAsync(Func<int, Task<Change?>> run)
    {
        if (!await ChangeAsync(run)) return false;
        AlbumsChanged?.Invoke();
        return true;
    }

    /// <summary>Carries out one change and tells how it went. True when something changed, or may have.</summary>
    private async Task<bool> ChangeAsync(Func<int, Task<Change?>> run)
    {
        if (Start() is not { } turn) return false;
        var account = services.Collections.Account;
        try
        {
            if (await run(account) is not { } change) return false;
            window.ShowToast(change.Text, change.Done ? Severity.Success : Severity.Error);
            return true;
        }
        finally { End(turn, account); }
    }

    /// <summary>The last delete can come back, also after its message is gone.</summary>
    public bool CanUndo => services.Delete.CanUndo && !IsBusy;

    public async void Undo()
    {
        // Without a turn nothing was taken: the delete can still be undone later.
        if (!services.Delete.CanUndo || Start() is not { } turn) return;
        var account = services.Delete.Account;
        UndoResult result;
        try
        {
            ShowRunning(account, "Restoring...");
            result = await services.Delete.UndoAsync();
        }
        finally { End(turn, account); }
        var (problem, restored) = result;
        if (account != services.Delete.Account) return;
        window.ShowToast(problem ?? "Restored. Your NAS needs a moment to show the photos again. Albums and favorite marks do not come back.",
            problem is null ? Severity.Success : Severity.Warning);
        Undone?.Invoke(restored);
        await services.Sync.SyncAsync();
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
                // No default extension: it would be added after the question about replacing a file, so another file could be replaced.
                var file = await window.Pickers.SaveFilePickerAsync(new FilePickerSaveOptions
                { Title = "Save a copy", SuggestedFileName = name, ShowOverwritePrompt = true });
                if (file is null) return;
                single = file.TryGetLocalPath();
            }
            else
            {
                var folders = await window.Pickers.OpenFolderPickerAsync(new FolderPickerOpenOptions { Title = "Save copies in" });
                if (folders.Count == 0) return;
                folder = folders[0].TryGetLocalPath();
            }
            if (account != services.Delete.Account) return; // signed out while the question was open
            if (folder is null && single is null) { window.ShowToast("Choose a folder on this PC.", Severity.Warning); return; }

            var replace = single is not null && File.Exists(single); // the picker asked about that
            for (var i = 0; i < assets.Count; i++)
            {
                window.ShowToast(assets.Count == 1 ? "Saving..." : $"Saving {i + 1} of {assets.Count}...");
                var source = await services.Originals.GetAsync(space, assets[i]);
                if (account != services.Delete.Account) return;
                if (single is not null) single = await Task.Run(() => PrivateFiles.CopyOut(source, single, replace));
                else await Task.Run(() => PrivateFiles.Share(SafeCopy.AsNew(source, folder!, OriginalsStore.CopyName(assets[i]))));
                if (account != services.Delete.Account) return;
            }
            window.ShowToast(assets.Count == 1 ? $"Saved to {single}" : $"{assets.Count:N0} items saved to {folder}", Severity.Success);
        }
        catch (Exception) when (account != services.Delete.Account) { } // signed out: no message for the next user
        catch (Exception e) { window.ShowToast(e.UserMessage($"Could not save the file. {e.Message}"), Severity.Error); }
    }

    /// <summary>More would keep the other program waiting for a very long time.</summary>
    private const int DragLimit = 100;

    private bool CanDrag(int count)
    {
        if (count <= DragLimit) return true;
        window.ShowToast($"You can drag up to {DragLimit} items at a time. Use \"Save a copy\" for more.", Severity.Warning);
        return false;
    }

    /// <summary>The account whose originals are being loaded.</summary>
    private int? _fetching;

    /// <summary>The mouse button is up long before a download ends, so the originals are fetched first and dragged after that.</summary>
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
            if (services.Originals.AreHere(space, assets)) window.ShowProgress(assets.Count == 1 ? "Ready to drag" : $"{assets.Count} originals are ready to drag", Severity.Success);
            else window.ShowToast("These originals need more space than Settings allows for downloads. Use \"Save a copy\" instead.", Severity.Warning);
        }
        catch (Exception e) { if (account == services.Delete.Account) window.ShowToast(e.UserMessage("Could not load the originals."), Severity.Error); }
        finally { if (_fetching == account) _fetching = null; }
    }

    /// <summary>Copies of the originals for another program. Null when there is nothing to drag yet.</summary>
    public async Task<DataTransfer?> OfferAsync(Space space, IReadOnlyList<Asset> assets)
    {
        if (assets.Count == 0 || !CanDrag(assets.Count)) return null;
        if (!services.Originals.AreHere(space, assets)) { FetchForDrag(space, assets); return null; }
        var account = services.Delete.Account;
        try
        {
            var data = new DataTransfer();
            foreach (var path in await services.Originals.CopyToDragAsync(space, assets))
                if (await window.StorageProvider.TryGetFileFromPathAsync(path) is { } file) data.Add(DataTransferItem.CreateFile(file));
            return account == services.Delete.Account ? data : null;
        }
        catch (Exception) when (account != services.Delete.Account) { return null; } // signed out: no message for the next user
        catch (Exception e) { window.ShowToast(e.UserMessage("Could not hand over the originals."), Severity.Error); return null; }
    }

    /// <summary>The edited copy is on the NAS.</summary>
    public async Task CopySavedAsync()
    {
        window.ShowToast("Saved as a new photo in the Edited folder. The original is unchanged.", Severity.Success);
        await services.Sync.SyncAsync();
    }

    public async Task<bool> AskAsync(string title, string message, string action) => await window.ShowDialogAsync(title, message, action, "Cancel") == true;

    public void Tell(string message, Severity severity) => window.ShowToast(message, severity);
}
