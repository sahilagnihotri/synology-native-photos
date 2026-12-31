using MySynologyPhotos.Auth;

namespace MySynologyPhotos.Tests;

public class SignInTests
{
    private static readonly byte[] Der = [1, 2, 3], OtherDer = [9, 9];
    private readonly MemorySecrets _store = new();
    private readonly AppSettings _settings = new();
    private readonly IPhotosCore _core;
    private readonly FakeCore _fake;
    private readonly AccountSecrets _secrets;

    public SignInTests()
    {
        (_core, _fake) = FakeCore.Create();
        _secrets = new(_store);
        _fake.On("FetchCertificate", _ => new CertInfo(Der, "aa", "nas"))
             .On("Login", _ => new Session("sid", "token", "me", "device"));
    }

    private SignInModel Model() => new(Make.Client(_core), _secrets, _settings) { Host = "nas:5001", Username = "me", Password = "pw" };

    [Fact]
    public async Task Nothing_is_sent_before_the_certificate_is_approved()
    {
        var m = Model();
        await m.SubmitAsync();
        Assert.Equal(SignInStage.NeedsCertificate, m.Stage);
        Assert.Equal(0, _fake.Count("Login"));

        await m.ApproveCertificateAsync();
        Assert.Equal(SignInStage.SignedIn, m.Stage);
        var connection = (Connection)_fake.Calls.Single(c => c.Name == "Login").Args[0]!;
        Assert.Equal(Der, connection.pinnedCertDer);
        Assert.False(connection.allowUntrustedTls);
        Assert.True(connection.verifyTls);
        Assert.Equal("https://nas:5001", connection.host);
        Assert.Equal("", m.Password);
    }

    [Fact]
    public async Task Rejecting_the_certificate_sends_nothing_and_stores_nothing()
    {
        var m = Model();
        await m.SubmitAsync();
        m.RejectCertificate();
        await m.ApproveCertificateAsync();
        Assert.Equal(0, _fake.Count("Login"));
        Assert.Empty(_store.Items);
    }

    [Fact]
    public async Task An_approval_does_not_carry_over_to_an_edited_address()
    {
        var m = Model();
        await m.SubmitAsync();
        m.Host = "other:5001";
        await m.ApproveCertificateAsync();
        Assert.Equal(0, _fake.Count("Login"));
        Assert.Empty(_store.Items);
    }

    [Theory]
    [InlineData("http://nas:5001"), InlineData("HTTP://nas"), InlineData("ftp://nas"), InlineData(""), InlineData("https://")]
    [InlineData("https://user:pw@nas"), InlineData("nas/path"), InlineData("nas:99999")]
    public async Task An_address_that_is_not_plain_https_is_refused(string host)
    {
        var m = Model();
        m.Host = host;
        await m.SubmitAsync();
        Assert.Equal(SignInStage.Ready, m.Stage);
        Assert.NotNull(m.Message);
        Assert.Empty(_fake.Calls);
    }

    [Theory]
    [InlineData("nas"), InlineData("HTTPS://nas:5001/"), InlineData(" 192.168.1.10:5001 "), InlineData("[::1]:5001")]
    public void Usual_addresses_are_accepted(string host)
    {
        Assert.Null(SignInModel.HostProblem(host));
        Assert.StartsWith("https://", SignInModel.CleanHost(host));
    }

    [Fact]
    public async Task The_code_is_asked_for_and_then_sent()
    {
        _secrets.SaveCertificate("https://nas:5001", Der);
        _fake.On("Login", a => a[3] is null ? throw new CoreException.OtpRequired() : new Session("sid", null, "me", "device"));
        var m = Model();
        await m.SubmitAsync();
        Assert.True(m.ShowOtp);
        m.OtpCode = " 123456 ";
        await m.SubmitAsync();
        Assert.Equal(SignInStage.SignedIn, m.Stage);
        Assert.Equal("123456", _fake.Calls.Last().Args[3]);
        Assert.Equal("device", _secrets.LoadDeviceToken("https://nas:5001", "me"));
    }

    [Fact]
    public async Task A_trusted_device_token_is_reused()
    {
        _secrets.SaveCertificate("https://nas:5001", Der);
        _secrets.SaveDeviceToken("https://nas:5001", "me", "trusted");
        await Model().SubmitAsync();
        Assert.Equal("trusted", _fake.Calls.Single(c => c.Name == "Login").Args[4]);
    }

