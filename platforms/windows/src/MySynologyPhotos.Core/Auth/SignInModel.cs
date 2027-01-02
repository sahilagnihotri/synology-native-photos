using CommunityToolkit.Mvvm.ComponentModel;

namespace MySynologyPhotos.Auth;

public enum SignInStage { Ready, Busy, NeedsCertificate, SignedIn }

/// <summary>
/// Sign in, restore and sign out. Nothing is sent to a server until the user
/// has approved its certificate; from then on only that certificate is accepted.
/// </summary>
public sealed partial class SignInModel : ObservableObject
{
    private readonly PhotosClient _client;
    private readonly AccountSecrets _secrets;
    private readonly AppSettings _settings;

    public SignInModel(PhotosClient client, AccountSecrets secrets, AppSettings settings)
    {
        (_client, _secrets, _settings) = (client, secrets, settings);
        (Host, Username, RememberMe) = (settings.Host, settings.Username, settings.RememberMe);
    }

    [ObservableProperty] public partial SignInStage Stage { get; private set; }
    [ObservableProperty] public partial string Host { get; set; }
    [ObservableProperty] public partial string Username { get; set; }
    [ObservableProperty] public partial string Password { get; set; } = "";
    [ObservableProperty] public partial string OtpCode { get; set; } = "";
    [ObservableProperty] public partial bool ShowOtp { get; private set; }
    [ObservableProperty] public partial bool RememberMe { get; set; }
    [ObservableProperty] public partial string? Message { get; private set; }
    /// <summary>True when the remembered session is still there and only the NAS did not answer.</summary>
    [ObservableProperty] public partial bool CanRetry { get; private set; }
    /// <summary>The certificate waiting for approval, and the host it came from.</summary>
    [ObservableProperty] public partial CertInfo? Certificate { get; private set; }
    /// <summary>True when an approved certificate was replaced by another one.</summary>
    [ObservableProperty] public partial bool CertificateChanged { get; private set; }

    private string _certificateHost = "";
    /// <summary>The account of the live session. The fields may be edited later.</summary>
    private (string Host, string Username) _account;
    /// <summary>Counts the attempts to sign in, so that a sign out that ends late leaves the next user alone.</summary>
    private int _attempts;

    /// <summary>https only: over http the password would be readable on the network.</summary>
    internal static string? HostProblem(string host)
    {
        var text = host.Trim();
        if (text.Length == 0 || text.Equals("https://", StringComparison.OrdinalIgnoreCase)) return "Enter the address of your NAS.";
        var scheme = text.IndexOf("://", StringComparison.Ordinal);
        if (scheme >= 0 && !text[..scheme].Equals("https", StringComparison.OrdinalIgnoreCase))
            return "Use an https:// address. Without it your password could be read on the network.";
        return Uri.TryCreate(CleanHost(text), UriKind.Absolute, out var uri) && uri.Host.Length > 0
            && uri.UserInfo.Length == 0 && uri.PathAndQuery == "/" && uri.Fragment.Length == 0
            ? null : "That address is not valid. Example: https://192.168.1.10:5001";
    }

    /// <summary>A lower case https scheme, which is the only form the core recognizes.</summary>
    internal static string CleanHost(string host)
    {
        var text = host.Trim().TrimEnd('/');
        var scheme = text.IndexOf("://", StringComparison.Ordinal);
        return "https://" + (scheme >= 0 ? text[(scheme + 3)..] : text);
    }

    public async Task SubmitAsync()
    {
        if (Stage == SignInStage.Busy) return;
        if (HostProblem(Host) is { } problem) { Fail(problem); return; }
        var username = Username.Trim();
        if (username.Length == 0 || Password.Length == 0) { Fail("Enter your username and password."); return; }
        var (password, remember) = (Password, RememberMe);
        var host = CleanHost(Host);

        _attempts++;
        Stage = SignInStage.Busy;
        CanRetry = false;
        Message = null;
        Certificate = null;
        CertificateChanged = false;
        try
        {
            var (pin, device) = await StoreAsync(() => (_secrets.LoadCertificate(host), remember ? _secrets.LoadDeviceToken(host, username) : null));
            if (pin is null) { await AskForCertificateAsync(host, false); return; }
            Session session;
            try
            {
                var otp = ShowOtp && OtpCode.Trim().Length > 0 ? OtpCode.Trim() : null;
                session = await _client.Account(c => c.Login(
                    Pinned(host, pin), username, password, otp, device));
            }
            catch (CoreException.OtpRequired)
            {
                var retry = ShowOtp && OtpCode.Trim().Length > 0;
                ShowOtp = true;
                OtpCode = "";
                Fail(retry ? "That code was not accepted. Enter a new two-factor code."
                           : "Enter your two-factor code to continue.");
                return;
            }
            catch (CoreException.Network)
            {
                if (await IsCertificateChangedAsync(host, pin)) return;
                throw;
            }
            await AcceptAsync(host, session, remember);
        }
        catch (StoreException) { Fail(StoreProblem); }
        catch (Exception e) { Fail(e.UserMessage("Could not sign in.")); }
    }

