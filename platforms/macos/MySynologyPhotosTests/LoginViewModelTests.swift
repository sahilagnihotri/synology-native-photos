import Testing
import Foundation
import PhotosCore
@testable import MySynologyPhotos

@MainActor
struct LoginViewModelTests {
    /// Uses a fresh `UserDefaults` suite per test so `LoginPreferencesStore`
    /// reads/writes never leak between tests, into `.standard` (the real
    /// app's defaults), or depend on ordering. Every test that reaches
    /// `submit()` (which unconditionally saves prefill) must go through
    /// `makeModel` so this suite is the one that gets written to, and must
    /// tear it down with `removePersistentDomain` when done.
    private func freshDefaults() -> (suiteName: String, defaults: UserDefaults) {
        let suite = "com.synologynativephotos.tests.\(UUID().uuidString)"
        return (suite, UserDefaults(suiteName: suite)!)
    }

    /// Removes every key from the given suite's persistent domain. Call in
    /// a `defer` right after `freshDefaults()` so a fresh suite never
    /// outlives its test.
    private func teardown(_ suiteName: String) {
        UserDefaults.standard.removePersistentDomain(forName: suiteName)
    }

    /// `defaults` has no default value on purpose: every call site must
    /// pass an isolated suite (from `freshDefaults()`) rather than
    /// silently falling back to `.standard`, which is exactly the bug
    /// this file guards against.
    private func makeModel(fake: FakePhotosCore, defaults: UserDefaults) -> LoginFormModel {
        let auth = AuthStateMachine(client: fake)
        return LoginFormModel(auth: auth, client: fake, defaults: defaults, prefs: .empty)
    }

    @Test func syncShowsOtpFieldOnNeedsOtp() {
        let (suiteName, defaults) = freshDefaults()
        defer { teardown(suiteName) }
        let m = makeModel(fake: FakePhotosCore(), defaults: defaults)
        m.sync(with: .needsOtp(username: "photo"))
        #expect(m.showOtp == true)
        #expect(m.errorText?.localizedCaseInsensitiveContains("code") == true)
    }

    @Test func syncShowsErrorOnInvalid() {
        let (suiteName, defaults) = freshDefaults()
        defer { teardown(suiteName) }
        let m = makeModel(fake: FakePhotosCore(), defaults: defaults)
        m.sync(with: .invalid(message: "bad password"))
        #expect(m.errorText == "bad password")
        #expect(m.showOtp == false)
    }

    @Test func syncClearsErrorOnValid() {
        let (suiteName, defaults) = freshDefaults()
        defer { teardown(suiteName) }
        let m = makeModel(fake: FakePhotosCore(), defaults: defaults)
        m.errorText = "stale"
        m.sync(with: .valid(Session(sid: "S", synoToken: nil, username: "photo", deviceDid: nil)))
        #expect(m.errorText == nil)
    }

    @Test func defaultsAreRememberMeOnInsecureOff() {
        let (suiteName, defaults) = freshDefaults()
        defer { teardown(suiteName) }
        let m = makeModel(fake: FakePhotosCore(), defaults: defaults)
        #expect(m.rememberMe == true)
        #expect(m.allowUntrustedTls == false)
    }

    // MARK: - Cert approval (trust-on-first-use)

