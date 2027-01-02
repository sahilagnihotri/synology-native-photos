import SwiftUI
import AppKit
import PhotosCore

/// The Recently Deleted screen: a simple grid of the DSM recycle bin's
/// contents (`RecycleItem`s, keyed by `recyclePath`), each cell showing an
/// async thumbnail, the filename, and the date it was deleted.
///
/// This is deliberately NOT the `PhotoGridController`/`NSCollectionView` grid
/// the library uses: recycle-bin entries are not `Asset`s (no server id, no
/// local index), so they get their own lightweight `LazyVGrid`. Its own
/// action bar carries Restore (reversible) and the gated Delete Permanently,
/// the only permanent-delete surface in the app.
struct RecentlyDeletedView: View {
    @Bindable var model: RecentlyDeletedModel
    let client: PhotosCoreClient
    /// Refreshes the library after a restore so the returned items reappear
    /// in the main grid without the user having to trigger it themselves.
    let onLibraryShouldRefresh: () async -> Void

    private static let spacing: CGFloat = 12
    private let columns = [GridItem(.adaptive(minimum: RecycleItemCell.side), spacing: spacing)]
    /// Where the keyboard is.
    @State private var cursor: String?
    @State private var columnCount = 1
    @FocusState private var isGridFocused: Bool

