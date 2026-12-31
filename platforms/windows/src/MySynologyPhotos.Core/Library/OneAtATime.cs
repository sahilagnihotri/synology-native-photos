namespace MySynologyPhotos.Library;

/// <summary>
/// Lets one change run at a time. A change of an account that has signed out
/// does not count: it may wait for the NAS for a long time, and the next user
/// must not be held up by it. Use from one thread (the UI thread).
/// </summary>
/// <param name="account">Changes at every sign out.</param>
public sealed class OneAtATime(Func<int> account)
{
    private Turn? _running;

    public bool IsBusy => _running?.Account == account();

    /// <summary>Dispose it when the change has ended. Null when another one is running.</summary>
    public IDisposable? Start() => IsBusy ? null : _running = new Turn(this, account());

    private sealed class Turn(OneAtATime owner, int account) : IDisposable
    {
        public int Account => account;
        /// <summary>One that ends late must not end the turn of the next user.</summary>
        public void Dispose() { if (owner._running == this) owner._running = null; }
    }
}
