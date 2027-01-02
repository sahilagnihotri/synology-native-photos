import AppKit
import PhotosCore

/// `NSCollectionView` subclass whose only job is forwarding `keyDown` to
/// `keyHandler`. The collection view (not its view controller) is the
/// actual first responder for key events once it has focus, so the
/// keyboard map lives here rather than in a `PhotoGridController` override
/// that AppKit would never call. Unrecognized keys fall through to
/// `super.keyDown(with:)` so normal responder-chain behavior (e.g. type-
/// ahead, if ever enabled) is not broken by this subclass existing.
final class KeyHandlingCollectionView: NSCollectionView {
    var keyHandler: ((NSEvent) -> Bool)?
    /// Builds the right-click / control-click context menu for a click event,
    /// set by the controller so the menu offers the same actions the keyboard
    /// does (see `PhotoGridController.contextMenu(for:)`).
    var menuProvider: ((NSEvent) -> NSMenu?)?
    /// Runs the grid's Select All, set by the controller so the standard Edit
    /// menu's "Select All" (dispatched down the responder chain to this
    /// first-responder view) drives the SAME selection path Cmd-A does. Only
    /// runs when the grid itself is focused; a focused text field keeps its
    /// own field-editor Select All, so this never hijacks text selection.
    var selectAllHandler: (() -> Void)?
    /// Runs the grid's delete, wired the same way for the standard Edit menu's
    /// "Delete" item.
    var deleteHandler: (() -> Void)?

    override func keyDown(with event: NSEvent) {
        if keyHandler?(event) == true { return }
        super.keyDown(with: event)
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        menuProvider?(event) ?? super.menu(for: event)
    }

    override func selectAll(_ sender: Any?) {
        if let selectAllHandler { selectAllHandler() } else { super.selectAll(sender) }
    }

    @objc func delete(_ sender: Any?) {
        deleteHandler?()
    }
}

/// Hosts the fast photo grid: an `NSCollectionView` with cell reuse, backed
/// by a diffable data source keyed on `AssetItemID` rather than raw index.
///
/// The grid never holds a 20k-100k library in memory itself. It reads only
/// the bounded, already-loaded slice sitting in `WindowedDataSource` and
/// asks that data source to fetch more as `NSCollectionViewPrefetching`
/// reports upcoming index paths. Cells resolve their own thumbnail through
/// `ThumbnailCache`; the controller's job is identity and layout, not image
/// loading.
@MainActor
final class PhotoGridController: NSViewController, NSCollectionViewPrefetching, NSCollectionViewDelegate, NSCollectionViewDelegateFlowLayout {
    private let dataSource: WindowedDataSource
    private let cache: ThumbnailCache
    /// Used only to fulfill a drag-to-Finder export promise (downloading
    /// the ORIGINAL via `downloadOriginal(unitId:)`, see
    /// `PhotoExportPromiseDelegate`). Never used for anything that would
    /// mutate NAS state; the grid's own reads all go through `dataSource`.
    private let client: PhotosCoreClient
    private let originalCache: OriginalImageCache?
    /// The size of the tiles, for the toolbar slider too.
    let zoom: GridZoomModel
    let collectionView = KeyHandlingCollectionView()
    private var diffable: NSCollectionViewDiffableDataSource<GridSectionID, AssetItemID>?
    /// Small, fixed inter-item gap, matching Photos' tight justified grid.
    /// Item size itself is variable (driven by `applyZoom`); the gap stays
    /// constant across zoom levels.
    private static let interItemGap: CGFloat = 4
    /// Height of a date-section header. Applied only to `.day` sections (the
    /// space-backed library grid); the flat fallback (discovery/search) gets a
    /// zero-height header so those grids look exactly as they did before.
    private static let headerHeight: CGFloat = 34

    /// The floating date scrubber shown near the right scroll edge while the
    /// date-sectioned grid scrolls (Part F). It reports the date of the topmost
    /// visible cell, can be dragged, and fades out when scrolling stops.
    let scrubber = DateScrubberView()
    /// The enclosing scroll view, retained so scroll-notification handling and
    /// scrubber layout do not have to re-cast `view` each time.
    private weak var scrollView: NSScrollView?
    /// Pending fade-out of the scrubber, cancelled and rescheduled on every
    /// scroll tick so the indicator stays visible while scrolling continues.
    private var scrubberHideWorkItem: DispatchWorkItem?
    /// Inset of the scrubber from the scroll view's trailing/top edges. The
    /// extra trailing gap leaves room for the vertical scroller.
    private static let scrubberMargin: CGFloat = 10
    /// How long after the last scroll tick the scrubber fades out.
    private static let scrubberIdleFade: TimeInterval = 0.9

    /// Set when `applySnapshot()` is called before `viewDidLoad()` has set up
    /// `diffable` (e.g. the SwiftUI `.task` in `LibraryView` calls it right
    /// after the crawl finishes, while the grid is still gated out of the
    /// view hierarchy behind `env.crawl.isComplete` and this controller's
    /// view has therefore never loaded). `applySnapshot()` cannot build
    /// anything useful without `diffable`, so it records that a snapshot is
    /// owed and returns; `viewDidLoad()` clears the flag by applying one
    /// itself once the data source exists, which picks up whatever the
    /// underlying `dataSource`/`cache` state is by then rather than replaying
    /// a stale snapshot captured at the deferred call site.
    private var pendingSnapshotNeeded = false

    // What is on screen, as of the last `applySnapshot()`. The data source can
    // be ahead of it (a reload under the old pictures), so a click is mapped
    // with these and not with the data source's current state.
    private var appliedSections: GridDateSections?
    private var appliedItems: [AssetItemID] = []
    private var appliedGeneration = -1
    private var appliedRevision = -1

    /// Invoked with the absolute grid index behind a newly (plain-)
    /// selected cell, or `nil` on deselect. Index rather than `Asset`
    /// directly, so the caller (the detail viewer) can page by index
    /// Invoked whenever the current selection changes (click, arrow-key
    /// move, or cleared to nil), so the caller can track what is selected
    /// (toolbar count, future bulk actions). This NEVER opens the detail
    /// viewer: in Apple Photos, moving or clicking a cell only changes the
    /// selection; opening is a separate, deliberate gesture (double-click or
    /// Return, via `onOpenDetail`). Kept as an injectable closure so this
    /// controller stays AppKit/grid-only.
    var onSelectionChanged: ((Int?) -> Void)?

    /// The clean, AppKit-independent selection model: click/shift/cmd/
    /// select-all transitions all flow through this, and it is what future
    /// delete/album actions (and the toolbar's selection count) read.
    /// `NSCollectionView` still owns the actual mouse hit-testing and
    /// multi-select modifier handling (it already gets that right), this
    /// controller only mirrors whatever AppKit just selected into `selection`
    /// by inspecting the modifier flags active at delegate-callback time, so
    /// there is exactly one source of truth for "what is selected" that both
    /// the grid's own highlight and the rest of the app can read.
    let selection = PhotoSelectionModel()

    /// Invoked when Return/Enter opens detail on the current single
    /// selection. Kept separate from `onSelect` because the keyboard path
    /// has no selection-changed event to hang off of, it has to be asked
    /// for explicitly.
    var onOpenDetail: ((Int) -> Void)?