    /// The core scenario from the brief: fetch -> show fingerprint -> user
    /// approves -> pin stored in the Keychain -> used as the `Connection`
    /// pin for the login that follows.
    @Test func submitFetchesCertShowsFingerprintApprovePinsAndLogsIn() async throws {
        let host = "https://tofu-test.local:5001"
        let (suiteName, defaults) = freshDefaults()
        defer {
            try? KeychainCertPin.clear(host: host)
            teardown(suiteName)
        }

        let fake = FakePhotosCore()
        fake.fetchCertificateResult = .success(
            CertInfo(der: Data([1, 2, 3, 4]), sha256Hex: "AB:CD:EF", subject: "CN=tofu-test.local"))
        fake.loginResult = .success(Session(sid: "S1", synoToken: nil, username: "photo", deviceDid: nil))

        let m = makeModel(fake: fake, defaults: defaults)
        m.host = host; m.username = "photo"; m.password = "pw"

        // First submit: no pin stored yet, so it must stop at the
        // approval prompt without ever calling login.
        await m.submit()
        guard case .needsApproval(let info) = m.cert.phase else {
            Issue.record("expected needsApproval, got \(m.cert.phase)")
            return
        }
        #expect(info.sha256Hex == "AB:CD:EF")
        #expect(info.subject == "CN=tofu-test.local")
        #expect(fake.loginCallCount == 0)

        // Approve and retry: now the pin is stored and login proceeds
        // using it as `Connection.pinnedCertDer`.
        await m.approveCertAndRetry()

        #expect(fake.loginCallCount == 1)
        #expect(fake.lastLoginConnection?.pinnedCertDer == Data([1, 2, 3, 4]))
        #expect(try KeychainCertPin.load(host: host) == Data([1, 2, 3, 4]))
        guard case .valid(let session) = m.auth.phase else {
            Issue.record("expected valid phase after approved login")
            return
        }
        #expect(session.sid == "S1")
    }

    /// R4-3: under the unit test host the pin store must live in a temporary
    /// directory, never in the real Application Support pins folder.
    @Test func pinStoreIsIsolatedFromRealApplicationSupportUnderTests() throws {
        let host = "https://pin-isolation-\(UUID().uuidString).invalid:5001"
        defer { try? KeychainCertPin.clear(host: host) }
        try KeychainCertPin.save(der: Data([4, 2]), host: host)

        let realPins = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("SynologyNativePhotos/pins", isDirectory: true)
        let realFiles = (try? FileManager.default.contentsOfDirectory(atPath: realPins.path)) ?? []
        let encoded = host.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? host
        #expect(!realFiles.contains("\(encoded).der"), "a test pin reached the real pin store")
        #expect(try KeychainCertPin.load(host: host) == Data([4, 2]))
    }