    [Fact]
    public async Task A_replaced_certificate_is_shown_as_changed_and_not_trusted()
    {
        _secrets.SaveCertificate("https://nas:5001", OtherDer);
        _fake.On("Login", _ => throw new CoreException.Network("tls"));
        var m = Model();
        await m.SubmitAsync();
        Assert.Equal(SignInStage.NeedsCertificate, m.Stage);
        Assert.True(m.CertificateChanged);
        Assert.Equal(OtherDer, _secrets.LoadCertificate("https://nas:5001"));
    }

    [Fact]
    public async Task A_network_problem_with_the_same_certificate_is_just_that()
    {
        _secrets.SaveCertificate("https://nas:5001", Der);
        _fake.On("Login", _ => throw new CoreException.Network("down"));
        var m = Model();
        await m.SubmitAsync();
        Assert.Equal(SignInStage.Ready, m.Stage);
        Assert.Contains("down", m.Message);
    }

    [Theory, InlineData(true), InlineData(false)]
    public async Task The_session_is_kept_only_when_asked(bool remember)
    {
        _secrets.SaveCertificate("https://nas:5001", Der);
        var m = Model();
        m.RememberMe = remember;
        await m.SubmitAsync();
        Assert.Equal(remember, _secrets.LoadSession("https://nas:5001", "me") is not null);
        Assert.Equal(remember, _secrets.LoadDeviceToken("https://nas:5001", "me") is not null);
    }

    [Fact]
    public async Task Turning_remember_me_off_removes_an_older_device_token()
    {
        _secrets.SaveCertificate("https://nas:5001", Der);
        _secrets.SaveDeviceToken("https://nas:5001", "me", "old");
        var m = Model();
        m.RememberMe = false;
        await m.SubmitAsync();
        Assert.Null(_fake.Calls.Last().Args[4]); // and it was not used either
        Assert.Null(_secrets.LoadDeviceToken("https://nas:5001", "me"));
    }

    [Fact]
    public async Task A_session_that_could_not_be_removed_is_not_used_after_sign_out()
    {
        _secrets.SaveCertificate("https://nas:5001", Der);
        _fake.On("SignOut", _ => null).On("RestoreSession", _ => SessionState.Valid);
        var m = Model();
        await m.SubmitAsync();
        _store.FailDelete = true;
        await m.SignOutAsync();
        Assert.Contains("did not remove", m.Message);
        Assert.NotNull(_secrets.LoadSession("https://nas:5001", "me"));
        _store.FailDelete = false;
        Assert.False(await Model().RestoreAsync());
        Assert.Null(_secrets.LoadSession("https://nas:5001", "me")); // removed at the next start
    }

    [Theory, InlineData(SessionState.Valid, true), InlineData(SessionState.Expired, false)]
    public async Task A_remembered_session_continues_while_the_NAS_accepts_it(SessionState state, bool expected)
    {
        _secrets.SaveCertificate("https://nas:5001", Der);
        await Model().SubmitAsync();
        _fake.On("RestoreSession", _ => state);
        var m = Model();
        Assert.Equal(expected, await m.RestoreAsync());
        Assert.Equal(expected ? SignInStage.SignedIn : SignInStage.Ready, m.Stage);
        Assert.Equal(Der, ((Connection)_fake.Calls.Last().Args[0]!).pinnedCertDer);
    }

    [Fact]
    public async Task An_unreachable_NAS_keeps_the_remembered_session()
    {
        _secrets.SaveCertificate("https://nas:5001", Der);
        await Model().SubmitAsync();
        _fake.On("RestoreSession", _ => throw new CoreException.Network("down"));
        var m = Model();
        Assert.False(await m.RestoreAsync());
        Assert.NotNull(_secrets.LoadSession("https://nas:5001", "me"));
        Assert.True(m.CanRetry);
        _fake.On("RestoreSession", _ => SessionState.Valid);
        Assert.True(await m.RestoreAsync()); // "Try again", without the password
        Assert.Equal((false, null, SignInStage.SignedIn), (m.CanRetry, m.Message, m.Stage));
    }

