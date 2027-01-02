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
    /// <summary>What the question said about getting the photos back.</summary>
    internal RecycleBinStatus Status { get; init; }
    /// <summary>
    /// The paths in the recycle bin before the delete, or null when they are not
    /// known. Only needed when nobody knows whether the bin is on: if it is off,
    /// the photos never get there, and an older file with the same name and size
    /// would look like the deleted one.
    /// </summary>
    internal Task<IReadOnlySet<string>?> BinBefore { get; init; } = Task.FromResult<IReadOnlySet<string>?>(new HashSet<string>());
}

/// <summary>The end of a delete: a text for the user, or null when everything is gone, and the photos that are gone for certain.</summary>
public sealed record DeleteResult(string? Problem, IReadOnlyList<Asset> Deleted)
{
    /// <summary>The NAS did not answer, so more can be gone. Only a sync can tell.</summary>
    public bool IsUnclear { get; init; }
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

    /// <summary>One request for thousands of photos can take longer than an answer may take.</summary>
    internal const int PartSize = 100;

    private const string NotChecked = "Could not check the Synology recycle bin, so nothing was deleted.";
    private const string BinIsOff =
        "The recycle bin for home folders is turned off in DSM, so a delete would be permanent. "
        + "This app will not delete anything until it is on. To turn it on, open DSM Control Panel, "
        + "then User, then Advanced, and under Enable user home service select Enable Recycle Bin.";

    private IReadOnlyList<Asset> _lastDeleted = [];
    private IReadOnlySet<string> _undoIgnores = new HashSet<string>();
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
            return new DeleteCheck.Refuse("Nothing Was Deleted", e.UserMessage(NotChecked));
        }
        if (account != Account) return null;
        if (status == RecycleBinStatus.Disabled)
            return new DeleteCheck.Refuse("Recycle Bin Is Off", BinIsOff);
        // The NAS answers for home folders only. Shared photos have another recycle bin.
        if (space != Space.Personal) status = RecycleBinStatus.Unknown;
        var request = space == Space.Personal && status == RecycleBinStatus.Unknown
            ? new DeleteRequest(space, [.. assets]) { Account = account, Status = status, BinBefore = PathsInBinAsync() }
            : new DeleteRequest(space, [.. assets]) { Account = account, Status = status };
        return new DeleteCheck.Ask(request,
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

    private async Task<IReadOnlySet<string>?> PathsInBinAsync()
    {
        try
        {
            var bin = await _client.Remote(c => c.RecycleBinContents());
            return bin.complete ? bin.items.Select(i => i.recyclePath).ToHashSet() : null;
        }
        catch { return null; } // then the delete has no undo
    }

    /// <summary>
    /// Reads the setting again after the yes: it can be switched off in DSM while
    /// the question is open. Returns an error text when what the question said
    /// about getting the photos back no longer holds.
    /// </summary>
    private async Task<string?> BinProblemAsync(DeleteRequest request)
    {
        RecycleBinStatus now;
        try { now = await _client.Remote(c => c.RecycleBinStatus()); }
        catch (Exception e) { return e.UserMessage(NotChecked); }
        if (now == RecycleBinStatus.Disabled) return BinIsOff;
        return request.Status == RecycleBinStatus.Enabled && now != RecycleBinStatus.Enabled ? NotChecked : null;
    }

    /// <summary>Deletes after the user said yes, in parts. What is gone for certain can be undone, also when a later part failed.</summary>
    public async Task<DeleteResult> ConfirmAsync(DeleteRequest request)
    {
        if (request.Used) return new(null, []);
        request.Used = true;
        if (request.Account != Account) return new("You were signed out, so nothing was deleted.", []);
        // Whatever happens now, an undo must never bring back an older delete instead.
        _lastDeleted = [];
        if (await BinProblemAsync(request) is { } refused) return new(refused, []);
        var ignored = await request.BinBefore;
        var (assets, deleted) = (request.Assets, new List<Asset>());
        string? problem = null;
        var unclear = false;
        try
        {
            foreach (var part in assets.Chunk(PartSize))
            {
                // The ids mean other photos to another account.
                if (request.Account != Account) return new("You were signed out, so not everything was deleted.", deleted);
                await _client.Remote(c => c.DeleteAssets(request.Space, [.. part.Select(a => a.id)]));
                deleted.AddRange(part);
            }
        }
        catch (Exception e)
        {
            problem = e.UserMessage("Could not delete the selected items.");
            unclear = MayHaveHappened(e);
            if (unclear) problem += " Some of the items may have been deleted. Check Recently Deleted.";
            else if (deleted.Count > 0) problem = $"{deleted.Count:N0} of {assets.Count:N0} items were deleted. {problem}";
        }
        // Undo looks in the home recycle bin, so not for shared photos.
        if (request.Account == Account && request.Space == Space.Personal && ignored is not null)
            (_lastDeleted, _undoIgnores) = (deleted, ignored);
        return new(problem, deleted) { IsUnclear = unclear };
    }

    /// <summary>
    /// No answer, one that cannot be read, or "some items failed": all or some of
    /// the photos can be gone. Only a refusal of the NAS is certain, and the core
    /// words that one with "error code". Should that text change, the result is a
    /// warning too many.
    /// </summary>
    private static bool MayHaveHappened(Exception error) => error switch
    {
        CoreException.Network or CoreException.Decode => true,
        CoreException.UnexpectedResponse e => !e.message.Contains("error code", StringComparison.Ordinal),
        _ => false,
    };

    /// <summary>The account signed out.</summary>
    public void Forget()
    {
        Account++;
        _lastDeleted = [];
    }

    /// <summary>Restores the last delete.</summary>
    public async Task<UndoResult> UndoAsync()
    {
        var (wanted, ignored) = (_lastDeleted, _undoIgnores);
        var nothing = new HashSet<long>();
        if (wanted.Count == 0 || _undo.Start() is not { } turn) return new(null, nothing);
        var account = Account;
        try
        {
            var bin = await _client.Remote(c => c.RecycleBinContents());
            if (account != Account) return new(null, nothing); // this bin may belong to someone else
            // With a gap in the list the right file can be missing, and another one look like the only match.
            // The gap can be gone a moment later, so the undo stays.
            if (!bin.complete)
                return new("The recycle bin could not be read completely, so nothing was restored. "
                    + "Try again, or open Recently Deleted to restore by hand.", nothing);
            var found = Match(wanted, [.. bin.items.Where(i => !ignored.Contains(i.recyclePath))]);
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
    /// <summary>The core lists no more files than this (MAX_FILES in recycle.rs).</summary>
    internal const int Maximum = 5000;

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
