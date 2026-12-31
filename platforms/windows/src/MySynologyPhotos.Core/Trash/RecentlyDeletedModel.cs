using CommunityToolkit.Mvvm.ComponentModel;

namespace MySynologyPhotos.Trash;

/// <summary>
/// The recycle bin. The only place with a permanent delete, which works only on
/// the exact paths the user was asked about.
/// </summary>
public sealed partial class RecentlyDeletedModel(PhotosClient client) : ObservableObject
{
    public sealed class EmptyRequest
    {
        internal EmptyRequest(string[] paths) => Paths = paths;
        internal string[] Paths { get; }
        internal bool Used { get; set; }
        internal int Account { get; init; }
        public string Message => Paths.Length == 1
            ? "This permanently deletes 1 item. This cannot be undone."
            : $"This permanently deletes {Paths.Length:N0} items. This cannot be undone.";
    }

    [ObservableProperty] public partial IReadOnlyList<RecycleItem> Items { get; private set; } = [];
    [ObservableProperty] public partial bool IsBusy { get; private set; }
    [ObservableProperty] public partial string? Error { get; private set; }
    private int _account;
    private bool _again;
    private Task _running = Task.CompletedTask;
    public bool IsTruncated => Items.Count >= RecycleBin.Maximum;

    /// <summary>Files came back to the library.</summary>
    public event Action? Restored;

    /// <summary>The account signed out. An answer that is still on its way is dropped.</summary>
    public void Forget()
    {
        _account++;
        _again = false;
        (Items, Error, IsBusy) = ([], null, false);
    }

    /// <summary>Lists the bin. While something else runs, it is listed once more at the end of that.</summary>
    public Task LoadAsync()
    {
        if (IsBusy) { _again = true; return Task.CompletedTask; }
        return Run(() => Task.CompletedTask, "Could not load Recently Deleted.");
    }

    public async Task RestoreAsync(IEnumerable<RecycleItem> items)
    {
        string[] paths = [.. items.Select(i => i.recyclePath)];
        if (paths.Length == 0 || IsBusy) return;
        var account = _account;
        await Run(() => client.Remote(c => c.RestoreRecentlyDeleted(paths)), "Could not restore the selected items.");
        if (account != _account) return;
        // Also after an error: the core stops at the first failure, and the ones before it came back.
        Restored?.Invoke();
    }

    public EmptyRequest? RequestEmpty(IEnumerable<RecycleItem> items)
    {
        string[] paths = [.. items.Select(i => i.recyclePath)];
        return paths.Length == 0 ? null : new EmptyRequest(paths) { Account = _account };
    }

    public async Task ConfirmEmptyAsync(EmptyRequest request)
    {
        if (request.Used) return;
        request.Used = true;
        // The list can load again behind the question. The user said yes, so the delete waits for that.
        while (IsBusy && request.Account == _account) await _running;
        if (request.Account != _account) return;
        await Run(() => client.Remote(c => c.EmptyRecentlyDeleted(request.Paths)), "Could not permanently delete the selected items.");
    }

    /// <summary>Runs an action, then lists the bin again whatever happened, because an action can end halfway.</summary>
    private Task Run(Func<Task> action, string fallback)
    {
        if (IsBusy) return Task.CompletedTask;
        IsBusy = true;
        return _running = RunNow(action, fallback);
    }

    private async Task RunNow(Func<Task> action, string fallback)
    {
        var account = _account;
        string? error = null, listError;
        try { await action(); } catch (Exception e) { error = e.UserMessage(fallback); }
        if (account != _account) return;
        IReadOnlyList<RecycleItem>? items = null;
        do
        {
            (_again, listError) = (false, null); // an older failure no longer matters when the next try works
            try { items = await RecycleBin.ListAsync(client); } catch (Exception e) { listError = e.UserMessage(fallback); }
            if (account != _account) return;
        } while (_again);
        if (items is not null) Items = items;
        Error = error ?? listError;
        IsBusy = false;
    }
}