    /// Invoked on Space, toggling QuickLook for the current selection. The
    /// caller owns the actual show/hide toggle state; this just reports
    /// which index Space was pressed against.
    var onToggleQuickLook: ((Int) -> Void)?

    /// Invoked on Delete/Cmd-Delete with the current selection count. The
    /// controller performs no delete itself: the caller resolves the
    /// selection to asset ids and runs the `DeleteController` confirm flow.
    var onDeleteRequested: ((Int) -> Void)?

    /// Invoked on Cmd-Z, asking the caller to undo the most recent delete.
    /// The controller holds no undo state itself; the caller (which owns the
    /// `DeleteController` that remembers the last delete) decides whether
    /// there is anything to undo and performs the restore.
    var onUndoDelete: (() -> Void)?
    /// More of the right click menu, asked for after the click changed the selection.
    var photoMenuItems: (() -> [NSMenuItem])?

    /// Invoked on Escape when there is nothing to clear at the grid level
    /// beyond the selection itself (detail already handles its own Escape
    /// to close). Lets the caller know the grid consumed the key.
    var onClearSelection: (() -> Void)?

    /// Maps an item's `IndexPath` (its section plus its position within that
    /// section) to the flat absolute index the data source pages by. For the
    /// date-sectioned library grid this walks the histogram prefix sums
    /// (`dataSource.dateSections`); for the flat fallback (discovery/search,
    /// or a space whose histogram has not loaded) the section is 0 and the
    /// absolute index is just the item. A coordinate outside the known
    /// sections falls back to `indexPath.item`, which cannot make an
    /// out-of-range read worse than the flat case already could.
    private func absoluteIndex(for indexPath: IndexPath) -> Int {
        if let sections = appliedSections,
           let absolute = sections.absoluteIndex(section: indexPath.section, item: indexPath.item) {
            return absolute
        }
        return indexPath.item
    }

    /// The inverse of `absoluteIndex(for:)`: the `IndexPath` for a flat
    /// absolute index under the current section geometry (or section 0 when
    /// flat). Used to push a keyboard/selection change made in absolute-index
    /// space back into the collection view's own `(section, item)` coordinates
    /// for scrolling and highlighting.
    private func indexPath(forAbsolute absolute: Int) -> IndexPath {
        if let sections = appliedSections,
           let pos = sections.position(forAbsolute: absolute) {
            return IndexPath(item: pos.item, section: pos.section)
        }
        return IndexPath(item: absolute, section: 0)
    }

    /// The identifier for the item at a flat absolute index: the real
    /// `(space, serverId)` pair when its row is already resident, or a stable
    /// negative placeholder derived from the absolute index when it is not.
    /// Reads through `residentItem(at:)`, which NEVER schedules a page load,
    /// so building the whole snapshot's identity list (one per row, across
    /// every section) touches no paging at all -- cells load lazily through
    /// the item provider and `prefetchItemsAt` as they scroll into view. The
    /// placeholder id is derived from the ABSOLUTE index (not a per-section
    /// one) so it stays globally unique across sections, the same property the
    /// single-section grid relied on.
    private func identifier(forAbsolute absolute: Int) -> AssetItemID {
        if let asset = dataSource.residentItem(at: absolute) {
            return AssetItemID(space: asset.space, serverId: asset.id)
        }
        return placeholder(forAbsolute: absolute)
    }

    private func placeholder(forAbsolute absolute: Int) -> AssetItemID {
        AssetItemID(space: dataSource.space, serverId: -Int64(absolute) - 1)
    }

    /// The formatted date title for a section, read from the current section
    /// geometry. Empty for the flat fallback (which shows no header at all).
    private func headerTitle(forSection section: Int) -> String {
        guard let sections = appliedSections, section < sections.sections.count else { return "" }
        return DateSectionFormatter.headerTitle(dayStart: sections.sections[section].dayStart)
    }

