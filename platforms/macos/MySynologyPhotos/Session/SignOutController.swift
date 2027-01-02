import Foundation
import PhotosCore

/// Clean single-account sign-out / account-switch teardown.
///
/// This is deliberately narrow: one account signed in at a time (locked
/// decision, see the brief), so "sign out" always means "tear this one
/// account down completely and land back on the login screen." It is not an
/// account manager and never will store more than one account's material at
/// once.
///
/// Sequence, always run in this order regardless of failures along the way:
///  1. Advance `sessionWatch`: what was started before no longer counts.
///  2. Clear this account's Keychain-stored SID (`KeychainSID.clear`) so a
///     later launch's `AuthStateMachine.restore` has nothing to restore and
///     genuinely lands on the login screen rather than silently re-logging
///     the old account back in.
///  3. Wipe this account's on-disk cache directory (thumbnails, any other
///     per-account cached files) so a subsequent sign-in under a different
///     account can never read stale bytes left behind by this one.
///  4. Drop the in-memory thumbnail cache (`ThumbnailCache`) and run the
///     optional temp-cache teardown hook, so nothing from this account's
///     session lingers in memory either.
///  5. Sign out in the core (`PhotosCoreClient.signOut`), which waits for the
///     NAS to drop the session too. That can take long, and the NAS can refuse
///     the old session meanwhile, which shows the login screen: somebody else
///     may be signed in when the wait is over. All above is done before it, so
///     that it cannot take anything from them.
///  6. Only if nobody signed in meanwhile: steps 3 and 4 again, for photos that
///     arrived during the wait, and `AuthStateMachine` back to `.loggedOut`,
///     the state the login view renders from.
///
/// This type never touches the NAS beyond the ordinary, reversible act of
/// logging the session out server-side (the same as closing a browser tab on
/// DSM); it never deletes, moves, or edits any asset on the NAS. All cache
/// wiping here is local-only.
///
/// Safety: every step is best-effort. A `PhotosCoreClient.signOut()` that
/// throws (already logged out, network drop, expired session) does not stop
/// the teardown, nor does a Keychain error, nor a filesystem error clearing
/// the cache directory. The point of "sign out" is to *always* land the app
/// back on the login screen for a clean account switch; a partial failure on
/// any one of these best-effort steps must never leave the user stuck mid
/// sign-out. `auth.reset()` runs last unless somebody signed in meanwhile, so
/// `signOut()` never leaves the old account on screen and is safe to call again
/// (idempotent) if the app is already signed out. Only a session that stays in
/// the Keychain is told there (`.invalid` instead of `.loggedOut`).
@MainActor
final class SignOutController {
    private let client: PhotosCoreClient
    private let auth: AuthStateMachine
    private let keychainHost: String
    private let keychainUsername: String
    private let accountCacheDir: URL
    private let thumbnailCache: ThumbnailCache
    private let clearTempCache: () async -> Void
    private let clearSession: (_ host: String, _ username: String) throws -> Void

    /// - Parameters:
    ///   - client: bridge to the core; asked to log the session out
    ///     server-side.
    ///   - auth: the app's single `AuthStateMachine`; reset to `.loggedOut`
    ///     once teardown completes.
    ///   - keychainHost: host the stored SID was saved under, matching what
    ///     `AuthStateMachine.attemptLogin`/`restore` used.
    ///   - keychainUsername: account whose Keychain entry is cleared.
    ///   - accountCacheDir: this account's on-disk cache directory (e.g. its
    ///     thumbnail cache folder). Its *contents* are removed; the
    ///     directory itself is left in place so callers don't need to
    ///     recreate it before the next sign-in.
    ///   - thumbnailCache: in-memory thumbnail cache to drop.
    ///   - clearTempCache: optional hook for clearing any other per-account
    ///     temp/scratch cache (e.g. a downloaded-original temp-file cache).
    ///     Defaults to a no-op so this controller has no hard dependency on
    ///     a temp-cache type; callers that have one pass its clear method
    ///     (e.g. `tempCache.clearAll`) here.
    ///   - clearSession: removes the stored session; replaced in tests only.
    init(
        client: PhotosCoreClient,
        auth: AuthStateMachine,
        keychainHost: String,
        keychainUsername: String,
        accountCacheDir: URL,
        thumbnailCache: ThumbnailCache,
        clearTempCache: @escaping () async -> Void = {},
        clearSession: @escaping (_ host: String, _ username: String) throws -> Void = {
            try KeychainSID.clear(host: $0, username: $1)
        }
    ) {
        self.client = client
        self.auth = auth
        self.keychainHost = keychainHost
        self.keychainUsername = keychainUsername
        self.accountCacheDir = accountCacheDir
        self.thumbnailCache = thumbnailCache
        self.clearTempCache = clearTempCache
        self.clearSession = clearSession
    }

    /// Runs the full teardown sequence and lands on `.loggedOut`.
    ///
    /// Idempotent: calling this when already signed out (no live session,
    /// nothing in the Keychain, an empty or missing cache directory) is not
    /// an error, every step degrades to a no-op, and the phase is still
    /// `.loggedOut` afterward.
    func signOut() async {
        client.sessionWatch.advance()
        let epoch = client.sessionWatch.epoch

        // Before the wait: the next sign in may be of the same account.
        // Prefer the host the live session logged in with: the launch-time
        // host handed to the initialiser is empty after a first login.
        var isSessionKept = false
        do { try clearSession(auth.sessionHost ?? keychainHost, keychainUsername) } catch { isSessionKept = true }

        await clearCaches()

        // Best-effort: an already-expired session or a dropped connection must
        // not block the rest of the teardown.
        let isEndedOnNas: Bool
        do { try await client.signOut(); isEndedOnNas = true } catch { isEndedOnNas = false }

        guard isNobodySignedIn(since: epoch) else { return }
        await clearCaches()
        guard isNobodySignedIn(since: epoch) else { return }
        auth.reset(problem: isSessionKept ? Self.keptSessionMessage(isEndedOnNas: isEndedOnNas) : nil)
    }

    private func clearCaches() async {
        // Missing directory (nothing to clear) or a per-item removal failure
        // both fall through silently; whatever can be removed is removed.
        if let items = try? FileManager.default.contentsOfDirectory(
            at: accountCacheDir, includingPropertiesForKeys: nil
        ) {
            for item in items {
                try? FileManager.default.removeItem(at: item)
            }
        }
        await thumbnailCache.invalidate(assetId: -1)
        await clearTempCache()
    }

    /// Nor is trying to. The epoch also changes when the NAS refuses the old
    /// session during the sign out, and then the phase is `.expired`.
    private func isNobodySignedIn(since epoch: Int) -> Bool {
        client.sessionWatch.epoch == epoch || auth.phase == .expired
    }

    static func keptSessionMessage(isEndedOnNas: Bool) -> String {
        "You are signed out, but the saved session could not be removed from the Keychain. "
            + (isEndedOnNas ? "Your NAS has ended it, so it no longer works."
                : "Your NAS did not confirm the sign out, so the app may open signed in next time. "
                    + "Then sign out again.")
    }
}
