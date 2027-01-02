import Testing
import AppKit
import PhotosCore
@testable import MySynologyPhotos

/// End-to-end proof that the library grid sections by day: the controller
/// builds one collection-view section per histogram bucket, keeps the total
/// item count and cross-section selection/navigation correct, and leaves the
/// flat discovery/search grids unsectioned.
@MainActor
struct PhotoGridSectioningTests {
    private func asset(_ id: Int64, takenAt: Int64?) -> Asset {
        Asset(id: id, unitId: id, cacheKey: "v", filename: "\(id).jpg", mediaKind: .photo,
              takenAt: takenAt, addedAt: nil, width: 100, height: 100,
              fileSize: nil, space: .personal, serverVersion: id)
    }

    private func videoAsset(_ id: Int64, takenAt: Int64?) -> Asset {
        Asset(id: id, unitId: id, cacheKey: "v", filename: "\(id).mov", mediaKind: .video,
              takenAt: takenAt, addedAt: nil, width: 1920, height: 1080,
              fileSize: nil, space: .personal, serverVersion: id)
    }

    private func keyEvent(_ keyCode: UInt16) -> NSEvent {
        NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
            windowNumber: 0, context: nil, characters: "", charactersIgnoringModifiers: "",
            isARepeat: false, keyCode: keyCode)!
    }

    /// Three calendar days, provided newest-first so the fake's array order
    /// matches the histogram's newest-first order (making per-section item
    /// identity line up): day A has 2, day B has 3, day C has 1.
    private func threeDayFixture() -> [Asset] {
        let dayA: Int64 = 1_480_032_000        // 2016-11-25 UTC
        let dayB: Int64 = dayA - 86_400         // 2016-11-24
        let dayC: Int64 = dayA - 2 * 86_400     // 2016-11-23
        return [
            asset(10, takenAt: dayA + 500),
            asset(11, takenAt: dayA + 100),
            asset(20, takenAt: dayB + 700),
            asset(21, takenAt: dayB + 300),
            asset(22, takenAt: dayB + 100),
            asset(30, takenAt: dayC + 42),
        ]
    }

    private func makeSpaceController(_ assets: [Asset]) async -> (PhotoGridController, WindowedDataSource) {
        let fake = FakePhotosCore()
        fake.assets[.personal] = assets
        fake.progressBySpace[.personal] = CrawlProgress(
            space: .personal, done: UInt64(assets.count), total: UInt64(assets.count), complete: true)
        let client = PhotosCoreClient(core: fake)
        let ds = WindowedDataSource(client: client, space: .personal, pageSize: max(assets.count, 1))
        let cache = ThumbnailCache(client: client)
        let controller = PhotoGridController(dataSource: ds, cache: cache, client: client)
        _ = controller.view
        await ds.refreshCount()
        await ds.loadWindow(offset: 0, limit: max(assets.count, 1))
        await controller.applySnapshot()
        return (controller, ds)
    }

    @Test func buildsOneSectionPerDayWithCorrectCounts() async {
        let (controller, ds) = await makeSpaceController(threeDayFixture())
        #expect(ds.dateSections?.sections.count == 3)
        #expect(ds.dateSections?.sections.map(\.count) == [2, 3, 1])
        #expect(controller.collectionView.numberOfSections == 3)
        #expect(controller.collectionView.numberOfItems(inSection: 0) == 2)
        #expect(controller.collectionView.numberOfItems(inSection: 1) == 3)
        #expect(controller.collectionView.numberOfItems(inSection: 2) == 1)
        // Total across sections still equals the whole library.
        #expect(controller.snapshotItemCount() == 6)
    }

    @Test func undatedRowsFormATrailingUnknownDateSection() async {
        var assets = threeDayFixture()
        assets.append(asset(40, takenAt: nil))
        assets.append(asset(41, takenAt: nil))
        let (controller, ds) = await makeSpaceController(assets)
        // 3 dated days + 1 Unknown Date bucket.
        #expect(ds.dateSections?.sections.count == 4)
        #expect(ds.dateSections?.sections.last?.dayStart == Int64.min)
        #expect(ds.dateSections?.sections.last?.count == 2)
        #expect(controller.collectionView.numberOfSections == 4)
        #expect(controller.snapshotItemCount() == 8)
    }

    /// Selecting a range that straddles the day A -> day B boundary resolves to
    /// the correct assets on both sides, proving the (section, item) -> absolute
    /// mapping is wired through selection.
    @Test func selectionAcrossSectionBoundaryResolvesTheRightAssets() async {
        let (controller, _) = await makeSpaceController(threeDayFixture())
        controller.selection.click(1)      // last item of day A (absolute 1)
        controller.selection.shiftClick(2) // first item of day B (absolute 2)
        #expect(await controller.selectedAssetIds() == [11, 20])
    }

    /// Right arrow steps by one absolute index, crossing cleanly from the end
    /// of one day section into the start of the next (left/right nav does not
    /// depend on row geometry, so this is exact regardless of layout width).
    @Test func rightArrowCrossesFromEndOfOneDayIntoTheNext() async {
        let (controller, _) = await makeSpaceController(threeDayFixture())
        controller.selection.click(1) // last item of day A
        #expect(controller.handleKey(keyEvent(KeyCode.rightArrow)) == true)
        #expect(controller.selection.selected == [2]) // first item of day B
    }

    // MARK: - Scrolling

    /// 40 days with 10 photos each, newest first, in a window of 600 by 400.
    private func tallController() async -> (PhotoGridController, NSWindow) {
        let first: Int64 = 1_480_032_000
        let (controller, _) = await makeSpaceController((0..<400).map {
            asset($0 + 1, takenAt: first - ($0 / 10) * 86_400 + 500 - $0 % 10)
        })
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 600, height: 400), styleMask: [], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        window.contentView = controller.view
        controller.view.layoutSubtreeIfNeeded()
        return (controller, window)
    }

    private func offset(_ controller: PhotoGridController) -> CGFloat {
        controller.collectionView.enclosingScrollView!.contentView.bounds.origin.y
    }

    @Test func endAndHomeScrollAndKeepTheSelection() async {
        let (controller, window) = await tallController()
        defer { window.close() }
        controller.selection.click(5)
        #expect(controller.handleKey(keyEvent(KeyCode.end)))
        let height = controller.collectionView.frame.height
        #expect(height > 4000)
        #expect(abs(offset(controller) - (height - 400)) < 1)
        #expect(controller.selection.selected == [5])
        #expect(controller.handleKey(keyEvent(KeyCode.home)))
        #expect(offset(controller) == 0)
        #expect(controller.selection.selected == [5])
    }

    /// A list that fits has nowhere to go.
    @Test func endInAShortListStaysAtTheTop() async {
        let (controller, _) = await makeSpaceController(threeDayFixture())
        controller.view.frame = NSRect(x: 0, y: 0, width: 600, height: 2000)
        controller.view.layoutSubtreeIfNeeded()
        controller.perform(.scrollToBottom)
        #expect(offset(controller) == 0)
    }

    private func mouse(_ type: NSEvent.EventType, _ y: CGFloat, in window: NSWindow) -> NSEvent {
        NSEvent.mouseEvent(
            with: type, location: NSPoint(x: 560, y: y), modifierFlags: [], timestamp: 0,
            windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)!
    }

    @Test func draggingTheScrubberJumpsToADate() async {
        let (controller, window) = await tallController()
        defer { window.close() }
        let scrubber = controller.scrubber
        controller.collectionView.enclosingScrollView!.contentView.scroll(to: NSPoint(x: 0, y: 1))
        #expect(scrubber.text == "2016 / 11")
        // In the window 0 is the bottom. At the top of the list it is at the top.
        func middle() -> CGFloat { scrubber.convert(NSPoint(x: 0, y: scrubber.bounds.midY), to: nil).y }
        let start = middle()
        #expect(start > 350)
        let length = 400 - scrubber.frame.height - 20

        scrubber.mouseDown(with: mouse(.leftMouseDown, start, in: window))
        scrubber.mouseDragged(with: mouse(.leftMouseDragged, start - length / 2, in: window))
        let end = controller.collectionView.frame.height - 400
        #expect(abs(offset(controller) - end / 2) < 2)
        // Day 20 of 40, and the handle stays under the mouse.
        #expect(abs(middle() - (start - length / 2)) < 2)
        scrubber.mouseDragged(with: mouse(.leftMouseDragged, -500, in: window))
        #expect(abs(offset(controller) - end) < 1)
        // 39 days before 25 November.
        #expect(scrubber.text == "2016 / 10")
        #expect(scrubber.isDragging)
        scrubber.mouseUp(with: mouse(.leftMouseUp, 0, in: window))
        #expect(!scrubber.isDragging)
        scrubber.mouseDragged(with: mouse(.leftMouseDragged, 300, in: window))
        #expect(abs(offset(controller) - end) < 1, "no drag without a grip")
    }

    private final class Pinch: NSMagnificationGestureRecognizer {
        var (at, now): (NSPoint, NSGestureRecognizer.State) = (.zero, .began)
        override var state: NSGestureRecognizer.State { get { now } set { now = newValue } }
        override func location(in view: NSView?) -> NSPoint { at }
    }

    /// The photo under the fingers stays where it is, and the slider follows.
    @Test func pinchingResizesTheTilesAroundThePhotoUnderTheFingers() async throws {
        let (controller, window) = await tallController()
        defer { window.close() }
        let grid = controller.collectionView
        func middle(_ photo: IndexPath) -> CGFloat {
            grid.layoutAttributesForItem(at: photo)!.frame.midY - offset(controller)
        }
        grid.enclosingScrollView!.contentView.scroll(to: NSPoint(x: 0, y: 13_000))
        grid.layoutSubtreeIfNeeded()
        let photo = try #require(grid.indexPathsForVisibleItems().first { $0.item == 3 })
        let frame = try #require(grid.layoutAttributesForItem(at: photo)).frame
        let before = middle(photo)

        let pinch = Pinch(target: nil, action: nil)
        pinch.at = NSPoint(x: frame.midX, y: frame.midY)
        controller.handlePinch(pinch)
        pinch.now = .changed
        pinch.magnification = 0.005
        controller.handlePinch(pinch)
        #expect(controller.zoom.itemSize == 160, "too small a step")
        pinch.magnification = -0.5
        controller.handlePinch(pinch)
        #expect(controller.zoom.itemSize == 80)
        #expect(abs(middle(photo) - before) < 1)
        pinch.now = .ended
        pinch.magnification = 9
        controller.handlePinch(pinch)
        #expect(controller.zoom.itemSize == GridZoomModel.maxItemSize)
        #expect(abs(middle(photo) - before) < 1)
        // Nothing runs on without a new beginning.
        pinch.now = .changed
        pinch.magnification = -0.5
        controller.handlePinch(pinch)
        #expect(controller.zoom.itemSize == GridZoomModel.maxItemSize)
        pinch.now = .began
        controller.handlePinch(pinch)
        pinch.now = .cancelled
        controller.handlePinch(pinch)
        pinch.now = .changed
        controller.handlePinch(pinch)
        #expect(controller.zoom.itemSize == GridZoomModel.maxItemSize, "a cancelled pinch is over")
        // Between the photos, the top one on screen stays.
        grid.layoutSubtreeIfNeeded()
        let top = try #require(grid.indexPathsForVisibleItems().filter {
            grid.layoutAttributesForItem(at: $0)!.frame.maxY > grid.visibleRect.minY
        }.min())
        let topBefore = middle(top)
        pinch.at = NSPoint(x: -10, y: -10)
        pinch.now = .began
        controller.handlePinch(pinch)
        pinch.now = .ended
        controller.handlePinch(pinch)
        #expect(controller.zoom.itemSize == 160)
        #expect(abs(middle(top) - topBefore) < 1)
        #expect(grid.gestureRecognizers.contains { $0 is NSMagnificationGestureRecognizer })
    }

    /// A hidden scrubber lies over the photos at the right edge.
    @Test func aHiddenScrubberLetsClicksThrough() {
        let scrubber = DateScrubberView(frame: NSRect(x: 10, y: 10, width: 80, height: 24))
        #expect(scrubber.hitTest(NSPoint(x: 20, y: 20)) === scrubber)
        #expect(scrubber.hitTest(NSPoint(x: 200, y: 20)) == nil)
        scrubber.alphaValue = 0
        #expect(scrubber.hitTest(NSPoint(x: 20, y: 20)) == nil)
    }

    /// Select-all spans every section, and the resolved ids cover all six rows
    /// in grid order across the section boundaries.
    @Test func selectAllSpansEverySection() async {
        let (controller, _) = await makeSpaceController(threeDayFixture())
        controller.selection.selectAll(count: controller.snapshotItemCount())
        #expect(await controller.selectedAssetIds() == [10, 11, 20, 21, 22, 30])
    }

    /// A discovery collection grid is never date-sectioned: it stays a single
    /// flat section, exactly as before this feature.
    @Test func discoveryCollectionGridStaysFlat() async {
        let fake = FakePhotosCore()
        let personId = DiscoveryCollection.person(id: 1)
        fake.assetsForCollection[personId] = (0..<3).map { asset(Int64($0), takenAt: 1_480_032_000 + Int64($0)) }
        let client = PhotosCoreClient(core: fake)
        let ds = WindowedDataSource(client: client, space: .personal, pageSize: 50)
        let cache = ThumbnailCache(client: client)
        let controller = PhotoGridController(dataSource: ds, cache: cache, client: client)
        _ = controller.view
        await ds.setCollection(personId)
        _ = await ds.loadWindow(offset: 0, limit: 50)
        await controller.applySnapshot()
        #expect(ds.dateSections == nil)
        #expect(controller.collectionView.numberOfSections == 1)
        #expect(controller.snapshotItemCount() == 3)
    }

    // MARK: - Quick Filter reconciliation (sectioned library <-> flat filter)

    /// A library fixture spanning two calendar days, each mixing photos and
    /// videos, so a Videos-only Quick Filter produces a strictly smaller,
    /// differently-shaped result (2 rows) than the full library (5 rows across
    /// 2 day sections). Newest-first so the fake's array order matches the
    /// histogram's newest-first order.
    private func mixedMediaFixture() -> [Asset] {
        let dayA: Int64 = 1_480_032_000    // 2016-11-25 UTC
        let dayB: Int64 = dayA - 86_400     // 2016-11-24
        return [
            asset(10, takenAt: dayA + 500),
            videoAsset(11, takenAt: dayA + 100),
            asset(20, takenAt: dayB + 700),
            asset(21, takenAt: dayB + 300),
            videoAsset(22, takenAt: dayB + 100),
        ]
    }

    /// The reported bug: applying a Quick Filter (File Type = Videos) over the
    /// date-sectioned library must switch the grid to the flat, videos-only
    /// result. Before the fix the collection view kept showing the old
    /// date-sectioned library (2 sections, 5 items) instead of the single flat
    /// section of 2 videos, because the section geometry was not reconciled
    /// when the source flipped from `.space` (dateSections set) to `.filter`
    /// (dateSections nil).
    @Test func applyingVideoFilterSwitchesGridToFlatVideosOnly() async {
        let (controller, ds) = await makeSpaceController(mixedMediaFixture())
        // Precondition: the plain library is date-sectioned (2 days, 5 items).
        #expect(controller.collectionView.numberOfSections == 2)
        #expect(controller.snapshotItemCount() == 5)

        // Apply the Videos Quick Filter exactly as `RootView.applyQuickFilter`
        // does: switch the source, load the first window, re-apply.
        controller.clearSelection()
        await ds.setFilter(space: .personal, query: FilterQuery(mediaKind: .video))
        await ds.loadWindow(offset: 0, limit: 50)
        await controller.applySnapshot()

        // The grid must now be a single flat section of exactly the two videos,
        // with none of the old day sections or photo rows lingering.
        #expect(ds.dateSections == nil)
        #expect(controller.collectionView.numberOfSections == 1)
        #expect(controller.collectionView.numberOfItems(inSection: 0) == 2)
        #expect(controller.snapshotItemCount() == 2)
        controller.selection.selectAll(count: controller.snapshotItemCount())
        #expect(await controller.selectedAssetIds() == [11, 22])
    }

    /// Clearing the filter restores the plain, date-sectioned library: the grid
    /// goes back from the flat 2-video result to the 2 day sections / 5 rows.
    /// Proves the reconciliation is symmetric (flat -> sectioned as well as
    /// sectioned -> flat).
    @Test func clearingFilterRestoresTheSectionedLibrary() async {
        let (controller, ds) = await makeSpaceController(mixedMediaFixture())

        await ds.setFilter(space: .personal, query: FilterQuery(mediaKind: .video))
        await ds.loadWindow(offset: 0, limit: 50)
        await controller.applySnapshot()
        #expect(controller.collectionView.numberOfSections == 1)
        #expect(controller.snapshotItemCount() == 2)

        // Clear back to the space source, as `RootView.clearQuickFilter` does.
        controller.clearSelection()
        await ds.setSpace(.personal)
        await ds.loadWindow(offset: 0, limit: 50)
        await controller.applySnapshot()

        #expect(ds.dateSections?.sections.count == 2)
        #expect(controller.collectionView.numberOfSections == 2)
        #expect(controller.snapshotItemCount() == 5)
        controller.selection.selectAll(count: controller.snapshotItemCount())
        #expect(await controller.selectedAssetIds() == [10, 11, 20, 21, 22])
    }
}
