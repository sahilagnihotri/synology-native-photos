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
    /// <summary>Photos were deleted, with their ids. Empty when it is not known which ones.</summary>
    public event Action<IReadOnlySet<long>>? LibraryChanged;
    /// <summary>A delete is being prepared, asked about or carried out. Nothing else may start or close meanwhile.</summary>
    public bool IsBusy { get; private set; }

    /// <summary>Asks, then moves to the recycle bin. True when the photos are gone.</summary>
    public async Task<bool> DeleteAsync(Space space, IReadOnlyList<Asset> assets)
    {
        if (IsBusy) return false;
        IsBusy = true;
        try
        {
            switch (await services.Delete.CheckAsync(space, assets))
            {
                case DeleteCheck.Refuse refuse:
                    await TellAsync(refuse.Title, refuse.Message);
                    return false;
                case DeleteCheck.Ask ask:
                    if (!await AskAsync(ask.Title, ask.Message, "Delete")) return false;
                    if (await services.Delete.ConfirmAsync(ask.Request) is { } error)
                    {
                        window.ShowToast(error, InfoBarSeverity.Error);
                        LibraryChanged?.Invoke(new HashSet<long>()); // a part may be gone
                        return false;
                    }
                    break;
                default: return false;
            }
        }
        finally { IsBusy = false; }
        window.ShowToast(assets.Count == 1 ? "1 item deleted" : $"{assets.Count:N0} items deleted", InfoBarSeverity.Success,
            CanUndo ? "Undo" : null, Undo);
        LibraryChanged?.Invoke(assets.Select(a => a.id).ToHashSet());
        return true;
    }

    /// <summary>The last delete can come back, also after its message is gone.</summary>
    public bool CanUndo => services.Delete.CanUndo && !IsBusy;

    public async void Undo()
    {
        if (!CanUndo) return;
        window.ShowToast("Restoring...");
        var problem = await services.Delete.UndoAsync();
        window.ShowToast(problem ?? "Restored. Your NAS needs a moment to show the photos again.",
            problem is null ? InfoBarSeverity.Success : InfoBarSeverity.Warning);
        await services.Sync.SyncAsync();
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

    /// <summary>Offers the originals to another program. They are downloaded when it takes them.</summary>
    public bool Offer(DataPackage data, Space space, IReadOnlyList<Asset> assets)
    {
        if (assets.Count > DragLimit)
        {
            window.ShowToast($"You can drag up to {DragLimit} items at a time. Use \"Save a copy\" for more.", InfoBarSeverity.Warning);
            return false;
        }
        data.RequestedOperation = DataPackageOperation.Copy;
        Task<IStorageItem[]>? files = null; // some programs ask more than once
        data.SetDataProvider(StandardDataFormats.StorageItems, async request =>
        {
            var deferral = request.GetDeferral();
            try
            {
                Say(assets.Count == 1 ? "Loading the original..." : $"Loading {assets.Count} originals...", InfoBarSeverity.Informational);
                request.SetData(await (files ??= Files()));
                Say(assets.Count == 1 ? "1 original handed over" : $"{assets.Count} originals handed over", InfoBarSeverity.Success);
            }
            catch (Exception e)
            {
                files = null;
                Say(e.UserMessage("Could not load the originals."), InfoBarSeverity.Error);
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
        void Say(string text, InfoBarSeverity severity) => window.DispatcherQueue.TryEnqueue(() => window.ShowToast(text, severity));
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
