import Foundation
import PhotosCore

/// What the user is told about an action on photos, and the turn it holds:
/// one action of a kind runs at a time. Ends silently when the account it
/// began in is gone, so the next user never sees a message about it.
@MainActor
@Observable
final class ActionStatus {
    /// What is going on, or nil.
    private(set) var working: String?
    private(set) var canCancel = false
    private(set) var isBusy = false
    /// Cancelled steps that the NAS has not answered yet. They take no turn.
    private(set) var finishing = 0
    /// Good news, which goes away by itself.
    var notice: String?
    var errorMessage: String?

    @ObservationIgnored private let account: () -> Int
    @ObservationIgnored private let loadDelay: Duration
    @ObservationIgnored private var started = 0
    @ObservationIgnored private var hasEnded = false
    @ObservationIgnored private var onCancel: (() -> Void)?

    static let busyMessage = "Another change is still running. Try again when it is done."
    static let finishingText = "Cancelled. Your NAS is still finishing the last request."
    static let loadingText = "Loading the selected photos..."
    static let selectAllFailedMessage = "Not all photos could be loaded, so nothing was selected. Try again."
    static let listChangedMessage =
        "The list changed or could not be loaded completely. Nothing was done. Select again."

    /// - Parameters:
    ///   - account: changes at every sign in and sign out.
    ///   - loadDelay: a shorter load is not worth a message.
    init(account: @escaping () -> Int, loadDelay: Duration = .milliseconds(300)) {
        self.account = account
        self.loadDelay = loadDelay
    }

    /// Takes the turn. False, and the user is told, when it is taken.
    func begin() -> Bool {
        guard !hasEnded else { return false }
        guard !isBusy else {
            notice = Self.busyMessage
            return false
        }
        isBusy = true
        started = account()
        notice = nil
        return true
    }

    /// The user that began the action is still the one who is signed in.
    var isCurrent: Bool { !hasEnded && started == account() }

    func finish() {
        isBusy = false
        working = nil
        if notice == Self.busyMessage { notice = nil } // not true any more
    }

    func show(_ text: String) { working = text }

    func cancel() { onCancel?() }

    /// The user signs out: nothing goes on and nothing more is said.
    func signedOut() {
        hasEnded = true
        cancel()
        finish()
        finishing = 0
        notice = nil
        errorMessage = nil
    }

    /// Runs a step that the user can cancel. Nil after a cancel or a sign out.
    /// Does not wait for a cancelled step: that one sees `Task.isCancelled`
    /// when it goes on and has to clean up after itself. Until then it counts
    /// as `finishing`, because a request that is on its way cannot be stopped.
    func run<T>(_ text: String, after delay: Duration = .zero, _ step: @escaping @MainActor () async -> T) async -> T? {
        let message = Task {
            if delay > .zero { try? await Task.sleep(for: delay) }
            guard !Task.isCancelled else { return }
            working = text
            canCancel = true
        }
        let result: T? = await withCheckedContinuation { continuation in
            var waiting: CheckedContinuation<T?, Never>? = continuation
            func answer(_ value: T?) {
                waiting?.resume(returning: value)
                waiting = nil
            }
            var isLate = false
            let task = Task {
                let value = await step()
                if isLate, !hasEnded { finishing -= 1 }
                answer(value)
            }
            onCancel = {
                task.cancel()
                if waiting != nil {
                    isLate = true
                    self.finishing += 1
                }
                answer(nil)
            }
        }
        message.cancel()
        onCancel = nil
        canCancel = false
        working = nil
        return isCurrent ? result : nil
    }

    /// The photos an action is about. Nil when there is nothing to do: the
    /// user cancelled, or was told that the list changed.
    func load(_ photos: @escaping @MainActor () async -> [Asset]?) async -> [Asset]? {
        guard let answer = await run(Self.loadingText, after: loadDelay, photos) else { return nil }
        guard let assets = answer else {
            errorMessage = Self.listChangedMessage
            return nil
        }
        return assets.isEmpty ? nil : assets
    }

    nonisolated static func items(_ count: Int) -> String { count == 1 ? "1 item" : "\(count.formatted()) items" }
}