    /// <summary>The user compared the fingerprint and trusts this server.</summary>
    public async Task ApproveCertificateAsync()
    {
        if (Stage != SignInStage.NeedsCertificate || Certificate is not { } certificate) return;
        if (CleanHost(Host) != _certificateHost)
        {
            // The address was edited while the question was open.
            Certificate = null;
            Fail("The address changed. Sign in again to check its certificate.");
            return;
        }
        var host = _certificateHost;
        Stage = SignInStage.Busy;
        if (!await TryStoreAsync(() => _secrets.SaveCertificate(host, certificate.der)))
        {
            Certificate = null;
            Fail($"Could not save the certificate in {Words.SecretStore}.");
            return;
        }
        Certificate = null;
        Stage = SignInStage.Ready;
        await SubmitAsync();
    }

    public void RejectCertificate()
    {
        Certificate = null;
        CertificateChanged = false;
        Fail("The certificate was not approved, so nothing was sent.");
    }

    /// <summary>Continues the remembered session. False means the user has to sign in.</summary>
    public async Task<bool> RestoreAsync()
    {
        if (Stage != SignInStage.Ready) return false;
        CanRetry = false;
        var (saved, username) = (_settings.Host, _settings.Username);
        if (!_settings.SessionActive && saved.Length > 0) // a removal that failed at sign out gets another chance
            await TryStoreAsync(() => _secrets.ClearSession(saved, username));
        if (Stage != SignInStage.Ready) return false; // the user was faster
        if (!_settings.RememberMe || !_settings.SessionActive || saved.Length == 0 || HostProblem(saved) is not null) return false;
        var host = CleanHost(saved);
        Stage = SignInStage.Busy;
        Message = null;
        try
        {
            var (session, pin) = await StoreAsync(() => (_secrets.LoadSession(host, username), _secrets.LoadCertificate(host)));
            if (session is null || pin is null) { Stage = SignInStage.Ready; return false; }
            if (await _client.Account(c => c.RestoreSession(Pinned(host, pin), session)) == SessionState.Valid)
            {
                _account = (host, username);
                Stage = SignInStage.SignedIn;
                return true;
            }
            Fail("Your session expired. Sign in again.");
        }
        catch (StoreException) { Fail(StoreProblem); CanRetry = true; }
        // The session is kept: the NAS may only be out of reach for now.
        catch (Exception e)
        {
            Fail(e.UserMessage("Could not reach your NAS."));
            CanRetry = e is not CoreException.Auth;
        }
        return false;
    }

    /// <summary>The NAS refused the session while the app was in use.</summary>
    public void SessionLost()
    {
        if (Stage != SignInStage.SignedIn) return;
        _ = ClearSessionAsync();
        Fail("Your session expired. Sign in again.");
    }

    /// <summary>
    /// Ends on the sign in page, also when the NAS cannot be reached. A lost session can show that
    /// page while this still waits for the NAS, and then the next user may have begun to sign in.
    /// </summary>
    public async Task SignOutAsync()
    {
        var attempts = _attempts;
        var left = await ClearSessionAsync();
        try { await _client.Account(async c => { await c.SignOut(); return true; }); }
        catch (Exception) { }
        if (attempts != _attempts) return;
        Password = OtpCode = "";
        ShowOtp = false;
        Message = left;
        Stage = SignInStage.Ready;
    }