    var body: some View {
        VStack(spacing: 8) {
            actionBar
            if !model.items.isEmpty {
                // The NAS gives a restored photo a new id, and albums and
                // favorites go by id.
                Text("A restored photo keeps its rating and description, but not its albums and its favorite mark.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            content
        }
        // Every time, so what was deleted meanwhile is there. Not in `.task`:
        // leaving the view must not stop it halfway.
        .onAppear { Task { await model.load() } }
        .emptyRecycleBinConfirm(model)
        .alert(
            "Recently Deleted",
            isPresented: Binding(
                get: { model.errorMessage != nil },
                set: { if !$0 { model.errorMessage = nil } }
            )
        ) {
            Button("OK", role: .cancel) { model.errorMessage = nil }
        } message: {
            Text(model.errorMessage ?? "")
        }
    }

    // MARK: - Action bar

    @ViewBuilder
    private var actionBar: some View {
        HStack(spacing: 12) {
            if model.selectedCount > 0 {
                Text("\(model.selectedCount.formatted()) of \(model.items.count.formatted()) selected")
                    .foregroundStyle(.secondary)
                    .accessibilityIdentifier("recentlydeleted.selectioncount")
                Button {
                    Task { await model.restoreSelected { await onLibraryShouldRefresh() } }
                } label: {
                    Label("Restore", systemImage: "arrow.uturn.backward")
                }
                .disabled(model.isBusy)
                .accessibilityIdentifier("recentlydeleted.restore")
                Button(role: .destructive) { model.requestEmpty() } label: {
                    Label("Delete Permanently", systemImage: "trash.slash")
                }
                .disabled(model.isBusy)
                .accessibilityIdentifier("recentlydeleted.deletepermanently")
            } else if model.isTruncated {
                Text("The newest \(model.items.count.formatted()) items").foregroundStyle(.secondary)
            }
            Spacer()
            if model.isBusy, model.hasLoaded {
                ProgressView().controlSize(.small).accessibilityLabel("Working")
            }
            Button {
                Task { await model.load() }
            } label: {
                Label("Refresh", systemImage: "arrow.clockwise")
            }
            .disabled(model.isBusy)
            .accessibilityIdentifier("recentlydeleted.refresh")
        }
        .padding(.horizontal, 12)
    }

    // MARK: - Content

    @ViewBuilder
    private var content: some View {
        if !model.hasLoaded {
            ProgressView("Loading...")
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .accessibilityIdentifier("recentlydeleted.progressview")
        } else if model.items.isEmpty, let error = model.loadError {
            RecentlyDeletedFailedView(message: error) { await model.load() }
        } else if model.items.isEmpty {
            RecentlyDeletedEmptyView()
        } else {
            if let error = model.loadError {
                HStack {
                    Label("This list may be out of date. \(error)", systemImage: "exclamationmark.triangle")
                    Button("Try Again") { Task { await model.load() } }.disabled(model.isBusy)
                }
                .accessibilityIdentifier("recentlydeleted.stale")
            }
            ScrollViewReader { scroller in
                grid.onMoveCommand { direction in
                    let move: RecentlyDeletedModel.Move
                    switch direction {
                    case .left: move = .left
                    case .right: move = .right
                    case .up: move = .up
                    case .down: move = .down
                    @unknown default: return
                    }
                    cursor = model.neighbor(of: cursor, move, columns: columnCount)
                    if let cursor { scroller.scrollTo(cursor) }
                }
            }
        }
    }

    /// Arrow keys move, Space selects, Command A selects all, Escape none.
    private var grid: some View {
        ScrollView {
            LazyVGrid(columns: columns, spacing: 16) {
                ForEach(model.items, id: \.recyclePath) { item in
                    RecycleItemCell(
                        item: item,
                        isSelected: model.isSelected(item.recyclePath),
                        hasCursor: isGridFocused && cursor == item.recyclePath,
                        client: client
                    )
                    .onTapGesture {
                        cursor = item.recyclePath
                        isGridFocused = true
                        model.toggle(item.recyclePath)
                    }
                    .accessibilityAction { model.toggle(item.recyclePath) }
                    // Right-click a recycle-bin entry for its two actions,
                    // routed through the same model methods the action bar
                    // uses. A right click on an unselected entry selects
                    // just that entry, so the action targets what was clicked.
                    .contextMenu {
                        Button {
                            Task { await model.restoreFromContextMenu(item.recyclePath) { await onLibraryShouldRefresh() } }
                        } label: {
                            Label("Restore", systemImage: "arrow.uturn.backward")
                        }
                        .disabled(model.isBusy)
                        Button(role: .destructive) {
                            model.requestEmptyFromContextMenu(item.recyclePath)
                        } label: {
                            Label("Delete Permanently", systemImage: "trash.slash")
                        }
                        .disabled(model.isBusy)
                    }
                }
            }
            .padding(Self.spacing)
        }
        .onGeometryChange(for: Int.self) { proxy in
            max(1, Int((proxy.size.width - Self.spacing) / (RecycleItemCell.side + Self.spacing)))
        } action: { columnCount = $0 }
        .focusable()
        .focusEffectDisabled()
        .focused($isGridFocused)
        .onKeyPress(.space) {
            guard let cursor, model.items.contains(where: { $0.recyclePath == cursor }) else { return .ignored }
            model.toggle(cursor)
            return .handled
        }
        .onCommand(#selector(NSResponder.selectAll(_:))) { model.selectAll() }
        .onExitCommand { model.selection = [] }
        .accessibilityIdentifier("recentlydeleted.grid")
    }
}

/// A bin that cannot be read is not an empty one.
private struct RecentlyDeletedFailedView: View {
    let message: String
    let onRetry: () async -> Void

    var body: some View {
        ContentUnavailableView {
            Label("Could Not Load Recently Deleted", systemImage: "exclamationmark.triangle")
        } description: {
            Text(message)
        } actions: {
            Button("Try Again") { Task { await onRetry() } }
                .accessibilityIdentifier("recentlydeleted.tryagain")
        }
        .accessibilityIdentifier("recentlydeleted.failed")
    }
}

/// One recycle-bin entry: an async thumbnail (with a graceful placeholder
/// while loading or on error), the filename, and the date it was deleted.
/// Loads its thumbnail through `recycleThumbnail(recyclePath:size:)`, keyed
/// on `recyclePath` so a reused cell reloads for its new entry.
struct RecycleItemCell: View {
    let item: RecycleItem
    let isSelected: Bool
    let hasCursor: Bool
    let client: PhotosCoreClient

    @State private var image: NSImage?
    @State private var didFail = false

    static let side: CGFloat = 150

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            ZStack {
                RoundedRectangle(cornerRadius: 6)
                    .fill(Color.secondary.opacity(0.15))
                thumbnail
                if item.mediaKind == .video {
                    playBadge
                }
            }
            .frame(width: Self.side, height: Self.side)
            .clipShape(RoundedRectangle(cornerRadius: 6))
            .overlay(
                RoundedRectangle(cornerRadius: 6)
                    .strokeBorder(isSelected ? Color.accentColor : Color.clear, lineWidth: 3)
            )
            .overlay(alignment: .topTrailing) {
                if isSelected {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.system(size: 20))
                        .foregroundStyle(.white, Color.accentColor)
                        .padding(6)
                }
            }

            Text(item.filename)
                .font(.caption)
                .lineLimit(1)
                .truncationMode(.middle)
                .frame(width: Self.side, alignment: .leading)
            Text(Self.deletedDateText(item.deletedAt))
                .font(.caption2)
                .foregroundStyle(.secondary)
                .frame(width: Self.side, alignment: .leading)
        }
        .overlay {
            if hasCursor { RoundedRectangle(cornerRadius: 8).strokeBorder(.secondary, lineWidth: 1).padding(-4) }
        }
        .contentShape(Rectangle())
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(item.mediaKind == .video ? "Video \(item.filename)" : item.filename)
        .accessibilityValue("Deleted \(Self.deletedDateText(item.deletedAt))")
        .accessibilityAddTraits(isSelected ? [.isButton, .isSelected] : .isButton)
        .accessibilityIdentifier("recentlydeleted.cell")
        .task(id: item.recyclePath) { await loadThumbnail() }
    }

