import Testing
import PhotosCore
@testable import MySynologyPhotos

/// Exercises `RecentlyDeletedModel`, the view-model behind the recycle-bin
/// view. Proves it loads the bin, restores/permanently-deletes exactly the
/// selected `recyclePath`s (in display order), and that the permanent-delete
/// (empty) path always raises its confirm before ever calling the core.
///
/// Every assertion is against `FakePhotosCore`'s recording counters, so these
/// prove the exact core calls (and the absence of calls) independent of any
/// SwiftUI presentation.
@MainActor
struct RecentlyDeletedModelTests {
    private func item(_ path: String, filename: String = "IMG.jpg", kind: MediaKind = .photo) -> RecycleItem {
        RecycleItem(recyclePath: path, filename: filename, deletedAt: 1_700_000_000, fileSize: 1_024, mediaKind: kind)
    }

    private func makeModel(_ items: [RecycleItem]) -> (RecentlyDeletedModel, FakePhotosCore) {
        let fake = FakePhotosCore()
        fake.recentlyDeleted = items
        let model = RecentlyDeletedModel(client: PhotosCoreClient(core: fake))
        return (model, fake)
    }

    // MARK: - Load

    @Test func loadPopulatesItemsAndMarksLoaded() async {
        let (model, fake) = makeModel([item("#recycle/a"), item("#recycle/b")])
        #expect(!model.hasLoaded)
        await model.load()
        #expect(model.hasLoaded)
        #expect(model.items.map(\.recyclePath) == ["#recycle/a", "#recycle/b"])
        #expect(fake.fetchRecentlyDeletedCallCount == 1)
    }

    @Test func loadFailureSurfacesErrorMessage() async {
        let (model, fake) = makeModel([])
        fake.fetchRecentlyDeletedResult = .failure(.Auth(message: "expired"))
        await model.load()
        #expect(model.loadError == CoreError.Auth(message: "expired").userMessage)
        #expect(!model.isBusy)
    }

    @Test func aFailedReloadKeepsTheListAndTheNextOneClearsTheError() async {
        let (model, fake) = makeModel([item("a")])
        await model.load()
        fake.fetchRecentlyDeletedResult = .failure(.Network(message: "off"))
        await model.load()
        #expect(model.items.count == 1 && model.loadError != nil)
        fake.fetchRecentlyDeletedResult = nil
        await model.load()
        #expect(model.loadError == nil)
    }

    /// The view asks for a load each time it opens, also while one runs.
    @Test func aLoadAskedForMeanwhileReadsTheBinOnceMore() async {
        let (model, fake) = makeModel([item("a")])
        let gate = Gate()
        fake.onFetchRecentlyDeleted = { await gate.pass() }
        let first = Task { await model.load() }
        await waitUntil { gate.isWaiting }
        await model.load()
        gate.open()
        await first.value
        #expect(fake.fetchRecentlyDeletedCallCount == 2)
        #expect(!model.isBusy)
    }

    @Test func actionsAreOffWhileTheListLoads() async {
        let (model, fake) = makeModel([item("a")])
        await model.load()
        model.selection = ["a"]
        let gate = Gate()
        fake.onFetchRecentlyDeleted = { await gate.pass() }
        let load = Task { await model.load() }
        await waitUntil { gate.isWaiting }
        #expect(model.isBusy)
        model.requestEmpty()
        #expect(!model.isShowingEmptyConfirm)
        // Opens the gate by itself, so a restore that does run cannot hang here.
        gate.open()
        await model.restoreSelected()
        #expect(fake.restoreRecentlyDeletedCallCount == 0)
        await load.value
    }

    /// The user already said yes, so that delete waits for the load.
    @Test func aConfirmedDeleteWaitsForTheLoadBehindTheQuestion() async {
        let (model, fake) = makeModel([item("a")])
        await model.load()
        model.selection = ["a"]
        model.requestEmpty()
        let gate = Gate()
        fake.onFetchRecentlyDeleted = { await gate.pass() }
        let load = Task { await model.load() }
        await waitUntil { gate.isWaiting }
        let confirm = Task { await model.confirmEmpty() }
        await waitUntil { !model.isShowingEmptyConfirm }
        for _ in 0..<20 { await Task.yield() }
        #expect(fake.emptyRecentlyDeletedCallCount == 0)
        gate.open()
        await load.value
        await confirm.value
        #expect(fake.lastEmptyRecentlyDeletedPaths == ["a"])
    }

