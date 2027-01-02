import SwiftUI
import PhotosCore

/// The Map sidebar destination: loads the located photos for the current
/// space, shows a spinner while loading, a failure with Try Again, or a calm
/// empty state when nothing is located, and otherwise the clustering map. Tapping a cluster or a
/// single pin hands those photos UP to the host (`onOpenCluster`), which opens
/// them in the REAL library grid, so they inherit selection, delete, the full
/// detail viewer (stills and inline video), and context menus rather than a
/// second, weaker copy of the grid.
///
/// Renders full-bleed like `RecentlyDeletedView`: it is its own view, not the
/// photo grid.
struct MapDestinationView: View {
    let client: PhotosCoreClient
    let space: Space
    /// Goes up when a sync ends, and the map loads again.
    let syncs: Int
    /// Called with the photos behind a tapped cluster or pin. The host routes
    /// them into the library grid (see `RootView.mapClusterAssets`).
    let onOpenCluster: ([Asset]) -> Void

    @State private var model: MapModel

    init(
        client: PhotosCoreClient,
        space: Space,
        syncs: Int = 0,
        onOpenCluster: @escaping ([Asset]) -> Void
    ) {
        self.client = client
        self.space = space
        self.syncs = syncs
        self.onOpenCluster = onOpenCluster
        _model = State(initialValue: MapModel(client: client))
    }

    var body: some View {
        content
            .task(id: LoadKey(space: space, syncs: syncs)) { await model.load(space: space) }
    }

    private struct LoadKey: Equatable {
        let space: Space
        let syncs: Int
    }

    @ViewBuilder
    private var content: some View {
        if !model.hasLoaded {
            ProgressView("Loading Map...")
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .accessibilityIdentifier("map.progressview")
        } else if model.annotations.isEmpty, let error = model.errorMessage {
            ContentUnavailableView {
                Label("Could Not Load the Map", systemImage: "exclamationmark.triangle")
            } description: {
                Text(error)
            } actions: {
                retryButton
            }
            .accessibilityIdentifier("map.failed")
        } else if model.annotations.isEmpty {
            MapEmptyView()
        } else {
            VStack(spacing: 0) {
                if let error = model.errorMessage {
                    HStack {
                        Label("This map may be out of date. \(error)", systemImage: "exclamationmark.triangle")
                        retryButton
                    }
                    .padding(8)
                    .accessibilityIdentifier("map.stale")
                }
                PhotoMapView(annotations: model.annotations) { assets in
                    onOpenCluster(assets)
                }
                .accessibilityIdentifier("map.mapview")
            }
        }
    }

    private var retryButton: some View {
        Button("Try Again") { Task { await model.load(space: space) } }
            .accessibilityIdentifier("map.tryagain")
    }
}

/// Shown when the located set is empty. Worded to reassure the user that an
/// empty map is a normal state (photos need GPS, and a fresh re-crawl may not
/// have repopulated coordinates yet), never an error.
struct MapEmptyView: View {
    var body: some View {
        VStack(spacing: 12) {
            Image(systemName: "mappin.slash")
                .font(.system(size: 64))
                .foregroundStyle(.tertiary)
            Text("No Photos with Location")
                .font(.title2)
                .fontWeight(.medium)
            Text("Only photos that carry GPS location data appear on the map. Recently indexed photos may take a moment to show up here.")
                .font(.body)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(.horizontal, 40)
        .accessibilityIdentifier("map.empty")
    }
}
