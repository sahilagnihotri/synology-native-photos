import Foundation
import PhotosCore

/// One user on one NAS. Two spellings of an address count as two: better to
/// ask again than to mix up accounts.
struct NasAccount: Hashable {
    let host: String
    let username: String
}

/// Every state the login UI can be in, driven entirely by `AuthStateMachine`.
///
/// `needsOtp` carries the username so the OTP screen can re-show it without
/// the caller having to thread it through separately, and `valid` carries the
/// live `Session` the rest of the app needs to make authenticated calls.
enum AuthPhase: Equatable {
    case loggedOut
    case authenticating
    case needsOtp(username: String)
    case restoring
    case valid(Session)
    case expired
    /// The remembered session is still there, only the NAS did not answer.
    case unreachable(message: String)
    case invalid(message: String)

    static func == (l: AuthPhase, r: AuthPhase) -> Bool {
        switch (l, r) {
        case (.loggedOut, .loggedOut), (.authenticating, .authenticating),
             (.restoring, .restoring), (.expired, .expired): return true
        case let (.needsOtp(a), .needsOtp(b)): return a == b
        case let (.valid(a), .valid(b)): return a == b
        case let (.invalid(a), .invalid(b)): return a == b
        case let (.unreachable(a), .unreachable(b)): return a == b
        default: return false
        }
    }
}

/// Drives the login UI end to end: idle, authenticating, needing a 2FA code,
/// restoring a stored session, or landed on valid/expired/invalid.
///
/// Depends on `PhotosCoreProtocol` directly rather than a concrete client so
/// tests can inject `FakePhotosCore` and drive every transition without a
/// live NAS. `phase` is the single source of truth the login view observes;
/// every method here only ever moves `phase` forward along a transition the
/// brief defines, never leaves it in a half-updated state.
@MainActor
@Observable
final class AuthStateMachine {
    private let client: PhotosCoreProtocol
    var phase: AuthPhase = .loggedOut
    /// Host the live session was established against (set on a successful
    /// login or restore, cleared by `reset`). Sign-out uses it to clear the
    /// Keychain item under the host the session was actually saved with.
    private(set) var sessionHost: String?
    /// Runs right before a session becomes valid, after a sign in or a restore.
    @ObservationIgnored var willSignIn: () -> Void = {}
    /// The last failure was the network, which is also what a replaced
    /// certificate looks like (see `LoginFormModel.submit`).
    private(set) var failedOnNetwork = false
    private var lastRestore: (host: String, username: String, pin: Data?)?
    private let watch: SessionWatch?

    init(client: PhotosCoreProtocol, watch: SessionWatch? = nil) {
        self.client = client
        self.watch = watch
        watch?.onRefused { [weak self] epoch in
            Task { @MainActor in self?.sessionLost(in: epoch) }
        }
    }

    /// Who is signed in and where, or nil.
    var account: NasAccount? {
        guard case .valid(let session) = phase, let sessionHost else { return nil }
        return NasAccount(host: sessionHost, username: session.username)
    }

    /// The NAS refused the session while the app was in use.
    private func sessionLost(in epoch: Int) {
        guard epoch == watch?.epoch, case .valid(let session) = phase else { return }
        watch?.advance()
        if let sessionHost { try? KeychainSID.clear(host: sessionHost, username: session.username) }
        sessionHost = nil
        phase = .expired
    }

    /// Attempts a login (or an OTP-code retry of one). On success the phase
    /// becomes `.valid`. With `rememberMe` the session and the device token
    /// DSM returns are saved to the Keychain; without it both are cleared for
    /// this account (the token stands in for the two-factor code, so it
    /// follows the same choice). A remembered session that this sign in
    /// replaces, of this account or of `previous`, is removed and ended on its
    /// NAS. On
    /// `CoreError.OtpRequired` the phase becomes `.needsOtp(username:)` so
    /// the view can re-prompt for a code and call this again with `otpCode`
    /// set. Any other failure becomes `.invalid(message:)` with a message
    /// suitable for display.
    func attemptLogin(
        host: String,
        username: String,
        password: String,
        otpCode: String?,
        pinnedCertDer: Data?,
        allowUntrustedTls: Bool = false,
        deviceToken: String? = nil,
        rememberMe: Bool = true,
        previous: (host: String, username: String)? = nil
    ) async {
        phase = .authenticating
        failedOnNetwork = false
        watch?.advance()
        let connection = Connection(
            host: host, verifyTls: true, pinnedCertDer: pinnedCertDer, allowUntrustedTls: allowUntrustedTls)
        do {
            let session = try await client.login(
                connection: connection,
                username: username,
                password: password,
                otpCode: otpCode,
                deviceToken: deviceToken
            )
            let account = (host: host, username: session.username)
            let replaced = [previous, account].compactMap { $0 }.compactMap {
                (try? KeychainSID.load(host: $0.host, username: $0.username)) ?? nil
            }
            if let previous, previous != account {
                try? KeychainSID.clear(host: previous.host, username: previous.username)
            }
            if rememberMe {
                if let did = session.deviceDid, !did.isEmpty {
                    try? KeychainDeviceToken.save(did, host: host, username: username)
                }
                try? KeychainSID.save(session, host: host)
            } else {
                try? KeychainSID.clear(host: host, username: session.username)
                try? KeychainDeviceToken.clear(host: host, username: username)
            }
            endReplaced(replaced, keeping: session.sid)
            sessionHost = host
            willSignIn()
            phase = .valid(session)
        } catch let error as CoreError {
            switch error {
            case .OtpRequired:
                phase = .needsOtp(username: username)
            case .Network:
                failedOnNetwork = true
                phase = .invalid(message: error.userMessage)
            default:
                phase = .invalid(message: error.userMessage)
            }
        } catch {
            phase = .invalid(message: error.localizedDescription)
        }
    }

