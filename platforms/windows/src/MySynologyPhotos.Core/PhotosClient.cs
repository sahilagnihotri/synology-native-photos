namespace MySynologyPhotos;

/// <summary>
/// The only way the app reaches the core. Every call runs on a worker thread,
/// because the core's local reads are synchronous and its async calls do their
/// first work on the calling thread.
/// </summary>
public sealed class PhotosClient(IPhotosCore core)
{
    /// <summary>How often and how long a local read waits for a running sync.</summary>
    internal TimeSpan BusyDelay { get; init; } = TimeSpan.FromMilliseconds(250);
    internal int BusyRetries { get; init; } = 12;

    /// <summary>
    /// Raised (on a worker thread) when the NAS no longer accepts the session,
    /// so the app can go back to sign in. Not raised by sign in itself.
    /// </summary>
    public event Action? SessionLost;

    /// <summary>Counts sign in and sign out calls, so a late refusal of an old session cannot end the next one.</summary>
    private int _session;

    /// <summary>A call to the NAS.</summary>
    public async Task<T> Remote<T>(Func<IPhotosCore, Task<T>> call)
    {
        var session = Volatile.Read(ref _session);
        try { return await Task.Run(() => call(core)).ConfigureAwait(false); }
        catch (CoreException.Auth) { if (session == Volatile.Read(ref _session)) SessionLost?.Invoke(); throw; }
    }

    public Task Remote(Func<IPhotosCore, Task> call) =>
        Remote(async c => { await call(c).ConfigureAwait(false); return true; });

    /// <summary>A call to the NAS where a refusal must not end the session (sign in, sign out).</summary>
    public Task<T> Account<T>(Func<IPhotosCore, Task<T>> call)
    {
        Interlocked.Increment(ref _session);
        return Task.Run(() => call(core));
    }

    /// <summary>A call about another session than the live one. Its outcome says nothing about the live one.</summary>
    public Task Aside(Func<IPhotosCore, Task> call) => Task.Run(() => call(core));

    /// <summary>
    /// A read of the local index. A sync holds the index for moments at a time
    /// and the core then answers with a storage error, so try again briefly.
    /// </summary>
    public async Task<T> Local<T>(Func<IPhotosCore, T> read)
    {
        for (var attempt = 0; ; attempt++)
        {
            try { return await Task.Run(() => read(core)).ConfigureAwait(false); }
            catch (CoreException.Storage e) when (attempt < BusyRetries && IsBusy(e))
            {
                await Task.Delay(BusyDelay).ConfigureAwait(false);
            }
        }
    }

    /// <summary>A sync holds the index. Reads work again when it ends.</summary>
    public static bool IsBusy(Exception error) =>
        error is CoreException.Storage e && e.message.Contains("busy", StringComparison.OrdinalIgnoreCase);
}

public static class CoreErrors
{
    /// <summary>The text shown to the user. Same wording as the Mac app.</summary>
    public static string UserMessage(this Exception error, string fallback = "Something went wrong.") => error switch
    {
        CoreException.Auth e => $"Sign in failed. {e.message}",
        CoreException.OtpRequired => "Enter your two-factor code to continue.",
        CoreException.Network e => $"Network problem. {e.message}",
        CoreException.Decode e => $"The server sent something we could not read. {e.message}",
        CoreException.UnexpectedResponse e => $"Unexpected response from the NAS. {e.message}",
        CoreException.WriteRefused => "This action was blocked. The app is in read-only mode.",
        CoreException.Storage e => $"Local storage problem. {e.message}",
        CoreException.CapabilityUnavailable e => $"Your NAS does not offer a required feature: {e.api}.",
        _ => fallback,
    };
}
