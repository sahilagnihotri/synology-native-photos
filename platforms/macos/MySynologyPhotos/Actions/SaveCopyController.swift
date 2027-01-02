import Foundation
import PhotosCore

/// "Save a Copy": downloads the unedited originals of the selected photos to a
/// folder on this Mac. Only reads from the NAS.
@MainActor
@Observable
final class SaveCopyController {
    let status: ActionStatus
    @ObservationIgnored private let chooseFolder: @MainActor (Int) async -> URL?
    /// Runs the closure with the original on disk and keeps it there meanwhile.
    @ObservationIgnored private let withOriginal: (Space, Asset, @escaping (URL) async throws -> URL) async throws -> URL

    /// - Parameters:
    ///   - chooseFolder: asks the user, for this many photos. Nil is a cancel.
    ///   - originals: shared with the viewer and with drags to the Finder, so
    ///     none of them takes a file away from another.
    init(
        status: ActionStatus,
        chooseFolder: @escaping @MainActor (Int) async -> URL?,
        originals: OriginalImageCache,
        client: PhotosCoreClient
    ) {
        self.status = status
        self.chooseFolder = chooseFolder
        withOriginal = { space, asset, copy in
            try await originals.withOriginal(
                cacheKey: OriginalKey.of(asset, in: space),
                // The names the viewer uses.
                preferredFilename: asset.mediaKind == .video
                    ? VideoTempFilename.derive(for: asset) : QuickLookFilename.derive(for: asset),
                isPassing: true, expectedSize: asset.fileSize,
                download: {
                    // unit_id, not id: the download endpoint keys on unit_id.
                    try await client.downloadOriginal(space: space, unitId: asset.unitId, cacheKey: asset.cacheKey)
                }, copy)
        }
    }

    /// Until `RootView` uses the one above.
    init(
        status: ActionStatus,
        chooseFolder: @escaping @MainActor (Int) async -> URL?,
        download: @escaping (Space, Asset) async throws -> String
    ) {
        self.status = status
        self.chooseFolder = chooseFolder
        withOriginal = { space, asset, copy in
            let source = URL(fileURLWithPath: try await download(space, asset))
            defer { try? FileManager.default.removeItem(at: source) }
            return try await copy(source)
        }
    }

    func save(in space: Space, photos: @escaping @MainActor () async -> [Asset]?) async {
        guard status.begin() else { return }
        defer { status.finish() }
        guard let assets = await status.load(photos) else { return }
        guard let folder = await chooseFolder(assets.count), status.isCurrent else { return }

        var last: URL?
        for (i, asset) in assets.enumerated() {
            let text = assets.count == 1 ? "Saving..." : "Saving \(i + 1) of \(assets.count)..."
            guard let result = await status.run(text, { await self.saveOne(asset, in: space, to: folder) }) else {
                if status.isCurrent {
                    status.notice = i == 0 ? "Saving was cancelled."
                        : "Saving was cancelled. The copies made so far are in \"\(folder.lastPathComponent)\"."
                }
                return
            }
            switch result {
            case .success(let url): last = url
            case .failure(let error):
                let reason = (error as? CoreError)?.userMessage ?? "Could not save the file. \(error.localizedDescription)"
                status.errorMessage = assets.count == 1 ? reason
                    : "\(i) of \(assets.count) items were saved to \"\(folder.lastPathComponent)\". \(reason)"
                return
            }
        }
        status.notice = assets.count == 1 ? "Saved as \"\(last?.lastPathComponent ?? "")\" in \"\(folder.lastPathComponent)\""
            : "\(ActionStatus.items(assets.count)) saved to \"\(folder.lastPathComponent)\""
    }

    private func saveOne(_ asset: Asset, in space: Space, to folder: URL) async -> Result<URL, Error> {
        do {
            return .success(try await withOriginal(space, asset) { source in
                // After a cancel nobody waits for it any more.
                try Task.checkCancellation()
                let writing = Task.detached {
                    try CopyFile.write(source, to: folder, as: CopyFile.name(for: asset), isCancelled: { Task.isCancelled })
                }
                return try await withTaskCancellationHandler { try await writing.value } onCancel: { writing.cancel() }
            })
        } catch { return .failure(error) }
    }
}