    /// Regression test for the real-NAS bug: typing a Tailscale MagicDNS
    /// host (e.g. `nas.example.ts.net`) whose certificate's subject
    /// names a completely different, unreachable public DDNS hostname (e.g.
    /// `nas.example.com`) must never cause the app to connect to, pin,
    /// fetch a second certificate from, or log in against the SUBJECT. The
    /// subject is display-only. Every network-shaped call in this flow
    /// (`fetchCertificate`, the pin's Keychain key, and the login
    /// `Connection.host`) must carry exactly the host the user typed, from
    /// first submit through approval through the login that follows.
    @Test func loginTargetsTypedHostNeverTheCertSubject() async throws {
        let typedHost = "https://pin-test-typed.invalid:5001"
        let subjectHost = "CN=nas.example.com"
        let (suiteName, defaults) = freshDefaults()
        defer {
            try? KeychainCertPin.clear(host: typedHost)
            teardown(suiteName)
        }

        let fake = FakePhotosCore()
        fake.fetchCertificateResult = .success(
            CertInfo(der: Data([5, 5, 5, 5]), sha256Hex: "55:55", subject: subjectHost))
        fake.loginResult = .success(Session(sid: "TS1", synoToken: nil, username: "photo", deviceDid: nil))

        let m = makeModel(fake: fake, defaults: defaults)
        m.host = typedHost; m.username = "photo"; m.password = "pw"

        await m.submit()
        // The very first fetch must be against the typed host, never the
        // (as yet unknown, since it comes back IN the response) subject.
        #expect(fake.lastFetchCertificateHost == typedHost)
        #expect(fake.fetchCertificateCallCount == 1)

        guard case .needsApproval(let info) = m.cert.phase else {
            Issue.record("expected needsApproval, got \(m.cert.phase)")
            return
        }
        #expect(info.subject == subjectHost, "subject is shown for display only")

        await m.approveCertAndRetry()

        // No second fetch: the DER from the first fetch is reused as the pin.
        #expect(fake.fetchCertificateCallCount == 1, "approving must not trigger a second certificate fetch")
        #expect(fake.loginCallCount == 1)
        #expect(fake.lastLoginConnection?.host == typedHost, "login must target the typed host, not the cert subject")
        #expect(fake.lastLoginConnection?.host != subjectHost)
        #expect(fake.lastLoginConnection?.pinnedCertDer == Data([5, 5, 5, 5]))
        #expect(try KeychainCertPin.load(host: typedHost) == Data([5, 5, 5, 5]),
                "the pin must be stored keyed by the typed host, not the subject")
        #expect(try KeychainCertPin.load(host: subjectHost) == nil,
                "nothing should ever be pinned under the subject as a key")
        guard case .valid(let session) = m.auth.phase else {
            Issue.record("expected valid phase after approved login")
            return
        }
        #expect(session.sid == "TS1")
    }

    /// Once a host has a stored pin (from an earlier approval), a fresh
    /// `LoginFormModel`/`CertApprovalViewModel` for the same host must load
    /// it straight into `.approved` with no fetch and no approval prompt.
    @Test func submitSkipsApprovalWhenPinAlreadyStored() async throws {
        let host = "https://tofu-existing.local:5001"
        try KeychainCertPin.save(der: Data([9, 9, 9]), host: host)
        let (suiteName, defaults) = freshDefaults()
        defer {
            try? KeychainCertPin.clear(host: host)
            teardown(suiteName)
        }

        let fake = FakePhotosCore()
        fake.loginResult = .success(Session(sid: "S2", synoToken: nil, username: "photo", deviceDid: nil))

        let m = makeModel(fake: fake, defaults: defaults)
        m.host = host; m.username = "photo"; m.password = "pw"

        await m.submit()

        #expect(fake.fetchCertificateCallCount == 0)
        #expect(fake.loginCallCount == 1)
        #expect(fake.lastLoginConnection?.pinnedCertDer == Data([9, 9, 9]))
    }

    @Test func certFetchFailureShowsErrorWithoutAttemptingLogin() async {
        let host = "https://tofu-unreachable.local:5001"
        let (suiteName, defaults) = freshDefaults()
        defer { teardown(suiteName) }

        let fake = FakePhotosCore()
        fake.fetchCertificateResult = .failure(.Network(message: "could not connect"))

        let m = makeModel(fake: fake, defaults: defaults)
        m.host = host; m.username = "photo"; m.password = "pw"

        await m.submit()

        #expect(fake.loginCallCount == 0)
        #expect(m.errorText != nil)
    }

    // MARK: - Insecure toggle

    @Test func insecureToggleSetsAllowUntrustedTlsOnConnection() async throws {
        let host = "https://insecure-test.local:5001"
        try KeychainCertPin.save(der: Data([1]), host: host) // skip the approval prompt for this test
        let (suiteName, defaults) = freshDefaults()
        defer {
            try? KeychainCertPin.clear(host: host)
            teardown(suiteName)
        }

        let fake = FakePhotosCore()
        fake.loginResult = .success(Session(sid: "S3", synoToken: nil, username: "photo", deviceDid: nil))

        let m = makeModel(fake: fake, defaults: defaults)
        m.host = host; m.username = "photo"; m.password = "pw"
        m.allowUntrustedTls = true

        await m.submit()

        #expect(fake.lastLoginConnection?.allowUntrustedTls == true)
    }

    @Test func insecureToggleDefaultsOffOnConnection() async throws {
        let host = "https://secure-test.local:5001"
        try KeychainCertPin.save(der: Data([1]), host: host)
        let (suiteName, defaults) = freshDefaults()
        defer {
            try? KeychainCertPin.clear(host: host)
            teardown(suiteName)
        }

        let fake = FakePhotosCore()
        fake.loginResult = .success(Session(sid: "S4", synoToken: nil, username: "photo", deviceDid: nil))

        let m = makeModel(fake: fake, defaults: defaults)
        m.host = host; m.username = "photo"; m.password = "pw"

        await m.submit()

        #expect(fake.lastLoginConnection?.allowUntrustedTls == false)
    }

    // MARK: - Remember me

    @Test func rememberMeOnPersistsSessionForRestore() async throws {
        let host = "https://remember-on.local:5001"
        let username = "rememberonuser"
        try KeychainCertPin.save(der: Data([1]), host: host)
        let (suiteName, defaults) = freshDefaults()
        defer {
            try? KeychainCertPin.clear(host: host)
            try? KeychainSID.clear(host: host, username: username)
            teardown(suiteName)
        }

        let fake = FakePhotosCore()
        fake.loginResult = .success(Session(sid: "S5", synoToken: "TOK5", username: username, deviceDid: nil))

        let m = makeModel(fake: fake, defaults: defaults)
        m.host = host; m.username = username; m.password = "pw"
        m.rememberMe = true

        await m.submit()

        let stored = try KeychainSID.load(host: host, username: username)
        #expect(stored?.sid == "S5")

        // A later restore against the same (host, username) must land
        // back on `.valid` using exactly what was persisted.
        let restoreAuth = AuthStateMachine(client: fake)
        await restoreAuth.restore(host: host, username: username)
        guard case .valid(let restored) = restoreAuth.phase else {
            Issue.record("expected valid after restore, got \(restoreAuth.phase)")
            return
        }
        #expect(restored.sid == "S5")
    }

    @Test func rememberMeOffDoesNotPersistSession() async throws {
        let host = "https://remember-off.local:5001"
        let username = "rememberoffuser"
        try KeychainCertPin.save(der: Data([1]), host: host)
        let (suiteName, defaults) = freshDefaults()
        defer {
            try? KeychainCertPin.clear(host: host)
            try? KeychainSID.clear(host: host, username: username)
            teardown(suiteName)
        }

        let fake = FakePhotosCore()
        fake.loginResult = .success(Session(sid: "S6", synoToken: nil, username: username, deviceDid: nil))

        let m = makeModel(fake: fake, defaults: defaults)
        m.host = host; m.username = username; m.password = "pw"
        m.rememberMe = false

        await m.submit()

        // The phase itself is still valid for this run (remember-me only
        // controls whether a *future launch* can restore it).
        guard case .valid = m.auth.phase else {
            Issue.record("expected valid phase for the current run regardless of remember-me")
            return
        }
        #expect(try KeychainSID.load(host: host, username: username) == nil)
    }

    @Test func rememberMeOffClearsAnyPriorStoredSessionForSameAccount() async throws {
        let host = "https://remember-off-clears.local:5001"
        let username = "clearprioruser"
        try KeychainSID.save(Session(sid: "OLD", synoToken: nil, username: username, deviceDid: nil), host: host)
        try KeychainCertPin.save(der: Data([1]), host: host)
        let (suiteName, defaults) = freshDefaults()
        defer {
            try? KeychainCertPin.clear(host: host)
            try? KeychainSID.clear(host: host, username: username)
            teardown(suiteName)
        }

        let fake = FakePhotosCore()
        fake.loginResult = .success(Session(sid: "NEW", synoToken: nil, username: username, deviceDid: nil))

        let m = makeModel(fake: fake, defaults: defaults)
        m.host = host; m.username = username; m.password = "pw"
        m.rememberMe = false

        await m.submit()

        #expect(try KeychainSID.load(host: host, username: username) == nil)
    }

    /// Pinning is server-identity material, not session material: turning
    /// remember-me off must not remove the pin that was just approved.
    @Test func rememberMeOffKeepsCertPin() async throws {
        let host = "https://remember-off-keeps-pin.local:5001"
        let username = "keeppinuser"
        let (suiteName, defaults) = freshDefaults()
        defer {
            try? KeychainCertPin.clear(host: host)
            try? KeychainSID.clear(host: host, username: username)
            teardown(suiteName)
        }

        let fake = FakePhotosCore()
        fake.fetchCertificateResult = .success(
            CertInfo(der: Data([7, 7, 7]), sha256Hex: "77:77", subject: "CN=remember-off-keeps-pin.local"))
        fake.loginResult = .success(Session(sid: "S7", synoToken: nil, username: username, deviceDid: nil))

        let m = makeModel(fake: fake, defaults: defaults)
        m.host = host; m.username = username; m.password = "pw"
        m.rememberMe = false

        await m.submit() // stops at approval
        await m.approveCertAndRetry()

        #expect(try KeychainCertPin.load(host: host) == Data([7, 7, 7]))
        #expect(try KeychainSID.load(host: host, username: username) == nil)
    }

    // MARK: - Device token 2FA

    /// A login that requires OTP and succeeds with `enable_device_token`
    /// must persist the token the core returned on `Session.deviceDid`.
    @Test func otpLoginStoresReturnedDeviceToken() async throws {
        let host = "https://devicetoken-store.local:5001"
        let username = "devicetokenuser"
        try KeychainCertPin.save(der: Data([1]), host: host)
        let (suiteName, defaults) = freshDefaults()
        defer {
            try? KeychainCertPin.clear(host: host)
            try? KeychainSID.clear(host: host, username: username)
            try? KeychainDeviceToken.clear(host: host, username: username)
            teardown(suiteName)
        }

        let fake = FakePhotosCore()
        fake.loginResult = .success(
            Session(sid: "S8", synoToken: nil, username: username, deviceDid: "DEVICE-TOKEN-XYZ"))

        let m = makeModel(fake: fake, defaults: defaults)
        m.host = host; m.username = username; m.password = "pw"
        m.showOtp = true; m.otpCode = "123456"

        await m.submit()

        #expect(try KeychainDeviceToken.load(host: host, username: username) == "DEVICE-TOKEN-XYZ")
    }

    /// On a later login attempt for the same (host, username), the stored
    /// device token must be loaded and sent, and DSM (the fake, standing
    /// in for it) must accept it without requiring an OTP code at all.
    @Test func reLoginSendsStoredDeviceTokenAndSkipsOtp() async throws {
        let host = "https://devicetoken-send.local:5001"
        let username = "devicetokenresend"
        try KeychainCertPin.save(der: Data([1]), host: host)
        try KeychainDeviceToken.save("STORED-TOKEN-1", host: host, username: username)
        let (suiteName, defaults) = freshDefaults()
        defer {
            try? KeychainCertPin.clear(host: host)
            try? KeychainSID.clear(host: host, username: username)
            try? KeychainDeviceToken.clear(host: host, username: username)
            teardown(suiteName)
        }

        let fake = FakePhotosCore()
        // Without the right device token, login would need an OTP; the
        // fake models this exactly like the real DSM contract (see
        // `synology_api::auth::login`'s doc comment): a login attempted
        // with no accepted token, and no OTP either, fails closed.
        fake.loginResult = .failure(.OtpRequired)
        fake.acceptedDeviceToken = "STORED-TOKEN-1"
        fake.deviceTokenLoginResult = .success(
            Session(sid: "S9", synoToken: nil, username: username, deviceDid: "STORED-TOKEN-1"))

        let m = makeModel(fake: fake, defaults: defaults)
        m.host = host; m.username = username; m.password = "pw"
        // Deliberately no OTP typed in and `showOtp` left false: the
        // stored device token alone must be enough.

        await m.submit()

        #expect(fake.lastDeviceToken == .some(.some("STORED-TOKEN-1")))
        #expect(fake.lastOtpCode == .some(.none))
        guard case .valid(let session) = m.auth.phase else {
            Issue.record("expected valid phase, stored device token should have skipped OTP, got \(m.auth.phase)")
            return
        }
        #expect(session.sid == "S9")
    }

    // MARK: - Checks before and after a sign in

    /// A model for a host with an approved certificate. `cleanup` removes all
    /// that the test stored.
    private func pinned(_ name: String, prefs: LoginPreferences = .empty) throws
        -> (m: LoginFormModel, fake: FakePhotosCore, host: String, cleanup: () -> Void) {
        let host = "https://\(name).local:5001"
        try KeychainCertPin.save(der: Data([1]), host: host)
        let (suite, defaults) = freshDefaults()
        let fake = FakePhotosCore()
        fake.loginResult = .success(Session(sid: "NEW", synoToken: nil, username: name, deviceDid: "TOKEN"))
        let m = LoginFormModel(auth: AuthStateMachine(client: fake), client: fake, defaults: defaults, prefs: prefs)
        m.host = host; m.username = name; m.password = "pw"
        return (m, fake, host, {
            try? KeychainCertPin.clear(host: host)
            try? KeychainSID.clear(host: host, username: name)
            try? KeychainDeviceToken.clear(host: host, username: name)
            teardown(suite)
        })
    }

    @Test func nothingIsSentForAnUnusableForm() async throws {
        let t = try pinned("unusable"); defer { t.cleanup() }
        t.m.host = "http://unusable.local:5000"
        await t.m.submit()
        #expect(t.m.errorText?.contains("https") == true)
        t.m.host = t.host; t.m.password = ""
        await t.m.submit()
        #expect(t.m.errorText == "Enter your username and password.")
        #expect(t.fake.loginCallCount == 0)
        #expect(t.fake.fetchCertificateCallCount == 0)
    }

    @Test func aFormMadeAfterTheSessionWasLostSaysSo() async throws {
        let fake = FakePhotosCore()
        let client = PhotosCoreClient(core: fake)
        let auth = AuthStateMachine(client: fake, watch: client.sessionWatch)
        fake.loginResult = .success(Session(sid: "S", synoToken: nil, username: "formlost", deviceDid: nil))
        await auth.attemptLogin(host: "https://h:5001", username: "formlost", password: "pw", otpCode: nil, pinnedCertDer: nil, rememberMe: false)
        client.sessionWatch.refused(in: client.sessionWatch.epoch)
        for _ in 0..<50 { await Task.yield() }
        let (suite, defaults) = freshDefaults()
        defer { teardown(suite) }
        #expect(LoginFormModel(auth: auth, client: fake, defaults: defaults, prefs: .empty).errorText != nil)
    }

    @Test func theFormOffersToTryAnUnreachableNasAgain() async throws {
        let t = try pinned("tryagain"); defer { t.cleanup() }
        try KeychainSID.save(Session(sid: "KEPT", synoToken: nil, username: "tryagain", deviceDid: nil), host: t.host)
        #expect(!t.m.canRetry)
        t.fake.restoreResult = .failure(.Network(message: "timeout"))
        await t.m.auth.restore(host: t.host, username: "tryagain")
        t.m.phaseChanged(to: t.m.auth.phase)
        #expect(t.m.canRetry)
        #expect(t.m.errorText != nil)
        t.fake.restoreResult = .success(.valid)
        await t.m.retry()
        guard case .valid = t.m.auth.phase else { Issue.record("got \(t.m.auth.phase)"); return }
        #expect(t.m.errorText == nil)
    }

    @Test func aRefusedCodeIsSaidAndCleared() async throws {
        let t = try pinned("badcode"); defer { t.cleanup() }
        t.fake.loginResult = .failure(.OtpRequired)
        await t.m.submit()
        #expect(t.m.showOtp)
        #expect(t.m.errorText?.contains("not accepted") == false)
        t.m.otpCode = "111111"
        await t.m.submit()
        #expect(t.m.errorText?.contains("not accepted") == true)
        #expect(t.m.otpCode.isEmpty)
        #expect(t.m.password == "pw")
        t.m.phaseChanged(to: t.m.auth.phase) // the view, after the submit
        #expect(t.m.errorText?.contains("not accepted") == true)
    }

    @Test func thePasswordAndCodeAreGoneAfterASignIn() async throws {
        let t = try pinned("cleared"); defer { t.cleanup() }
        t.m.showOtp = true; t.m.otpCode = "123456"
        await t.m.submit()
        #expect(t.m.password.isEmpty)
        #expect(t.m.otpCode.isEmpty)
        #expect(!t.m.showOtp)
    }

    @Test func withoutRememberMeTheDeviceTokenIsNeitherUsedNorKept() async throws {
        let t = try pinned("notoken"); defer { t.cleanup() }
        try KeychainDeviceToken.save("OLD", host: t.host, username: "notoken")
        t.m.rememberMe = false
        await t.m.submit()
        #expect(t.fake.lastDeviceToken == .some(.none))
        #expect(try KeychainDeviceToken.load(host: t.host, username: "notoken") == nil)
    }

    @Test func theReplacedSessionIsForgottenAndEndedOnItsNas() async throws {
        let old = "https://replaced.local:5001"
        let t = try pinned("replacing", prefs: LoginPreferences(
            host: old, username: "before", rememberMe: true, allowUntrustedTls: false))
        defer {
            t.cleanup()
            try? KeychainSID.clear(host: old, username: "before")
            try? KeychainCertPin.clear(host: old)
        }
        try KeychainCertPin.save(der: Data([2]), host: old)
        try KeychainSID.save(Session(sid: "OLD", synoToken: nil, username: "before", deviceDid: nil), host: old)
        await t.m.submit()
        for _ in 0..<50 { await Task.yield() }
        #expect(try KeychainSID.load(host: old, username: "before") == nil)
        #expect(t.fake.endedSessions == ["OLD \(old)"])
        #expect(try KeychainSID.load(host: t.host, username: "replacing")?.sid == "NEW")
    }

    // MARK: - A certificate that changed

    private func info(_ bytes: [UInt8]) -> CertInfo { CertInfo(der: Data(bytes), sha256Hex: "AA", subject: "CN=x") }

    @Test func aChangedCertificateIsAskedForAgainAndThenWorks() async throws {
        let t = try pinned("changed"); defer { t.cleanup() }
        let success = t.fake.loginResult
        t.fake.loginResult = .failure(.Network(message: "tls"))
        t.fake.fetchCertificateResult = .success(info([9]))
        await t.m.submit()
        guard case .needsApproval(let found) = t.m.cert.phase else { Issue.record("got \(t.m.cert.phase)"); return }
        #expect(found.der == Data([9]))
        #expect(t.m.cert.isChanged)
        t.m.phaseChanged(to: t.m.auth.phase)
        #expect(t.m.errorText == nil, "no network error next to the question")
        #expect(try KeychainCertPin.load(host: t.host) == Data([1]), "the old pin stays until the user approves")

        t.fake.loginResult = success
        await t.m.approveCertAndRetry()
        #expect(t.fake.lastLoginConnection?.pinnedCertDer == Data([9]))
        guard case .valid = t.m.auth.phase else { Issue.record("got \(t.m.auth.phase)"); return }
    }

    @Test func aNetworkFailureWithTheSameCertificateIsOnlyAnError() async throws {
        let t = try pinned("samecert"); defer { t.cleanup() }
        t.fake.loginResult = .failure(.Network(message: "timeout"))
        t.fake.fetchCertificateResult = .success(info([1]))
        await t.m.submit()
        #expect(!t.m.cert.isChanged)
        #expect(t.m.errorText != nil)
    }

    @Test func aCertificateIsNotApprovedForAnotherAddress() async throws {
        let t = try pinned("edited"); defer { t.cleanup() }
        let other = "https://edited-other.local:5001"
        defer { try? KeychainCertPin.clear(host: other) }
        try KeychainCertPin.clear(host: t.host)
        await t.m.submit()
        t.m.host = other
        await t.m.approveCertAndRetry()
        #expect(try KeychainCertPin.load(host: other) == nil)
        #expect(try KeychainCertPin.load(host: t.host) == nil)
        #expect(t.fake.loginCallCount == 0)
        #expect(t.m.errorText?.contains("address changed") == true)
    }

    // MARK: - UserDefaults isolation (regression)

    /// Regression test for the real bug: `submit()` used to save prefill
    /// unconditionally to `UserDefaults.standard` regardless of which
    /// suite the model was built with, so running the test suite in the
    /// app host process left fixture values like this test's host and
    /// username sitting in the REAL app's defaults, pre-filling the login
    /// screen on next launch even with Remember Me on. Submitting through
    /// an isolated suite must never touch `.standard` at all.
    @Test func submitNeverLeaksPrefillIntoStandardDefaults() async throws {
        let host = "https://leak-check.local:5001"
        let username = "leakcheckuser"
        try KeychainCertPin.save(der: Data([1]), host: host)
        let (suiteName, defaults) = freshDefaults()
        defer {
            try? KeychainCertPin.clear(host: host)
            try? KeychainSID.clear(host: host, username: username)
            teardown(suiteName)
        }

        // Baseline: nothing under these keys in `.standard` before we start.
        let hostKey = "se.agnihotri.mysynologyphotos.login.host"
        let usernameKey = "se.agnihotri.mysynologyphotos.login.username"
        let standardHostBefore = UserDefaults.standard.string(forKey: hostKey)
        let standardUsernameBefore = UserDefaults.standard.string(forKey: usernameKey)

        let fake = FakePhotosCore()
        fake.loginResult = .success(Session(sid: "SLEAK", synoToken: nil, username: username, deviceDid: nil))

        let m = makeModel(fake: fake, defaults: defaults)
        m.host = host; m.username = username; m.password = "pw"

        await m.submit()

        // The isolated suite got the write.
        let saved = LoginPreferencesStore.load(defaults: defaults)
        #expect(saved.host == host)
        #expect(saved.username == username)

        // `.standard` is untouched: still whatever it was before this
        // test ran (nil on a clean machine), and specifically never this
        // test's fixture values.
        #expect(UserDefaults.standard.string(forKey: hostKey) == standardHostBefore)
        #expect(UserDefaults.standard.string(forKey: usernameKey) == standardUsernameBefore)
        #expect(UserDefaults.standard.string(forKey: hostKey) != host)
        #expect(UserDefaults.standard.string(forKey: usernameKey) != username)
    }
}