    /// The same path can be a file of the next account.
    @Test func aQuestionOfOneAccountDeletesNothingForTheNext() async {
        let fake = FakePhotosCore(), client = PhotosCoreClient(core: fake)
        fake.recentlyDeleted = [item("a")]
        let model = RecentlyDeletedModel(client: client)
        await model.load()
        model.selection = ["a"]
        model.requestEmpty()
        client.sessionWatch.advance()
        await model.confirmEmpty()
        #expect(fake.emptyRecentlyDeletedCallCount == 0)
    }

    @Test func aListOfTheLastAccountIsNotShown() async {
        let fake = FakePhotosCore(), client = PhotosCoreClient(core: fake)
        fake.recentlyDeleted = [item("a")]
        fake.onFetchRecentlyDeleted = { client.sessionWatch.advance() }
        let model = RecentlyDeletedModel(client: client)
        await model.load()
        #expect(model.items.isEmpty && !model.isBusy)
    }

    @Test func arrowKeysStayInTheGrid() async {
        let (model, _) = makeModel(["a", "b", "c", "d", "e"].map { item($0) })
        await model.load()
        #expect(model.neighbor(of: nil, .down, columns: 3) == "a")
        #expect(model.neighbor(of: "a", .right, columns: 3) == "b")
        #expect(model.neighbor(of: "a", .left, columns: 3) == "a")
        #expect(model.neighbor(of: "b", .down, columns: 3) == "e")
        #expect(model.neighbor(of: "c", .down, columns: 3) == "c")
        #expect(model.neighbor(of: "e", .up, columns: 3) == "b")
        model.selectAll()
        #expect(model.selectedCount == 5)
    }

    @Test func loadDropsSelectionForVanishedPaths() async {
        let (model, _) = makeModel([item("#recycle/a"), item("#recycle/b")])
        await model.load()
        model.selection = ["#recycle/a", "#recycle/gone"]
        await model.load()
        #expect(model.selection == ["#recycle/a"])
    }

    // MARK: - Restore (no confirm)

    @Test func restoreCallsRestoreWithSelectedPathsInDisplayOrderThenReloads() async {
        let (model, fake) = makeModel([item("#recycle/a"), item("#recycle/b"), item("#recycle/c")])
        await model.load()
        // Selection set order is arbitrary; the call must use display order.
        model.selection = ["#recycle/c", "#recycle/a"]
        let fetchesBefore = fake.fetchRecentlyDeletedCallCount

        var libraryRefreshed = false
        await model.restoreSelected { libraryRefreshed = true }

        #expect(fake.restoreRecentlyDeletedCallCount == 1)
        #expect(fake.lastRestoreRecentlyDeletedPaths == ["#recycle/a", "#recycle/c"])
        #expect(model.selection.isEmpty)
        #expect(fake.fetchRecentlyDeletedCallCount > fetchesBefore, "restore should reload the bin")
        #expect(libraryRefreshed, "restore should ask the library to refresh")
    }

    /// R4-5: the core stops at the first failing path after earlier ones
    /// already moved. The list must reload so those rows leave it, the message
    /// ("restored N of M") must survive the reload, and a retry must not
    /// resend the path that already went.
    @Test func partialRestoreFailureReloadsKeepsTheMessageAndRetriesOnlyTheRest() async {
        let (model, fake) = makeModel([item("#recycle/a"), item("#recycle/b"), item("#recycle/c")])
        await model.load()
        model.selection = ["#recycle/a", "#recycle/b", "#recycle/c"]
        fake.restoreRecentlyDeletedResult = .failure(
            .UnexpectedResponse(message: "restored 1 of 3 item(s) before failing: boom"))
        fake.recycleOpRemovesBeforeFailing = ["#recycle/a"]

        var libraryRefreshed = false
        await model.restoreSelected { libraryRefreshed = true }

        #expect(model.items.map(\.recyclePath) == ["#recycle/b", "#recycle/c"], "the restored row must leave the list")
        #expect(model.selection == ["#recycle/b", "#recycle/c"])
        #expect(model.errorMessage?.contains("restored 1 of 3") == true, "the partial progress message must be shown")
        #expect(libraryRefreshed, "the restored item is back in the library, which must refresh")

        fake.restoreRecentlyDeletedResult = .success(())
        await model.restoreSelected {}
        #expect(fake.lastRestoreRecentlyDeletedPaths == ["#recycle/b", "#recycle/c"], "retry must not resend the restored path")
    }

