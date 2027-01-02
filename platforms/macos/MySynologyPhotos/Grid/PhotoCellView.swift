import AppKit
import PhotosCore

/// A single reusable grid cell.
///
/// The thumbnail load is asynchronous and the cell can be recycled by
/// `NSCollectionView` before that load finishes (fast scroll is the normal
/// case, not the edge case). `representedAssetId` is the guard against the
/// classic reuse bug: every `configure` call captures the asset id it was
/// called for, and the completion only paints the image if the cell is
/// still showing that same id when the load finishes. If the cell was
/// reused for a different asset in the meantime, the late image is dropped
/// silently rather than painted over the wrong photo.
final class PhotoCellView: NSCollectionViewItem {
    static let reuseIdentifier = NSUserInterfaceItemIdentifier("PhotoCellView")

    private let thumbView = NSImageView()
    /// Accent-colored ring and, in the corner, a white check mark on an accent
    /// circle, as in Recently Deleted. The check mark is also there for those
    /// who cannot tell the ring from the picture by its color.
    private let selectionRing = CALayer()
    private let checkmark = NSImageView()
    /// Shown in the bottom-trailing corner of a video: a play symbol and the
    /// length, on a dark shade so that it is readable on any picture.
    private let videoBadge = NSStackView()
    private let lengthLabel = NSTextField(labelWithString: "")
    private static let ringInset: CGFloat = 3
    private static let cornerRadius: CGFloat = 6

    /// The asset id this cell is currently configured to show, or -1 when
    /// idle (freshly created or just reset by `prepareForReuse`). A pending
    /// thumbnail load is only applied while it still matches this value.
    private(set) var representedAssetId: Int64 = -1

    /// The asset this cell was last configured with, kept so the VoiceOver
    /// label can be rebuilt when the selection state changes.
    private var configuredAsset: Asset?

    private func refreshAccessibilityLabel() {
        guard isViewLoaded else { return }
        if let asset = configuredAsset {
            view.setAccessibilityLabel(GridAccessibility.cellLabel(asset: asset, isSelected: isSelected))
        } else {
            view.setAccessibilityLabel(nil)
        }
    }

    /// The in-flight async load for the current configuration, if any.
    /// Cancelled on reuse and on every re-`configure` so a superseded load
    /// can never win a race against a newer one.
    private var loadTask: Task<Void, Never>?

    /// The exact key (asset, size) whose decoded image is currently painted
    /// into `thumbView`, or `nil` when nothing is painted yet (idle, reused,
    /// or still loading). Compared against the newly requested key on every
    /// `configure` call so a diffable snapshot re-apply that reconfigures a
    /// cell for the asset it is already showing can recognize that and skip
    /// touching the image entirely, rather than clearing then repainting the
    /// same pixels.
    private var displayedKey: ThumbKey?

    /// The image currently painted into the cell, if any. Internal (not
    /// private) purely so tests can observe whether a stale, late-arriving
    /// thumbnail load was actually dropped by the reuse guard rather than
    /// painted; production code never reads this, it only ever writes
    /// `thumbView.image`.
    var displayedImage: NSImage? { thumbView.image }

    /// Whether the play badge is currently showing. Internal (not private)
    /// for the same reason as `displayedImage`: production code never reads
    /// this, only tests asserting `configure` shows/hides it correctly for
    /// video vs non-video assets.
    var isShowingPlayBadge: Bool { !videoBadge.isHidden }
    /// For tests, as above.
    var displayedLength: String { lengthLabel.isHidden ? "" : lengthLabel.stringValue }

    /// For tests, as above.
    var isShowingCheckmark: Bool { !checkmark.isHidden && checkmark.image != nil }

