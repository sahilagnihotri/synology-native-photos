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
    /// A request is being prepared. Another one must not replace it.
    private var isPreparing = false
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
    /// Overwritten by the next successful delete, unlike
    /// `lastDeleted` also for the Shared space.
    private(set) var lastDeletedIds: [Int64] = []
    /// Whether there is a just-deleted set the next Cmd-Z can bring back.
    var canUndoDelete: Bool { !lastDeleted.isEmpty && !isUndoing }

    /// Surfaced to the user when the delete throws (e.g. auth expiry mid
    /// action). Nil while there is nothing to report.
    var errorMessage: String?

    init(client: PhotosCoreClient) { self.client = client }

    /// The grid's delete: gets the photos behind the selection, which may
    /// have to load first, then goes on like `requestDelete(_:in:)`. A
    /// selection that does not resolve deletes nothing and says so.
    func requestDelete(in space: Space, resolving photos: () async -> [Asset]?) async {
        guard !isPreparing else { return }
        isPreparing = true
        defer { isPreparing = false }
        guard let assets = await photos() else {
            errorMessage = Self.selectionChangedMessage
            return
        }
        await prepare(assets, in: space)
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
        guard !isPreparing else { return }
        isPreparing = true
        defer { isPreparing = false }
        await prepare(assets, in: space)
    }

    private func prepare(_ assets: [Asset], in space: Space) async {
        guard !assets.isEmpty else { return }
        var status: RecycleBinStatus
        do {
            status = try await client.recycleBinStatus()
        } catch {
            errorMessage = (error as? CoreError)?.userMessage
                ?? "Could not check the Synology recycle bin, so nothing was deleted."
            return
        }
        guard status != .disabled else {
            cancelDelete()
            isShowingRecycleBinOff = true
            return
        }
        // DSM answers for home folders only. Shared photos have another bin.
        if space != .personal { status = .unknown }
        pendingDelete = assets
        pendingSpace = space
        pendingRecycleBinStatus = status
        isShowingDeleteConfirm = true
    }

    /// Step 2: the user confirmed. Deletes the pending photos from the library
    /// (recoverable via the recycle bin), clears the confirm, then runs
    /// `onDone` (the caller's grid refresh / viewer close) only after the
    /// delete succeeds. On failure nothing is refreshed and `errorMessage`
    /// is set. On success the photos become the pending undo.
    func confirmDelete(onDone: () async -> Void) async {
        let assets = pendingDelete
        let space = pendingSpace
        let status = pendingRecycleBinStatus
        cancelDelete()
        // A disabled recycle bin never raises a confirm; refuse here too so no
        // path can turn the everyday delete into a permanent one.
        guard !assets.isEmpty, status != .disabled else { return }
        // Whatever happens now, an undo must never restore an older delete.
        lastDeleted = []
        do {
            try await client.deleteAssets(space: space, assetIds: assets.map(\.id))
            // Undo looks in the home recycle bin, so not for shared photos.
            if space == .personal { lastDeleted = assets }
            lastDeletedIds = assets.map(\.id)
            await onDone()
        } catch {
            errorMessage = (error as? CoreError)?.userMessage ?? "Could not delete the selected items."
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
    }

    // MARK: - Undo the last delete (best-effort, via the recycle bin)

    /// Brings back the last delete (Cmd-Z): finds its photos in the recycle
    /// bin and restores exactly those. What cannot be told apart is left alone
    /// and the user is sent to Recently Deleted for it. Runs `onDone` (the
    /// caller's library refresh) only after a restore. A thrown error keeps
    /// the undo, so the user can try again.
    func undoLastDelete(onDone: () async -> Void) async {
        let wanted = lastDeleted
        guard !wanted.isEmpty, !isUndoing else { return }
        isUndoing = true
        defer { isUndoing = false }
        do {
            let paths = Self.recyclePathsToRestore(for: wanted, in: try await recycleBinContents())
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
    static let recycleMaximum = 10_000

    /// The whole bin: it is ordered by the age of the files and not by when
    /// they were deleted, so a file deleted just now can be on any page.
    private func recycleBinContents() async throws -> [RecycleItem] {
        var all: [RecycleItem] = []
        while all.count < Self.recycleMaximum {
            let page = try await client.fetchRecentlyDeleted(offset: UInt32(all.count), limit: Self.recyclePageSize)
            all += page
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
        content.alert(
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