    [Fact]
    public async Task An_expired_session_or_a_new_sign_in_offers_no_retry()
    {
        _secrets.SaveCertificate("https://nas:5001", Der);
        await Model().SubmitAsync();
        _fake.On("RestoreSession", _ => SessionState.Expired);
        var m = Model();
        await m.RestoreAsync();
        Assert.False(m.CanRetry);
        _fake.On("RestoreSession", _ => throw new CoreException.Network("down"));
        await m.RestoreAsync();
        Assert.True(m.CanRetry);
        _fake.On("Login", _ => throw new CoreException.Network("down"));
        await m.SubmitAsync();
        Assert.False(m.CanRetry);
    }

    [Theory, InlineData("other:5001", "me"), InlineData("nas:5001", "ben")]
    public async Task Another_account_or_address_leaves_no_session_of_the_one_before(string host, string user)
    {
        foreach (var known in new[] { "https://nas:5001", "https://other:5001" }) _secrets.SaveCertificate(known, Der);
        _fake.On("Login", a => new Session("sid", "token", (string)a[1]!, "device")).On("SignOut", _ => null);
        await Model().SubmitAsync();
        _fake.On("RestoreSession", _ => throw new CoreException.Network("down"));
        var m = Model();
        await m.RestoreAsync();
        (m.Host, m.Username) = (host, user);
        await m.SubmitAsync();
        Assert.Null(_secrets.LoadSession("https://nas:5001", "me"));
        Assert.NotNull(_secrets.LoadSession($"https://{host}", user));
        await m.SignOutAsync();
        Assert.DoesNotContain(_store.Items.Keys, k => k.Contains("session"));
    }

    [Theory, InlineData("other:5001", "me"), InlineData("nas:5001", "ben"), InlineData("nas:5001", "me")]
    public async Task A_replaced_session_is_ended_on_its_own_NAS(string host, string user)
    {
        _secrets.SaveCertificate("https://nas:5001", Der);
        _secrets.SaveCertificate("https://other:5001", OtherDer);
        await Model().SubmitAsync();
        var ended = new TaskCompletionSource<(Connection To, Session Old)>(TaskCreationOptions.RunContinuationsAsynchronously);
        _fake.On("RestoreSession", _ => throw new CoreException.Network("down"))
             .On("Login", a => new Session("new", "token", (string)a[1]!, "device"))
             .On("EndSession", a => { ended.TrySetResult(((Connection)a[0]!, (Session)a[1]!)); throw new CoreException.Network("down"); });
        var m = Model();
        await m.RestoreAsync();
        (m.Host, m.Username) = (host, user);
        await m.SubmitAsync();
        Assert.Equal((SignInStage.SignedIn, null), (m.Stage, m.Message));
        var (to, old) = await ended.Task.WaitAsync(TimeSpan.FromSeconds(5));
        Assert.Equal(("https://nas:5001", "sid", "me"), (to.host, old.sid, old.username));
        Assert.Equal(Der, to.pinnedCertDer);
        Assert.Equal("new", _secrets.LoadSession($"https://{host}", user)?.sid);
    }

    [Fact]
    public async Task The_same_session_given_again_is_not_ended()
    {
        _secrets.SaveCertificate("https://nas:5001", Der);
        _fake.On("EndSession", _ => null);
        await Model().SubmitAsync();
        await Model().SubmitAsync(); // the NAS answers with the same session
        await Task.Delay(200);
        Assert.Equal(0, _fake.Count("EndSession"));
    }

    [Fact]
    public async Task A_late_refusal_of_the_old_session_does_not_end_the_new_one()
    {
        var client = Make.Client(_core);
        var lost = 0;
        client.SessionLost += () => lost++;
        var old = new TaskCompletionSource<Person[]>(TaskCreationOptions.RunContinuationsAsynchronously);
        _fake.On("FetchPeople", _ => old.Task);
        var slow = client.Remote(c => c.FetchPeople(0, 1));
        await client.Account(c => c.Login(null!, "", "", null, null));
        old.SetException(new CoreException.Auth("expired"));
        await Assert.ThrowsAsync<CoreException.Auth>(() => slow);
        Assert.Equal(0, lost);
    }

    [Fact]
    public async Task Sign_out_forgets_the_session_even_when_the_NAS_is_unreachable()
    {
        _secrets.SaveCertificate("https://nas:5001", Der);
        var m = Model();
        await m.SubmitAsync();
        m.Host = "edited";
        _fake.On("SignOut", _ => throw new CoreException.Network("down"));
        await m.SignOutAsync();
        Assert.Equal(SignInStage.Ready, m.Stage);
        Assert.Null(_secrets.LoadSession("https://nas:5001", "me"));
    }