    /// Without `originalCache` a drag to Finder always downloads.
    init(
        dataSource: WindowedDataSource, cache: ThumbnailCache, client: PhotosCoreClient,
        originalCache: OriginalImageCache? = nil, zoom: GridZoomModel? = nil
    ) {
        self.zoom = zoom ?? GridZoomModel()
        self.dataSource = dataSource
        self.cache = cache
        self.client = client
        self.originalCache = originalCache
        super.init(nibName: nil, bundle: nil)
        selection.identify = { [weak self] in self?.knownId(at: $0) }
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) not used")
    }

    override func loadView() {
        let scroll = NSScrollView()
        let layout = NSCollectionViewFlowLayout()
        layout.itemSize = NSSize(width: zoom.itemSize, height: zoom.itemSize)
        layout.minimumInteritemSpacing = Self.interItemGap
        layout.minimumLineSpacing = Self.interItemGap
        // Day headers stay pinned to the top of the viewport as their section
        // scrolls, matching Photos' sticky date headers. Header size is
        // per-section (see referenceSizeForHeaderInSection), so this is inert
        // for the flat discovery/search grids, whose header height is zero.
        layout.sectionHeadersPinToVisibleBounds = true
        collectionView.collectionViewLayout = layout
        collectionView.isSelectable = true
        collectionView.allowsMultipleSelection = true
        collectionView.prefetchDataSource = self
        collectionView.delegate = self
        collectionView.register(PhotoCellView.self, forItemWithIdentifier: PhotoCellView.reuseIdentifier)
        collectionView.register(
            DateSectionHeaderView.self,
            forSupplementaryViewOfKind: NSCollectionView.elementKindSectionHeader,
            withIdentifier: DateSectionHeaderView.reuseIdentifier)
        collectionView.setAccessibilityIdentifier("grid.collection")
        // Drag-to-Finder export (read-only): registering the file-promise
        // pasteboard type is what lets AppKit treat a drag started from
        // this collection view as a file-promise drag Finder/Desktop can
        // accept a real file drop for. The actual promise objects are
        // built per-drag in `collectionView(_:pasteboardWriterForItemAt:)`.
        collectionView.registerForDraggedTypes([.fileURL])
        collectionView.setDraggingSourceOperationMask(.copy, forLocal: false)
        collectionView.keyHandler = { [weak self] event in
            self?.handleKey(event) ?? false
        }
        // Route the standard Edit-menu Select All / Delete (dispatched to this
        // first-responder view) through the same action path the keyboard uses.
        collectionView.selectAllHandler = { [weak self] in self?.perform(.selectAll) }
        collectionView.deleteHandler = { [weak self] in self?.perform(.delete) }
        // Right-click / control-click context menu, offering the same actions
        // the keyboard does and routing them through `perform(_:)`.
        collectionView.menuProvider = { [weak self] event in self?.contextMenu(for: event) }
        // Double-click opens the detail viewer (Apple Photos: single click
        // selects, double-click opens). A gesture recognizer set to require
        // two clicks fires only on the second click and leaves AppKit's own
        // single-click selection handling untouched.
        let doubleClick = NSClickGestureRecognizer(target: self, action: #selector(handleDoubleClick(_:)))
        doubleClick.numberOfClicksRequired = 2
        collectionView.addGestureRecognizer(doubleClick)
        collectionView.addGestureRecognizer(
            NSMagnificationGestureRecognizer(target: self, action: #selector(handlePinch(_:))))
        scroll.documentView = collectionView
        scroll.hasVerticalScroller = true

        // Floating date scrubber (Part F): a subview that stays fixed over the
        // viewport as the content scrolls under it. Starts hidden and only
        // appears while scrolling. `addFloatingSubview` is the AppKit-blessed
        // way to overlay a non-scrolling control on a scroll view.
        scrubber.alphaValue = 0
        scrubber.onDrag = { [weak self] in self?.dragScrubber(to: $0) }
        scrubber.onDragEnd = { [weak self] in self?.showScrubberThenScheduleFade() }
        scroll.addFloatingSubview(scrubber, for: .vertical)
        // Observe every scroll change (user drags, wheel, and programmatic
        // `scrollToItems` from keyboard nav all move the clip view's bounds),
        // so the scrubber tracks keyboard navigation too, not just live drags.
        scroll.contentView.postsBoundsChangedNotifications = true
        NotificationCenter.default.addObserver(
            self, selector: #selector(scrollDidChange),
            name: NSView.boundsDidChangeNotification, object: scroll.contentView)
        self.scrollView = scroll

        self.view = scroll
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
    }

    /// Handles one key event per the Apple Photos keyboard map (see the
    /// design spec). Returns `true` when the event was consumed (so
    /// `KeyHandlingCollectionView` does not also forward it to
    /// `super.keyDown`), `false` to let AppKit's default handling run.
    ///
    /// The "current" item for Left/Right/Up/Down/Space/Return is the
    /// selection's anchor when there is one, falling back to the first
    /// selected index, and to index 0 if nothing is selected yet (so the
    /// very first arrow-key press on a fresh grid starts navigation at the
    /// top rather than doing nothing).
    @discardableResult
    func handleKey(_ event: NSEvent) -> Bool {
        guard let action = GridKeyMapper.action(for: event) else { return false }
        return perform(action)
    }

    /// The Select All that waits for the rest of its list.
    private(set) var selectAllTask: Task<Void, Never>?
    /// Not all photos could be loaded, so nothing was selected.
    var onSelectAllFailed: (() -> Void)?

    /// An album or a search has no count before its end is loaded, and "all"
    /// must not mean the part that happens to be here. What the user does
    /// meanwhile wins.
    private func selectAllToTheEnd() async {
        let (before, asked) = (selection.selected, dataSource.generation)
        let isComplete = await dataSource.loadToEnd()
        guard !Task.isCancelled, asked == dataSource.generation, selection.selected == before else { return }
        guard isComplete else {
            onSelectAllFailed?()
            return
        }
        await applySnapshot()
        guard !Task.isCancelled, asked == dataSource.generation, selection.selected == before else { return }
        selection.selectAll(count: snapshotItemCount())
        syncSelectionHighlight()
    }

    /// The photo at every place of the list on screen, read for a selection
    /// that reaches past the loaded rows.
    private var listIds: (generation: Int, ids: [Int64])?
    private(set) var listIdsTask: Task<Void, Never>?
    /// The list loaded again and it was not certain which photos were selected.
    var onSelectionLost: (() -> Void)?
    static let selectionLostMessage = "The list changed, so the selection was cleared. Select again."
    /// A drag did not start, as not all of its photos are loaded.
    var onDragRefused: (() -> Void)?
    static let dragRefusedMessage =
        "Not all selected photos are loaded yet, so nothing was dragged. Choose Save a Copy to save all of them."
    /// From here on a sync looks for the selected photos in the whole list.
    private static let largeSelection = 1000

    /// Finds out which photos a selection with rows that are not loaded stands
    /// for. Only then can it survive a sync, and a delete can check each photo.
    private func identifySelection() {
        guard !selection.isAllShown, dataSource.canReloadInPlace,
              dataSource.generation == appliedGeneration, listIds?.generation != appliedGeneration else { return }
        listIdsTask?.cancel()
        listIdsTask = Task {
            let asked = appliedGeneration
            guard let ids = await dataSource.readIds(), !Task.isCancelled,
                  asked == appliedGeneration, asked == dataSource.generation, ids.count == appliedItems.count,
                  // The index can be ahead of the pictures on screen.
                  zip(appliedItems, ids).allSatisfy({ $0.serverId < 0 || $0.serverId == $1 }) else { return }
            listIds = (asked, ids)
            selection.identifyRest()
        }
    }

    private func loseSelection() {
        guard !selection.isEmpty else { return }
        selection.clear()
        syncSelectionHighlight()
        onSelectionLost?()
    }

    /// Runs a single `GridKeyAction`, the one dispatch path shared by the
    /// keyboard (`handleKey`), the right-click context menu, and the app's
    /// Edit-menu Select All / Delete (via the responder-chain handlers on
    /// `KeyHandlingCollectionView`). Returns `true` when the action was
    /// consumed. Keeping every surface on this one method is what guarantees a
    /// menu click and a keypress do exactly the same thing.
    @discardableResult
    func perform(_ action: GridKeyAction) -> Bool {
        // Bounded by the collection view's own applied item count, not
        // `dataSource.totalCount` directly: the two can disagree (e.g.
        // before `applySnapshot()` has ever run, or between the data
        // source's count updating and the next snapshot apply picking it
        // up), and `scrollToItems`/`selectionIndexPaths` below crash with
        // an AppKit-level assertion if asked for an index path the
        // collection view has not actually laid out yet.
        let count = snapshotItemCount()

        switch action {
        case .selectAll:
            if dataSource.canReloadInPlace {
                selection.selectAll(count: count)
                syncSelectionHighlight()
                identifySelection()
            } else {
                selectAllTask?.cancel()
                selectAllTask = Task { await selectAllToTheEnd() }
            }
            return true

        case .clearSelectionOrClose:
            selectAllTask?.cancel()
            selection.clear()
            syncSelectionHighlight()
            onClearSelection?()
            return true

        case .delete:
            onDeleteRequested?(selection.count)
            return true

        case .undoDelete:
            onUndoDelete?()
            return true

        case .scrollToTop:
            scroll(toFraction: 0)
            return true

        case .scrollToBottom:
            scroll(toFraction: 1)
            return true

        case .toggleQuickLook:
            guard let index = currentIndex() else { return true }
            onToggleQuickLook?(index)
            return true

        case .openDetail:
            guard let index = currentIndex() else { return true }
            onOpenDetail?(index)
            return true

        case .previous, .next, .up, .down, .extendPrevious, .extendNext, .extendUp, .extendDown:
            guard count > 0 else { return false }
            let isExtend: Bool
            switch action {
            case .extendPrevious, .extendNext, .extendUp, .extendDown: isExtend = true
            default: isExtend = false
            }
            let target: Int
            // A plain arrow always steps from the anchor (there is at most
            // one selected item on that path). A Shift+arrow must instead
            // step from the current range's far edge, the end away from the
            // anchor, e.g. after Shift+Right takes {4,5} the very next
            // Shift+Right has to step from 5, not from the anchor 4 again,
            // or every extend press would just toggle between the anchor and
            // one neighbor instead of growing the range. `farEdge()` returns
            // the anchor itself for a single-item (non-extended) selection,
            // so the very first Shift+arrow press still steps one away from
            // the anchor, matching shift-click's own first-press behavior.
            let origin = isExtend ? farEdge() : currentIndex()
            if let current = origin {
                let perRow = GridNavigation.itemsPerRow(
                    availableWidth: collectionView.bounds.width,
                    itemSize: itemSize,
                    gap: Self.interItemGap)
                guard let moved = GridNavigation.target(for: action, from: current, itemsPerRow: perRow, count: count) else {
                    return true
                }
                target = moved
            } else {
                // No selection yet: any arrow key starts navigation at the
                // first item, matching Finder/Photos (pressing an arrow key
                // with nothing selected selects item 0 regardless of
                // direction, rather than doing nothing or requiring Right
                // specifically). A Shift+arrow with nothing selected has no
                // anchor to extend from either, so it starts fresh the same
                // way a plain arrow does.
                target = 0
            }
            // Shift+arrow extends the existing range from the anchor
            // (`shiftClick`, the exact same range logic shift-click already
            // uses), a plain arrow replaces the selection with just the
            // target (`click`, which also moves the anchor). This mirrors
            // Finder/Photos: Shift+arrow keeps growing/shrinking one range
            // from a fixed anchor; a plain arrow starts a fresh single
            // selection and a fresh anchor at wherever it lands.
            if isExtend {
                selection.shiftClick(target)
                identifySelection()
            } else {
                selection.click(target)
            }
            syncSelectionHighlight()
            if target < snapshotItemCount() {
                collectionView.scrollToItems(at: [indexPath(forAbsolute: target)], scrollPosition: .nearestHorizontalEdge)
            }
            // Arrow keys (plain or Shift-extended) MOVE/EXTEND the selection
            // only; they never open the detail viewer (Apple Photos: arrows
            // walk the grid, Return/double-click open). Report the change
            // through the selection-changed path, NOT onOpenDetail.
            onSelectionChanged?(target)
            return true
        }
    }

    /// The index arrow-key navigation should move from: the selection
    /// anchor if there is one, else the first selected index, else `nil`
    /// (no selection to navigate from yet, in which case `handleKey`
    /// starts fresh at index 0).
    /// Clears the current selection and its on-screen highlight, and forgets
    /// where a Shift click starts. Called when the grid gets another list or
    /// loads again, so that no place of the old list is used in the new one.
    func clearSelection() {
        selection.reset()
        syncSelectionHighlight()
    }

    /// The id of the photo on screen at a place, or nil for a row that is not
    /// loaded yet (its placeholder id is negative).
    private func shownId(at index: Int) -> Int64? {
        guard appliedItems.indices.contains(index), appliedItems[index].serverId >= 0 else { return nil }
        return appliedItems[index].serverId
    }

    private func knownId(at index: Int) -> Int64? {
        if let id = shownId(at: index) { return id }
        if dataSource.generation == appliedGeneration, let asset = dataSource.residentItem(at: index) { return asset.id }
        guard let listIds, listIds.generation == appliedGeneration, listIds.ids.indices.contains(index) else { return nil }
        return listIds.ids[index]
    }

    /// The photos behind the whole selection, in grid order, for an action on
    /// them. Loads the ones that are not loaded yet (Select All reaches far
    /// past what was scrolled to). `nil` when they cannot all be loaded or are
    /// not what the user saw: then the action must do nothing.
    func resolveSelection() async -> [Asset]? {
        let photos = await dataSource.resolve(
            selection.sortedIndices, generation: appliedGeneration, shown: selection.shown)
        // All rows are here now, so the reload after the action can follow them.
        if photos != nil { selection.identifyRest() }
        return photos
    }

    /// Double-click opens the detail viewer on the clicked cell. Maps the
    /// click location to an index path; a click in empty space (no item)
    /// does nothing. Bounds-checked against the applied snapshot for the
    /// same reason `currentIndex()` is (a stale index must never open a
    /// blank frame).
    @objc private func handleDoubleClick(_ gesture: NSClickGestureRecognizer) {
        let point = gesture.location(in: collectionView)
        guard let indexPath = collectionView.indexPathForItem(at: point) else { return }
        let index = absoluteIndex(for: indexPath)
        guard index < snapshotItemCount() else { return }
        selection.click(index)
        syncSelectionHighlight()
        onOpenDetail?(index)
    }

    private func currentIndex() -> Int? {
        // Clamp against the applied snapshot (not dataSource.totalCount) so a
        // selection carried over from a larger space cannot open the detail
        // viewer on a stale, out-of-range row. All keyboard paths (arrow nav,
        // QuickLook, open detail) funnel through here. See GridNavigation.
        let candidate = selection.anchor ?? selection.sortedIndices.first
        return GridNavigation.clampedCurrent(candidate, count: snapshotItemCount())
    }

    /// The end of the current selection range farthest from the anchor, the
    /// index a Shift+arrow press should step from next so consecutive
    /// presses keep growing the range instead of bouncing between the
    /// anchor and its immediate neighbor.
    ///
    /// With no selection at all, behaves exactly like `currentIndex()`
    /// (falls through to `selection.anchor`, then `nil`), so a bare
    /// Shift+arrow with nothing selected still starts fresh at item 0 via
    /// `handleKey`'s own no-selection branch. With a single-item selection
    /// (no extended range yet), the far edge and the anchor are the same
    /// index, so the very first Shift+arrow press correctly steps one away
    /// from the anchor, matching a fresh shift-click's own behavior.
    private func farEdge() -> Int? {
        guard let anchor = selection.anchor else { return currentIndex() }
        let sorted = selection.sortedIndices
        guard let first = sorted.first, let last = sorted.last else { return anchor }
        // The far edge is whichever bound of the sorted range is NOT the
        // anchor's own side: if the anchor sits at or before the range's
        // start, the range extends rightward and the far edge is the max;
        // otherwise the range extends leftward and the far edge is the min.
        let candidate = anchor <= first ? last : first
        return GridNavigation.clampedCurrent(candidate, count: snapshotItemCount())
    }

    /// The flow layout's current square item size, read back for the
    /// itemsPerRow calculation so keyboard row navigation always matches
    /// whatever zoom level is actually on screen.
    private var itemSize: CGFloat {
        (collectionView.collectionViewLayout as? NSCollectionViewFlowLayout)?.itemSize.width ?? GridZoomModel.defaultItemSize
    }

    /// Applies a new square item size to the flow layout, invalidating it so
    /// the grid re-lays-out immediately (Photos-style: dragging the zoom
    /// slider resizes thumbnails live, no reload needed since identity and
    /// image content are unaffected by size).
    func applyZoom(itemSize: CGFloat) {
        zoom.set(itemSize)
        guard let layout = collectionView.collectionViewLayout as? NSCollectionViewFlowLayout else { return }
        let clamped = GridZoomModel.clamp(itemSize)
        guard layout.itemSize.width != clamped else { return }
        layout.itemSize = NSSize(width: clamped, height: clamped)
        layout.invalidateLayout()
    }

    /// A running pinch: the tile size it began with, and the photo under the
    /// fingers with its height in the window, where it stays.
    private var pinch: (size: CGFloat, photo: Int?, y: CGFloat)?
    /// Each new size lays out the whole library again, so tiny steps are left out.
    private static let pinchStep: CGFloat = 2

    @objc func handlePinch(_ gesture: NSMagnificationGestureRecognizer) {
        switch gesture.state {
        case .began:
            let point = gesture.location(in: collectionView)
            let photo = collectionView.indexPathForItem(at: point).map(absoluteIndex(for:)) ?? topmostVisibleAbsoluteIndex()
            pinch = (zoom.itemSize, photo, photo.flatMap(middle(ofPhoto:)).map { $0 - collectionView.visibleRect.minY } ?? 0)
        case .changed, .ended:
            guard let pinch else { return }
            let size = GridZoomModel.clamp(pinch.size * (1 + gesture.magnification))
            if abs(size - zoom.itemSize) >= Self.pinchStep || gesture.state == .ended {
                applyZoom(itemSize: size)
                // The height of the list must be the new one before it scrolls.
                collectionView.layoutSubtreeIfNeeded()
                if let photo = pinch.photo, let middle = middle(ofPhoto: photo) { scroll(toOffset: middle - pinch.y) }
            }
            if gesture.state == .ended { self.pinch = nil }
        default:
            pinch = nil
        }
    }

    private func middle(ofPhoto index: Int) -> CGFloat? {
        guard index < appliedItems.count else { return nil }
        return collectionView.collectionViewLayout?.layoutAttributesForItem(at: indexPath(forAbsolute: index))?.frame.midY
    }

    /// The scroll offsets of the top and of the bottom of the list.
    private func scrollRange(in scroll: NSScrollView) -> (top: CGFloat, bottom: CGFloat) {
        let insets = scroll.contentInsets
        let bottom = collectionView.frame.height + insets.bottom - scroll.contentView.bounds.height
        return (-insets.top, max(bottom, -insets.top))
    }

    /// 0 is the top of the list, 1 is the bottom.
    private func scroll(toFraction fraction: CGFloat) {
        guard let scroll = scrollView else { return }
        let (top, bottom) = scrollRange(in: scroll)
        self.scroll(toOffset: top + fraction * (bottom - top))
    }

    private func scroll(toOffset y: CGFloat) {
        guard let scroll = scrollView else { return }
        let (top, bottom) = scrollRange(in: scroll)
        scroll.contentView.scroll(to: NSPoint(x: 0, y: min(max(y, top), bottom)))
        scroll.reflectScrolledClipView(scroll.contentView)
    }

    /// Recovers the grid's scroll geometry after the shared controller's view
    /// has been re-parented (unmounted then re-mounted) by a route switch.
    /// Coming back to the grid from the Map route (whose `MKMapView` teardown
    /// runs a layout pass that can leave this collection view's enclosing
    /// scroll view sized to the viewport rather than its content) otherwise
    /// leaves the grid unscrollable: `applySnapshot` sets the items but never
    /// re-derives the flow layout's content size. Invalidating the layout
    /// forces that recompute so the document view grows to fit all rows, and
    /// resetting the clip view to the top puts a freshly re-shown grid at its
    /// start rather than a stale offset. Cheap and idempotent; a no-op before
    /// the view is loaded.
    func relayoutAfterRemount() {
        guard isViewLoaded else { return }
        collectionView.collectionViewLayout?.invalidateLayout()
        if let clip = scrollView?.contentView {
            clip.scroll(to: NSPoint(x: 0, y: 0))
            scrollView?.reflectScrolledClipView(clip)
        }
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        diffable = NSCollectionViewDiffableDataSource<GridSectionID, AssetItemID>(
            collectionView: collectionView
        ) { [weak self] collectionView, indexPath, itemID in
            let item = collectionView.makeItem(withIdentifier: PhotoCellView.reuseIdentifier, for: indexPath)
            guard let cell = item as? PhotoCellView, let self else { return item }
            // Map the (section, item) coordinate to the flat absolute index
            // before reading the data source. `item(at:)` here (unlike the
            // snapshot builder's `residentItem(at:)`) intentionally schedules
            // the covering page's load: the item provider only runs for cells
            // the collection view actually realizes, so this is exactly the
            // lazy "this cell is coming into view, load its page" signal.
            let absolute = self.absoluteIndex(for: indexPath)
            if let asset = self.dataSource.item(at: absolute) {
                cell.configure(asset: asset, space: itemID.space, cache: self.cache)
            }
            return cell
        }
        // Section headers: the date title for a `.day` section, nothing for
        // the flat fallback (whose header height is zero, so this is never
        // asked for it). Kept on the same diffable data source so header and
        // cell lifetimes stay in sync across snapshot applies.
        diffable?.supplementaryViewProvider = { [weak self] collectionView, kind, indexPath in
            let header = collectionView.makeSupplementaryView(
                ofKind: kind, withIdentifier: DateSectionHeaderView.reuseIdentifier, for: indexPath)
                as? DateSectionHeaderView
            header?.configure(title: self?.headerTitle(forSection: indexPath.section) ?? "")
            return header
        }
        // A caller may have asked for a snapshot before this view ever
        // loaded (see `pendingSnapshotNeeded`). `diffable` now exists, so
        // catch up immediately on whatever the data source currently holds
        // rather than leaving the grid empty until the next prefetch or
        // space-toggle triggers another `applySnapshot()` call.
        if pendingSnapshotNeeded {
            pendingSnapshotNeeded = false
            Task { await applySnapshot() }
        }
    }

    /// Rebuilds the snapshot with one item identifier per row the current
    /// source is expected to have. For the space-backed library grid the rows
    /// are split into one section per histogram day (`dataSource.dateSections`,
    /// see the sectioning logic below); every other grid stays a single flat
    /// section.
    ///
    /// This intentionally still renders whatever rows exist while
    /// `dataSource.isReady` is false: the initial crawl can take a long time
    /// on a large library, and blocking the grid entirely until it finishes
    /// would make the app unusable during that window. What must NEVER
    /// happen is presenting that partial state as if it were the finished
    /// library. `snapshotIsComplete` (set below from the same `isReady` read)
    /// is the explicit, count-independent signal callers use to show the
    /// "Importing N of M" banner: `snapshotItemCount()` alone climbing
    /// toward some number is not evidence of completeness, only
    /// `dataSource.isReady`/`CrawlProgress.complete` is. This method reads
    /// `isReady` on every call specifically so a stale read from an earlier
    /// snapshot can never linger after the barrier flips.
    ///
    /// Item identity for a not-yet-loaded index is still well-defined:
    /// `AssetItemID` only needs `space` and a stable per-row `serverId`, and
    /// since the real server id is not known until the row loads, a
    /// negative placeholder id derived from the index is used instead. This
    /// keeps the item count (and therefore scrollbar geometry) correct as
    /// soon as `totalCount` is known, without waiting for every page to
    /// load first. When a row's real asset loads, its identifier changes
    /// from the negative placeholder to the real `(space, serverId)` pair;
    /// the diffable data source treats that as a normal identity change
    /// (remove the placeholder item, insert the real one at the same
    /// position) and calls the item provider for it, which is exactly the
    /// "this row now has data, ask the cell to configure" signal this
    /// method needs, with no separate reconfigure step. Until a row loads,
    /// its cell renders an empty placeholder background (`PhotoCellView`
    /// shows nothing when `dataSource.item(at:)` returns `nil`).
    ///
    /// `animatingDifferences: false` is deliberate: an animated diff over a
    /// 100k-item collection is expensive and pointless here, the resident
    /// set only ever grows or the space changes wholesale, neither of which
    /// benefits from a cross-fade.
    ///
    /// Guarded against redundant re-apply: `NSCollectionViewPrefetching`
    /// fires `prefetchItemsAt` repeatedly even while the grid is completely
    /// idle (no scrolling), and every one of those ticks used to call this
    /// method unconditionally. Re-applying an identical snapshot makes the
    /// diffable data source re-run its item provider for the visible cells,
    /// which reconfigures them for no reason, so the fix computes the
    /// proposed sections and their item-id lists first and skips
    /// `diffable.apply(...)` entirely when they exactly match what is already
    /// applied. `snapshotIsComplete` is still
    /// updated on every call regardless of that guard: the crawl barrier
    /// can flip between two calls that happen to propose the same row
    /// identifiers, and callers must see that transition without needing a
    /// row to change too.
    func applySnapshot() async {
        // `diffable` only exists once this controller's view has actually
        // loaded (`viewDidLoad()` builds it). `LibraryView`'s `.task` calls
        // `applySnapshot()` unconditionally right after the crawl finishes,
        // but the grid itself is gated behind `env.crawl.isComplete` in
        // `RootView`/`LibraryView`, so on first login this call can land
        // before SwiftUI has ever put `PhotoGridView` (and therefore this
        // controller's view) into the hierarchy. Rather than force-unwrap
        // and crash, no-op safely and remember that a snapshot is owed;
        // `viewDidLoad()` applies one as soon as `diffable` is ready.
        guard let diffable else {
            pendingSnapshotNeeded = true
            return
        }
        // Captured up front (not derived from the row count below) so the
        // "is this presentation of the grid the complete library" question
        // always has one answer, driven only by the crawl barrier. This is
        // read fresh on every call: a snapshot applied while mid-crawl and
        // then never refreshed after the barrier flips would otherwise keep
        // reporting stale readiness forever.
        snapshotIsComplete = dataSource.isReady
        appliedGeneration = dataSource.generation
        appliedRevision = dataSource.revision

        // Compute the proposed section identifiers and, per section, its item
        // identity list. For the space-backed library grid the section
        // structure comes from the histogram (`dataSource.dateSections`): one
        // `.day` section per bucket, whose absolute-index range is filled with
        // resident asset ids or index-derived placeholders. Every other grid,
        // and a space whose histogram has not loaded yet, stays a single
        // `.flat` section, exactly the original unsectioned layout.
        //
        // Identity is read through `identifier(forAbsolute:)`, which uses the
        // non-scheduling `residentItem(at:)`: building the whole structure for
        // a 100k library allocates one id per row but triggers no page loads,
        // so sections stay lazy. Rows load on demand through the item provider
        // and `prefetchItemsAt` as they scroll into view.
        var proposedSections: [GridSectionID] = []
        var proposedItems: [[AssetItemID]] = []
        // While a sync writes, a page read later can repeat a photo of an
        // earlier one. A snapshot must not hold an identifier twice.
        var used: Set<AssetItemID> = []
        func uniqueIdentifier(forAbsolute index: Int) -> AssetItemID {
            let id = identifier(forAbsolute: index)
            guard id.serverId >= 0, !used.insert(id).inserted else { return id }
            return placeholder(forAbsolute: index)
        }
        if let sections = dataSource.dateSections, sections.totalCount > 0 {
            proposedSections.reserveCapacity(sections.sections.count)
            proposedItems.reserveCapacity(sections.sections.count)
            for section in sections.sections {
                proposedSections.append(.day(section.dayStart))
                var ids: [AssetItemID] = []
                ids.reserveCapacity(section.count)
                for offset in 0..<section.count {
                    ids.append(uniqueIdentifier(forAbsolute: section.base + offset))
                }
                proposedItems.append(ids)
            }
        } else {
            proposedSections.append(.flat)
            var ids: [AssetItemID] = []
            ids.reserveCapacity(dataSource.totalCount)
            for index in 0..<dataSource.totalCount {
                ids.append(uniqueIdentifier(forAbsolute: index))
            }
            proposedItems.append(ids)
        }

        appliedSections = proposedSections.first == .flat ? nil : dataSource.dateSections
        appliedItems = proposedItems.flatMap { $0 }

        // No-op guard (the original flicker fix, now section-aware): skip the
        // apply entirely when the section identifiers AND every section's item
        // list are byte-for-byte what is already applied. `NSCollectionView`
        // fires `prefetchItemsAt` even while fully idle, and re-applying an
        // identical snapshot would needlessly reconfigure the visible cells.
        // `itemIdentifiers(inSection:)` traps on an absent section, so it is
        // only ever queried after confirming the section lists match.
        let existing = diffable.snapshot()
        if existing.sectionIdentifiers == proposedSections {
            var changed = false
            for (i, sectionID) in proposedSections.enumerated()
            where existing.itemIdentifiers(inSection: sectionID) != proposedItems[i] {
                changed = true
                break
            }
            if !changed { return }
        }

        // `animatingDifferences: false` is deliberate: an animated diff over a
        // 100k-item collection is expensive and pointless here.
        var snapshot = NSDiffableDataSourceSnapshot<GridSectionID, AssetItemID>()
        snapshot.appendSections(proposedSections)
        for (i, sectionID) in proposedSections.enumerated() {
            snapshot.appendItems(proposedItems[i], toSection: sectionID)
        }
        diffable.apply(snapshot, animatingDifferences: false)
        // A row that loads gets another identifier, and AppKit then drops its
        // cell from the selection.
        syncSelectionHighlight()
    }

    /// Shows the library again after a sync. The selection stays on its
    /// photos, and `moved` lets an open viewer stay on its own. When it is not
    /// certain which photos those are, it is cleared and `onSelectionLost` says
    /// so. When the new state cannot be read, the list stays as it is and the
    /// answer is false.
    /// A list that changes while it is read is read again, a few times.
    func reloadInPlace(viewing: () -> Int?, moved: (WindowedDataSource.Moves) -> Void) async -> Bool {
        for _ in 0..<3 {
            let asked = dataSource.generation
            if await reloadOnce(viewing: viewing, moved: moved) { return true }
            // Another source took over and loads by itself.
            if asked != dataSource.generation { return true }
        }
        // The caller starts the list over.
        loseSelection()
        return false
    }

    private func reloadOnce(viewing: () -> Int?, moved: (WindowedDataSource.Moves) -> Void) async -> Bool {
        func isLarge() -> Bool { selection.isAllShown && selection.count >= Self.largeSelection }
        var isLost = false
        let isNew = await dataSource.reload(keeping: {
            var photos = isLarge() || !selection.isAllShown ? [] : selection.sortedIndices
            if let open = viewing() { photos.append(open) }
            let visible = isViewLoaded ? collectionView.indexPathsForVisibleItems().map(absoluteIndex(for:)) : []
            return (photos, visible)
        }, ids: {
            isLarge() || !selection.isAllShown ? [] : Set(selection.shown.values)
        }, everywhere: isLarge, moved: { moves in
            // Following only the known photos would turn "all" into a few.
            if selection.isAllShown { selection.follow(moves.place(ofPhoto:)) } else { isLost = true }
            moved(moves)
        })
        guard isNew else { return false }
        if isLost { loseSelection() }
        await applySnapshot()
        refreshVisibleCells()
        if diffable != nil { syncSelectionHighlight() }
        return true
    }

    /// Configures the visible cells again from the rows that are loaded now.
    /// A photo that changed on the NAS keeps its id, so the snapshot stays
    /// equal and `applySnapshot()` leaves its cell alone, with the old
    /// thumbnail. A cell whose photo did not change keeps its picture:
    /// `PhotoCellView.configure` returns early for an equal `cache_key`.
    func refreshVisibleCells() {
        guard diffable != nil else { return }
        for indexPath in collectionView.indexPathsForVisibleItems() {
            guard let cell = collectionView.item(at: indexPath) as? PhotoCellView,
                  let asset = dataSource.residentItem(at: absoluteIndex(for: indexPath)) else { continue }
            cell.configure(asset: asset, space: dataSource.space, cache: cache)
        }
    }

    /// Pure comparison extracted for testing: whether the row identity list
    /// `applySnapshot()` just computed actually differs from what is
    /// currently applied. Order matters (it is the grid's row order), so
    /// this is a plain element-wise comparison, not a set comparison; two
    /// snapshots with the same identifiers in a different order are, for
    /// this grid, actually different content and must still apply.
    static func identifiersChanged(current: [AssetItemID], proposed: [AssetItemID]) -> Bool {
        current != proposed
    }

    /// Whether the most recently applied snapshot reflects a fully-crawled
    /// library, per `dataSource.isReady` at the time `applySnapshot()` last
    /// ran. `snapshotItemCount()` climbing to match `dataSource.totalCount`
    /// is NOT sufficient evidence of this: a mid-crawl `totalCount` grows
    /// too, so `snapshotItemCount() == totalCount` can be true while this is
    /// still false. Callers deciding whether to present the grid as "the
    /// full library" must check this, not the item count.
    private(set) var snapshotIsComplete: Bool = false

    func snapshotItemCount() -> Int {
        diffable?.snapshot().numberOfItems ?? 0
    }

    /// `NSCollectionViewPrefetching`: loads the pages of the cells that come
    /// into view soon. AppKit calls this repeatedly even while the grid is
    /// idle, so a loaded page is not read again, and the snapshot is only
    /// rebuilt when a row or the total changed since the last one (a live
    /// source also changes its total for an empty page).
    func collectionView(_ collectionView: NSCollectionView, prefetchItemsAt indexPaths: [IndexPath]) {
        let indices = indexPaths.map { absoluteIndex(for: $0) }
        Task {
            await dataSource.ensureLoaded(indices)
            guard dataSource.revision != appliedRevision else { return }
            await applySnapshot()
        }
    }

    /// `NSCollectionViewDelegate`: a drag starts only when every dragged photo
    /// is loaded. A row that is not loaded has nothing to download from yet, and
    /// AppKit would leave it out without a word: after Select All the folder
    /// would look like a complete copy.
    func collectionView(_ collectionView: NSCollectionView, canDragItemsAt indexPaths: Set<IndexPath>) -> Bool {
        guard !indexPaths.isEmpty else { return false }
        if indexPaths.allSatisfy({ dataSource.residentItem(at: absoluteIndex(for: $0)) != nil }) { return true }
        onDragRefused?()
        return false
    }

    /// `NSCollectionViewDelegate`: the drag-to-Finder export itself. Builds
    /// one `NSFilePromiseProvider` per dragged cell, backed by a
    /// `PhotoExportPromiseDelegate` that hands over the asset's ORIGINAL file,
    /// never a thumbnail. Read-only on the NAS.
    func collectionView(_ collectionView: NSCollectionView, pasteboardWriterForItemAt indexPath: IndexPath) -> NSPasteboardWriting? {
        guard let asset = dataSource.item(at: absoluteIndex(for: indexPath)) else { return nil }
        return PhotoExportPromiseDelegate.provider(
            for: asset, space: dataSource.space, client: client, originalCache: originalCache)
    }

    /// `NSCollectionViewDelegate`: mirrors AppKit's own hit-testing/modifier
    /// handling into `selection` (see the property's doc comment for why),
    /// Mirrors AppKit's mouse selection into `selection` by inspecting the
    /// active modifier flags: shift extends a range, cmd toggles, a plain
    /// click replaces. A single click only SELECTS (Apple Photos does not
    /// open the viewer on a single click); opening is double-click, handled
    /// separately by `handleDoubleClick`. All three gestures report through
    /// `onSelectionChanged`, none of them opens detail.
    func collectionView(_ collectionView: NSCollectionView, didSelectItemsAt indexPaths: Set<IndexPath>) {
        guard let indexPath = indexPaths.first else { return }
        let index = absoluteIndex(for: indexPath)
        let flags = NSApp.currentEvent?.modifierFlags ?? []
        if flags.contains(.shift) {
            selection.shiftClick(index)
            identifySelection()
        } else if flags.contains(.command) {
            // AppKit reports a cell it showed as not selected.
            selection.add(index)
        } else {
            selection.click(index)
        }
        onSelectionChanged?(currentIndex())
    }

    /// `NSCollectionViewDelegate`: mirrors deselection into `selection`
    /// (a cmd-click on an already-selected cell deselects it through this
    /// path; every index AppKit reports here was selected, so removing it
    /// from `selection` is always a toggle-out) and clears the detail view
    /// once nothing at all remains selected (e.g. the user dismisses the
    /// sheet, which deselects the underlying cell).
    func collectionView(_ collectionView: NSCollectionView, didDeselectItemsAt indexPaths: Set<IndexPath>) {
        selection.deselect(indexPaths.map(absoluteIndex(for:)))
        if collectionView.selectionIndexPaths.isEmpty {
            onSelectionChanged?(nil)
        }
    }

    /// Applies `selection.selected` to the real `NSCollectionView`
    /// selection. Needed whenever `selection` changes from something other
    /// than AppKit's own mouse handling (Cmd-A, keyboard range moves): those
    /// paths mutate `selection` directly and must push the result back into
    /// AppKit so the accent-ring highlight matches.
    ///
    /// Filtered to indices actually within the applied snapshot's row
    /// count: `selection` is driven by `dataSource.totalCount`, which can
    /// be ahead of what the collection view has actually laid out (e.g.
    /// before the first `applySnapshot()`), and handing AppKit an index
    /// path it has no item for is an assertion crash, not a graceful no-op.
    func syncSelectionHighlight() {
        let itemCount = snapshotItemCount()
        let indexPaths = Set(selection.selected.filter { $0 < itemCount }.map { indexPath(forAbsolute: $0) })
        collectionView.selectionIndexPaths = indexPaths
    }

    /// `NSCollectionViewDelegateFlowLayout`: only the date-sectioned library
    /// grid shows day headers. A `.zero` header for the flat fallback
    /// (discovery/search, or a space before its histogram loads) keeps those
    /// grids pixel-identical to the pre-sectioning layout, and lets the same
    /// pinned-header layout be inert there.
    func collectionView(
        _ collectionView: NSCollectionView,
        layout collectionViewLayout: NSCollectionViewLayout,
        referenceSizeForHeaderInSection section: Int
    ) -> NSSize {
        guard appliedSections != nil else { return .zero }
        return NSSize(width: collectionView.bounds.width, height: Self.headerHeight)
    }

    // MARK: - Context menu

    /// One right-click context-menu entry, as a pure value so the label and
    /// enabled decision are unit-testable without a live event or on-screen
    /// collection view (`contextMenuItems(selectionCount:)` below).
    struct GridContextMenuItem: Equatable {
        let title: String
        let isEnabled: Bool
    }

    /// The context-menu entries for a given selection count, in order: Open
    /// (only for a single selection, since opening the viewer is a single-
    /// photo action), Delete (any non-empty selection, pluralized), and Undo
    /// Delete (always offered; a safe no-op when there is nothing to undo).
    static func contextMenuItems(selectionCount: Int) -> [GridContextMenuItem] {
        [
            GridContextMenuItem(title: "Open", isEnabled: selectionCount == 1),
            GridContextMenuItem(
                title: selectionCount <= 1 ? "Delete" : "Delete \(selectionCount) Photos",
                isEnabled: selectionCount > 0),
            GridContextMenuItem(title: "Undo Delete", isEnabled: true),
        ]
    }

    /// Builds the grid's right-click menu, routing every item through
    /// `perform(_:)` so a menu click and the matching keypress are one code
    /// path. Right-clicking a cell outside the current selection selects it
    /// first (matching Finder/Photos), so the action targets what was clicked.
    private func contextMenu(for event: NSEvent) -> NSMenu? {
        let point = collectionView.convert(event.locationInWindow, from: nil)
        if let indexPath = collectionView.indexPathForItem(at: point) {
            let index = absoluteIndex(for: indexPath)
            if index < snapshotItemCount(), !selection.isSelected(index) {
                selection.click(index)
                syncSelectionHighlight()
                onSelectionChanged?(currentIndex())
            }
        }
        return makeContextMenu()
    }

    func makeContextMenu() -> NSMenu {
        let specs = Self.contextMenuItems(selectionCount: selection.count)
        let selectors: [Selector] = [
            #selector(contextOpen(_:)), #selector(contextDelete(_:)), #selector(contextUndoDelete(_:))]
        let menu = NSMenu()
        menu.autoenablesItems = false
        for (i, spec) in specs.enumerated() {
            // A separator sets the everyday Open apart from the destructive
            // Delete / recoverable Undo pair below it.
            if i == 1 {
                if let more = photoMenuItems?(), !more.isEmpty {
                    menu.addItem(.separator())
                    more.forEach(menu.addItem)
                }
                menu.addItem(.separator())
            }
            let item = NSMenuItem(title: spec.title, action: selectors[i], keyEquivalent: i == 0 ? "\r" : "")
            item.target = self
            item.isEnabled = spec.isEnabled
            menu.addItem(item)
        }
        return menu
    }

    @objc private func contextOpen(_ sender: Any?) { perform(.openDetail) }
    @objc private func contextDelete(_ sender: Any?) { perform(.delete) }
    @objc private func contextUndoDelete(_ sender: Any?) { perform(.undoDelete) }

    // MARK: - Date scrubber (Part F)

    /// Every scroll change (user drag, wheel, or a programmatic
    /// `scrollToItems` from keyboard nav) ticks through here. Only the
    /// date-sectioned library grid has dates to show; on the flat
    /// discovery/search grids the indicator never appears.
    @objc private func scrollDidChange() {
        guard dataSource.dateSections != nil else { return }
        if updateScrubber() {
            showScrubberThenScheduleFade()
        }
    }

    /// Names the topmost visible cell's day on the scrubber and positions the
    /// indicator to track the scroll position. Returns `false` (and shows
    /// nothing) when there is no visible cell or no section geometry yet.
    @discardableResult
    private func updateScrubber() -> Bool {
        guard let sections = dataSource.dateSections,
              let scroll = scrollView,
              let top = topmostVisibleAbsoluteIndex(),
              let dayStart = sections.dayStart(forAbsolute: top) else { return false }
        scrubber.setText(DateSectionFormatter.scrubberLabel(dayStart: dayStart))
        positionScrubber(in: scroll)
        return true
    }

    /// The lowest ABSOLUTE index in the viewport, i.e. its top-left in the
    /// grid's newest-first order, or `nil` when nothing is laid out yet. Asks
    /// the layout, as the cells come only after a jump.
    private func topmostVisibleAbsoluteIndex() -> Int? {
        guard let clip = scrollView?.contentView else { return nil }
        return collectionView.collectionViewLayout?.layoutAttributesForElements(in: clip.bounds)
            .filter { $0.representedElementCategory == .item && $0.frame.maxY > clip.bounds.minY }
            .compactMap { $0.indexPath.map(absoluteIndex(for:)) }.min()
    }

    /// Where the top edge of the scrubber can be. The view that AppKit puts
    /// floating subviews in is flipped, so 0 is the top of the grid.
    private func scrubberTrack(in scroll: NSScrollView) -> (first: CGFloat, length: CGFloat) {
        (Self.scrubberMargin, max(scroll.bounds.height - scrubber.fittingSize.height - 2 * Self.scrubberMargin, 0))
    }

    private func dragScrubber(to y: CGFloat) {
        guard let scroll = scrollView else { return }
        let (first, length) = scrubberTrack(in: scroll)
        guard length > 0 else { return }
        self.scroll(toFraction: (y - first) / length)
    }

    /// Places the scrubber at the trailing edge, vertically proportional to
    /// the scroll position so it tracks the scroller thumb.
    private func positionScrubber(in scroll: NSScrollView) {
        let size = scrubber.fittingSize
        let (top, bottom) = scrollRange(in: scroll)
        let fraction = min(max((scroll.contentView.bounds.origin.y - top) / max(bottom - top, 1), 0), 1)
        let (first, length) = scrubberTrack(in: scroll)
        let y = first + fraction * length
        let x = scroll.bounds.width - size.width - Self.scrubberMargin - 4
        scrubber.frame = NSRect(x: x, y: y, width: size.width, height: size.height)
    }

    /// Shows the scrubber immediately (no fade-in, so it keeps up with a fast
    /// scroll) and schedules a fade-out after a short idle, cancelling any
    /// previously scheduled fade so it stays up while scrolling continues.
    private func showScrubberThenScheduleFade() {
        scrubberHideWorkItem?.cancel()
        scrubber.alphaValue = 1
        let work = DispatchWorkItem { [weak self] in
            guard let self, !self.scrubber.isDragging else { return }
            // It must not go away under a mouse that is about to drag it.
            if self.scrubber.isUnderMouse { return self.showScrubberThenScheduleFade() }
            self.scrubber.animator().alphaValue = 0
        }
        scrubberHideWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.scrubberIdleFade, execute: work)
    }

    override func viewDidLayout() {
        super.viewDidLayout()
        // Keep the indicator pinned to the trailing edge across window resizes
        // while it is on screen (it is fixed during layout, not scrolled).
        if scrubber.alphaValue > 0, let scroll = scrollView {
            positionScrubber(in: scroll)
        }
    }
}