    @ViewBuilder
    private var thumbnail: some View {
        if let image {
            Image(nsImage: image)
                .resizable()
                .aspectRatio(contentMode: .fill)
                .frame(width: Self.side, height: Self.side)
        } else if didFail {
            Image(systemName: item.mediaKind == .video ? "video" : "photo")
                .font(.system(size: 32))
                .foregroundStyle(.secondary)
        } else {
            ProgressView().controlSize(.small)
        }
    }

    private var playBadge: some View {
        Image(systemName: "play.fill")
            .font(.system(size: 12, weight: .bold))
            .foregroundStyle(.white)
            .padding(6)
            .background(.black.opacity(0.5), in: Circle())
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomLeading)
            .padding(6)
    }

    private func loadThumbnail() async {
        didFail = false
        image = nil
        do {
            let data = try await client.recycleThumbnail(recyclePath: item.recyclePath, size: "medium")
            if let decoded = NSImage(data: data) {
                image = decoded
            } else {
                didFail = true
            }
        } catch {
            didFail = true
        }
    }

    /// Formats a unix-seconds `deletedAt` as an abbreviated local date, e.g.
    /// "Jul 20, 2026".
    static func deletedDateText(_ deletedAt: Int64) -> String {
        let date = Date(timeIntervalSince1970: TimeInterval(deletedAt))
        return date.formatted(date: .abbreviated, time: .omitted)
    }
}

/// The gated permanent-delete confirm for the recycle bin, shown every single
/// time before an unrecoverable delete. Deliberately blunt about
/// irreversibility. The destructive button routes into
/// `RecentlyDeletedModel.confirmEmpty` (the only path that permanently
/// deletes); Cancel calls `cancelEmpty`.
struct EmptyRecycleBinConfirmModifier: ViewModifier {
    @Bindable var model: RecentlyDeletedModel

    func body(content: Content) -> some View {
        content.alert(
            "Delete Permanently",
            isPresented: $model.isShowingEmptyConfirm
        ) {
            Button("Delete Permanently", role: .destructive) {
                Task { await model.confirmEmpty() }
            }
            .accessibilityIdentifier("recentlydeleted.empty.confirm")
            Button("Cancel", role: .cancel) { model.cancelEmpty() }
                .accessibilityIdentifier("recentlydeleted.empty.cancel")
        } message: {
            Text(RecentlyDeletedModel.emptyConfirmMessage(count: model.pendingEmptyCount))
        }
    }
}

extension View {
    /// Attaches the gated permanent-delete (empty recycle bin) confirm.
    func emptyRecycleBinConfirm(_ model: RecentlyDeletedModel) -> some View {
        modifier(EmptyRecycleBinConfirmModifier(model: model))
    }
}