    [Fact]
    public async Task A_refused_session_in_use_raises_SessionLost_but_a_failed_sign_in_does_not()
    {
        var client = Make.Client(_core);
        var lost = 0;
        client.SessionLost += () => lost++;
        _fake.On("Login", _ => throw new CoreException.Auth("bad")).On("FetchPeople", _ => throw new CoreException.Auth("expired"));
        await Assert.ThrowsAsync<CoreException.Auth>(() => client.Account(c => c.Login(null!, "", "", null, null)));
        Assert.Equal(0, lost);
        await Assert.ThrowsAsync<CoreException.Auth>(() => client.Remote(c => c.FetchPeople(0, 1)));
        Assert.Equal(1, lost);
    }

    [Fact]
    public void Uninstall_removes_the_rest_when_one_file_is_in_use()
    {
        var root = Directory.CreateTempSubdirectory("msp-tests-").FullName;
        try
        {
            var paths = AppPaths.Under(root);
            paths.Create();
            var photo = Path.Combine(paths.Cache, "opened.jpg");
            File.WriteAllText(photo, "");
            File.SetAttributes(photo, FileAttributes.ReadOnly);
            File.WriteAllText(paths.Settings, "{}");
            using (File.Open(Path.Combine(paths.Database, "index"), FileMode.Create, FileAccess.Write, FileShare.None))
                Assert.Throws<IOException>(paths.Remove);
            Assert.False(File.Exists(photo));
            Assert.False(File.Exists(paths.Settings));
            paths.Remove();
            Assert.False(Directory.Exists(root));
        }
        finally { if (Directory.Exists(root)) Directory.Delete(root, recursive: true); }
    }

    [Fact]
    public void Uninstall_removes_only_the_files_of_the_app()
    {
        var root = Directory.CreateTempSubdirectory("msp-tests-").FullName;
        try
        {
            var paths = AppPaths.Under(root);
            paths.Create();
            File.WriteAllText(Path.Combine(paths.Cache, "a"), "");
            File.WriteAllText(paths.Settings, "{}");
            File.WriteAllText(Path.Combine(root, "mine.txt"), "");
            paths.Remove();
            Assert.Equal(["mine.txt"], Directory.EnumerateFileSystemEntries(root).Select(Path.GetFileName));
            File.Delete(Path.Combine(root, "mine.txt"));
            paths.Remove();
            Assert.False(Directory.Exists(root));
            paths.Remove(); // nothing there is fine
        }
        finally { if (Directory.Exists(root)) Directory.Delete(root, recursive: true); }
    }

    /// <summary>The real Credential Manager, under a name of its own that is removed again.</summary>
    [Fact]
    public void Credential_manager_keeps_small_and_large_values()
    {
        // Windows mixes up entries when two processes write at once, so runs of this test take turns.
        using var turn = new Mutex(false, @"Local\MySynologyPhotos.Tests.Credentials");
        try { Assert.True(turn.WaitOne(TimeSpan.FromSeconds(60))); } catch (AbandonedMutexException) { }
        var name = $"MySynologyPhotos.Tests.{Guid.NewGuid():N}";
        var (store, other) = (new CredentialManagerStore(name), new CredentialManagerStore(name + "2"));
        try
        {
            foreach (var size in new[] { 0, 10, 2556, 2557, 2560, 9000 })
            {
                var value = new byte[size];
                Random.Shared.NextBytes(value);
                store.Write("x", value);
                Assert.Equal(value, store.Read("x"));
            }
            store.Write("x", [1]);
            Assert.Equal([1], store.Read("x")!);
            store.Write("x", new byte[9000]);
            store.Write("xy", [3]);
            store.Delete("x");
            Assert.Null(store.Read("x"));
            Assert.Equal([3], store.Read("xy")!); // a longer name is another value

            store.Write("y", new byte[6000]);
            other.Write("x", [2]);
            store.DeleteAll();
            Assert.Null(store.Read("x"));
            Assert.Null(store.Read("y"));
            Assert.Equal([2], other.Read("x")!);
        }
        finally
        {
            other.DeleteAll();
            store.DeleteAll();
            var left = store.Read("x");
            turn.ReleaseMutex();
            Assert.Null(left);
        }
    }
}
