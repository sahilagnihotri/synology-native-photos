import SwiftUI
import PhotosCore

/// Where this app run's local index (GRDB/SQLite) and on-disk thumbnail/temp
/// cache live. Both are per-machine, never synced anywhere: Application
/// Support for the durable local index, Caches for data the OS is free to
/// purge under disk pressure and this app can always regenerate from the NAS.
struct AppPaths {
    let dbDir: URL
    let cacheDir: URL

    /// The folders of the user, or for a unit test run new ones in a temporary
    /// folder. When that cannot be made it throws: a test run must never open
    /// the index and the cache of the user.
    static func forThisRun(
        isUnitTest: Bool = KeychainService.isUnitTestHost,
        makeTemporaryFolder: () throws -> URL = makeTestFolder
    ) throws -> AppPaths {
        guard isUnitTest else { return standard() }
        let folder = try makeTemporaryFolder()
        return AppPaths(
            dbDir: folder.appendingPathComponent("db", isDirectory: true),
            cacheDir: folder.appendingPathComponent("cache", isDirectory: true))
    }

    private static func makeTestFolder() throws -> URL {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("SynologyNativePhotos.testhost.\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        return folder
    }

    static func standard() -> AppPaths {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("SynologyNativePhotos", isDirectory: true)
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("SynologyNativePhotos", isDirectory: true)
        return AppPaths(
            dbDir: appSupport.appendingPathComponent("db", isDirectory: true),
            cacheDir: caches.appendingPathComponent("cache", isDirectory: true))
    }

    /// Creates both directories if missing. Throws rather than silently
    /// continuing: a `PhotosCore` opened against a directory that could not
    /// be created would just fail its own open with a less legible error.
    func ensureDirectoriesExist() throws {
        try FileManager.default.createDirectory(at: dbDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: cacheDir, withIntermediateDirectories: true)
    }
}

/// What `MySynologyPhotosApp` ends up showing: either the composed
/// `AppEnvironment` for a working core, or a message when the local store
/// could not be opened at all. Local-store-open failure (a corrupt SQLite
/// file, an unwritable directory, disk full) is not something the login
/// screen or a crash can meaningfully recover from, so it gets its own
/// terminal-looking screen instead of either.
private enum LaunchOutcome {
    case ready(AppEnvironment)
    case storeFailed(String)
}

extension AppEnvironment {
    /// The one the running app opened.
    fileprivate(set) static var launched: AppEnvironment?
}

/// Builds the real `AppEnvironment`, guarding `PhotosCore`'s constructor
/// (Task 32) with `CoreError` rather than trusting it to succeed. Failure
/// here means the local index/cache directories could not be opened at
/// all, e.g. disk full or a permissions problem; it must show an error
/// screen, not crash the app.
///
/// `host` is whatever this launch will use to scope the Keychain lookup
/// `AuthStateMachine.restore`/`attemptLogin` save under: the host of a
/// previously stored session if one exists (single-account app, see
/// `KeychainSID.loadAccountToRestore`), or empty when there is none yet,
/// since `LoginView` always supplies its own host text field value on the
/// first-ever sign-in and `AppEnvironment.host` only matters for
/// `SignOutController`'s Keychain-clear step thereafter, which is guarded
/// on `AuthPhase.valid` (a session that itself only exists once a host has
/// been used).
@MainActor
private func makeLaunchOutcome() -> LaunchOutcome {
    // A unit test host never reads stored sessions (see KeychainService).
    let storedHost = KeychainService.isUnitTestHost
        ? ""
        : KeychainSID.loadAccountToRestore(lastSignIn: LoginPreferencesStore.load())?.host ?? ""
    do {
        let paths = try AppPaths.forThisRun()
        try paths.ensureDirectoriesExist()
        let core = try PhotosCore(dbDir: paths.dbDir.path, cacheDir: paths.cacheDir.path)
        let env = AppEnvironment(core: core, accountCacheDir: paths.cacheDir, host: storedHost)
        AppEnvironment.launched = env
        EditorQuitGuard.keptEditors = { env.editors.kept }
        return .ready(env)
    } catch let error as CoreError {
        return .storeFailed(error.userMessage)
    } catch {
        return .storeFailed(error.localizedDescription)
    }
}

@main
struct MySynologyPhotosApp: App {
    /// Scene id for the custom About window, opened from the app menu's
    /// "About MySynology Photos" item (see the `.commands` block below).
    static let aboutWindowID = "about"

    /// Asks before Quit drops the edits of an open editor.
    @NSApplicationDelegateAdaptor(EditorQuitGuard.self) private var quitGuard

    private let outcome: LaunchOutcome

    init() {
        self.outcome = Self.makeOutcomeAndRestore()
    }

