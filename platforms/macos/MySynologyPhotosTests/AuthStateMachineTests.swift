import Testing
import PhotosCore
@testable import MySynologyPhotos

@MainActor
struct AuthStateMachineTests {
    @Test func successfulLoginBecomesValid() async {
        let fake = FakePhotosCore()
        fake.loginResult = .success(Session(sid: "S1", synoToken: nil, username: "photo", deviceDid: nil))
        let sm = AuthStateMachine(client: fake)
        await sm.attemptLogin(host: "https://h:5001", username: "photo", password: "pw", otpCode: nil, pinnedCertDer: nil)
        guard case .valid(let s) = sm.phase else {
            Issue.record("expected valid, got \(sm.phase)")
            return
        }
        #expect(s.sid == "S1")
    }

    @Test func otpRequiredMovesToNeedsOtp() async {
        let fake = FakePhotosCore()
        fake.loginResult = .failure(.OtpRequired)
        let sm = AuthStateMachine(client: fake)
        await sm.attemptLogin(host: "https://h:5001", username: "photo", password: "pw", otpCode: nil, pinnedCertDer: nil)
        #expect(sm.phase == .needsOtp(username: "photo"))
    }

    @Test func badCredentialsBecomesInvalid() async {
        let fake = FakePhotosCore()
        fake.loginResult = .failure(.Auth(message: "no such account"))
        let sm = AuthStateMachine(client: fake)
        await sm.attemptLogin(host: "https://h:5001", username: "photo", password: "bad", otpCode: nil, pinnedCertDer: nil)
        guard case .invalid(let message) = sm.phase else {
            Issue.record("expected invalid, got \(sm.phase)")
            return
        }
        #expect(message == "Sign in failed. no such account")
    }

    @Test func otpRetryWithCodeSucceeds() async {
        let fake = FakePhotosCore()
        fake.loginResult = .failure(.OtpRequired)
        let sm = AuthStateMachine(client: fake)
        await sm.attemptLogin(host: "https://h:5001", username: "photo", password: "pw", otpCode: nil, pinnedCertDer: nil)
        #expect(sm.phase == .needsOtp(username: "photo"))

        fake.loginResult = .success(Session(sid: "S2", synoToken: nil, username: "photo", deviceDid: "DID"))
        await sm.attemptLogin(host: "https://h:5001", username: "photo", password: "pw", otpCode: "654321", pinnedCertDer: nil)
        guard case .valid(let s) = sm.phase else {
            Issue.record("expected valid, got \(sm.phase)")
            return
        }
        #expect(s.sid == "S2")
        #expect(fake.lastOtpCode == .some("654321"))
    }

    @Test func restoreExpiredMarksExpired() async {
        let fake = FakePhotosCore()
        fake.restoreResult = .success(.expired)
        let sm = AuthStateMachine(client: fake)
        let host = "https://h:5001"
        try? KeychainSID.save(Session(sid: "OLD", synoToken: nil, username: "restuser", deviceDid: nil), host: host)
        defer { try? KeychainSID.clear(host: host, username: "restuser") }

        await sm.restore(host: host, username: "restuser")
        #expect(sm.phase == .expired)
    }

    @Test func restoreValidBecomesValid() async {
        let fake = FakePhotosCore()
        fake.restoreResult = .success(.valid)
        let sm = AuthStateMachine(client: fake)
        let host = "https://h:5001"
        try? KeychainSID.save(Session(sid: "RESTORED", synoToken: "TOK", username: "restuser2", deviceDid: nil), host: host)
        defer { try? KeychainSID.clear(host: host, username: "restuser2") }

        await sm.restore(host: host, username: "restuser2")
        guard case .valid(let s) = sm.phase else {
            Issue.record("expected valid, got \(sm.phase)")
            return
        }
        #expect(s.sid == "RESTORED")
    }

    @Test func restoreWithNoStoredSessionStaysLoggedOut() async {
        let fake = FakePhotosCore()
        let sm = AuthStateMachine(client: fake)
        await sm.restore(host: "https://h:5001", username: "nobody-ever-saved")
        #expect(sm.phase == .loggedOut)
        #expect(fake.restoreSessionCallCount == 0)
    }

    @Test func resetReturnsToLoggedOut() async {
        let sm = AuthStateMachine(client: FakePhotosCore())
        await sm.attemptLogin(host: "https://h:5001", username: "photo", password: "pw", otpCode: nil, pinnedCertDer: nil, rememberMe: false)
        sm.reset()
        #expect(sm.phase == .loggedOut)
    }

    // MARK: - The NAS refuses the session while the app is in use

    private func signedIn(_ user: String) async -> (AuthStateMachine, PhotosCoreClient, FakePhotosCore) {
        let fake = FakePhotosCore()
        let client = PhotosCoreClient(core: fake)
        let sm = AuthStateMachine(client: fake, watch: client.sessionWatch)
        await signIn(sm, fake, user)
        return (sm, client, fake)
    }

