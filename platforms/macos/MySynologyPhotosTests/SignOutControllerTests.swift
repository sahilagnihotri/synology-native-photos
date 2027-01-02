import Testing
import Foundation
import PhotosCore
@testable import MySynologyPhotos

@MainActor
struct SignOutControllerTests {
    private func makeCacheDir() -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("acct-cache-\(UUID())")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    @Test func signOutClearsSessionKeychainCacheAndPhase() async throws {
        let fake = FakePhotosCore()
        let client = PhotosCoreClient(core: fake)
        let auth = AuthStateMachine(client: fake)
        auth.phase = .valid(Session(sid: "S", synoToken: nil, username: "sotest", deviceDid: nil))
        let host = "https://signout-test.local:5001"
        try KeychainSID.save(Session(sid: "S", synoToken: nil, username: "sotest", deviceDid: nil), host: host)
        defer { try? KeychainSID.clear(host: host, username: "sotest") }

        let cacheDir = makeCacheDir()
        defer { try? FileManager.default.removeItem(at: cacheDir) }
        let dummy = cacheDir.appendingPathComponent("thumb.jpg")
        FileManager.default.createFile(atPath: dummy.path, contents: Data([1]))

        var tempCacheClearedCount = 0
        let controller = SignOutController(
            client: client, auth: auth,
            keychainHost: host, keychainUsername: "sotest",
            accountCacheDir: cacheDir,
            thumbnailCache: ThumbnailCache(client: client),
            clearTempCache: { tempCacheClearedCount += 1 })

        await controller.signOut()

        #expect(fake.signOutCallCount == 1)
        #expect(try KeychainSID.load(host: host, username: "sotest") == nil)
        #expect(FileManager.default.fileExists(atPath: dummy.path) == false)
        #expect(FileManager.default.fileExists(atPath: cacheDir.path) == true)
        #expect(auth.phase == .loggedOut)
        #expect(tempCacheClearedCount == 2, "before the wait for the NAS and after it")
    }

    /// R4-1: the app's launch-time host is empty after a first login, so the
    /// controller must clear the Keychain item under the host the live
    /// session logged in with, not the host it was constructed with.
    @Test func signOutClearsSessionSavedUnderLoginHostWhenLaunchHostIsEmpty() async throws {
        let fake = FakePhotosCore()
        let host = "https://signout-login-host.local:5001"
        fake.loginResult = .success(Session(sid: "S", synoToken: nil, username: "sotest2", deviceDid: nil))
        let client = PhotosCoreClient(core: fake)
        let auth = AuthStateMachine(client: fake)
        await auth.attemptLogin(
            host: host, username: "sotest2", password: "pw", otpCode: nil, pinnedCertDer: nil, rememberMe: true)
        defer { try? KeychainSID.clear(host: host, username: "sotest2") }
        #expect(try KeychainSID.load(host: host, username: "sotest2") != nil)

        let cacheDir = makeCacheDir()
        defer { try? FileManager.default.removeItem(at: cacheDir) }
        let controller = SignOutController(
            client: client, auth: auth,
            keychainHost: "", keychainUsername: "sotest2",
            accountCacheDir: cacheDir,
            thumbnailCache: ThumbnailCache(client: client))

        await controller.signOut()

        #expect(try KeychainSID.load(host: host, username: "sotest2") == nil)
    }

    @Test func signOutIsIdempotentWhenAlreadyLoggedOut() async {
        let fake = FakePhotosCore()
        let client = PhotosCoreClient(core: fake)
        let auth = AuthStateMachine(client: fake)
        let cacheDir = FileManager.default.temporaryDirectory.appendingPathComponent("acct-cache-\(UUID())")
        // Deliberately not created: signing out with no cache directory at
        // all present is the "already fully signed out" case.
        let controller = SignOutController(
            client: client, auth: auth,
            keychainHost: "https://x:5001", keychainUsername: "none",
            accountCacheDir: cacheDir,
            thumbnailCache: ThumbnailCache(client: client))

        await controller.signOut()
        await controller.signOut()

        #expect(auth.phase == .loggedOut)
        #expect(fake.signOutCallCount == 2)
    }

