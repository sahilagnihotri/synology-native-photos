import SwiftUI
import PhotosCore

/// Owns the everyday delete flow and its confirm state, kept out of any
/// SwiftUI view so the "confirm is always shown before a mutation" contract
/// is directly unit-testable against `FakePhotosCore`.
///
/// The everyday delete (`requestDelete` -> confirm -> `confirmDelete`) is a
/// REAL delete: it removes the assets from the Synology library (gone from
/// the web app and phone too) and drops the local rows on success. The items
/// land in the DSM recycle bin and can be restored from the Recently Deleted
/// view. That only holds while the DSM home recycle bin is on, so every
/// request reads its status first and refuses to delete when it is off.
/// Permanent deletion lives ONLY in the Recently Deleted view
/// (`RecentlyDeletedModel`), keyed by recycle path, and is never reachable
/// from this everyday flow.
///
/// SAFETY: no method here calls `deleteAssets` before the matching
/// `confirmDelete` step, and never while the recycle bin is reported off.
/// `requestDelete` only reads the recycle bin status; `cancelDelete` never
/// touches the core.
@MainActor
@Observable
final class DeleteController {
    private let client: PhotosCoreClient

    // MARK: - Everyday delete confirm state

    /// Drives the "Delete Photo(s)?" confirm. Set true by `requestDelete`;
    /// the view binds an alert to it.
    var isShowingDeleteConfirm = false
    /// The photos captured when the confirm was raised, deleted on
    /// `confirmDelete`. Never acted on until the user confirms.
    private(set) var pendingDelete: [Asset] = []
    /// The space they are in, captured with them: the grid may show another
    /// one by the time the user answers.
    private(set) var pendingSpace: Space = .personal
    var pendingDeleteCount: Int { pendingDelete.count }
    /// The session the photos were selected in. Their ids mean other photos to
    /// another account.
    private var pendingEpoch = 0
    /// Counts the requests: a newer one replaces one that is being prepared.
    private var latestRequest = 0
    /// The files in the bin before the delete, when DSM did not say that the
    /// bin is on. Read while the confirm is up; nil when it could not be read.
    private var binBefore: Task<Set<String>?, Never>?
    private var undoIgnores: Set<String> = []
    /// The recycle bin status read for the pending request; picks the confirm
    /// wording. Never `.disabled` while a confirm is up, since a disabled bin
    /// never raises one.
    private(set) var pendingRecycleBinStatus: RecycleBinStatus = .unknown
    /// Drives the "recycle bin is off" notice raised instead of the confirm
    /// when DSM reports the home recycle bin disabled.
    var isShowingRecycleBinOff = false

    /// The photos of the most recent delete, kept so a single Cmd-Z can
    /// restore them from the recycle bin. Dropped when the next delete starts
    /// and when an undo ran, so an undo never brings back an older delete.
    private(set) var lastDeleted: [Asset] = []
    private var isUndoing = false
    /// The asset ids of the most recent SUCCESSFUL delete. Kept so a caller can
    /// reconcile an in-memory view (e.g. a map-cluster grid backed by a fixed
    /// asset set) against exactly what was just removed, without re-querying.
    /// Overwritten by the next delete, unlike `lastDeleted` also for the
    /// Shared space.
    private(set) var lastDeletedIds: [Int64] = []
    /// The NAS did not answer the last delete, so it may have done it or still
    /// be at it. Only a sync can tell.
    private(set) var isOutcomeUnknown = false
    /// Whether there is a just-deleted set the next Cmd-Z can bring back.
    var canUndoDelete: Bool { !lastDeleted.isEmpty && !isUndoing }

    /// What a running delete is doing, or nil.
    private(set) var progressText: String?

    /// Surfaced to the user when the delete throws (e.g. auth expiry mid
    /// action). Nil while there is nothing to report.
    var errorMessage: String?

    init(client: PhotosCoreClient) { self.client = client }

    /// The grid's delete: gets the photos behind the selection, which may
    /// have to load first, then goes on like `requestDelete(_:in:)`. A
    /// selection that does not resolve deletes nothing and says so.
    ///
    /// - Parameter isCurrent: whether the same photos are still selected. When
    ///   not, the confirm would be about others than the user looks at now.
    func requestDelete(
        in space: Space, isCurrent: () -> Bool = { true }, resolving photos: () async -> [Asset]?
    ) async {
        guard !isShowingDeleteConfirm, progressText == nil else { return }
        latestRequest += 1
        let (request, epoch) = (latestRequest, client.sessionWatch.epoch)
        let found = await photos()
        guard request == latestRequest, epoch == client.sessionWatch.epoch, isCurrent() else { return }
        guard let assets = found else {
            errorMessage = Self.selectionChangedMessage
            return
        }
        await prepare(assets, in: space, request: request, epoch: epoch, isCurrent: isCurrent)
    }