    private func signIn(_ sm: AuthStateMachine, _ fake: FakePhotosCore, _ user: String) async {
        fake.loginResult = .success(Session(sid: "S-\(user)", synoToken: nil, username: user, deviceDid: nil))
        await sm.attemptLogin(host: "https://h:5001", username: user, password: "pw", otpCode: nil, pinnedCertDer: nil)
    }

    /// The report goes to the main actor in a task of its own.
    private func settle() async { for _ in 0..<50 { await Task.yield() } }

    @Test func aRefusedSessionLeadsToSignInAndIsForgotten() async throws {
        let (sm, client, fake) = await signedIn("lost1")
        defer { try? KeychainSID.clear(host: "https://h:5001", username: "lost1") }
        #expect(try KeychainSID.load(host: "https://h:5001", username: "lost1") != nil)
        fake.deleteAssetsResult = .failure(.Auth(message: "session expired"))
        await #expect(throws: CoreError.self) { try await client.deleteAssets(space: .personal, assetIds: [1]) }
        await settle()
        #expect(sm.phase == .expired)
        #expect(try KeychainSID.load(host: "https://h:5001", username: "lost1") == nil)
    }

    @Test func anotherFailureKeepsTheSession() async throws {
        let (sm, client, fake) = await signedIn("lost2")
        defer { try? KeychainSID.clear(host: "https://h:5001", username: "lost2") }
        fake.deleteAssetsResult = .failure(.Network(message: "timeout"))
        try? await client.deleteAssets(space: .personal, assetIds: [1])
        await settle()
        guard case .valid = sm.phase else { Issue.record("got \(sm.phase)"); return }
    }

    @Test func aLateRefusalDoesNotEndTheNextSession() async throws {
        let (sm, client, fake) = await signedIn("lost3")
        defer {
            try? KeychainSID.clear(host: "https://h:5001", username: "lost3")
            try? KeychainSID.clear(host: "https://h:5001", username: "lost4")
        }
        let old = client.sessionWatch.epoch
        sm.reset()
        await signIn(sm, fake, "lost4")
        client.sessionWatch.refused(in: old)
        await settle()
        guard case .valid(let session) = sm.phase else { Issue.record("got \(sm.phase)"); return }
        #expect(session.username == "lost4")
    }

    // MARK: - Restore

    @Test func anUnreachableNasKeepsTheSessionAndCanBeTriedAgain() async throws {
        let fake = FakePhotosCore()
        fake.restoreResult = .failure(.Network(message: "timeout"))
        let sm = AuthStateMachine(client: fake)
        let host = "https://h:5001"
        try KeychainSID.save(Session(sid: "KEPT", synoToken: nil, username: "restuser3", deviceDid: nil), host: host)
        defer { try? KeychainSID.clear(host: host, username: "restuser3") }

        await sm.restore(host: host, username: "restuser3")
        guard case .unreachable = sm.phase else { Issue.record("got \(sm.phase)"); return }
        #expect(try KeychainSID.load(host: host, username: "restuser3") != nil)

        fake.restoreResult = .success(.valid)
        await sm.retryRestore()
        guard case .valid(let session) = sm.phase else { Issue.record("got \(sm.phase)"); return }
        #expect(session.sid == "KEPT")
    }

    @Test func aSessionSavedForHttpIsNotSent() async throws {
        let fake = FakePhotosCore()
        let sm = AuthStateMachine(client: fake)
        try KeychainSID.save(Session(sid: "X", synoToken: nil, username: "restuser4", deviceDid: nil), host: "http://h:5000")
        defer { try? KeychainSID.clear(host: "http://h:5000", username: "restuser4") }
        await sm.restore(host: "http://h:5000", username: "restuser4")
        #expect(fake.restoreSessionCallCount == 0)
        #expect(sm.phase == .loggedOut)
    }

    @Test func launchRestoresTheAccountOfTheLastSignIn() throws {
        let host = "https://h:5001"
        for user in ["launch1", "launch2", "launch3"] {
            try KeychainSID.save(Session(sid: user, synoToken: nil, username: user, deviceDid: nil), host: host)
        }
        defer { for user in ["launch1", "launch2", "launch3"] { try? KeychainSID.clear(host: host, username: user) } }
        for user in ["launch1", "launch2", "launch3"] {
            let last = LoginPreferences(host: host, username: user, rememberMe: true, allowUntrustedTls: false)
            #expect(KeychainSID.loadAccountToRestore(lastSignIn: last)?.sid == user)
        }
    }

    // MARK: - Address

    @Test(arguments: [
        ("nas:5001", "https://nas:5001"), (" HTTPS://nas:5001/ ", "https://nas:5001"), ("192.168.1.2", "https://192.168.1.2"),
    ])
    func anAddressIsCleaned(typed: String, clean: String) {
        #expect(LoginHost.problem(typed) == nil)
        #expect(LoginHost.clean(typed) == clean)
    }

    @Test(arguments: ["", "https://", "http://nas:5000", "HTTP://nas", "ftp://nas", "nas:5001/photo", "user:pw@nas", "na s"])
    func anAddressThatCannotWorkIsRefused(typed: String) {
        #expect(LoginHost.problem(typed) != nil)
    }
}