    /// <summary>The user goes on at once. Saving the secrets may wait for a question of the system.</summary>
    private async Task AcceptAsync(string host, Session session, bool remember)
    {
        // Only the settings know the session of the account before, for example after a start without the NAS.
        var (oldHost, oldName) = (_settings.Host, _settings.Username);
        _account = (host, session.username);
        (_settings.Host, _settings.Username, _settings.RememberMe) = (host, session.username, remember);
        _settings.SessionActive = remember;
        _settings.Save();
        Password = OtpCode = "";
        ShowOtp = false;
        Stage = SignInStage.SignedIn;

        // Best effort: without the secrets the user signs in again next time, and ones that
        // could not be removed are not used while RememberMe and SessionActive are off.
        // The device token stands in for the two-factor code, so it follows the same choice.
        // All in one piece, so that a sign out right after this comes last and removes it.
        Session? old = null;
        byte[]? pin = null;
        await TryStoreAsync(() =>
        {
            if (oldHost.Length > 0 && HostProblem(oldHost) is null)
                Try(() => (old, pin) = (_secrets.LoadSession(CleanHost(oldHost), oldName), _secrets.LoadCertificate(CleanHost(oldHost))));
            if (oldHost.Length > 0 && (oldHost, oldName) != (host, session.username)) Try(() => _secrets.ClearSession(oldHost, oldName));
            if (remember)
            {
                if (session.deviceDid is { Length: > 0 } token) Try(() => _secrets.SaveDeviceToken(host, session.username, token));
                Try(() => _secrets.SaveSession(host, session));
            }
            else
            {
                Try(() => _secrets.ClearSession(host, session.username));
                Try(() => _secrets.ClearDeviceToken(host, session.username));
            }
        });
        // A remembered session that this sign in replaces would stay open on its NAS until it expires.
        // In the background: that NAS may be away.
        if (old is not null && pin is not null && old.sid != session.sid) _ = EndAsync(Pinned(CleanHost(oldHost), pin), old);
    }

    private static void Try(Action action)
    {
        try { action(); }
        catch (Exception) { }
    }

    private async Task EndAsync(Connection connection, Session session)
    {
        try { await _client.Aside(c => c.EndSession(connection, session)); }
        catch (Exception) { }
    }

    private async Task AskForCertificateAsync(string host, bool changed)
    {
        var found = await _client.Account(c => c.FetchCertificate(host));
        _certificateHost = host;
        CertificateChanged = changed;
        Certificate = found;
        Stage = SignInStage.NeedsCertificate;
    }

    /// <summary>
    /// A replaced certificate looks like a network failure. Look at what the
    /// server presents now and ask again when it is not the approved one.
    /// </summary>
    private async Task<bool> IsCertificateChangedAsync(string host, byte[] pin)
    {
        CertInfo found;
        try { found = await _client.Account(c => c.FetchCertificate(host)); }
        catch (Exception) { return false; }
        if (found.der.AsSpan().SequenceEqual(pin)) return false;
        _certificateHost = host;
        CertificateChanged = true;
        Certificate = found;
        Stage = SignInStage.NeedsCertificate;
        return true;
    }

    /// <summary>Returns a warning when something of the session stays behind.</summary>
    private async Task<string?> ClearSessionAsync()
    {
        var (host, username) = _account;
        _settings.SessionActive = false;
        var saved = _settings.Save();
        if (await TryStoreAsync(() => _secrets.ClearSession(host, username))) return null;
        return saved
            ? $"You are signed out, but {Words.SecretStore} did not remove the old session. It will not be used again."
            : "The saved session could not be removed. " + Words.RemoveSecrets;
    }

    // The store of the system may ask the user something first, for example the password of a
    // locked keyring, and wait for the answer. So never on the thread of the window, and one
    // after the other: a removal that waits must not take away what a later sign in saved.

    private sealed class StoreException(Exception inner) : Exception(null, inner);
    private static readonly string StoreProblem = $"Could not read {Words.SecretStore}. It may be locked. Unlock it and try again.";
    private Task _lastStoreWork = Task.CompletedTask;

    private Task<T> StoreAsync<T>(Func<T> work)
    {
        var before = _lastStoreWork;
        var mine = Task.Run(async () =>
        {
            await before.ConfigureAwait(ConfigureAwaitOptions.SuppressThrowing);
            try { return work(); }
            catch (Exception e) { throw new StoreException(e); }
        });
        _lastStoreWork = mine;
        return mine;
    }

    private async Task<bool> TryStoreAsync(Action work)
    {
        try { await StoreAsync(() => { work(); return true; }); return true; }
        catch (StoreException) { return false; }
    }

    private void Fail(string message)
    {
        Message = message;
        Stage = SignInStage.Ready;
    }

    private static Connection Pinned(string host, byte[] pin) => new(host, true, pin, false);
}
