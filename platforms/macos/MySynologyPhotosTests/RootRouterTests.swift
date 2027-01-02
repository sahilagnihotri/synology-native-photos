import SwiftUI
import Testing
import AppKit
import PhotosCore
@testable import MySynologyPhotos

struct RootRouterTests {
    @Test func validPhaseRoutesToLibrary() {
        let route = RootRouter.route(for: .valid(Session(sid: "S", synoToken: nil, username: "u", deviceDid: nil)))
        #expect(route == .library)
    }
    @Test func loggedOutRoutesToLogin() { #expect(RootRouter.route(for: .loggedOut) == .login) }
    @Test func expiredRoutesToLogin() { #expect(RootRouter.route(for: .expired) == .login) }
    @Test func unreachableRoutesToLogin() { #expect(RootRouter.route(for: .unreachable(message: "x")) == .login) }
    @Test func needsOtpRoutesToLogin() { #expect(RootRouter.route(for: .needsOtp(username: "u")) == .login) }
    @Test func invalidRoutesToLogin() { #expect(RootRouter.route(for: .invalid(message: "x")) == .login) }
    @Test func authenticatingRoutesToLogin() { #expect(RootRouter.route(for: .authenticating) == .login) }
    @Test func restoringRoutesToLogin() { #expect(RootRouter.route(for: .restoring) == .login) }
}

/// Exercises the activation auto-sync debounce: it always syncs the first
/// time (no prior sync), skips while inside the minimum interval, and syncs
/// again once the interval has elapsed. Keeps the "do not reconcile on every
/// trivial focus change" rule honest without needing a live scene.
struct AutoSyncGateTests {
    @Test func syncsWhenNoPriorSyncHasRun() {
        #expect(AutoSyncGate.shouldSync(lastSyncAt: nil, now: Date()))
    }

    @Test func onlyAListThatCanBeReadAgainInPlaceSyncsByItself() {
        let now = Date()
        func syncs(_ change: (inout AutoSyncGate.Screen) -> Void = { _ in }, last: Date? = nil) -> Bool {
            var screen = AutoSyncGate.Screen()
            change(&screen)
            return AutoSyncGate.shouldSync(screen, lastSyncAt: last, now: now)
        }
        #expect(syncs())
        #expect(!syncs { $0.isLibraryGrid = false })
        #expect(!syncs { $0.isImported = false })
        #expect(!syncs { $0.canReloadInPlace = false })
        #expect(!syncs { $0.isSelectionShown = false })
        #expect(!syncs(last: now.addingTimeInterval(-1)))
    }

    @Test func skipsWithinTheMinimumInterval() {
        let last = Date()
        let soon = last.addingTimeInterval(AutoSyncGate.minimumInterval - 1)
        #expect(!AutoSyncGate.shouldSync(lastSyncAt: last, now: soon))
    }

    @Test func syncsOnceTheMinimumIntervalHasElapsed() {
        let last = Date()
        let later = last.addingTimeInterval(AutoSyncGate.minimumInterval + 1)
        #expect(AutoSyncGate.shouldSync(lastSyncAt: last, now: later))
        // Exactly at the boundary counts as elapsed.
        let atBoundary = last.addingTimeInterval(AutoSyncGate.minimumInterval)
        #expect(AutoSyncGate.shouldSync(lastSyncAt: last, now: atBoundary))
    }

    /// A periodic tick landing right after another sync (manual Refresh or
    /// on-activation) must coalesce: the debounce clock is shared, so a tick
    /// inside the minimum interval is skipped even though the interval itself
    /// is minutes long.
    @Test func aPeriodicTickWithinTheDebounceWindowIsSkipped() {
        let last = Date()
        let shortlyAfter = last.addingTimeInterval(AutoSyncGate.minimumInterval - 1)
        #expect(!AutoSyncGate.shouldSync(lastSyncAt: last, now: shortlyAfter))
    }

    /// The periodic cadence is a light every-few-minutes tick (the brief's
    /// "roughly every 2 to 3 minutes"), and comfortably longer than the
    /// coalescing debounce so a tick is never gated purely by its own cadence.
    @Test func periodicIntervalIsRoughlyTwoToThreeMinutes() {
        #expect(AutoSyncGate.periodicInterval >= 120)
        #expect(AutoSyncGate.periodicInterval <= 180)
        #expect(AutoSyncGate.periodicInterval > AutoSyncGate.minimumInterval)
    }
}

/// Exercises the decision behind what the library area shows once the crawl
/// barrier is (or is not) complete: the importing spinner while incomplete
/// and healthy, the failed state while incomplete with a recorded failure,
/// the empty placeholder for a completed-but-empty space, and the grid once
/// there is at least one item. This is what stops a completed empty library
/// from either looking stuck on "Importing..." or rendering as a blank void
/// indistinguishable from one, and what stops a genuinely failed crawl from
/// looking identical to one still in progress.
struct LibraryContentRouteTests {
    @Test func incompleteWithNoFailureShowsImportingRegardlessOfCount() {
        #expect(LibraryContentRoute.route(isComplete: false, itemCount: 0) == .importing)
        #expect(LibraryContentRoute.route(isComplete: false, itemCount: 500) == .importing)
    }

    @Test func completeWithZeroItemsShowsEmptyState() {
        #expect(LibraryContentRoute.route(isComplete: true, itemCount: 0) == .empty)
    }

    @Test func completeWithItemsShowsGrid() {
        #expect(LibraryContentRoute.route(isComplete: true, itemCount: 1) == .grid)
        #expect(LibraryContentRoute.route(isComplete: true, itemCount: 40_000) == .grid)
    }

    @Test func incompleteWithFailureShowsFailedRegardlessOfCount() {
        #expect(LibraryContentRoute.route(isComplete: false, itemCount: 0, failure: "Network problem.") == .failed(message: "Network problem."))
        #expect(LibraryContentRoute.route(isComplete: false, itemCount: 500, failure: "Network problem.") == .failed(message: "Network problem."))
    }

    /// A failure recorded from an earlier attempt must not resurface once the
    /// barrier has actually flipped: completion is authoritative and wins.
    @Test func completeIgnoresStaleFailure() {
        #expect(LibraryContentRoute.route(isComplete: true, itemCount: 0, failure: "stale") == .empty)
        #expect(LibraryContentRoute.route(isComplete: true, itemCount: 0, readFailure: "broken") == .failed(message: "broken"))
        #expect(LibraryContentRoute.route(isComplete: true, itemCount: 5, readFailure: "broken") == .grid)
        #expect(LibraryContentRoute.route(isComplete: true, itemCount: 5, failure: "stale") == .grid)
    }
}

/// Exercises the launch decision end to end against `AuthStateMachine` +
/// `FakePhotosCore`, without any SwiftUI view involved: stored session ->
/// library, no stored session -> login. This is the actual behavior the app
/// depends on (`AuthStateMachine.restore` reading the Keychain), not just the
/// pure `RootRoute` mapping above.
@MainActor
struct RootLaunchDecisionTests {
    private let host = "https://root-router-test.local:5001"

    @Test func storedSessionRoutesToLibraryAfterRestore() async throws {
        let fake = FakePhotosCore()
        let auth = AuthStateMachine(client: fake)
        let session = Session(sid: "S", synoToken: nil, username: "launchtest", deviceDid: nil)
        try KeychainSID.save(session, host: host)
        defer { try? KeychainSID.clear(host: host, username: "launchtest") }

        await auth.restore(host: host, username: "launchtest")

        #expect(RootRouter.route(for: auth.phase) == .library)
    }

    @Test func noStoredSessionRoutesToLogin() async {
        let fake = FakePhotosCore()
        let auth = AuthStateMachine(client: fake)

        await auth.restore(host: host, username: "no-such-account")

        #expect(RootRouter.route(for: auth.phase) == .login)
    }

    @Test func signOutTeardownReturnsToLogin() async throws {
        let fake = FakePhotosCore()
        let client = PhotosCoreClient(core: fake)
        let auth = AuthStateMachine(client: fake)
        let session = Session(sid: "S", synoToken: nil, username: "signouttest", deviceDid: nil)
        auth.phase = .valid(session)
        try KeychainSID.save(session, host: host)
        defer { try? KeychainSID.clear(host: host, username: "signouttest") }

        let cacheDir = FileManager.default.temporaryDirectory.appendingPathComponent("root-router-\(UUID())")
        try FileManager.default.createDirectory(at: cacheDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: cacheDir) }

        var tempCacheCleared = false
        let so = SignOutController(
            client: client, auth: auth,
            keychainHost: host, keychainUsername: "signouttest",
            accountCacheDir: cacheDir,
            thumbnailCache: ThumbnailCache(client: client),
            clearTempCache: { tempCacheCleared = true })

        #expect(RootRouter.route(for: auth.phase) == .library)

        await so.signOut()

        #expect(RootRouter.route(for: auth.phase) == .login)
        #expect(tempCacheCleared)
        #expect(try KeychainSID.load(host: host, username: "signouttest") == nil)
    }
}

/// R5-5 and R5-7: the active search and its debounce token live in one small
/// model so the sidebar can drop a search and an in-flight run can be refused.
@MainActor
struct SearchSessionTests {
    /// R5-7: clearing the box while a run is in flight must stop that run from
    /// committing an active search afterwards.
    @Test func aRunCancelledMidFlightCannotCommit() {
        let session = SearchSession()
        let token = session.begin()
        session.cancel()
        #expect(session.commit("dog", token: token) == false)
        #expect(session.activeKeyword == nil)
    }

    /// R5-7: a newer keystroke supersedes an older run, whichever finishes last.
    @Test func anOlderRunCannotOverwriteANewerOne() {
        let session = SearchSession()
        let old = session.begin()
        let new = session.begin()
        #expect(session.commit("dogs", token: new))
        #expect(session.commit("do", token: old) == false)
        #expect(session.activeKeyword == "dogs")
    }

    /// R5-5: cancelling (what a sidebar change does) drops an active search.
    @Test func cancelDropsTheActiveSearch() {
        let session = SearchSession()
        let token = session.begin()
        #expect(session.commit("beach", token: token))
        #expect(session.activeKeyword == "beach")
        session.cancel()
        #expect(session.activeKeyword == nil)
    }
}

/// Edits in the photo editor when the NAS ends the session.
@MainActor
struct OpenEditorsTests {
    private let host = "https://open-editors.local:5001"

    private func makeEnv() throws -> (env: AppEnvironment, fake: FakePhotosCore, cleanup: () -> Void) {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("editors-\(UUID())")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let fake = FakePhotosCore()
        fake.progressBySpace[.personal] = CrawlProgress(space: .personal, done: 0, total: 0, complete: true)
        return (AppEnvironment(core: fake, accountCacheDir: dir, host: host), fake, {
            try? FileManager.default.removeItem(at: dir)
        })
    }

    private func signIn(_ env: AppEnvironment, _ fake: FakePhotosCore, _ user: String, host: String? = nil) async {
        fake.loginResult = .success(Session(sid: "S-\(user)", synoToken: nil, username: user, deviceDid: nil))
        await env.auth.attemptLogin(
            host: host ?? self.host, username: user, password: "pw", otpCode: nil, pinnedCertDer: nil, rememberMe: false)
    }

    private func loseSession(_ env: AppEnvironment) async {
        env.client.sessionWatch.refused(in: env.client.sessionWatch.epoch)
        for _ in 0..<50 { await Task.yield() }
    }

    private func makeEditor(
        _ env: AppEnvironment, edited: Bool = true,
        render: @escaping (Int, Bool, CGRect) async throws -> Data = { _, _, _ in Data([1]) }
    ) -> PhotoEditorModel {
        let asset = Asset(
            id: 1, unitId: 10, cacheKey: "CK", filename: "sunset.jpg", mediaKind: .photo, takenAt: nil, addedAt: nil,
            width: 8, height: 8, fileSize: nil, space: .personal, serverVersion: nil)
        let model = PhotoEditorModel(
            asset: asset, space: .personal, client: env.client, originalCache: env.originalCache, render: render)
        model.setSourceImage(CGContext(
            data: nil, width: 8, height: 8, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!.makeImage())
        if edited { model.rotateRight() }
        return model
    }

    @Test func editsComeBackWhenTheSameUserSignsInAgain() async throws {
        let (env, fake, cleanup) = try makeEnv(); defer { cleanup() }
        await signIn(env, fake, "anna")
        let editor = makeEditor(env)
        env.editors.open(editor)
        #expect(env.editors.current?.model === editor)
        #expect(env.editors.kept.isEmpty, "on screen, so Quit asks it directly")
        #expect(env.editors.notice == nil)

        await loseSession(env)
        #expect(env.auth.phase == .expired)
        #expect(env.editors.current == nil)
        #expect(env.editors.kept.first === editor)
        let notice = try #require(env.editors.notice)
        for part in ["sunset.jpg", "anna", host] { #expect(notice.contains(part)) }

        await signIn(env, fake, "anna")
        #expect(env.editors.current?.model === editor)
        #expect(editor.hasUnsavedEdits)
        #expect(env.editors.notice == nil)
    }

    @Test func anotherAccountOrNasNeverGetsTheEdits() async throws {
        let (env, fake, cleanup) = try makeEnv(); defer { cleanup() }
        await signIn(env, fake, "anna")
        let editor = makeEditor(env)
        env.editors.open(editor)
        await loseSession(env)

        await signIn(env, fake, "bo")
        #expect(env.editors.current == nil)
        let other = makeEditor(env)
        env.editors.open(other)
        env.editors.close()
        env.auth.reset()
        await signIn(env, fake, "anna", host: "https://another-nas.local:5001")
        #expect(env.editors.current == nil)
        #expect(env.editors.kept.first === editor, "and they still wait")
        env.auth.reset()
        await signIn(env, fake, "anna")
        #expect(env.editors.current?.model === editor)
        #expect(fake.saveEditedPhotoCallCount == 0)
    }

    @Test func anEditorWithoutEditsDoesNotComeBack() async throws {
        let (env, fake, cleanup) = try makeEnv(); defer { cleanup() }
        await signIn(env, fake, "anna")
        env.editors.open(makeEditor(env, edited: false))
        await loseSession(env)
        #expect(env.editors.notice == nil)
        #expect(env.editors.kept.isEmpty)
        await signIn(env, fake, "anna")
        #expect(env.editors.current == nil)
    }

    /// What a sign out and another sidebar row ask first.
    @Test func editsAreAskedAboutBeforeTheEditorGoesAway() async throws {
        let (env, fake, cleanup) = try makeEnv(); defer { cleanup() }
        await signIn(env, fake, "anna")
        let before = EditorQuitGuard.openEditor
        defer { EditorQuitGuard.openEditor = before }

        let edited = makeEditor(env)
        env.editors.open(edited)
        EditorQuitGuard.openEditor = edited
        #expect(!env.editors.closeUnlessItAsks())
        #expect(edited.isAskingToDiscard)
        #expect(env.editors.current?.model === edited)

        let untouched = makeEditor(env, edited: false)
        env.editors.open(untouched)
        EditorQuitGuard.openEditor = untouched
        #expect(env.editors.closeUnlessItAsks())
        #expect(env.editors.current == nil)
    }

    /// The save itself is often what finds out that the session is over.
    @Test func aSaveThatTheNasRefusedCanBeTriedAgainAfterTheSignIn() async throws {
        let (env, fake, cleanup) = try makeEnv(); defer { cleanup() }
        await signIn(env, fake, "anna")
        let editor = makeEditor(env)
        env.editors.open(editor)
        fake.saveEditedPhotoResult = .failure(.Auth(message: "session expired"))
        await editor.save {}
        for _ in 0..<50 { await Task.yield() }
        #expect(env.auth.phase == .expired)

        await signIn(env, fake, "anna")
        #expect(env.editors.current?.model === editor)
        #expect(!editor.isShowingSaveFailure)
        fake.saveEditedPhotoResult = .success(())
        await editor.save {}
        #expect(editor.state == .saved)
    }

    /// The real views: the sign in screen takes the library and its sheet
    /// away, and the sheet is back after the sign in.
    @Test func theSheetIsBackOnScreenAfterTheSignIn() async throws {
        let (env, fake, cleanup) = try makeEnv(); defer { cleanup() }
        await signIn(env, fake, "anna")
        let window = NSWindow(
            contentRect: CGRect(x: 0, y: 0, width: 900, height: 600), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.alphaValue = 0
        window.contentView = NSHostingView(rootView: RootView(env: env))
        window.orderBack(nil)
        defer { window.close() }

        let editor = makeEditor(env)
        env.editors.open(editor)
        #expect(await becomes { window.attachedSheet != nil })
        await loseSession(env)
        #expect(await becomes { window.attachedSheet == nil })
        #expect(env.editors.kept.first === editor)
        await signIn(env, fake, "anna")
        #expect(await becomes { window.attachedSheet != nil })
        #expect(env.editors.current?.model === editor)
        #expect(editor.hasUnsavedEdits)
        env.editors.close()
        #expect(await becomes { window.attachedSheet == nil })
    }

    private func becomes(_ check: () -> Bool) async -> Bool {
        for _ in 0..<300 {
            if check() { return true }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return false
    }
}

/// The whole window over a fake NAS, with the grid controller the view made.
@MainActor
final class HostedLibrary {
    let env: AppEnvironment
    let fake: FakePhotosCore
    let window: NSWindow
    /// What the bubble at the bottom shows.
    let status: ActionStatus
    private let dir: URL
    private let suite = "hosted-\(UUID())"

    init(photos: Int, itemSize: Double? = nil) async throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        fake = FakePhotosCore()
        fake.assets[.personal] = (0..<photos).map {
            Asset(id: Int64($0), unitId: Int64($0) + 10_000, cacheKey: "v", filename: "\($0).jpg", mediaKind: .photo,
                  takenAt: 1_700_000_000, addedAt: nil, width: 1, height: 1,
                  fileSize: nil, space: .personal, serverVersion: 1)
        }
        fake.progressBySpace[.personal] = CrawlProgress(
            space: .personal, done: UInt64(photos), total: UInt64(photos), complete: true)
        fake.loginResult = .success(Session(sid: "S", synoToken: nil, username: "anna", deviceDid: nil))
        let defaults = UserDefaults(suiteName: suite)!
        if let itemSize { defaults.set(itemSize, forKey: GridZoomModel.storageKey) }
        env = AppEnvironment(core: fake, accountCacheDir: dir, host: "https://hosted.local:5001", defaults: defaults)
        await env.auth.attemptLogin(
            host: env.host, username: "anna", password: "pw", otpCode: nil, pinnedCertDer: nil, rememberMe: false)
        let watch = env.client.sessionWatch
        status = ActionStatus(account: { watch.epoch })
        window = NSWindow(
            contentRect: CGRect(x: 0, y: 0, width: 1100, height: 700), styleMask: [.titled], backing: .buffered,
            defer: false)
        window.isReleasedWhenClosed = false
        window.alphaValue = 0
        window.contentView = NSHostingView(rootView: LibraryView(env: env, status: status))
        window.orderBack(nil)
    }

    func close() {
        window.close()
        env.defaults.removePersistentDomain(forName: suite)
        try? FileManager.default.removeItem(at: dir)
    }

    /// Once the grid is on screen.
    func controller() async throws -> PhotoGridController {
        var found: PhotoGridController?
        _ = await Self.becomes { [self] in
            found = Self.views(in: window.contentView).lazy
                .compactMap { ($0 as? NSCollectionView)?.delegate as? PhotoGridController }.first
            return found != nil
        }
        return try #require(found)
    }

    static func becomes(_ check: () -> Bool) async -> Bool {
        for _ in 0..<300 {
            if check() { return true }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return false
    }

    static func views(in view: NSView?) -> [NSView] {
        guard let view else { return [] }
        return [view] + view.subviews.flatMap { views(in: $0) }
    }
}

/// What the library view connects to the grid.
@MainActor
struct LibraryGridHookupTests {
    @Test func theWindowSaysHowManyPhotosTheLibraryHas() async throws {
        let library = try await HostedLibrary(photos: 12); defer { library.close() }
        #expect(await HostedLibrary.becomes { library.window.subtitle == "12 items" })
    }

    @Test func theGridStartsWithTheTileSizeOfTheLastLaunchAndKeepsANewOne() async throws {
        let library = try await HostedLibrary(photos: 12, itemSize: 220); defer { library.close() }
        let controller = try await library.controller()
        #expect(controller.zoom.itemSize == 220)
        controller.applyZoom(itemSize: 100)
        #expect(library.env.defaults.double(forKey: GridZoomModel.storageKey) == 100)
    }

    @Test func aLostSelectionIsSaidOnScreen() async throws {
        let library = try await HostedLibrary(photos: 12); defer { library.close() }
        let controller = try await library.controller()
        #expect(await HostedLibrary.becomes { controller.onSelectionLost != nil })
        #expect(library.status.notice == nil)
        controller.onSelectionLost?()
        #expect(library.status.notice == PhotoGridController.selectionLostMessage)
    }

    @Test func aRefusedDragIsSaidOnScreen() async throws {
        let library = try await HostedLibrary(photos: 12); defer { library.close() }
        let controller = try await library.controller()
        #expect(await HostedLibrary.becomes { controller.onDragRefused != nil })
        #expect(library.status.notice == nil)
        controller.onDragRefused?()
        #expect(library.status.notice == PhotoGridController.dragRefusedMessage)
    }

    @Test func theGridTakesTheKeysBackAfterTheViewerButNotFromTheSearchField() async throws {
        let library = try await HostedLibrary(photos: 12); defer { library.close() }
        let controller = try await library.controller()
        #expect(await HostedLibrary.becomes { controller.onOpenDetail != nil && library.env.dataSource.item(at: 5) != nil })
        let window = library.window
        func isViewerUp() -> Bool {
            HostedLibrary.views(in: window.contentView).contains { $0 is KeyCatcherView }
        }

        controller.onOpenDetail?(5)
        #expect(await HostedLibrary.becomes { isViewerUp() && window.firstResponder is KeyCatcherView })
        controller.onClearSelection?()
        #expect(await HostedLibrary.becomes { window.firstResponder === controller.collectionView })

        controller.onOpenDetail?(5)
        #expect(await HostedLibrary.becomes { isViewerUp() && window.firstResponder is KeyCatcherView })
        let field = NSTextField(string: "beach")
        window.contentView?.addSubview(field)
        #expect(window.makeFirstResponder(field))
        #expect(window.firstResponder is NSText)
        controller.onClearSelection?()
        #expect(await HostedLibrary.becomes { !isViewerUp() })
        try await Task.sleep(for: .milliseconds(200))
        #expect(window.firstResponder is NSText, "still typing")
    }
}

/// The unit tests run inside the real app, which must not open what belongs to
/// the user.
@MainActor
struct TestHostFenceTests {
    private struct NoRoom: Error {}

    @Test func aTestRunGetsTemporaryFoldersAndANormalLaunchTheUsual() throws {
        let folder = URL(fileURLWithPath: "/nowhere/temporary")
        let test = try AppPaths.forThisRun(isUnitTest: true) { folder }
        #expect(test.dbDir.path == "/nowhere/temporary/db")
        #expect(test.cacheDir.path == "/nowhere/temporary/cache")

        let normal = try AppPaths.forThisRun(isUnitTest: false) { throw NoRoom() }
        #expect(normal.dbDir.path.hasSuffix("/Library/Application Support/SynologyNativePhotos/db"))
        #expect(normal.cacheDir.path.hasSuffix("/Library/Caches/SynologyNativePhotos/cache"))
    }

    @Test func aTestRunWithoutATemporaryFolderStops() {
        #expect(throws: NoRoom.self) { try AppPaths.forThisRun(isUnitTest: true) { throw NoRoom() } }
    }

    @Test func theRunningHostIsInATemporaryFolderAndSignedOut() throws {
        let env = try #require(AppEnvironment.launched)
        let temporary = FileManager.default.temporaryDirectory.standardizedFileURL.path
        #expect(env.accountCacheDir.standardizedFileURL.path.hasPrefix(temporary + "/SynologyNativePhotos.testhost."))
        #expect(env.host.isEmpty)
        #expect(env.auth.phase == .loggedOut)
        #expect(env.defaults !== UserDefaults.standard)
        #expect(UserDefaults.app !== UserDefaults.standard)
        // The index is beside the cache.
        let index = env.accountCacheDir.deletingLastPathComponent().appendingPathComponent("db")
        #expect(try !FileManager.default.contentsOfDirectory(atPath: index.path).isEmpty)
    }
}

@MainActor
struct AppEnvironmentTests {
    @Test func theWindowOpensInTheThemeThatTheUserChose() async throws {
        let before = NSApp.appearance
        let suite = "theme-\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        defer {
            NSApp.appearance = before
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: dir)
        }
        CacheSettingsStore(defaults: defaults).theme = .dark
        let env = AppEnvironment(
            core: FakePhotosCore(), accountCacheDir: dir, host: "https://environment.local:5001", defaults: defaults)
        let window = NSWindow(
            contentRect: CGRect(x: 0, y: 0, width: 500, height: 500), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.alphaValue = 0
        window.contentView = NSHostingView(rootView: RootView(env: env))
        window.orderBack(nil)
        defer { window.close() }
        #expect(await HostedLibrary.becomes { NSApp.appearance?.name == .darkAqua })
    }

    /// Ids mean other photos under another account.
    @Test func anOriginalThatArrivesAfterAnotherSignInIsNotKept() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("environment-\(UUID())")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let env = AppEnvironment(core: FakePhotosCore(), accountCacheDir: dir, host: "https://environment.local:5001")
        let download = dir.appendingPathComponent("download")
        let watch = env.client.sessionWatch
        for signsIn in [true, false] {
            try Data(count: 10).write(to: download)
            let original = Task {
                try await env.originalCache.withOriginal(
                    cacheKey: "k", preferredFilename: "x.jpg",
                    download: {
                        if signsIn { watch.advance() }
                        return download.path
                    }, { try Data(contentsOf: $0).count })
            }
            if signsIn {
                await #expect(throws: CancellationError.self) { try await original.value }
                #expect(await env.originalCache.diskFileCount() == 0)
            } else {
                #expect(try await original.value == 10)
            }
        }
    }
}

struct OpenPhotoTests {
    @Test func aDeleteClosesTheViewerOnlyOnThatPhotoOrInAMapGroup() {
        #expect(OpenPhoto.closes(open: 2, deleted: [1, 2], inMapGroup: false))
        #expect(!OpenPhoto.closes(open: 3, deleted: [1, 2], inMapGroup: false))
        #expect(!OpenPhoto.closes(open: nil, deleted: [1, 2], inMapGroup: false))
        #expect(OpenPhoto.closes(open: 3, deleted: [1, 2], inMapGroup: true))
    }

    @Test func aListReadAgainKeepsTheViewerOnlyOnTheSamePhoto() {
        #expect(OpenPhoto.stays(before: 1, now: 1))
        #expect(!OpenPhoto.stays(before: 1, now: 2))
        #expect(!OpenPhoto.stays(before: 1, now: nil))
    }

    @Test func anAlbumChangeClosesTheViewerOnlyWhenPhotosLeftTheAlbumOnScreen() {
        let left = CollectionsController.Change.albums(id: 5, photosLeft: true)
        #expect(OpenPhoto.closes(after: left, shown: .album(id: 5)))
        #expect(!OpenPhoto.closes(after: left, shown: .album(id: 6)))
        #expect(!OpenPhoto.closes(after: left, shown: nil))
        #expect(!OpenPhoto.closes(after: .albums(id: 5, photosLeft: false), shown: .album(id: 5)))
        #expect(OpenPhoto.closes(after: .favorites(photosLeft: true), shown: .favorites))
    }
}

/// In the real view: a wrong target would change photos that nobody chose.
@MainActor
struct ActionTargetTests {
    private func addToFavorites(_ library: HostedLibrary, _ controller: PhotoGridController) async throws {
        let item = try #require(controller.photoMenuItems?().first { $0.title == "Add to Favorites" })
        _ = item.target?.perform(item.action, with: item)
        let before = library.fake.collectionCalls.count
        #expect(await HostedLibrary.becomes { library.fake.collectionCalls.count > before })
        #expect(await HostedLibrary.becomes { library.status.begin() })
        library.status.finish()
    }

    @Test func anActionGetsTheOpenPhotoAndOtherwiseTheSelection() async throws {
        let library = try await HostedLibrary(photos: 12); defer { library.close() }
        let controller = try await library.controller()
        #expect(await HostedLibrary.becomes { controller.photoMenuItems != nil && library.env.dataSource.item(at: 5) != nil })
        #expect(controller.photoMenuItems?().isEmpty == true, "nothing is selected")

        controller.selection.click(3)
        try await addToFavorites(library, controller)
        controller.onOpenDetail?(5)
        try await addToFavorites(library, controller)
        controller.onClearSelection?()
        try await addToFavorites(library, controller)
        #expect(library.fake.collectionCalls == [.favorite([3], true), .favorite([5], true), .favorite([3], true)])
    }

    @Test func aPhotoThatIsNotLoadedGetsNoActionInsteadOfTheSelection() {
        #expect(ActionTarget.of(isViewerOpen: true, open: nil, isPhotoGrid: true, hasSelection: true) == .nothing)
        #expect(ActionTarget.of(isViewerOpen: false, open: nil, isPhotoGrid: true, hasSelection: true) == .selection)
        #expect(ActionTarget.of(isViewerOpen: false, open: nil, isPhotoGrid: false, hasSelection: true) == .nothing)
        #expect(ActionTarget.of(isViewerOpen: false, open: nil, isPhotoGrid: true, hasSelection: false) == .nothing)
    }
}

struct LibraryProblemTests {
    private func shown(
        library: Bool = true, filtered: Bool = false, photos: Bool = true, sync: String? = "No answer.",
        page: String? = "Gone."
    ) -> [LibraryProblem] {
        LibraryProblem.shown(
            isLibraryGrid: library, isFiltered: filtered, isPhotoGrid: photos, syncFailure: sync, pageFailure: page)
    }

    @Test func aFailedSyncIsSaidOnlyOverTheListThatItIsAbout() {
        #expect(shown(page: nil) == [.sync("No answer.")])
        #expect(shown(library: false, page: nil).isEmpty)
        #expect(shown(filtered: true, page: nil).isEmpty)
        #expect(shown(sync: nil, page: nil).isEmpty)
    }

    @Test func photosThatDidNotLoadAreSaidOverEveryGrid() {
        #expect(shown(sync: nil) == [.photos("Gone.")])
        #expect(shown(library: false) == [.photos("Gone.")])
        #expect(shown(filtered: true) == [.photos("Gone.")])
        #expect(shown(library: false, photos: false).isEmpty)
        #expect(shown() == [.sync("No answer."), .photos("Gone.")])
    }

    @Test func eachSaysWhatFailedAndWhy() {
        #expect(LibraryProblem.sync("No answer.").text == "Could not check for changes. No answer.")
        #expect(LibraryProblem.photos("Gone.").text == "Some photos could not be loaded. Gone.")
        #expect(LibraryProblem.sync("").id == "library.syncfailed")
        #expect(LibraryProblem.photos("").id == "library.pagefailed")
    }
}

/// VF-1: the view wiring behind 9fad604 and fdf4855, driven through the seams
/// the view now calls (`LibraryStartup.prepare`, `SearchSession.run`,
/// `SearchSession.dropForSidebarChange`).
@MainActor
struct LibraryWiringTests {
    private func asset(_ id: Int64) -> Asset {
        Asset(id: id, unitId: id + 10_000, cacheKey: "v", filename: "\(id).jpg", mediaKind: .photo,
              takenAt: 1_700_000_000, addedAt: nil, width: 1, height: 1,
              fileSize: nil, space: .personal, serverVersion: id)
    }

    private func makeFake() -> FakePhotosCore {
        let fake = FakePhotosCore()
        fake.assets[.personal] = (0..<10).map { asset(Int64($0)) }
        fake.assetsForKeyword["dog"] = (0..<3).map { asset(Int64($0) + 9000) }
        fake.progressBySpace[.personal] = CrawlProgress(space: .personal, done: 10, total: 10, complete: true)
        return fake
    }

    private func makeDataSource(_ fake: FakePhotosCore) -> WindowedDataSource {
        WindowedDataSource(client: PhotosCoreClient(core: fake), space: .personal, pageSize: 50)
    }

    /// 9fad604: a re-login builds the view over a data source still on a search.
    @Test func startupRestoresTheLibraryWhenTheDataSourceIsStillOnASearch() async throws {
        let fake = makeFake()
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("wiring-\(UUID())")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let env = AppEnvironment(core: fake, accountCacheDir: dir, host: "https://wiring.local:5001")
        await env.dataSource.setSearch("dog")
        _ = await env.dataSource.loadWindow(offset: 0, limit: 50)
        #expect(env.dataSource.totalCount == 3)

        await LibraryStartup.prepare(env: env)

        #expect(env.dataSource.isShowingSpace(.personal))
        #expect(env.dataSource.totalCount == 10, "the library, not the old search, must be showing")
    }

    /// The data source outlives a sign out, and its rows are then another
    /// account's: a delete would send their ids.
    @Test func startupDropsTheRowsOfTheAccountBefore() async throws {
        let fake = makeFake()
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("wiring-\(UUID())")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let env = AppEnvironment(core: fake, accountCacheDir: dir, host: "https://wiring.local:5001")
        let size = env.dataSource.pageSize
        fake.assets[.personal] = (0..<(2 * size)).map { asset(Int64($0)) }
        await LibraryStartup.prepare(env: env)
        await env.dataSource.loadWindow(offset: size, limit: size)
        let before = env.dataSource.generation

        fake.assets[.personal] = (0..<(2 * size)).map { asset(Int64($0) + 7000) }
        await LibraryStartup.prepare(env: env)
        #expect(env.dataSource.residentItem(at: size) == nil)
        #expect(env.dataSource.residentItem(at: 0)?.id == 7000)
        #expect(env.dataSource.generation != before)
    }

    /// People and places of one account must not be offered to the next.
    @Test func startupForgetsTheFiltersAndCoversOfTheAccountBefore() async throws {
        let fake = makeFake()
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("wiring-\(UUID())")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let env = AppEnvironment(core: fake, accountCacheDir: dir, host: "https://wiring.local:5001")
        env.quickFilter.personId = 7
        env.searchFilters.startDate = Date()
        let image = NSImage(size: NSSize(width: 2, height: 2), flipped: false) { NSColor.red.setFill(); $0.fill(); return true }
        fake.thumbnailResult = .success(ThumbnailData(cachedPath: "", bytes: try #require(image.tiffRepresentation)))
        #expect(await env.discoveryCoverCache.cover(unitId: 1) != nil)
        #expect(fake.thumbnailCallCount == 1)
        await LibraryStartup.prepare(env: env)
        #expect(!env.quickFilter.hasActiveFilter)
        #expect(env.searchFilters.startDate == nil)
        _ = await env.discoveryCoverCache.cover(unitId: 1)
        #expect(fake.thumbnailCallCount == 2, "the picture came from the account before")
    }

    /// fdf4855: a sidebar change drops an active search and invalidates runs.
    @Test func aSidebarChangeDropsAnActiveSearchAndInFlightRuns() {
        let session = SearchSession()
        let token = session.begin()
        #expect(session.commit("dog", token: token))
        let inFlight = session.begin()
        #expect(session.dropForSidebarChange(queryText: "dog"))
        #expect(session.activeKeyword == nil)
        #expect(session.commit("dog", token: inFlight) == false)
    }

    @Test func aSidebarChangeWithNoSearchAndAnEmptyBoxDropsNothing() {
        let session = SearchSession()
        let token = session.begin()
        #expect(session.dropForSidebarChange(queryText: "") == false)
        #expect(session.isCurrent(token), "an idle sidebar change must not invalidate a run")
    }

    @Test func aSidebarChangeWithTextInTheBoxButNoActiveSearchStillCancels() {
        let session = SearchSession()
        let token = session.begin()
        #expect(session.dropForSidebarChange(queryText: "do"))
        #expect(session.isCurrent(token) == false)
    }

    private func runDog(
        _ session: SearchSession, token: Int?, ds: WindowedDataSource, box: String,
        events: Events
    ) async {
        await session.run(
            "dog", token: token, dataSource: ds,
            filters: SearchFilters(startTime: nil, endTime: nil),
            queryText: { box },
            prepare: { events.prepared += 1 },
            applySnapshot: { events.snapshots += 1 },
            restoreRoute: { events.restores += 1 })
    }

    @MainActor final class Events { var prepared = 0; var snapshots = 0; var restores = 0 }

    @Test func aCurrentRunShowsTheResultsAndCommits() async {
        let fake = makeFake()
        let ds = makeDataSource(fake)
        let session = SearchSession()
        let events = Events()
        await runDog(session, token: nil, ds: ds, box: "dog", events: events)
        #expect(session.activeKeyword == "dog")
        #expect(ds.totalCount == 3)
        #expect(events.prepared == 1 && events.snapshots == 1 && events.restores == 0)
    }

    /// A run already superseded before it starts must not touch the data source.
    @Test func aSupersededRunDoesNothingAtAll() async {
        let fake = makeFake()
        let ds = makeDataSource(fake)
        let session = SearchSession()
        let events = Events()
        let token = session.begin()
        session.cancel()
        await runDog(session, token: token, ds: ds, box: "", events: events)
        #expect(session.activeKeyword == nil)
        #expect(events.prepared == 0 && events.snapshots == 0 && events.restores == 0)
        #expect(fake.searchAssetsFilteredCallCount + fake.searchAssetsCallCount == 0)
    }

    /// R5-7: the box is cleared while the NAS is answering. The run must not
    /// commit or show results, and must put the route back.
    @Test func aRunClearedWhileTheNasAnswersAbandonsAndRestoresTheRoute() async {
        let fake = makeFake()
        let ds = makeDataSource(fake)
        let session = SearchSession()
        let events = Events()
        fake.onSearchCall = { session.cancel() }
        await runDog(session, token: nil, ds: ds, box: "  ", events: events)
        #expect(session.activeKeyword == nil, "a cleared run must not commit")
        #expect(events.snapshots == 0)
        #expect(events.restores == 1)
    }

    /// Superseded by a newer keystroke (box not empty): abandon, but leave the
    /// route alone because the newer run will take over.
    @Test func aRunSupersededByANewerKeystrokeAbandonsWithoutRestoring() async {
        let fake = makeFake()
        let ds = makeDataSource(fake)
        let session = SearchSession()
        let events = Events()
        fake.onSearchCall = { _ = session.begin() }
        await runDog(session, token: nil, ds: ds, box: "dogs", events: events)
        #expect(session.activeKeyword == nil)
        #expect(events.snapshots == 0)
        #expect(events.restores == 0)
    }
}

/// VF-1 wiring guard. The four view hunks (LibraryView `.task`, the sidebar
/// drop and `runSearch`, the RecentlyDeletedView context menu and the editor
/// `.alert`) cannot be driven without a scene, so the behaviour lives in the
/// seams tested above and this pins that each view still calls its seam.
/// Reverting a view hunk to its old inline code fails here.
struct ViewWiringGuardTests {
    private func source(_ relative: String) throws -> String {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("MySynologyPhotos")
        return try String(contentsOf: root.appendingPathComponent(relative), encoding: .utf8)
    }

    @Test func libraryViewCallsTheStartupAndSearchSeams() throws {
        let s = try source("RootView.swift")
        #expect(s.contains("await LibraryStartup.prepare(env: env)"))
        #expect(s.contains("searchSession.dropForSidebarChange(queryText: searchQuery)"))
        #expect(s.contains("await searchSession.run("))
    }

    @Test func recentlyDeletedContextMenuCallsTheEntryTargetingSeams() throws {
        let s = try source("Trash/RecentlyDeletedView.swift")
        #expect(s.contains("model.restoreFromContextMenu(item.recyclePath)"))
        #expect(s.contains("model.requestEmptyFromContextMenu(item.recyclePath)"))
        #expect(!s.contains("model.toggle(item.recyclePath) }\n                                Task"))
    }

    @Test func editorShowsTheSaveFailureAlertFromTheModelBinding() throws {
        let s = try source("Detail/PhotoEditorView.swift")
        #expect(s.contains(".alert("))
        #expect(s.contains("\"Could Not Save\""))
        #expect(s.contains("model.isShowingSaveFailure"))
    }
}
