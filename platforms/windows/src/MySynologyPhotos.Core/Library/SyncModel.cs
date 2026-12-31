using CommunityToolkit.Mvvm.ComponentModel;

namespace MySynologyPhotos.Library;

/// <summary>
/// Keeps the local index of one space in step with the NAS: a full import
/// first, then only changes. The core lends its index to one sync at a time, so
/// the models of the two spaces share a turn.
/// </summary>
public sealed partial class SyncModel(PhotosClient client, Space space, SemaphoreSlim? turn = null, TimeProvider? time = null) : ObservableObject
{
    public static readonly TimeSpan AutomaticInterval = TimeSpan.FromSeconds(150);
    public static readonly TimeSpan MinimumInterval = TimeSpan.FromSeconds(20);

    private readonly TimeProvider _time = time ?? TimeProvider.System;
    private DateTimeOffset _last = DateTimeOffset.MinValue;
    private readonly SemaphoreSlim _turn = turn ?? new SemaphoreSlim(1);
    private Task? _running;
    private int _account;

    [ObservableProperty] public partial bool IsRunning { get; private set; }
    [ObservableProperty] public partial string Status { get; private set; } = "";
    [ObservableProperty] public partial string? Error { get; private set; }
    /// <summary>0 to 1 while the first import runs, otherwise null.</summary>
    [ObservableProperty] public partial double? Progress { get; private set; }

    public Space Space => space;

    /// <summary>A sync ended and the index may have changed.</summary>
    public event Action? Completed;

    /// <summary>For the timer and window activation: does nothing when a sync ran just now.</summary>
    public Task SyncIfDueAsync(TimeSpan interval) =>
        _time.GetUtcNow() - _last < interval ? Task.CompletedTask : SyncAsync();

    public Task SyncAsync()
    {
        if (_running is { IsCompleted: false }) return _running;
        return _running = RunAsync();
    }

    /// <summary>The account signed out. A sync still on its way reports nothing any more.</summary>
    public void Forget()
    {
        _account++;
        _running = null;
        _last = DateTimeOffset.MinValue;
        (IsRunning, Progress, Error, Status) = (false, null, null, "");
    }

    private async Task RunAsync()
    {
        var account = _account;
        IsRunning = true;
        Error = null;
        Status = _turn.CurrentCount == 0 ? "Waiting for the other library..." : "";
        await _turn.WaitAsync();
        try
        {
            if (account != _account) return;
            var known = await client.Local(c => c.CrawlProgress(space));
            CrawlProgress result;
            if (known.complete)
            {
                Status = "Checking for changes...";
                result = await client.Remote(c => c.ReconcileDelta(space));
            }
            else
            {
                Status = "Importing...";
                var context = SynchronizationContext.Current;
                var observer = new Observer(p =>
                {
                    if (context is null) Report(p); else context.Post(_ => Report(p), null);
                    void Report(CrawlProgress step) { if (account == _account) Show(step); }
                });
                result = await client.Remote(c => c.CrawlSpace(space, observer));
            }
            if (account == _account) Status = $"{result.done:N0} items";
        }
        catch (Exception e)
        {
            if (account == _account) (Error, Status) = (Explain(e), "");
        }
        finally
        {
            _turn.Release();
            if (account == _account)
            {
                _last = _time.GetUtcNow();
                Progress = null;
                IsRunning = false;
            }
        }
        if (account == _account) Completed?.Invoke();
    }

    /// <summary>Synology Photos answers 801 to every Shared Space call while that space is off or closed to this user.</summary>
    private string Explain(Exception e) =>
        space == Space.Shared && e is CoreException.UnexpectedResponse { message: var text } && text.EndsWith(" 801", StringComparison.Ordinal)
            ? "Shared Space is turned off on your NAS, or your account has no access to it. An administrator can turn it on in Synology Photos, under Settings, Shared Space."
            : e.UserMessage("Could not sync with your NAS.");

    private void Show(CrawlProgress p)
    {
        if (!IsRunning) return; // a late callback after the end
        Progress = p.total > 0 ? Math.Min(1, (double)p.done / p.total) : null;
        Status = p.total > 0 ? $"Importing {p.done:N0} of {p.total:N0}" : "Importing...";
    }

    private sealed class Observer(Action<CrawlProgress> report) : FfiCrawlObserver
    {
        public void OnProgress(CrawlProgress progress) => report(progress);
    }
}
