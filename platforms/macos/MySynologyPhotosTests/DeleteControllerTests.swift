import Testing
import PhotosCore
@testable import MySynologyPhotos

/// Exercises the everyday delete contract on `DeleteController`: a confirm is
/// always shown before any mutation, and confirming calls the REAL delete
/// (`deleteAssets`) with exactly the selected ids. Permanent deletion no
/// longer lives here at all (it moved to `RecentlyDeletedModel`, keyed by
/// recycle path), so there is nothing on this controller that can bypass the
/// recycle bin.
///
/// Every assertion is against `FakePhotosCore`'s recording counters, so these
/// prove the exact core calls (and, crucially, the absence of calls) each
/// step makes, independent of any SwiftUI presentation.
@MainActor
struct DeleteControllerTests {
    private func makeController() -> (DeleteController, FakePhotosCore) {
        let fake = FakePhotosCore()
        let controller = DeleteController(client: PhotosCoreClient(core: fake))
        return (controller, fake)
    }

    @Test func requestDeletePresentsConfirmBeforeAnyCoreCall() async {
        let (controller, fake) = makeController()
        await controller.requestDelete(ids: [1, 2, 3])
        #expect(controller.isShowingDeleteConfirm)
        #expect(controller.pendingDeleteCount == 3)
        // The confirm must be up with nothing yet deleted.
        #expect(fake.deleteAssetsCallCount == 0)
    }

    @Test func requestDeleteWithEmptySelectionShowsNoConfirm() async {
        let (controller, fake) = makeController()
        await controller.requestDelete(ids: [])
        #expect(!controller.isShowingDeleteConfirm)
        #expect(fake.deleteAssetsCallCount == 0)
    }

    @Test func cancelDeleteMakesZeroCoreCalls() async {
        let (controller, fake) = makeController()
        await controller.requestDelete(ids: [7, 8])
        controller.cancelDelete()
        #expect(!controller.isShowingDeleteConfirm)
        #expect(controller.pendingDeleteCount == 0)
        #expect(fake.deleteAssetsCallCount == 0)
    }

    @Test func confirmDeleteCallsDeleteAssetsWithExactlyTheSelectedIds() async {
        let (controller, fake) = makeController()
        await controller.requestDelete(ids: [10, 20, 30])

        var didRefresh = false
        await controller.confirmDelete { didRefresh = true }

        #expect(fake.deleteAssetsCallCount == 1)
        #expect(fake.lastDeleteAssetsIds == [10, 20, 30])
        #expect(fake.lastDeleteAssetsSpace == .personal)
        // Refresh runs only after a successful delete, and the confirm clears.
        #expect(didRefresh)
        #expect(!controller.isShowingDeleteConfirm)
        #expect(controller.pendingDeleteCount == 0)
    }

    @Test func confirmDeleteFailureSurfacesErrorAndSkipsRefresh() async {
        let (controller, fake) = makeController()
        fake.deleteAssetsResult = .failure(.Network(message: "dropped"))
        await controller.requestDelete(ids: [1])

        var didRefresh = false
        await controller.confirmDelete { didRefresh = true }

        #expect(fake.deleteAssetsCallCount == 1)
        #expect(!didRefresh)
        #expect(controller.errorMessage != nil)
    }

    /// The full-photo detail viewer wires its Delete button / key to the SAME
    /// controller with the shown asset's id (see `LibraryView.detailViewer`'s
    /// `onDelete`). This proves that path: a single-asset request raises the
    /// confirm and, on confirm, deletes exactly that asset, never touching the
    /// core before the confirm.
    @Test func detailViewerDeleteRunsTheSameConfirmedDeleteFlowForTheShownAsset() async {
        let (controller, fake) = makeController()
        let shown = asset(4242)

        // Mirror the detail viewer's onDelete closure exactly.
        await controller.requestDelete(ids: [shown.id])
        #expect(controller.isShowingDeleteConfirm)
        #expect(controller.pendingDeleteCount == 1)
        #expect(fake.deleteAssetsCallCount == 0)

        var didClose = false
        await controller.confirmDelete { didClose = true }

        #expect(fake.deleteAssetsCallCount == 1)
        #expect(fake.lastDeleteAssetsIds == [4242])
        #expect(didClose)
        #expect(!controller.isShowingDeleteConfirm)
    }

    /// End-to-end guard on the "exactly the selected ids" claim: a grid
    /// controller resolves its loaded selection to server ids, and those are
    /// what the delete confirm carries. Proves the resolution the real delete
    /// path relies on, using a controller backed by a windowed data source.
    /// Minimal asset fixture with an explicit id, kept as its own function
    /// (rather than an inline closure literal) so the type-checker resolves it
    /// quickly instead of choking on a complex expression.
    private func asset(_ id: Int64) -> Asset {
        Asset(id: id, unitId: id, cacheKey: "v", filename: "\(id).jpg", mediaKind: .photo,
              takenAt: 1_700_000_000 + id, addedAt: nil, width: 10, height: 10,
              fileSize: nil, space: .personal, serverVersion: id)
    }