    /// R4-5, permanent delete flavour.
    @Test func partialPermanentDeleteFailureReloadsAndKeepsTheMessage() async {
        let (model, fake) = makeModel([item("#recycle/a"), item("#recycle/b")])
        await model.load()
        model.selection = ["#recycle/a", "#recycle/b"]
        fake.emptyRecentlyDeletedResult = .failure(
            .UnexpectedResponse(message: "deleted 1 of 2 item(s) before failing: boom"))
        fake.recycleOpRemovesBeforeFailing = ["#recycle/a"]

        model.requestEmpty()
        await model.confirmEmpty()

        #expect(model.items.map(\.recyclePath) == ["#recycle/b"])
        #expect(model.selection == ["#recycle/b"])
        #expect(model.errorMessage?.contains("deleted 1 of 2") == true)
    }

    /// R4-6: a right click on an unselected entry acts on that entry alone,
    /// like the Finder and Apple Photos, never on an off screen selection.
    @Test func contextMenuOnAnUnselectedItemTargetsOnlyThatItem() async {
        let (model, _) = makeModel([item("#recycle/a"), item("#recycle/b"), item("#recycle/c")])
        await model.load()
        model.selection = ["#recycle/a", "#recycle/b"]
        model.selectForContextMenu("#recycle/c")
        #expect(model.selection == ["#recycle/c"])
        model.requestEmpty()
        #expect(model.pendingEmptyCount == 1)
    }

    /// R4-6: a right click on a selected entry keeps the whole selection.
    @Test func contextMenuOnASelectedItemKeepsTheSelection() async {
        let (model, _) = makeModel([item("#recycle/a"), item("#recycle/b"), item("#recycle/c")])
        await model.load()
        model.selection = ["#recycle/a", "#recycle/b"]
        model.selectForContextMenu("#recycle/b")
        #expect(model.selection == ["#recycle/a", "#recycle/b"])
    }

    @Test func restoreWithEmptySelectionMakesNoCall() async {
        let (model, fake) = makeModel([item("#recycle/a")])
        await model.load()
        await model.restoreSelected {}
        #expect(fake.restoreRecentlyDeletedCallCount == 0)
    }

    // MARK: - Permanent delete (gated, always confirmed)

    @Test func requestEmptyPresentsConfirmBeforeAnyCoreCall() async {
        let (model, fake) = makeModel([item("#recycle/a"), item("#recycle/b")])
        await model.load()
        model.selection = ["#recycle/a", "#recycle/b"]
        model.requestEmpty()
        #expect(model.isShowingEmptyConfirm)
        #expect(model.pendingEmptyCount == 2)
        #expect(fake.emptyRecentlyDeletedCallCount == 0)
    }

    @Test func requestEmptyWithEmptySelectionShowsNoConfirm() async {
        let (model, fake) = makeModel([item("#recycle/a")])
        await model.load()
        model.requestEmpty()
        #expect(!model.isShowingEmptyConfirm)
        #expect(fake.emptyRecentlyDeletedCallCount == 0)
    }

    @Test func cancelEmptyMakesZeroCoreCalls() async {
        let (model, fake) = makeModel([item("#recycle/a")])
        await model.load()
        model.selection = ["#recycle/a"]
        model.requestEmpty()
        model.cancelEmpty()
        #expect(!model.isShowingEmptyConfirm)
        #expect(model.pendingEmptyCount == 0)
        #expect(fake.emptyRecentlyDeletedCallCount == 0)
    }

