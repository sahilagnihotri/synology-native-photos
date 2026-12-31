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
        var host = CleanHost(Host);

        Stage = SignInStage.Busy;
        CanRetry = false;
        Message = null;
        Certificate = null;
        CertificateChanged = false;
        try
        {
            if (_secrets.LoadCertificate(host) is not { } pin) { await AskForCertificateAsync(host, false); return; }
            Session session;
            try
            {
                var otp = ShowOtp && OtpCode.Trim().Length > 0 ? OtpCode.Trim() : null;
                var device = RememberMe ? _secrets.LoadDeviceToken(host, username) : null;
                session = await _client.Account(c => c.Login(
                    Pinned(host, pin), username, Password, otp, device));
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
            Accept(host, session);
        }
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
        try { _secrets.SaveCertificate(_certificateHost, certificate.der); }
        catch (Exception) { Fail("Could not save the certificate in Windows Credential Manager."); return; }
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
        if (!_settings.SessionActive && _settings.Host.Length > 0) // a removal that failed at sign out gets another chance
            Try(() => _secrets.ClearSession(_settings.Host, _settings.Username));
        if (!_settings.RememberMe || !_settings.SessionActive || _settings.Host.Length == 0 || HostProblem(_settings.Host) is not null) return false;
        var (host, username) = (CleanHost(_settings.Host), _settings.Username);
        try
        {
            if (_secrets.LoadSession(host, username) is not { } session || _secrets.LoadCertificate(host) is not { } pin) return false;
            Stage = SignInStage.Busy;
            Message = null;
            if (await _client.Account(c => c.RestoreSession(Pinned(host, pin), session)) == SessionState.Valid)
            {
                _account = (host, username);
                Stage = SignInStage.SignedIn;
                return true;
            }
            Fail("Your session expired. Sign in again.");
        }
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
        ClearSession();
        Fail("Your session expired. Sign in again.");
    }

    /// <summary>Always ends on the sign in page, also when the NAS cannot be reached.</summary>
    public async Task SignOutAsync()
    {
        var left = ClearSession();
        try { await _client.Account(async c => { await c.SignOut(); return true; }); }
        catch (Exception) { }
        Password = OtpCode = "";
        ShowOtp = false;
        Message = left;
        Stage = SignInStage.Ready;
    }

    private void Accept(string host, Session session)
    {
        // Only the settings know the session of the account before, for example after a start without the NAS.
        EndReplaced(session.sid);
        if (_settings.Host.Length > 0 && (_settings.Host, _settings.Username) != (host, session.username))
            Try(() => _secrets.ClearSession(_settings.Host, _settings.Username));
        // Best effort: without the secrets the user signs in again next time, and ones that
        // could not be removed are not used while RememberMe and SessionActive are off.
        // The device token stands in for the two-factor code, so it follows the same choice.
        if (RememberMe)
        {
            if (session.deviceDid is { Length: > 0 } token) Try(() => _secrets.SaveDeviceToken(host, session.username, token));
            Try(() => _secrets.SaveSession(host, session));
        }
        else
        {
            Try(() => _secrets.ClearSession(host, session.username));
            Try(() => _secrets.ClearDeviceToken(host, session.username));
        }
        _account = (host, session.username);
        (_settings.Host, _settings.Username, _settings.RememberMe) = (host, session.username, RememberMe);
        _settings.SessionActive = RememberMe;
        _settings.Save();
        Password = OtpCode = "";
        ShowOtp = false;
        Stage = SignInStage.SignedIn;
    }

    /// <summary>
    /// A remembered session that this sign in replaces would stay open on its NAS until it expires.
    /// Best effort in the background: that NAS may be away, and the user should not wait for it.
    /// </summary>
    private void EndReplaced(string newSid)
    {
        if (_settings.Host.Length == 0 || HostProblem(_settings.Host) is not null) return;
        var host = CleanHost(_settings.Host);
        Session? old = null;
        byte[]? pin = null;
        Try(() => (old, pin) = (_secrets.LoadSession(host, _settings.Username), _secrets.LoadCertificate(host)));
        if (old is null || pin is null || old.sid == newSid) return;
        _ = EndAsync(Pinned(host, pin), old);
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
    private string? ClearSession()
    {
        _settings.SessionActive = false;
        var saved = _settings.Save();
        if (Try(() => _secrets.ClearSession(_account.Host, _account.Username))) return null;
        return saved
            ? "You are signed out, but Windows Credential Manager did not remove the old session. It will not be used again."
            : "The saved session could not be removed. Open Credential Manager in Windows and delete the MySynologyPhotos entries.";
    }

    private static bool Try(Action action)
    {
        try { action(); return true; }
        catch (Exception) { return false; }
    }

    private void Fail(string message)
    {
        Message = message;
        Stage = SignInStage.Ready;
    }

    private static Connection Pinned(string host, byte[] pin) => new(host, true, pin, false);
}