    static let selectionChangedMessage =
        "The selected photos changed or could not all be loaded, so nothing was deleted. Select them again."

    /// Step 1: records the photos to delete and raises the confirm. Never
    /// calls `deleteAssets`. A no-op for no photos, so an empty confirm can
    /// never appear.
    ///
    /// Before raising the confirm it reads the DSM recycle bin setting, fresh
    /// on every request (never cached, since the user can flip it in DSM at
    /// any time). Disabled means a delete would be permanent, so the confirm
    /// is NOT raised and nothing becomes pending; `isShowingRecycleBinOff`
    /// explains why instead. Unknown still raises the confirm, with wording
    /// that says the delete may be permanent. If the check itself throws,
    /// nothing is raised and `errorMessage` is set.
    func requestDelete(_ assets: [Asset], in space: Space) async {
        await requestDelete(in: space) { assets }
    }

    private func prepare(
        _ assets: [Asset], in space: Space, request: Int, epoch: Int, isCurrent: () -> Bool
    ) async {
        guard !assets.isEmpty else { return }
        var status: RecycleBinStatus
        do {
            status = try await client.recycleBinStatus()
        } catch {
            guard request == latestRequest else { return }
            errorMessage = (error as? CoreError)?.userMessage
                ?? "Could not check the Synology recycle bin, so nothing was deleted."
            return
        }
        guard request == latestRequest, epoch == client.sessionWatch.epoch, isCurrent() else { return }
        guard status != .disabled else {
            cancelDelete()
            isShowingRecycleBinOff = true
            return
        }
        // DSM answers for home folders only. Shared photos have another bin.
        if space != .personal { status = .unknown }
        binBefore = nil
        if space == .personal, status == .unknown {
            binBefore = Task { [weak self] in
                guard let bin = (try? await self?.recycleBinContents()) ?? nil else { return nil }
                return Set(bin.map(\.recyclePath))
            }
        }
        pendingEpoch = epoch
        pendingDelete = assets
        pendingSpace = space
        pendingRecycleBinStatus = status
        isShowingDeleteConfirm = true
    }

    /// Reads the recycle bin setting again once the user confirmed: it can be
    /// switched off in DSM while the question is open, and the user agreed to
    /// what the question said about getting the photos back. False, with the
    /// reason on screen, when that no longer holds.
    private func binIsStill(
        _ confirmed: RecycleBinStatus, in space: Space, epoch: Int
    ) async -> Bool {
        let now: RecycleBinStatus
        do {
            now = try await client.recycleBinStatus()
        } catch {
            guard epoch == client.sessionWatch.epoch else { return false }
            errorMessage = (error as? CoreError)?.userMessage
                ?? "Could not check the Synology recycle bin, so nothing was deleted."
            return false
        }
        guard epoch == client.sessionWatch.epoch else { return false }
        if now == .disabled {
            isShowingRecycleBinOff = true
            return false
        }
        if space == .personal, confirmed == .enabled, now != .enabled {
            errorMessage = "Could not check the Synology recycle bin, so nothing was deleted."
            return false
        }
        return true
    }

    /// Step 2: the user confirmed. Deletes the pending photos from the library
    /// (recoverable via the recycle bin) and clears the confirm. In parts: one
    /// request for thousands of photos can take longer than the time an answer
    /// may take. `onDone` (the caller's grid refresh / viewer close) runs when
    /// something was deleted or may have been. What was deleted for certain
    /// becomes the pending undo, also when a later part failed.
    func confirmDelete(onDone: () async -> Void) async {
        let assets = pendingDelete
        let space = pendingSpace
        let status = pendingRecycleBinStatus
        let (epoch, binBefore) = (pendingEpoch, binBefore)
        cancelDelete()
        // A disabled recycle bin never raises a confirm; refuse here too so no
        // path can turn the everyday delete into a permanent one.
        guard !assets.isEmpty, status != .disabled else { return }
        // Whatever happens now, an undo must never restore an older delete.
        lastDeleted = []
        lastDeletedIds = []
        isOutcomeUnknown = false
        progressText = "Deleting…"
        defer { progressText = nil }
        guard await binIsStill(status, in: space, epoch: epoch) else { return }
        let ignored = status == .enabled ? [] : await binBefore?.value
        var deleted: [Asset] = []
        do {
            for start in stride(from: 0, to: assets.count, by: Self.partSize) {
                guard epoch == client.sessionWatch.epoch else { return }
                let part = assets[start..<min(start + Self.partSize, assets.count)]
                try await client.deleteAssets(space: space, assetIds: part.map(\.id))
                deleted += part
                progressText = "Deleting… \(deleted.count) of \(assets.count)"
            }
        } catch {
            let reason = (error as? CoreError)?.userMessage ?? "Could not delete the selected items."
            isOutcomeUnknown = Self.mayHaveHappened(error)
            if isOutcomeUnknown {
                errorMessage = reason + " Some of the items may have been deleted. Check Recently Deleted."
            } else if deleted.isEmpty {
                errorMessage = reason
            } else {
                errorMessage = "\(deleted.count) of \(assets.count) items were deleted. " + reason
            }
        }
        guard epoch == client.sessionWatch.epoch else { return }
        // Undo looks in the home recycle bin, so not for shared photos. And
        // never without knowing what was in it, see `binBefore`.
        if space == .personal, let ignored {
            lastDeleted = deleted
            undoIgnores = ignored
        }
        lastDeletedIds = deleted.map(\.id)
        if !deleted.isEmpty || isOutcomeUnknown { await onDone() }
    }

