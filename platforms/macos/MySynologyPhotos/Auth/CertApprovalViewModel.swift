import Foundation
import PhotosCore

/// Trust-on-first-use state for the certificate approval prompt.
///
/// `idle` is the state before any host has been checked. `needsApproval`
/// carries the fetched `CertInfo` so the view can render the fingerprint
/// and subject for the user to compare/approve. `approved` means the DER
/// is now pinned in a file and ready to use for `login`. `failed`
/// covers a fetch that could not complete at all (host unreachable, DNS
/// failure, etc), which is different from the user declining to approve
/// (there is no state for that: declining just leaves the flow at
/// `needsApproval`, since there is nothing further to do until the user
/// either approves or gives up).
enum CertTrustPhase: Equatable {
    case idle
    case checking
    case needsApproval(CertInfo)
    case approved(Data)
    case failed(message: String)
}

/// Drives the trust-on-first-use certificate approval flow for one host at
/// a time: on `checkHost`, load any already-pinned DER from its file;
/// if there is none, fetch the server's live certificate over
/// `PhotosCore.fetchCertificate` and surface it for the user to approve.
///
/// Depends on `PhotosCoreProtocol` (not a concrete client) so tests can
/// drive every transition with `FakePhotosCore`, matching the pattern
/// `AuthStateMachine` already uses.
@MainActor
@Observable
final class CertApprovalViewModel {
    private let client: PhotosCoreProtocol
    var phase: CertTrustPhase = .idle
    /// An approved certificate was replaced by another one.
    private(set) var isChanged = false
    /// Where the certificate that waits for approval came from.
    private(set) var pendingHost = ""

    init(client: PhotosCoreProtocol) {
        self.client = client
    }

    /// The DER to use as `Connection.pinnedCertDer` right now, if the flow
    /// has one ready (already pinned, or freshly approved this session).
    var pinnedCertDer: Data? {
        if case .approved(let der) = phase { return der }
        return nil
    }

    /// Checks `host`: if a pin is already stored, loads it straight into
    /// `.approved` with no network call. Otherwise fetches the live
    /// certificate and moves to `.needsApproval` for the user to review.
    ///
    /// Safe to call again for a different host; each call replaces `phase`
    /// from scratch, there is no per-host history kept beyond what is in
    /// the pinned certificate file.
    func checkHost(_ host: String) async {
        if let stored = (try? KeychainCertPin.load(host: host)) ?? nil {
            phase = .approved(stored)
            return
        }
        phase = .checking
        isChanged = false
        do {
            let info = try await client.fetchCertificate(host: host)
            pendingHost = host
            phase = .needsApproval(info)
        } catch let error as CoreError {
            phase = .failed(message: error.userMessage)
        } catch {
            phase = .failed(message: error.localizedDescription)
        }
    }

    /// A replaced certificate looks like a network failure. Looks at what the
    /// server presents now and asks again when it is not the approved one.
    func askIfChanged(host: String) async -> Bool {
        guard let pin = pinnedCertDer, let found = try? await client.fetchCertificate(host: host),
              found.der != pin else { return false }
        pendingHost = host
        isChanged = true
        phase = .needsApproval(found)
        return true
    }

    /// Approves the certificate that waits for it and pins it for the host it
    /// came from. False when nothing waits, or when it is for another host
    /// than `host`: the address was edited while the question was open.
    func approve(host: String) -> Bool {
        guard case .needsApproval(let info) = phase else { return false }
        guard host == pendingHost else {
            phase = .idle
            return false
        }
        try? KeychainCertPin.save(der: info.der, host: host)
        phase = .approved(info.der)
        return true
    }
}