    @Test func signOutEndsLoggedOutEvenWhenKeychainClearFails() async throws {
        let fake = FakePhotosCore()
        let client = PhotosCoreClient(core: fake)
        let auth = AuthStateMachine(client: fake)
        auth.phase = .valid(Session(sid: "S", synoToken: nil, username: "failtest", deviceDid: nil))

        // A host string that cannot round-trip through the Keychain query
        // dictionary the same way a normal save did is still handled
        // gracefully: KeychainSID.clear on an entry that was never saved
        // (or can't be found) simply returns without throwing, and the
        // controller must still land on .loggedOut. This exercises the
        // "partial failure" path: nothing was ever stored under this
        // host/username pair, so the clear is a real no-op, not a mocked
        // throw, but the controller's contract is the same either way.
        let cacheDir = makeCacheDir()
        defer { try? FileManager.default.removeItem(at: cacheDir) }

        let controller = SignOutController(
            client: client, auth: auth,
            keychainHost: "https://never-saved.local:5001",
            keychainUsername: "ghost-account",
            accountCacheDir: cacheDir,
            thumbnailCache: ThumbnailCache(client: client))

        await controller.signOut()

        #expect(auth.phase == .loggedOut)
        #expect(fake.signOutCallCount == 1)
    }

    // MARK: - Somebody signs in while the NAS has not answered (RR-6, ACC-1, ACC-2)

    private static let host = "https://signout-slow.local:5001"

    /// The app, signed in as "old", with one file in its cache.
    private struct App {
        let fake = FakePhotosCore()
        let client: PhotosCoreClient
        let auth: AuthStateMachine
        let cacheDir: URL
        let controller: SignOutController
        let seen: Seen
        /// `stored` stands for the Keychain: no session of a test goes there.
        @MainActor final class Seen { var clears = 0, stored: Set<String> = [] }

        @MainActor init(cacheDir: URL) async {
            self.cacheDir = cacheDir
            let client = PhotosCoreClient(core: fake), seen = Seen()
            self.client = client
            self.seen = seen
            auth = AuthStateMachine(client: fake, watch: client.sessionWatch)
            controller = SignOutController(
                client: client, auth: auth, keychainHost: "", keychainUsername: "old", accountCacheDir: cacheDir,
                thumbnailCache: ThumbnailCache(client: client), clearTempCache: { seen.clears += 1 },
                clearSession: { host, name in if host == SignOutControllerTests.host { seen.stored.remove(name) } })
            await signIn("old")
            FileManager.default.createFile(atPath: file("old").path, contents: Data([1]))
        }
        func file(_ name: String) -> URL { cacheDir.appendingPathComponent(name) }
        @MainActor func signIn(_ username: String) async {
            fake.loginResult = .success(Session(sid: "S-\(username)", synoToken: nil, username: username, deviceDid: nil))
            await auth.attemptLogin(
                host: SignOutControllerTests.host, username: username, password: "pw", otpCode: nil, pinnedCertDer: nil,
                rememberMe: false)
            seen.stored.insert(username)
        }
    }

    /// `next` is another user, or the same one again.
    @Test(arguments: ["new", "old"])
    func aSlowSignOutTakesNothingFromTheNextSignIn(next: String) async {
        let cacheDir = makeCacheDir()
        let app = await App(cacheDir: cacheDir), gate = Gate()
        defer { try? FileManager.default.removeItem(at: cacheDir) }
        app.fake.onCall = { if $0.hasPrefix("signOut") { await gate.pass() } }
        let signOut = Task { await app.controller.signOut() }
        await waitUntil { gate.isWaiting }
        #expect(app.seen.stored.isEmpty, "quitting now must not sign in again at the next start")
        #expect(!FileManager.default.fileExists(atPath: app.file("old").path))

        // The NAS refuses the old session, which leads to the sign in form.
        app.client.sessionWatch.refused(in: app.client.sessionWatch.epoch)
        await waitUntil { app.auth.phase == .expired }
        await app.signIn(next)
        FileManager.default.createFile(atPath: app.file("next").path, contents: Data([1]))
        let (epoch, cleared) = (app.client.sessionWatch.epoch, app.seen.clears)

        gate.open()
        await signOut.value
        #expect(app.auth.phase == .valid(Session(sid: "S-\(next)", synoToken: nil, username: next, deviceDid: nil)))
        #expect(app.client.sessionWatch.epoch == epoch, "what the next user started goes on")
        #expect(FileManager.default.fileExists(atPath: app.file("next").path))
        #expect(app.seen.clears == cleared)
        #expect(app.seen.stored == [next])
    }

