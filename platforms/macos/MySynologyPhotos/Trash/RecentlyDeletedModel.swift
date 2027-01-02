import Foundation
import PhotosCore

/// Backs the Recently Deleted view: the DSM recycle bin, read live from the
/// NAS (there is no local mirror of the recycle bin, so every load is a File
/// Station read, not a local index query).
///
/// Items are `RecycleItem`s, NOT `Asset`s: they have no server id and are
/// keyed entirely by their `recyclePath`, which is the handle every action
/// (restore, permanent delete, thumbnail) takes. Selection is therefore a set
/// of `recyclePath`s rather than the grid's index-based selection.
///
/// Two action surfaces, matching Apple's Recently Deleted:
///  - Restore (`restoreSelected`) is fully reversible and non-destructive, so
///    it needs no confirm.
///  - Delete Permanently (`requestEmpty` -> confirm -> `confirmEmpty`) is the
///    ONLY permanent-delete path in the whole app, and its strongly-worded
///    confirm is shown every single time, never suppressed by any flag.
///
/// SAFETY: `confirmEmpty` is the sole caller of `emptyRecentlyDeleted`;
/// `requestEmpty`/`cancelEmpty` never touch the core.
@MainActor
@Observable
final class RecentlyDeletedModel {
    private let client: PhotosCoreClient
    private let pageSize: UInt32
    /// Safety cap on how many recycle-bin entries a single load will pull, so
    /// a NAS that somehow keeps returning full pages can never spin this into
    /// an unbounded fetch loop.
    /// The core lists no more files than the default (`MAX_FILES` in `recycle.rs`).
    private let maxItems: Int

    /// The recycle-bin entries, newest first (the order the core returns).
    private(set) var items: [RecycleItem] = []
    /// True once at least one load has completed, so the view can tell "not
    /// loaded yet" (show a spinner) apart from "loaded and genuinely empty"
    /// (show the empty state).
    private(set) var hasLoaded = false
    /// A load or an action runs. Only one does at a time.
    private(set) var isBusy = false
    /// Why the list could not be read. What was read before stays on screen.
    private(set) var loadError: String?
    /// The bin may hold more than one load reads.
    var isTruncated: Bool { items.count >= maxItems }
    @ObservationIgnored private var loadAgain = false
    /// Callers that wait until nothing runs.
    @ObservationIgnored private var waiting: [CheckedContinuation<Void, Never>] = []

    /// The selected entries, by `recyclePath`. A plain set the view toggles;
    /// `selectedPaths` reads it back in display order for a deterministic
    /// argument list to the core.
    var selection: Set<String> = []

    /// Why an action failed. Nil while there is nothing to report.
    var errorMessage: String?

    // MARK: - Permanent-delete (empty) confirm state

    /// Drives the strongly-worded "Delete Permanently?" confirm. Set true by
    /// `requestEmpty`; shown every time, never suppressed.
    var isShowingEmptyConfirm = false
    private(set) var pendingEmptyPaths: [String] = []
    var pendingEmptyCount: Int { pendingEmptyPaths.count }
    /// The sign in the question belongs to: the same path can be a file of the
    /// next account.
    @ObservationIgnored private var pendingEpoch = 0

    init(client: PhotosCoreClient, pageSize: UInt32 = 200, maxItems: Int = 5000) {
        self.client = client
        self.pageSize = pageSize
        self.maxItems = maxItems
    }

    /// The current selection in display order (matching `items`), so the
    /// argument list handed to the core is deterministic rather than the
    /// selection set's arbitrary iteration order.
    var selectedPaths: [String] {
        items.map(\.recyclePath).filter { selection.contains($0) }
    }

    var selectedCount: Int { selection.count }

    // MARK: - Load

    /// (Re)loads the whole recycle bin, paging until a short page. Drops any
    /// selection whose entry is no longer present (e.g. it was restored or
    /// permanently deleted on another client since the last load). While
    /// something else runs, the bin is read once more at the end of that.
    func load() async {
        guard !isBusy else {
            loadAgain = true
            return
        }
        isBusy = true
        await readAndFinish(in: client.sessionWatch.epoch)
    }

    /// Reads the bin and ends the turn.
    private func readAndFinish(in epoch: Int) async {
        repeat {
            loadAgain = false
            do {
                let read = try await readAll()
                guard epoch == client.sessionWatch.epoch else { break }
                items = read
                loadError = nil
                selection.formIntersection(Set(items.map(\.recyclePath)))
            } catch {
                guard epoch == client.sessionWatch.epoch else { break }
                loadError = (error as? CoreError)?.userMessage ?? "Could not load Recently Deleted."
            }
            hasLoaded = true
        } while loadAgain
        loadAgain = false
        isBusy = false
        let callers = waiting
        waiting = []
        callers.forEach { $0.resume() }
    }

    private func readAll() async throws -> [RecycleItem] {
        var collected: [RecycleItem] = []
        while collected.count < maxItems {
            let page = try await client.fetchRecentlyDeleted(offset: UInt32(collected.count), limit: pageSize)
            collected.append(contentsOf: page)
            if page.count < Int(pageSize) { break }
        }
        return collected
    }