    /// Builds the environment and, on success, kicks off the launch
    /// restore-session attempt (`AuthStateMachine.restore`) so the app can
    /// land straight on the library without the user re-entering
    /// credentials, per the safety invariant that nothing here ever
    /// invents a session: `restore` itself decides `.valid` vs `.expired`
    /// vs `.loggedOut` from what is actually in the Keychain and confirmed
    /// against the NAS. With nothing stored (fresh install, or after a
    /// sign-out), `env.host` is empty and `restore` is skipped entirely;
    /// `RootRouter` reads `env.auth.phase` still at its initial
    /// `.loggedOut` and renders the login screen.
    @MainActor
    private static func makeOutcomeAndRestore() -> LaunchOutcome {
        // As the host of a unit test run, touch no stored state at all: no
        // legacy migration, no session restore. Tests set up their own.
        if KeychainService.isUnitTestHost {
            return makeLaunchOutcome()
        }
        // One-time cleanup: any pin left over from the old Keychain-backed
        // store is copied to the file store and removed from the Keychain,
        // so a launch after upgrading past this change never prompts for
        // Keychain access to read a pin again.
        KeychainCertPin.migrateAllFromLegacyKeychain()

        let outcome = makeLaunchOutcome()
        let stored = KeychainSID.loadAccountToRestore(lastSignIn: LoginPreferencesStore.load())
        if case .ready(let env) = outcome, let stored {
            // The pinned cert for this host (if one was approved on an
            // earlier launch) is loaded here so a restored session goes
            // through the same trusted-server check a fresh login would;
            // restore never trusts a host it has no pin for beyond
            // whatever the underlying `Connection.verifyTls` system-trust
            // path already provides. Absence of a pin (LAN-only setups,
            // or a host never TOFU-approved) is not an error, `restore`
            // simply proceeds with `pinnedCertDer = nil`.
            let pin = try? KeychainCertPin.load(host: stored.host)
            Task { @MainActor in
                await env.auth.restore(host: stored.host, username: stored.username, pinnedCertDer: pin ?? nil)
            }
        }
        return outcome
    }

    var body: some Scene {
        WindowGroup {
            switch outcome {
            case .ready(let env):
                RootView(env: env).frame(minWidth: 900, minHeight: 600)
            case .storeFailed(let message):
                StoreFailedView(message: message).frame(minWidth: 480, minHeight: 320)
            }
        }
        .commands {
            // Replace the stock "About MySynologyPhotos" item so it opens our
            // custom About window (app + build, git commit, core version, and
            // the Synology API versions) instead of the default panel.
            CommandGroup(replacing: .appInfo) {
                AboutMenuButton()
            }
            // The real menu bar: Edit/View items surfacing the grid and viewer
            // commands the app already implements (undo delete, zoom, info,
            // sidebar), wired to the running window via FocusedValues.
            LibraryCommands()
        }

        // Fixed-size, non-resizable About window, opened by id from the menu
        // button above. A dedicated Window scene (rather than the AppKit
        // standard about panel) is what lets it show the richer version info.
        Window("About MySynology Photos", id: Self.aboutWindowID) {
            AboutView()
        }
        .windowResizability(.contentSize)
        .defaultPosition(.center)

        // Preferences window (Cmd-,): the cache size controls. Wired to the
        // running `OriginalImageCache` when the local store opened, so a size
        // change live-applies and the usage/clear controls act on the real
        // cache; on a store-open failure there is no live cache and the panel
        // just persists the chosen sizes for next launch.
        Settings {
            CacheSettingsView(model: CacheSettingsModel(store: CacheSettingsStore(defaults: .app), cache: settingsCache))
        }
    }

    /// The live original cache to wire the Settings panel to, or `nil` when the
    /// local store failed to open (no environment was built).
    @MainActor
    private var settingsCache: OriginalImageCache? {
        if case .ready(let env) = outcome { return env.originalCache }
        return nil
    }
}

/// The app menu's "About MySynology Photos" item. A tiny view rather than an
/// inline button so it can read the `openWindow` action out of the
/// environment (which command content receives) to open the About window.
private struct AboutMenuButton: View {
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Button("About MySynology Photos") {
            openWindow(id: MySynologyPhotosApp.aboutWindowID)
        }
    }
}

/// Shown when the local store (`PhotosCore(dbDir:cacheDir:)`) could not be
/// opened at all. There is no retry action here on purpose: the failure
/// modes that reach this screen (disk full, permissions, corrupt file) are
/// not things a button press inside the same process run can fix.
private struct StoreFailedView: View {
    let message: String

    var body: some View {
        VStack(spacing: 12) {
            Image(systemName: "exclamationmark.triangle").font(.largeTitle).foregroundStyle(.red)
            Text("Could not open the local photo index").font(.title2).bold()
            Text(message).font(.callout).foregroundStyle(.secondary).multilineTextAlignment(.center)
        }
        .padding(24)
        .accessibilityIdentifier("launch.storefailed")
    }
}
