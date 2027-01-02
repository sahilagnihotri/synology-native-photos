import SwiftUI

/// Asks for an album: one that exists or the name of a new one, or only a name.
struct AlbumPickerView: View {
    let controller: CollectionsController
    let choice: CollectionsController.Choice
    @State private var name = ""
    @State private var picked: DiscoveryTile.ID?

    private var typedName: String? { CollectionsController.albumName(name) }
    private var pickedAlbum: DiscoveryTile? {
        guard case .loaded(let albums) = controller.albumList else { return nil }
        return albums.first { $0.id == picked }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(choice.title).font(.headline)
            if !choice.photos.isEmpty {
                albums.frame(height: 220)
                Text("New album").font(.subheadline)
            }
            TextField("Name", text: $name)
                .accessibilityLabel("Name of the album")
                .accessibilityIdentifier("album.name")
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { controller.cancelChoice() }
                    .keyboardShortcut(.cancelAction)
                Button(choice.photos.isEmpty ? "Create" : "Add", action: confirm)
                    .keyboardShortcut(.defaultAction)
                    .disabled(typedName == nil && pickedAlbum == nil)
                    .accessibilityIdentifier("album.confirm")
            }
        }
        .padding(20)
        .frame(width: 380)
        .task { if !choice.photos.isEmpty { await controller.loadAlbums() } }
        // Either an album or a name, so it is always clear where the photos go.
        .onChange(of: name) { if typedName != nil { picked = nil } }
        .onChange(of: picked) { if picked != nil { name = "" } }
    }

    @ViewBuilder
    private var albums: some View {
        switch controller.albumList {
        case .loading:
            ProgressView("Loading your albums...").frame(maxWidth: .infinity, maxHeight: .infinity)
        case .failed(let message):
            VStack(spacing: 10) {
                Text(message).foregroundStyle(.secondary).multilineTextAlignment(.center)
                Button("Try Again") { Task { await controller.loadAlbums() } }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        case .loaded(let albums) where albums.isEmpty:
            Text("You have no album that photos can be added to. Make a new one.")
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        case .loaded(let albums):
            List(albums, selection: $picked) { album in
                HStack {
                    Text(album.displayName).lineLimit(1)
                    Spacer()
                    Text(ActionStatus.items(Int(album.itemCount))).foregroundStyle(.secondary)
                }
                .accessibilityElement(children: .combine)
            }
            .accessibilityLabel("Your albums")
            .accessibilityIdentifier("album.list")
        }
    }

    private func confirm() {
        if let album = pickedAlbum {
            Task { await controller.add(to: album) }
        } else {
            Task { await controller.create(named: name) }
        }
    }
}

extension View {
    /// The questions of `CollectionsController`: which album, and whether to delete one.
    func albumDialogs(_ controller: CollectionsController) -> some View {
        sheet(item: Binding(get: { controller.choice }, set: { if $0 == nil { controller.cancelChoice() } })) { choice in
            AlbumPickerView(controller: controller, choice: choice)
        }
        // Only the buttons end the question, so no dismissal can drop the
        // album before the answer is handled.
        .alert(
            "Delete Album",
            isPresented: Binding(get: { controller.albumToDelete != nil }, set: { _ in }),
            presenting: controller.albumToDelete
        ) { _ in
            Button("Delete", role: .destructive) { Task { await controller.confirmDelete() } }
                .accessibilityIdentifier("album.delete.confirm")
            Button("Cancel", role: .cancel) { controller.cancelDelete() }
        } message: { album in
            Text(CollectionsController.deleteQuestion(album))
        }
    }
}