    /// Runs an action, then reads the bin again whatever happened: the core
    /// stops at the first failing path, after earlier ones already went, and a
    /// retry must not send those again. False when the user signed out.
    private func run(_ paths: [String], failed: String, _ action: () async throws -> Void) async -> Bool {
        let epoch = client.sessionWatch.epoch
        isBusy = true
        errorMessage = nil
        do {
            try await action()
            selection.subtract(paths)
        } catch {
            if epoch == client.sessionWatch.epoch { errorMessage = (error as? CoreError)?.userMessage ?? failed }
        }
        await readAndFinish(in: epoch)
        return epoch == client.sessionWatch.epoch
    }

    // MARK: - Selection

    /// Toggles one entry's membership in the selection.
    func toggle(_ recyclePath: String) {
        if selection.contains(recyclePath) {
            selection.remove(recyclePath)
        } else {
            selection.insert(recyclePath)
        }
    }

    func selectAll() { selection = Set(items.map(\.recyclePath)) }

    func isSelected(_ recyclePath: String) -> Bool { selection.contains(recyclePath) }

    enum Move { case left, right, up, down }

    /// Where an arrow key goes in a grid with this many columns. Starts at the
    /// first entry, and stays when there is nothing in that direction.
    func neighbor(of recyclePath: String?, _ move: Move, columns: Int) -> String? {
        guard let recyclePath, let at = items.firstIndex(where: { $0.recyclePath == recyclePath }) else {
            return items.first?.recyclePath
        }
        let step = switch move {
        case .left: -1
        case .right: 1
        case .up: -columns
        case .down: columns
        }
        return items.indices.contains(at + step) ? items[at + step].recyclePath : recyclePath
    }

    /// Prepares the selection for a context menu action on `recyclePath`,
    /// matching the Finder and Apple Photos: a right click on a selected entry
    /// acts on the whole selection, on an unselected one acts on that entry
    /// alone (never on top of an off screen selection).
    func selectForContextMenu(_ recyclePath: String) {
        if !selection.contains(recyclePath) { selection = [recyclePath] }
    }

    /// Context menu Restore on `recyclePath`: targets that entry (or the whole
    /// selection if it is part of it), then restores.
    func restoreFromContextMenu(_ recyclePath: String, onDone: () async -> Void = {}) async {
        guard !isBusy else { return }
        selectForContextMenu(recyclePath)
        await restoreSelected(onDone: onDone)
    }

    /// Context menu Delete Permanently on `recyclePath`: same targeting, then
    /// raises the usual confirm (never deletes directly).
    func requestEmptyFromContextMenu(_ recyclePath: String) {
        guard !isBusy else { return }
        selectForContextMenu(recyclePath)
        requestEmpty()
    }

    // MARK: - Restore (no confirm: fully reversible, non-destructive)

    /// Restores the selected entries back into the library, then runs `onDone`
    /// (the library refresh), also after an error: some may have come back. A
    /// no-op on an empty selection.
    func restoreSelected(onDone: () async -> Void = {}) async {
        let paths = selectedPaths
        guard !paths.isEmpty, !isBusy else { return }
        let isCurrent = await run(paths, failed: "Could not restore the selected items.") {
            try await client.restoreRecentlyDeleted(recyclePaths: paths)
        }
        if isCurrent { await onDone() }
    }

    // MARK: - Permanent delete (gated, always confirmed)

    /// Step 1: records the selected paths and raises the strongly-worded
    /// confirm. Does NOT call the core. A no-op on an empty selection.
    func requestEmpty() {
        let paths = selectedPaths
        guard !paths.isEmpty, !isBusy else { return }
        pendingEmptyPaths = paths
        pendingEpoch = client.sessionWatch.epoch
        isShowingEmptyConfirm = true
    }

    /// Step 2: the user confirmed the permanent delete. The ONLY caller of
    /// `emptyRecentlyDeleted`. Clears the confirm, deletes, then reloads the
    /// recycle bin so the removed rows disappear.
    func confirmEmpty() async {
        let paths = pendingEmptyPaths, epoch = pendingEpoch
        isShowingEmptyConfirm = false
        pendingEmptyPaths = []
        guard !paths.isEmpty else { return }
        // The list can load again behind the question. The user said yes, so
        // the delete waits for that.
        while isBusy { await withCheckedContinuation { waiting.append($0) } }
        guard epoch == client.sessionWatch.epoch else { return }
        _ = await run(paths, failed: "Could not permanently delete the selected items.") {
            try await client.emptyRecentlyDeleted(recyclePaths: paths)
        }
    }

    /// Permanent-delete confirm wording, kept here so a test can pin that it
    /// says the delete cannot be undone.
    static func emptyConfirmMessage(count: Int) -> String {
        count == 1
            ? "This permanently deletes 1 item. This cannot be undone."
            : "This permanently deletes \(count) items. This cannot be undone."
    }

    /// The user dismissed the permanent-delete confirm. Clears state; never
    /// calls the core.
    func cancelEmpty() {
        isShowingEmptyConfirm = false
        pendingEmptyPaths = []
    }
}
