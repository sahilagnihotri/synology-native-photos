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

    /// <summary>Runs the call on a thread of its own and says whether it gave the thread back while the store waits.</summary>
    private async Task<Task> StartWhileLocked(Func<Task> call)
    {
        _store.Open.Reset();
        var started = Task.Run(() => new[] { call() });
        Assert.Same(started, await Task.WhenAny(started, Task.Delay(5000)));
        var running = (await started)[0];
        await Task.Delay(50);
        return running;
    }

    [Fact]
    public async Task A_locked_store_never_holds_the_window()
    {
        _secrets.SaveCertificate("https://nas:5001", Der);
        _fake.On("SignOut", _ => null).On("RestoreSession", _ => SessionState.Valid);
        var m = Model();
        var running = await StartWhileLocked(m.SubmitAsync);
        Assert.Equal(SignInStage.Busy, m.Stage);
        _store.Open.Set();
        await running;

        m = Model();
        running = await StartWhileLocked(m.RestoreAsync);
        Assert.Equal(SignInStage.Busy, m.Stage); // the page shows that something goes on
        _store.Open.Set();
        await running;
        Assert.Equal(SignInStage.SignedIn, m.Stage);

        running = await StartWhileLocked(() => { m.SessionLost(); return Task.CompletedTask; });
        Assert.Equal(SignInStage.Ready, m.Stage);
        _store.Open.Set();
        await m.SubmitAsync(); // waits for the removal, so the new session stays
        Assert.NotNull(_secrets.LoadSession("https://nas:5001", "me"));

        running = await StartWhileLocked(m.SignOutAsync);
        Assert.False(running.IsCompleted);
        _store.Open.Set();
        await running;
        Assert.Null(_secrets.LoadSession("https://nas:5001", "me"));
    }

    [Fact]
    public async Task Approving_a_certificate_with_a_locked_store_does_not_hold_the_window()
    {
        var m = Model();
        await m.SubmitAsync();
        var running = await StartWhileLocked(m.ApproveCertificateAsync);
        Assert.Equal(SignInStage.Busy, m.Stage);
        Assert.Equal(0, _fake.Count("Login")); // nothing is sent before it is saved
        _store.Open.Set();
        await running;
        Assert.Equal(SignInStage.SignedIn, m.Stage);
    }

    [Fact]
    public async Task The_photos_are_there_while_the_store_still_waits_and_a_sign_out_then_removes_all()
    {
        _secrets.SaveCertificate("https://nas:5001", Der);
        _fake.On("SignOut", _ => null).On("Login", _ => { _store.Open.Reset(); return new Session("sid", "token", "me", "device"); });
        var m = Model();
        var signIn = m.SubmitAsync();
        for (var i = 0; i < 100 && m.Stage != SignInStage.SignedIn; i++) await Task.Delay(20);
        Assert.Equal(SignInStage.SignedIn, m.Stage);
        Assert.False(signIn.IsCompleted);
        var signOut = m.SignOutAsync();
        _store.Open.Set();
        await Task.WhenAll(signIn, signOut);
        Assert.Null(_secrets.LoadSession("https://nas:5001", "me"));
        Assert.Equal(SignInStage.Ready, m.Stage);
    }

    [Fact]
    public async Task A_store_that_stays_locked_is_named_and_can_be_tried_again()
    {
        _secrets.SaveCertificate("https://nas:5001", Der);
        await Model().SubmitAsync();
        _fake.On("RestoreSession", _ => SessionState.Valid);
        _store.FailRead = true;
        var m = Model();
        Assert.False(await m.RestoreAsync());
        Assert.Contains(Words.SecretStore, m.Message);
        Assert.True(m.CanRetry);
        await m.SubmitAsync();
        Assert.Contains(Words.SecretStore, m.Message);
        Assert.Equal(1, _fake.Count("Login")); // not without looking for the approved certificate
        _store.FailRead = false;
        Assert.True(await m.RestoreAsync());
    }

    [Fact]
    public async Task A_certificate_that_could_not_be_saved_sends_nothing()
    {
        var m = Model();
        await m.SubmitAsync();
        _store.FailWrite = true;
        await m.ApproveCertificateAsync();
        Assert.Equal((SignInStage.Ready, null), (m.Stage, m.Certificate));
        Assert.Contains("Could not save the certificate", m.Message);
        Assert.Equal(0, _fake.Count("Login"));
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

    [Theory, InlineData(true), InlineData(false)]
    public async Task A_sign_out_that_ends_late_leaves_the_next_user_alone(bool known)
    {
        _secrets.SaveCertificate("https://nas:5001", Der);
        if (known) _secrets.SaveCertificate("https://other:5001", Der);
        var nas = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        _fake.On("Login", a => new Session("sid of " + a[1], "token", (string)a[1]!, "device")).On("SignOut", _ => nas.Task);
        var m = Model();
        await m.SubmitAsync();
        var signOut = m.SignOutAsync();
        for (var i = 0; i < 100 && _fake.Count("SignOut") == 0; i++) await Task.Delay(20);
        m.SessionLost(); // a call of the first user was refused meanwhile
        Assert.Equal(SignInStage.Ready, m.Stage);

        (m.Host, m.Username, m.Password) = ("other:5001", "ben", "pw");
        await m.SubmitAsync();
        var stage = known ? SignInStage.SignedIn : SignInStage.NeedsCertificate;
        Assert.Equal(stage, m.Stage);
        Assert.False(signOut.IsCompleted);
        nas.SetResult();
        await signOut;
        Assert.Equal((stage, null), (m.Stage, m.Message));
        if (!known) await m.ApproveCertificateAsync(); // with the password typed before

        Assert.Equal(SignInStage.SignedIn, m.Stage);
        Assert.Equal("sid of ben", _secrets.LoadSession("https://other:5001", "ben")?.sid);
        Assert.Null(_secrets.LoadSession("https://nas:5001", "me"));
        Assert.True(_settings.SessionActive);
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

#if WINDOWS // elsewhere an open file can be deleted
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
#endif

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
}