    /// A replaced session would stay open on its NAS until it expires. In the
    /// background: that NAS may be away. Without a pin nothing is sent.
    private func endReplaced(_ sessions: [StoredSession], keeping sid: String) {
        for old in sessions where old.sid != sid {
            guard LoginHost.problem(old.host) == nil,
                  let pin = (try? KeychainCertPin.load(host: old.host)) ?? nil else { continue }
            let connection = Connection(host: old.host, verifyTls: true, pinnedCertDer: pin, allowUntrustedTls: false)
            Task { [client] in try? await client.endSession(connection: connection, session: old.session) }
        }
    }

    /// Tries the last `restore` again after the NAS did not answer.
    func retryRestore() async {
        guard let lastRestore else { return }
        await restore(host: lastRestore.host, username: lastRestore.username, pinnedCertDer: lastRestore.pin)
    }

    /// Restores a previously saved session for (host, username) without
    /// re-prompting for credentials, e.g. on app launch. Absence of a stored
    /// session or a decode failure is treated as a plain sign-out (back to
    /// `.loggedOut`) rather than an error, since there is nothing to recover.
    /// This is only ever reached when remember-me was on for that account
    /// (remember-me off never leaves anything in `KeychainSID` to load), so
    /// no separate remember-me check is needed here.
    func restore(host: String, username: String, pinnedCertDer: Data? = nil) async {
        guard let stored = (try? KeychainSID.load(host: host, username: username)) ?? nil else {
            phase = .loggedOut
            return
        }
        // Saved by an older version that allowed http.
        guard LoginHost.problem(host) == nil else {
            phase = .loggedOut
            return
        }
        lastRestore = (host, username, pinnedCertDer)
        phase = .restoring
        watch?.advance()
        let session = stored.session
        let connection = Connection(
            host: host, verifyTls: true, pinnedCertDer: pinnedCertDer, allowUntrustedTls: false)
        do {
            let state = try await client.restoreSession(connection: connection, session: session)
            switch state {
            case .valid:
                sessionHost = host
                willSignIn()
                phase = .valid(session)
            case .expired:
                phase = .expired
            case .invalid:
                phase = .invalid(message: "Stored session is no longer valid.")
            }
        } catch let error as CoreError {
            // The stored session is kept: the NAS may only be out of reach.
            phase = error.isRetryable
                ? .unreachable(message: error.userMessage) : .invalid(message: error.userMessage)
        } catch {
            phase = .unreachable(message: "Could not reach your NAS.")
        }
    }

    /// Returns to `.loggedOut`, the state a signed-out or freshly launched
    /// app should present. Does not touch the Keychain; callers that mean
    /// "sign out" should clear the stored session themselves first.
    /// `problem` is told on the sign in screen.
    func reset(problem: String? = nil) {
        watch?.advance()
        sessionHost = nil
        phase = problem.map { .invalid(message: $0) } ?? .loggedOut
    }
}

extension StoredSession {
    var session: Session { Session(sid: sid, synoToken: synoToken, username: username, deviceDid: deviceDid) }
}

/// The address of the NAS as the user types it.
enum LoginHost {
    /// https only: over http the password would be readable on the network.
    static func problem(_ text: String) -> String? {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.isEmpty || text.lowercased() == "https://" { return "Enter the address of your NAS." }
        if let scheme = text.range(of: "://"), text[..<scheme.lowerBound].lowercased() != "https" {
            return "Use an https:// address. Without it your password could be read on the network."
        }
        guard let url = URLComponents(string: clean(text)), url.host?.isEmpty == false,
              url.user == nil, url.password == nil, url.path.isEmpty, url.query == nil, url.fragment == nil
        else { return "That address is not valid. Example: https://192.168.1.10:5001" }
        return nil
    }

    /// A lower case https scheme, which is the only form the core recognizes,
    /// and no slash at the end, so one NAS has one certificate and session.
    static func clean(_ text: String) -> String {
        var text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        while text.hasSuffix("/") { text.removeLast() }
        if let scheme = text.range(of: "://") { text = String(text[scheme.upperBound...]) }
        return "https://" + text
    }
}
