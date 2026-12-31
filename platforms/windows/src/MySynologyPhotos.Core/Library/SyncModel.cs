using CommunityToolkit.Mvvm.ComponentModel;

namespace MySynologyPhotos.Library;

/// <summary>Keeps the local index in step with the NAS: a full import first, then only changes.</summary>
public sealed partial class SyncModel(PhotosClient client, TimeProvider? time = null) : ObservableObject
{
    public static readonly TimeSpan AutomaticInterval = TimeSpan.FromSeconds(150);
    public static readonly TimeSpan MinimumInterval = TimeSpan.FromSeconds(20);

    private readonly TimeProvider _time = time ?? TimeProvider.System;
    private DateTimeOffset _last = DateTimeOffset.MinValue;
    private Task? _running;

    [ObservableProperty] public partial bool IsRunning { get; private set; }
    [ObservableProperty] public partial string Status { get; private set; } = "";
    [ObservableProperty] public partial string? Error { get; private set; }
    /// <summary>0 to 1 while the first import runs, otherwise null.</summary>
    [ObservableProperty] public partial double? Progress { get; private set; }

    /// <summary>A sync ended and the index may have changed.</summary>
    public event Action? Completed;

    /// <summary>For the timer and window activation: does nothing when a sync ran just now.</summary>
    public Task SyncIfDueAsync(Space space, TimeSpan interval) =>
        _time.GetUtcNow() - _last < interval ? Task.CompletedTask : SyncAsync(space);

    public Task SyncAsync(Space space)
    {
        if (_running is { IsCompleted: false }) return _running;
        return _running = RunAsync(space);
    }

    private async Task RunAsync(Space space)
    {
        IsRunning = true;
        Error = null;
        try
        {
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
                });
                result = await client.Remote(c => c.CrawlSpace(space, observer));
            }
            Status = $"{result.done:N0} items";
        }
        catch (Exception e)
        {
            Error = e.UserMessage("Could not sync with your NAS.");
            Status = "";
        }
        finally
        {
            _last = _time.GetUtcNow();
            Progress = null;
            IsRunning = false;
        }
        Completed?.Invoke();
    }

    private void Report(CrawlProgress p)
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
