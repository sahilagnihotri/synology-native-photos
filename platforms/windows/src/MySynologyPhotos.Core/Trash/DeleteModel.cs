using MySynologyPhotos.Library;

namespace MySynologyPhotos.Trash;

/// <summary>What must happen before a delete.</summary>
public abstract record DeleteCheck
{
    /// <summary>Ask the user. Only the request in here can be passed to ConfirmAsync.</summary>
    public sealed record Ask(DeleteRequest Request, string Title, string Message) : DeleteCheck;
    public sealed record Refuse(string Title, string Message) : DeleteCheck;
}

/// <summary>A delete the user was asked about. Made by <see cref="DeleteModel"/> only, and used once.</summary>
public sealed class DeleteRequest
{
    internal DeleteRequest(Space space, IReadOnlyList<Asset> assets) => (Space, Assets) = (space, assets);
    internal Space Space { get; }
    internal IReadOnlyList<Asset> Assets { get; }
    internal bool Used { get; set; }
    internal int Account { get; init; }
}

/// <summary>The end of an undo: a text for the user, or null when everything came back, and the photos that did.</summary>
public sealed record UndoResult(string? Problem, IReadOnlySet<long> Restored);

/// <summary>
/// The everyday delete. It moves originals to the Synology recycle bin, so it
/// is refused when that bin is off, and it always asks first.
/// </summary>
public sealed class DeleteModel
{
    private readonly PhotosClient _client;
    private readonly OneAtATime _undo;

    public DeleteModel(PhotosClient client)
    {
        _client = client;
        _undo = new(() => Account);
    }

    private IReadOnlyList<Asset> _lastDeleted = [];
    /// <summary>Changes at every sign out. An answer for an older one is about another account and must not be shown.</summary>
    public int Account { get; private set; }
    /// <summary>True from a delete until its undo or the next delete.</summary>
    public bool CanUndo => _lastDeleted.Count > 0 && !_undo.IsBusy;

    public async Task<DeleteCheck?> CheckAsync(Space space, IReadOnlyList<Asset> assets)
    {
        if (assets.Count == 0) return null;
        var account = Account;
        RecycleBinStatus status;
        try { status = await _client.Remote(c => c.RecycleBinStatus()); }
        catch (Exception e)
        {
            if (account != Account) return null;
            return new DeleteCheck.Refuse("Nothing Was Deleted",
                e.UserMessage("Could not check the Synology recycle bin, so nothing was deleted."));
        }
        if (account != Account) return null;
        if (status == RecycleBinStatus.Disabled)
            return new DeleteCheck.Refuse("Recycle Bin Is Off",
                "The recycle bin for home folders is turned off in DSM, so a delete would be permanent. "
                + "This app will not delete anything until it is on. To turn it on, open DSM Control Panel, "
                + "then User, then Advanced, and under Enable user home service select Enable Recycle Bin.");
        // The NAS answers for home folders only. Shared photos have another recycle bin.
        if (space != Space.Personal) status = RecycleBinStatus.Unknown;
        return new DeleteCheck.Ask(new DeleteRequest(space, [.. assets]) { Account = account },
            assets.Count == 1 ? "Delete Photo" : "Delete Photos", Question(assets, status));
    }

    internal static string Question(IReadOnlyList<Asset> assets, RecycleBinStatus status)
    {
        var count = assets.Count;
        var question = count == 1 ? $"Delete \"{assets[0].filename}\"?" : $"Delete {count:N0} items?";
        // Anything but a clear "on" gets the warning.
        return status == RecycleBinStatus.Enabled
            ? $"{question} {(count == 1 ? "It moves" : "They move")} to your Synology recycle bin and can be restored."
            : $"{question} The app could not confirm that your Synology recycle bin is on. "
              + "If it is off, this delete is permanent and cannot be undone.";
    }

    /// <summary>Deletes after the user said yes. Returns an error text, or null when done.</summary>
    public async Task<string?> ConfirmAsync(DeleteRequest request)
    {
        if (request.Used) return null;
        request.Used = true;
        if (request.Account != Account) return "You were signed out, so nothing was deleted.";
        // Whatever happens now, an undo must never bring back an older delete instead.
        _lastDeleted = [];
        try
        {
            await _client.Remote(c => c.DeleteAssets(request.Space, [.. request.Assets.Select(a => a.id)]));
            // Undo looks in the home recycle bin, so not for shared photos.
            if (request.Account == Account && request.Space == Space.Personal) _lastDeleted = request.Assets;
            return null;
        }
        catch (Exception e) { return e.UserMessage("Could not delete the selected items."); }
    }

    /// <summary>The account signed out.</summary>
    public void Forget()
    {
        Account++;
        _lastDeleted = [];
    }

    /// <summary>Restores the last delete.</summary>
    public async Task<UndoResult> UndoAsync()
    {
        var wanted = _lastDeleted;
        var nothing = new HashSet<long>();
        if (wanted.Count == 0 || _undo.Start() is not { } turn) return new(null, nothing);
        var account = Account;
        try
        {
            var bin = await RecycleBin.ListAsync(_client);
            if (account != Account) return new(null, nothing); // this bin may belong to someone else
            var found = Match(wanted, bin);
            if (found.Count > 0) await _client.Remote(c => c.RestoreRecentlyDeleted([.. found.Values]));
            if (ReferenceEquals(_lastDeleted, wanted)) _lastDeleted = []; // not a delete made meanwhile
            var missing = wanted.Count - found.Count;
            return new(missing == 0 ? null
                : $"{(missing == 1 ? "1 item" : $"{missing:N0} items")} could not be matched with certainty. "
                  + "Open Recently Deleted to restore by hand.", found.Keys.ToHashSet());
        }
        catch (Exception e) { return new(e.UserMessage("Could not undo the last delete."), nothing); }
        finally { turn.Dispose(); }
    }

    /// <summary>
    /// The recycle bin knows files, not photo ids. Names repeat (every phone
    /// has an IMG_0001), so a file counts only when its name and size fit
    /// exactly one entry and exactly one deleted photo. Returns the path of each.
    /// </summary>
    internal static IReadOnlyDictionary<long, string> Match(IReadOnlyList<Asset> deleted, IReadOnlyList<RecycleItem> bin)
    {
        var entries = bin.ToLookup(i => (i.filename, i.fileSize));
        return deleted.Where(a => a.fileSize is not null)
            .GroupBy(a => (a.filename, a.fileSize!.Value))
            .Where(g => g.Count() == 1 && entries[g.Key].Count() == 1)
            .ToDictionary(g => g.Single().id, g => entries[g.Key].Single().recyclePath);
    }
}

public static class RecycleBin
{
    /// <summary>A path in the recycle bin can be used again by another file, so the key of a picture has more than the path.</summary>
    public static string PictureKey(this RecycleItem item) => $"recycled:{item.deletedAt}/{item.fileSize}/{item.recyclePath}";

    private const uint PageSize = 1000;
    internal const int Maximum = 10_000;

    internal static async Task<IReadOnlyList<RecycleItem>> ListAsync(PhotosClient client)
    {
        var all = new List<RecycleItem>();
        while (all.Count < Maximum)
        {
            var page = await client.Remote(c => c.FetchRecentlyDeleted((uint)all.Count, PageSize));
            all.AddRange(page);
            if (page.Length < PageSize) break;
        }
        return all;
    }
}