    override func loadView() {
        let container = NSView()
        container.wantsLayer = true
        thumbView.imageScaling = .scaleProportionallyUpOrDown
        thumbView.translatesAutoresizingMaskIntoConstraints = false
        thumbView.wantsLayer = true
        thumbView.layer?.backgroundColor = NSColor.quaternaryLabelColor.cgColor
        thumbView.layer?.cornerRadius = Self.cornerRadius
        thumbView.layer?.masksToBounds = true
        container.addSubview(thumbView)
        NSLayoutConstraint.activate([
            thumbView.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: Self.ringInset),
            thumbView.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -Self.ringInset),
            thumbView.topAnchor.constraint(equalTo: container.topAnchor, constant: Self.ringInset),
            thumbView.bottomAnchor.constraint(equalTo: container.bottomAnchor, constant: -Self.ringInset),
        ])

        selectionRing.borderWidth = 3
        selectionRing.cornerRadius = Self.cornerRadius
        selectionRing.isHidden = true
        container.layer?.addSublayer(selectionRing)

        checkmark.image = NSImage(systemSymbolName: "checkmark.circle.fill", accessibilityDescription: nil)
        checkmark.translatesAutoresizingMaskIntoConstraints = false
        checkmark.isHidden = true
        // The label of the cell says "selected".
        checkmark.setAccessibilityElement(false)
        container.addSubview(checkmark)
        NSLayoutConstraint.activate([
            checkmark.trailingAnchor.constraint(equalTo: thumbView.trailingAnchor, constant: -6),
            checkmark.topAnchor.constraint(equalTo: thumbView.topAnchor, constant: 6),
        ])

        let play = NSImageView()
        play.image = NSImage(systemSymbolName: "play.fill", accessibilityDescription: nil)
        play.contentTintColor = .white
        play.symbolConfiguration = .init(pointSize: 9, weight: .semibold)
        // The label of the cell says both.
        play.setAccessibilityElement(false)
        lengthLabel.font = .monospacedDigitSystemFont(ofSize: 11, weight: .medium)
        lengthLabel.textColor = .white
        lengthLabel.lineBreakMode = .byTruncatingTail
        lengthLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        lengthLabel.setAccessibilityElement(false)
        videoBadge.setViews([play, lengthLabel], in: .leading)
        videoBadge.spacing = 3
        videoBadge.edgeInsets = NSEdgeInsets(top: 2, left: 5, bottom: 2, right: 5)
        videoBadge.wantsLayer = true
        videoBadge.layer?.backgroundColor = NSColor.black.withAlphaComponent(0.55).cgColor
        videoBadge.layer?.cornerRadius = 4
        videoBadge.translatesAutoresizingMaskIntoConstraints = false
        videoBadge.isHidden = true
        videoBadge.setAccessibilityIdentifier("grid.cell.playbadge")
        container.addSubview(videoBadge)
        NSLayoutConstraint.activate([
            videoBadge.trailingAnchor.constraint(equalTo: thumbView.trailingAnchor, constant: -5),
            videoBadge.bottomAnchor.constraint(equalTo: thumbView.bottomAnchor, constant: -5),
            videoBadge.leadingAnchor.constraint(greaterThanOrEqualTo: thumbView.leadingAnchor, constant: 5),
        ])

        self.view = container
    }

    override func viewDidLayout() {
        super.viewDidLayout()
        selectionRing.frame = view.bounds
    }

    /// Draws (or hides) the accent-colored selection ring. Reads
    /// `NSColor.controlAccentColor` fresh on every call rather than caching
    /// it once, since it must track the user's system accent color and the
    /// current light/dark appearance, both of which can change while the
    /// app is running.
    override var isSelected: Bool {
        didSet {
            refreshAccessibilityLabel()
            checkmark.isHidden = !isSelected
            checkmark.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 20, weight: .regular)
                .applying(.init(paletteColors: [.white, .controlAccentColor]))
            selectionRing.isHidden = !isSelected
            selectionRing.borderColor = NSColor.controlAccentColor.cgColor
            selectionRing.frame = view.bounds
        }
    }

    /// Called by `NSCollectionView` right before this item is handed back
    /// out for a different index path. Cancels any pending thumbnail load
    /// and clears both the displayed image and the represented id
    /// immediately, so there is no window where the cell shows a stale
    /// image (or could still accept one from a load started for the
    /// previous asset).
    override func prepareForReuse() {
        super.prepareForReuse()
        loadTask?.cancel()
        loadTask = nil
        thumbView.image = nil
        representedAssetId = -1
        configuredAsset = nil
        view.setAccessibilityLabel(nil)
        displayedKey = nil
        selectionRing.isHidden = true
        videoBadge.isHidden = true
    }

    /// Binds this cell to `asset` and kicks off its thumbnail load.
    ///
    /// A diffable snapshot re-apply reconfigures every visible cell even
    /// when the underlying row has not changed (identity is unchanged, the
    /// item provider still runs). `needsReload` below is the guard against
    /// that: when the cell is already showing exactly this asset at this
    /// size (same `ThumbKey`) and an image is already painted, this call is
    /// a complete no-op, no cancel, no nil, no reload, so a redundant
    /// reconfigure is invisible instead of a blank-then-repaint flash.
    ///
    /// When it genuinely is a new asset, `cache.peekMemory(_:)` is checked
    /// synchronously first. On a hit the decoded image is already sitting
    /// in the in-memory tier, so it is painted directly with no intermediate
    /// `nil`, no flash. Only a genuine miss falls back to clearing the image
    /// and awaiting the async load. Any load still pending from a previous
    /// configuration is cancelled first (covers reconfigure-in-place, not
    /// just reuse via `prepareForReuse`). The new load captures `targetId`
    /// and re-checks `representedAssetId == targetId` after the await
    /// resumes; if the cell moved on (reused for another asset, or
    /// reconfigured again for the same asset with a newer task) the result
    /// is discarded.
    @MainActor
    func configure(asset: Asset, space: Space, cache: ThumbnailCache) {
        configuredAsset = asset
        view.setAccessibilityLabel(GridAccessibility.cellLabel(asset: asset, isSelected: isSelected))
        let key = ThumbKey(assetId: asset.id, size: .sm, cacheKey: asset.cacheKey)
        if !Self.needsReload(currentKey: displayedKey, requestedKey: key, hasImage: thumbView.image != nil) {
            return
        }

        representedAssetId = asset.id
        view.setAccessibilityIdentifier("grid.cell.\(asset.id)")
        videoBadge.isHidden = asset.mediaKind != .video
        let length = GridAccessibility.videoLength(asset)
        lengthLabel.stringValue = length ?? ""
        lengthLabel.isHidden = length == nil
        loadTask?.cancel()

        if let cached = cache.peekMemory(key) {
            thumbView.image = NSImage(cgImage: cached, size: .zero)
            displayedKey = key
            loadTask = nil
            return
        }

        thumbView.image = nil
        displayedKey = nil
        let targetId = asset.id
        loadTask = Task { [weak self] in
            let cg = await cache.image(space: space, asset: asset, size: .sm)
            guard let self, self.representedAssetId == targetId, let cg else { return }
            self.thumbView.image = NSImage(cgImage: cg, size: .zero)
            self.displayedKey = key
        }
    }

    /// Pure decision extracted for testing: whether `configure` needs to do
    /// anything at all, given what the cell is currently showing versus what
    /// was just requested.
    ///
    /// `false` (no-op) only when the requested key exactly matches what is
    /// already displayed AND an image is actually on screen; a matching key
    /// with no image means a previous load is still pending or failed, so
    /// the load must still be (re)attempted.
    static func needsReload(currentKey: ThumbKey?, requestedKey: ThumbKey, hasImage: Bool) -> Bool {
        !(hasImage && currentKey == requestedKey)
    }
}