    @Test func selectedAssetIdsResolvesLoadedSelectionToServerIds() async {
        let fake = FakePhotosCore()
        fake.assets[.personal] = [100, 101, 102, 103, 104].map { asset(Int64($0)) }
        fake.progressBySpace[.personal] = CrawlProgress(space: .personal, done: 5, total: 5, complete: true)
        let client = PhotosCoreClient(core: fake)
        let ds = WindowedDataSource(client: client, space: .personal, pageSize: 10)
        let cache = ThumbnailCache(client: client)
        let controller = PhotoGridController(dataSource: ds, cache: cache, client: client)
        _ = controller.view
        await ds.refreshCount()
        await ds.loadWindow(offset: 0, limit: 10)
        await controller.applySnapshot()

        controller.selection.click(0)
        controller.selection.shiftClick(2)   // selects rows 0,1,2
        #expect(await controller.selectedAssetIds() == [100, 101, 102])
    }

    // MARK: - Undo the last delete (Cmd-Z)

    private func recycle(_ path: String, _ name: String, _ deletedAt: Int64, size: UInt64 = 1) -> RecycleItem {
        RecycleItem(recyclePath: path, filename: name, deletedAt: deletedAt, fileSize: size, mediaKind: .photo)
    }

    private func deleted(_ id: Int64, _ name: String, size: UInt64?) -> Asset {
        Asset(id: id, unitId: id, cacheKey: "v", filename: name, mediaKind: .photo,
              takenAt: nil, addedAt: nil, width: nil, height: nil,
              fileSize: size, space: .personal, serverVersion: nil)
    }

    @Test func canUndoDeleteIsFalseUntilADeleteSucceeds() async {
        let (controller, _) = makeController()
        #expect(!controller.canUndoDelete)
        await controller.requestDelete(ids: [1], filenames: ["a.jpg"])
        // Still nothing to undo while the confirm is merely up.
        #expect(!controller.canUndoDelete)
        await controller.confirmDelete {}
        #expect(controller.canUndoDelete)
    }

    @Test func undoRestoresTheDeletedFilesAndNoOlderOneWithTheSameName() async {
        let (controller, fake) = makeController()
        await controller.requestDelete(ids: [1, 2], filenames: ["a.jpg", "b.jpg"])
        await controller.confirmDelete {}

        // `deletedAt` is the age of the file, so the other a.jpg looks newer.
        fake.recentlyDeleted = [
            recycle("#recycle/a-other", "a.jpg", 900, size: 77),
            recycle("#recycle/a", "a.jpg", 200),
            recycle("#recycle/b", "b.jpg", 190),
            recycle("#recycle/c", "c.jpg", 210),
        ]

        var didRefresh = false
        await controller.undoLastDelete { didRefresh = true }

        #expect(fake.restoreRecentlyDeletedCallCount == 1)
        #expect(fake.lastRestoreRecentlyDeletedPaths == ["#recycle/a", "#recycle/b"])
        #expect(didRefresh)
        #expect(controller.errorMessage == nil)
        #expect(!controller.canUndoDelete)
    }

    @Test func undoFindsAFileThatIsNotOnTheFirstPageOfTheBin() async {
        let (controller, fake) = makeController()
        await controller.requestDelete(ids: [1], filenames: ["old.jpg"])
        await controller.confirmDelete {}
        fake.recentlyDeleted = (0..<1500).map { recycle("#recycle/\($0)", "\($0).jpg", 1000) }
            + [recycle("#recycle/old", "old.jpg", 1)]

        await controller.undoLastDelete {}
        #expect(fake.lastRestoreRecentlyDeletedPaths == ["#recycle/old"])
    }

    @Test func undoRestoresWhatIsCertainAndReportsTheRest() async {
        let (controller, fake) = makeController()
        await controller.requestDelete(ids: [1, 2], filenames: ["a.jpg", "b.jpg"])
        await controller.confirmDelete {}
        fake.recentlyDeleted = [
            recycle("#recycle/a1", "a.jpg", 2), recycle("#recycle/a2", "a.jpg", 1),
            recycle("#recycle/b", "b.jpg", 1),
        ]
        await controller.undoLastDelete {}
        #expect(fake.lastRestoreRecentlyDeletedPaths == ["#recycle/b"])
        #expect(controller.errorMessage?.contains("1 item could not be matched") == true)
    }

