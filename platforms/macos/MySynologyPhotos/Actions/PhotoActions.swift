import AppKit
import SwiftUI
import PhotosCore

/// What can be done with the selected photos, or with the photo in the viewer.
/// A nil closure means that it does not apply right now.
struct PhotoActions {
    var saveCopy: (() -> Void)?
    var addToFavorites: (() -> Void)?
    var removeFromFavorites: (() -> Void)?
    var addToAlbum: (() -> Void)?
    var removeFromAlbum: (() -> Void)?

    /// What applies now, for the right click menu of the grid.
    @MainActor
    func menuItems() -> [NSMenuItem] {
        let all: [(String, (() -> Void)?)] = [
            ("Save a Copy...", saveCopy),
            ("Add to Favorites", addToFavorites),
            ("Remove from Favorites", removeFromFavorites),
            ("Add to Album...", addToAlbum),
            ("Remove from Album", removeFromAlbum),
        ]
        return all.compactMap { title, run in run.map { ActionMenuItem(title: title, run: $0) } }
    }
}

/// A menu item that runs a closure. It is its own target, which the menu keeps alive.
private final class ActionMenuItem: NSMenuItem {
    private let run: () -> Void

    init(title: String, run: @escaping () -> Void) {
        self.run = run
        super.init(title: title, action: #selector(chosen(_:)), keyEquivalent: "")
        target = self
    }

    required init(coder: NSCoder) { fatalError("not used from a nib") }

    @objc private func chosen(_ sender: Any?) { run() }
}

/// Which of them apply, apart from the view so it can be tested.
struct PhotoActionAvailability: Equatable {
    var canSaveCopy = false
    var canAddToFavorites = false
    var canRemoveFromFavorites = false
    var canAddToAlbum = false
    var canRemoveFromAlbum = false

    /// - Parameters:
    ///   - hasPhotos: photos are selected, or one is open in the viewer.
    ///   - space: the one these photos are in. The NAS has albums and
    ///     favorites for personal photos only.
    ///   - collection: the one on screen, nil under a search or a filter.
    ///   - albumCanChange: that collection is an ordinary album.
    static func compute(
        hasPhotos: Bool, space: Space, collection: DiscoveryCollection?, albumCanChange: Bool
    ) -> PhotoActionAvailability {
        guard hasPhotos else { return PhotoActionAvailability() }
        let isPersonal = space == .personal, inFavorites = collection == .favorites
        var inAlbum = false
        if case .album = collection { inAlbum = true }
        return PhotoActionAvailability(
            canSaveCopy: true,
            canAddToFavorites: isPersonal && !inFavorites,
            canRemoveFromFavorites: isPersonal && inFavorites,
            canAddToAlbum: isPersonal,
            canRemoveFromAlbum: isPersonal && inAlbum && albumCanChange)
    }
}

/// The same items for the toolbar menu and the menu bar.
struct PhotoActionItems: View {
    let actions: PhotoActions
    /// The menu bar greys items out, a small menu leaves them away.
    var hidesUnavailable = true

    var body: some View {
        item("Save a Copy...", "photos.savecopy", actions.saveCopy)
        Divider()
        if actions.removeFromFavorites != nil {
            item("Remove from Favorites", "photos.unfavorite", actions.removeFromFavorites)
        } else {
            item("Add to Favorites", "photos.favorite", actions.addToFavorites)
        }
        item("Add to Album...", "photos.addtoalbum", actions.addToAlbum)
        item("Remove from Album", "photos.removefromalbum", actions.removeFromAlbum)
    }

    @ViewBuilder
    private func item(_ title: String, _ id: String, _ run: (() -> Void)?) -> some View {
        if run != nil || !hidesUnavailable {
            Button(title) { run?() }
                .disabled(run == nil)
                .accessibilityIdentifier(id)
        }
    }
}