    @Test func emptyIsCalledOnlyOnConfirmWithSelectedPaths() async {
        let (model, fake) = makeModel([item("#recycle/a"), item("#recycle/b"), item("#recycle/c")])
        await model.load()
        model.selection = ["#recycle/b", "#recycle/a"]
        model.requestEmpty()
        // Still nothing deleted at the confirm stage.
        #expect(fake.emptyRecentlyDeletedCallCount == 0)

        await model.confirmEmpty()

        #expect(fake.emptyRecentlyDeletedCallCount == 1)
        #expect(fake.lastEmptyRecentlyDeletedPaths == ["#recycle/a", "#recycle/b"])
        #expect(model.selection.isEmpty)
        #expect(!model.isShowingEmptyConfirm)
    }

    /// The permanent-delete confirm must never be suppressed by any prior
    /// interaction: cancelling once (or confirming once) does not arm a
    /// "don't ask again" path. Every request raises the confirm afresh.
    @Test func permanentEmptyConfirmIsShownEveryTime() async {
        let (model, fake) = makeModel([item("#recycle/a"), item("#recycle/b"), item("#recycle/c")])
        await model.load()

        model.selection = ["#recycle/a"]
        model.requestEmpty()
        #expect(model.isShowingEmptyConfirm)
        model.cancelEmpty()
        #expect(!model.isShowingEmptyConfirm)

        // Second time: still raises the confirm, still no call before confirm.
        model.selection = ["#recycle/b"]
        model.requestEmpty()
        #expect(model.isShowingEmptyConfirm)
        #expect(fake.emptyRecentlyDeletedCallCount == 0)
        await model.confirmEmpty()
        #expect(fake.emptyRecentlyDeletedCallCount == 1)

        // Third time after a real empty: the confirm is raised yet again.
        model.selection = ["#recycle/c"]
        model.requestEmpty()
        #expect(model.isShowingEmptyConfirm)
    }

    // MARK: - Context menu wiring (835e183)

    /// A right click Restore on an unselected entry restores that entry alone,
    /// not it on top of an off screen selection.
    @Test func contextMenuRestoreOnAnUnselectedEntryRestoresOnlyThatEntry() async {
        let (model, fake) = makeModel([item("#recycle/a"), item("#recycle/b"), item("#recycle/c")])
        await model.load()
        model.selection = ["#recycle/a"]
        await model.restoreFromContextMenu("#recycle/c")
        #expect(fake.lastRestoreRecentlyDeletedPaths == ["#recycle/c"])
    }

    @Test func contextMenuRestoreOnASelectedEntryActsOnTheWholeSelection() async {
        let (model, fake) = makeModel([item("#recycle/a"), item("#recycle/b"), item("#recycle/c")])
        await model.load()
        model.selection = ["#recycle/a", "#recycle/c"]
        await model.restoreFromContextMenu("#recycle/c")
        #expect(fake.lastRestoreRecentlyDeletedPaths == ["#recycle/a", "#recycle/c"])
    }

    /// Delete Permanently from the menu targets the clicked entry alone, only
    /// raises the confirm, and never reaches the core before the confirm.
    @Test func contextMenuDeletePermanentlyTargetsTheClickedEntryAndOnlyAsksToConfirm() async {
        let (model, fake) = makeModel([item("#recycle/a"), item("#recycle/b")])
        await model.load()
        model.selection = ["#recycle/a"]
        model.requestEmptyFromContextMenu("#recycle/b")
        #expect(model.isShowingEmptyConfirm)
        #expect(model.pendingEmptyCount == 1)
        #expect(fake.emptyRecentlyDeletedCallCount == 0)
        await model.confirmEmpty()
        #expect(fake.lastEmptyRecentlyDeletedPaths == ["#recycle/b"])
    }

    /// The core stops at 5000 files. Without this the page looks like the whole bin.
    @Test(arguments: [(4999, false), (5000, true)])
    func aFullListIsShownAsCutOff(files: Int, cut: Bool) async {
        let fake = FakePhotosCore()
        fake.recentlyDeleted = (0..<files).map {
            RecycleItem(recyclePath: "#recycle/\($0)", filename: "\($0).jpg", deletedAt: 1, fileSize: 1, mediaKind: .photo)
        }
        let model = RecentlyDeletedModel(client: PhotosCoreClient(core: fake))
        await model.load()
        #expect(model.items.count == files)
        #expect(model.isTruncated == cut)
    }
}