    @Test func undoLastDeleteWithNothingToUndoIsAZeroCoreCallNoOp() async {
        let (controller, fake) = makeController()
        var didRefresh = false
        await controller.undoLastDelete { didRefresh = true }
        #expect(fake.fetchRecentlyDeletedCallCount == 0)
        #expect(fake.restoreRecentlyDeletedCallCount == 0)
        #expect(!didRefresh)
    }

    @Test func undoLastDeleteWithNoMatchingRecycleEntryRestoresNothingAndSaysSo() async {
        let (controller, fake) = makeController()
        await controller.requestDelete(ids: [1], filenames: ["a.jpg"])
        await controller.confirmDelete {}
        fake.recentlyDeleted = [recycle("#recycle/x", "x.jpg", 1)]

        var didRefresh = false
        await controller.undoLastDelete { didRefresh = true }

        #expect(fake.restoreRecentlyDeletedCallCount == 0)
        #expect(!didRefresh)
        #expect(controller.errorMessage?.contains("Recently Deleted") == true)
        // No point offering the same failing undo again.
        #expect(!controller.canUndoDelete)
    }

    @Test func undoLastDeleteKeepsPendingUndoOnAThrownError() async {
        let (controller, fake) = makeController()
        await controller.requestDelete(ids: [1], filenames: ["a.jpg"])
        await controller.confirmDelete {}
        fake.recentlyDeleted = [recycle("#recycle/a", "a.jpg", 1)]
        fake.restoreRecentlyDeletedResult = .failure(.Network(message: "dropped"))

        await controller.undoLastDelete {}
        #expect(controller.errorMessage != nil)
        // The restore failed, so the undo is still available to retry.
        #expect(controller.canUndoDelete)
    }

    /// Cmd-Z after a delete that failed must not restore the one before it.
    @Test func aFailedDeleteDropsTheUndoOfAnEarlierOne() async {
        let (controller, fake) = makeController()
        await controller.requestDelete(ids: [1])
        await controller.confirmDelete {}
        #expect(controller.canUndoDelete)
        fake.deleteAssetsResult = .failure(.Network(message: "dropped"))
        await controller.requestDelete(ids: [2])
        await controller.confirmDelete {}
        #expect(!controller.canUndoDelete)
    }

    /// The bin that DSM reports on, and that undo reads, is the home one.
    @Test func aSharedDeleteIsNotCalledRecoverableAndHasNoUndo() async {
        let (controller, fake) = makeController()
        await controller.requestDelete(ids: [1], space: .shared)
        #expect(controller.pendingRecycleBinStatus == .unknown)
        await controller.confirmDelete {}
        #expect(fake.lastDeleteAssetsSpace == .shared)
        #expect(controller.lastDeletedIds == [1])
        #expect(!controller.canUndoDelete)
    }

    @Test func aSelectionThatDoesNotResolveDeletesNothingAndSaysSo() async {
        let (controller, fake) = makeController()
        await controller.requestDelete(in: .personal) { nil }
        #expect(!controller.isShowingDeleteConfirm)
        #expect(controller.errorMessage == DeleteController.selectionChangedMessage)
        await controller.confirmDelete {}
        #expect(fake.deleteAssetsCallCount == 0)
    }

    /// A second Delete press while the photos of the first one load.
    @Test func aRequestDuringAnotherOneIsIgnored() async {
        let (controller, fake) = makeController()
        await controller.requestDelete(in: .personal) {
            await controller.requestDelete(ids: [9])
            return [asset(1)]
        }
        #expect(fake.recycleBinStatusCallCount == 1)
        #expect(controller.pendingDelete.map(\.id) == [1])
    }

    @Test func recyclePathsNeedOneEntryAndOnePhotoPerNameAndSize() {
        let bin = [
            recycle("one", "a.jpg", 3, size: 10), recycle("two", "a.jpg", 2, size: 20),
            recycle("twin1", "b.jpg", 1, size: 5), recycle("twin2", "b.jpg", 1, size: 5),
            recycle("c", "c.jpg", 1, size: 7),
        ]
        func paths(_ assets: [Asset]) -> [String] { DeleteController.recyclePathsToRestore(for: assets, in: bin) }
        #expect(paths([deleted(1, "a.jpg", size: 20), deleted(2, "a.jpg", size: 10)]) == ["two", "one"])
        #expect(paths([deleted(1, "b.jpg", size: 5)]).isEmpty, "two files fit")
        #expect(paths([deleted(1, "c.jpg", size: 7), deleted(2, "c.jpg", size: 7)]).isEmpty, "two photos fit")
        #expect(paths([deleted(1, "c.jpg", size: nil)]).isEmpty, "the size is not known")
        #expect(paths([deleted(1, "c.jpg", size: 8)]).isEmpty, "another size")
    }
}
