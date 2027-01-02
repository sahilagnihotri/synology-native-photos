import Foundation
import PhotosCore

/// "Save a Copy": downloads the unedited originals of the selected photos to a
/// folder on this Mac. Only reads from the NAS.
@MainActor
@Observable
final class SaveCopyController {
    let status: ActionStatus
    @ObservationIgnored private let chooseFolder: @MainActor (Int) async -> URL?
    @ObservationIgnored private let download: (Space, Asset) async throws -> String

    /// - Parameters:
    ///   - chooseFolder: asks the user, for this many photos. Nil is a cancel.
    ///   - download: gives the path of a file that this controller removes again.
    init(
        status: ActionStatus,
        chooseFolder: @escaping @MainActor (Int) async -> URL?,
        download: @escaping (Space, Asset) async throws -> String
    ) {
        self.status = status
        self.chooseFolder = chooseFolder
        self.download = download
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
            let source = URL(fileURLWithPath: try await download(space, asset))
            // Thousands of originals would fill the disk a second time. Also
            // after a cancel or a sign out, when nobody waits for it any more.
            defer { try? FileManager.default.removeItem(at: source) }
            try Task.checkCancellation()
            let writing = Task.detached {
                try CopyFile.write(source, to: folder, as: CopyFile.name(for: asset), isCancelled: { Task.isCancelled })
            }
            return .success(try await withTaskCancellationHandler { try await writing.value } onCancel: { writing.cancel() })
        } catch { return .failure(error) }
    }
}