    static let partSize = 100

    /// No answer, one that cannot be read, or "some items failed": all or some
    /// of the photos can be gone. Only a refusal of the NAS is certain, and the
    /// core words that one with "error code". Should that text change, the
    /// result is a warning too many.
    private static func mayHaveHappened(_ error: Error) -> Bool {
        switch error {
        case CoreError.Network, CoreError.Decode: return true
        case CoreError.UnexpectedResponse(let message): return !message.contains("error code")
        default: return false
        }
    }

    /// Confirm dialog wording, kept here (not inline in the view) so a test can
    /// pin that the everyday delete says the items are recoverable only when
    /// the recycle bin is known to be on.
    static func confirmTitle(count: Int) -> String {
        count == 1 ? "Delete Photo" : "Delete Photos"
    }

    static func confirmMessage(count: Int, status: RecycleBinStatus) -> String {
        let question = count == 1 ? "Delete 1 item?" : "Delete \(count) items?"
        switch status {
        case .enabled:
            return count == 1
                ? "\(question) It moves to your Synology recycle bin and can be restored."
                : "\(question) They move to your Synology recycle bin and can be restored."
        case .unknown, .disabled:
            // `.disabled` never reaches a confirm; it shares the cautious text
            // so a slip can only ever over-warn.
            return "\(question) The app could not confirm that your Synology recycle bin is on. "
                + "If it is off, this delete is permanent and cannot be undone."
        }
    }

    /// Wording for the notice shown instead of the confirm when the recycle
    /// bin for home folders is off.
    static let recycleBinOffTitle = "Recycle Bin Is Off"
    static let recycleBinOffMessage =
        "The recycle bin for home folders is turned off in DSM, so a delete would be permanent. "
        + "This app will not delete anything until it is on. To turn it on, open DSM Control Panel, "
        + "then User, then Advanced, and under Enable user home service select Enable Recycle Bin."

    /// The user dismissed the confirm. Clears state; never calls the core.
    func cancelDelete() {
        isShowingDeleteConfirm = false
        pendingDelete = []
        pendingRecycleBinStatus = .unknown
        binBefore = nil
    }

    // MARK: - Undo the last delete (best-effort, via the recycle bin)

    /// Brings back the last delete (Cmd-Z): finds its photos in the recycle
    /// bin and restores exactly those. What cannot be told apart is left alone
    /// and the user is sent to Recently Deleted for it. Runs `onDone` (the
    /// caller's library refresh) only after a restore. A thrown error keeps
    /// the undo, so the user can try again.
    func undoLastDelete(onDone: () async -> Void) async {
        // Another delete can finish while the bin is read and replace both.
        let (wanted, ignored) = (lastDeleted, undoIgnores)
        guard !wanted.isEmpty, !isUndoing else { return }
        isUndoing = true
        defer { isUndoing = false }
        do {
            let bin = try await recycleBinContents() ?? []
            let paths = Self.recyclePathsToRestore(
                for: wanted, in: bin.filter { !ignored.contains($0.recyclePath) })
            if !paths.isEmpty { try await client.restoreRecentlyDeleted(recyclePaths: paths) }
            // Not a delete that was made meanwhile.
            if lastDeleted == wanted { lastDeleted = [] }
            let missing = wanted.count - paths.count
            if missing > 0 {
                errorMessage = "\(missing == 1 ? "1 item" : "\(missing) items") could not be matched with certainty. "
                    + "Open Recently Deleted to restore by hand."
            }
            if !paths.isEmpty { await onDone() }
        } catch {
            errorMessage = (error as? CoreError)?.userMessage ?? "Could not undo the last delete."
        }
    }