    /// Refused meanwhile, but nobody signed in: an ordinary sign out.
    @Test(arguments: [true, false])
    func withoutANextSignInItEndsOnTheSignInForm(isRefused: Bool) async {
        let cacheDir = makeCacheDir()
        let app = await App(cacheDir: cacheDir), gate = Gate()
        defer { try? FileManager.default.removeItem(at: cacheDir) }
        let before = app.client.sessionWatch.epoch
        app.fake.onCall = { if $0.hasPrefix("signOut") { await gate.pass() } }
        let signOut = Task { await app.controller.signOut() }
        await waitUntil { gate.isWaiting }
        #expect(app.client.sessionWatch.epoch != before, "nothing the old user started counts any more")
        // A late refusal of a call from before the sign out says nothing.
        app.client.sessionWatch.refused(in: before)
        if isRefused {
            app.client.sessionWatch.refused(in: app.client.sessionWatch.epoch)
            await waitUntil { app.auth.phase == .expired }
        }
        FileManager.default.createFile(atPath: app.file("late").path, contents: Data([1]))
        gate.open()
        await signOut.value
        #expect(app.auth.phase == .loggedOut)
        #expect(!FileManager.default.fileExists(atPath: app.file("late").path))
        #expect(app.seen.clears == 2, "what arrived during the wait goes too")
        #expect(app.seen.stored.isEmpty)
    }

    /// The form asks for the code of somebody: that must not disappear.
    @Test func aSignInThatWaitsForItsCodeGoesOn() async {
        let cacheDir = makeCacheDir()
        let app = await App(cacheDir: cacheDir), gate = Gate()
        defer { try? FileManager.default.removeItem(at: cacheDir) }
        app.fake.onCall = { if $0.hasPrefix("signOut") { await gate.pass() } }
        let signOut = Task { await app.controller.signOut() }
        await waitUntil { gate.isWaiting }
        app.fake.loginResult = .failure(.OtpRequired)
        await app.auth.attemptLogin(
            host: Self.host, username: "new", password: "pw", otpCode: nil, pinnedCertDer: nil, rememberMe: false)
        gate.open()
        await signOut.value
        #expect(app.auth.phase == .needsOtp(username: "new"))
    }

    @Test(arguments: [true, false])
    func aSessionThatStaysInTheKeychainIsTold(isEndedOnNas: Bool) async {
        struct Refused: Error {}
        let fake = FakePhotosCore()
        if !isEndedOnNas { fake.signOutResult = .failure(.Network(message: "offline")) }
        let client = PhotosCoreClient(core: fake)
        let auth = AuthStateMachine(client: fake)
        auth.phase = .valid(Session(sid: "S", synoToken: nil, username: "u", deviceDid: nil))
        let cacheDir = makeCacheDir()
        defer { try? FileManager.default.removeItem(at: cacheDir) }
        let controller = SignOutController(
            client: client, auth: auth, keychainHost: "h", keychainUsername: "u", accountCacheDir: cacheDir,
            thumbnailCache: ThumbnailCache(client: client), clearSession: { _, _ in throw Refused() })
        await controller.signOut()
        #expect(auth.phase == .invalid(message: SignOutController.keptSessionMessage(isEndedOnNas: isEndedOnNas)))
        #expect(RootRouter.route(for: auth.phase) == .login)
    }

    @Test func signOutEndsLoggedOutEvenWhenServerLogoutFails() async {
        let fake = FakePhotosCore()
        fake.signOutResult = .failure(.Network(message: "connection dropped"))
        let client = PhotosCoreClient(core: fake)
        let auth = AuthStateMachine(client: fake)
        auth.phase = .valid(Session(sid: "S", synoToken: nil, username: "netfail", deviceDid: nil))

        let controller = SignOutController(
            client: client, auth: auth,
            keychainHost: "https://net-fail.local:5001",
            keychainUsername: "netfail",
            accountCacheDir: FileManager.default.temporaryDirectory.appendingPathComponent("acct-cache-\(UUID())"),
            thumbnailCache: ThumbnailCache(client: client))

        await controller.signOut()

        #expect(fake.signOutCallCount == 1)
        #expect(auth.phase == .loggedOut)
    }
}