struct LoginPreferencesTests {
    private static let tlsKey = "se.agnihotri.mysynologyphotos.login.allowUntrustedTls"

    private func freshDefaults() -> (suiteName: String, defaults: UserDefaults) {
        let suite = "com.synologynativephotos.tests.\(UUID().uuidString)"
        return (suite, UserDefaults(suiteName: suite)!)
    }

    @Test func untrustedTlsIsNotPersistedAcrossSaveAndLoad() {
        let (suite, defaults) = freshDefaults()
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }

        LoginPreferencesStore.save(
            LoginPreferences(host: "h", username: "u", rememberMe: true, allowUntrustedTls: true),
            defaults: defaults)

        let loaded = LoginPreferencesStore.load(defaults: defaults)
        #expect(loaded.allowUntrustedTls == false)
        #expect(loaded.host == "h")
        #expect(loaded.username == "u")
        #expect(loaded.rememberMe == true)
        #expect(defaults.object(forKey: Self.tlsKey) == nil)
    }

    @Test func previouslyStoredTrueIsClearedOnLoad() {
        let (suite, defaults) = freshDefaults()
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }

        defaults.set("h", forKey: "se.agnihotri.mysynologyphotos.login.host")
        defaults.set(true, forKey: Self.tlsKey)

        let loaded = LoginPreferencesStore.load(defaults: defaults)
        #expect(loaded.allowUntrustedTls == false)
        #expect(defaults.object(forKey: Self.tlsKey) == nil)
    }

    @Test func storedTrueIsClearedEvenWithoutSavedHost() {
        let (suite, defaults) = freshDefaults()
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }

        defaults.set(true, forKey: Self.tlsKey)

        #expect(LoginPreferencesStore.load(defaults: defaults).allowUntrustedTls == false)
        #expect(defaults.object(forKey: Self.tlsKey) == nil)
    }
}