    static let recyclePageSize: UInt32 = 1000
    /// The core lists no more files than this (`MAX_FILES` in `recycle.rs`).
    static let recycleMaximum = 5000

    /// The whole bin: it is ordered by the age of the files and not by when
    /// they were deleted, so a file deleted just now can be on any page. Nil
    /// when it has more files than are listed: then the right one can be
    /// missing, and another one with its name would look like the only match.
    private func recycleBinContents() async throws -> [RecycleItem]? {
        var all: [RecycleItem] = []
        while true {
            let page = try await client.fetchRecentlyDeleted(offset: UInt32(all.count), limit: Self.recyclePageSize)
            all += page
            if all.count >= Self.recycleMaximum { return nil }
            if page.count < Int(Self.recyclePageSize) { break }
        }
        return all
    }

    private struct FileKey: Hashable {
        let filename: String
        let fileSize: UInt64
    }

    /// The recycle bin knows files, not photo ids. Names repeat (every phone
    /// has an IMG_0001), so a file counts only when its name and size fit
    /// exactly one entry and exactly one deleted photo.
    static func recyclePathsToRestore(for deleted: [Asset], in items: [RecycleItem]) -> [String] {
        let entries = Dictionary(grouping: items) { FileKey(filename: $0.filename, fileSize: $0.fileSize) }
        let keys = deleted.map { asset in asset.fileSize.map { FileKey(filename: asset.filename, fileSize: $0) } }
        let wanted = Dictionary(grouping: keys.compactMap { $0 }) { $0 }
        return keys.compactMap { key in
            guard let key, wanted[key]?.count == 1, let found = entries[key], found.count == 1 else { return nil }
            return found[0].recyclePath
        }
    }
}

/// The everyday delete confirm. Names the count, says the items go to the
/// Synology recycle bin and can be restored only when DSM reports it on (and
/// warns that the delete may be permanent when that is unknown), and offers a
/// plain Cancel. The destructive button routes back into
/// `DeleteController.confirmDelete`; Cancel calls `cancelDelete` so nothing
/// is left pending. Also carries the "recycle bin is off" notice and the
/// delete error alert.
struct DeleteConfirmModifier: ViewModifier {
    @Bindable var controller: DeleteController
    let onDone: () async -> Void

    func body(content: Content) -> some View {
        content.overlay(alignment: .bottom) {
            if let text = controller.progressText {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text(text)
                }
                .padding(.horizontal, 14).padding(.vertical, 10)
                .background(.regularMaterial, in: Capsule())
                .padding(.bottom, 20)
                .accessibilityIdentifier("delete.progress")
            }
        }
        .alert(
            DeleteController.confirmTitle(count: controller.pendingDeleteCount),
            isPresented: $controller.isShowingDeleteConfirm
        ) {
            // Delete is the alert's default action so pressing Return/Enter
            // confirms the delete (the user explicitly wants Enter to
            // confirm). The Cancel button keeps its `.cancel` role, so
            // Escape still dismisses without deleting.
            Button("Delete", role: .destructive) {
                Task { await controller.confirmDelete(onDone: onDone) }
            }
            .keyboardShortcut(.defaultAction)
            .accessibilityIdentifier("delete.confirm")
            Button("Cancel", role: .cancel) { controller.cancelDelete() }
                .accessibilityIdentifier("delete.cancel")
        } message: {
            Text(DeleteController.confirmMessage(
                count: controller.pendingDeleteCount, status: controller.pendingRecycleBinStatus))
        }
        .alert(DeleteController.recycleBinOffTitle, isPresented: $controller.isShowingRecycleBinOff) {
            Button("OK", role: .cancel) {}
                .accessibilityIdentifier("delete.recycleBinOff.ok")
        } message: {
            Text(DeleteController.recycleBinOffMessage)
        }
        .alert(
            "Something Went Wrong",
            isPresented: Binding(
                get: { controller.errorMessage != nil },
                set: { if !$0 { controller.errorMessage = nil } }
            )
        ) {
            Button("OK", role: .cancel) { controller.errorMessage = nil }
        } message: {
            Text(controller.errorMessage ?? "")
        }
    }
}

extension View {
    /// Attaches the everyday delete confirm.
    func deleteConfirm(_ controller: DeleteController, onDone: @escaping () async -> Void) -> some View {
        modifier(DeleteConfirmModifier(controller: controller, onDone: onDone))
    }
}
