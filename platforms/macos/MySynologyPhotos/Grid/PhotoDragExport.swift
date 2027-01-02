import AppKit
import UniformTypeIdentifiers
import PhotosCore

/// Pure filename/type derivation behind dragging a photo or video out to
/// Finder, kept free of `NSFilePromiseProvider` so it is directly testable.
///
/// This never re-derives the original bytes' actual format by inspecting
/// content: it trusts `QuickLookFilename.derive(for:)` (already shipped for
/// the QuickLook preview path, see `Detail/DetailQuickLookView.swift`) for
/// the filename, the exact same source of truth the viewer itself uses, so
/// a dragged-out file and the one QuickLook previewed always agree on name
/// and extension.
enum PhotoDragExport {
    /// The Uniform Type Identifier `NSFilePromiseProvider` needs, derived
    /// from the filename's own extension.
    ///
    /// `UTType(filenameExtension:)` never actually returns `nil` for a
    /// syntactically valid extension: an extension with no registered
    /// system UTI still comes back as a synthesized `dyn.*` placeholder
    /// identifier (verified: it still conforms to `.data`, so it is a
    /// perfectly usable, if opaque, UTI). This is normalized to the plain
    /// `public.data` identifier for an unrecognized/exotic extension (e.g.
    /// some RAW variants) so the pasteboard advertises a stable, standard
    /// type rather than a one-off synthesized identifier; the actual
    /// filename and extension Finder ends up writing are controlled
    /// entirely by `fileNameForType` below, not by this UTI, so this
    /// normalization never affects what file the user actually gets.
    static func fileType(for asset: Asset) -> String {
        let filename = QuickLookFilename.derive(for: asset)
        let ext = (filename as NSString).pathExtension
        guard !ext.isEmpty, let type = UTType(filenameExtension: ext) else {
            return UTType.data.identifier
        }
        return type.identifier.hasPrefix("dyn.") ? UTType.data.identifier : type.identifier
    }
}

/// Fulfills one `NSFilePromiseProvider` drag with the asset's ORIGINAL file,
/// from the originals cache when it is there. It only reads from the NAS, and
/// never replaces a file in the folder the user dropped on.
final class PhotoExportPromiseDelegate: NSObject, NSFilePromiseProviderDelegate {
    private let asset: Asset
    private let space: Space
    private let client: PhotosCoreClient
    private let originalCache: OriginalImageCache?
    private let onFailure: @MainActor (_ filename: String, _ reason: String) -> Void
    private let queue = OperationQueue()

    /// Without `originalCache` every drag downloads.
    init(
        asset: Asset, space: Space, client: PhotosCoreClient, originalCache: OriginalImageCache? = nil,
        onFailure: @escaping @MainActor (_ filename: String, _ reason: String) -> Void = { DragExportFailures.shared.add($0, $1) }
    ) {
        self.asset = asset
        self.space = space
        self.client = client
        self.originalCache = originalCache
        self.onFailure = onFailure
        queue.maxConcurrentOperationCount = 1
        super.init()
    }

    /// The pasteboard item for one dragged photo. The provider only has a weak
    /// reference to its delegate and may ask for the file after the drag has
    /// ended, so it also carries the delegate as its `userInfo`.
    static func provider(
        for asset: Asset, space: Space, client: PhotosCoreClient, originalCache: OriginalImageCache?
    ) -> NSFilePromiseProvider {
        let delegate = PhotoExportPromiseDelegate(
            asset: asset, space: space, client: client, originalCache: originalCache)
        let provider = NSFilePromiseProvider(fileType: PhotoDragExport.fileType(for: asset), delegate: delegate)
        provider.userInfo = delegate
        return provider
    }

    func filePromiseProvider(_ filePromiseProvider: NSFilePromiseProvider, fileNameForType fileType: String) -> String {
        QuickLookFilename.derive(for: asset)
    }

    func operationQueue(for filePromiseProvider: NSFilePromiseProvider) -> OperationQueue {
        queue
    }

    func filePromiseProvider(_ filePromiseProvider: NSFilePromiseProvider, writePromiseTo url: URL, completionHandler: @escaping (Error?) -> Void) {
        Task {
            do {
                try await export(to: url)
                completionHandler(nil)
            } catch {
                completionHandler(error)
                if let reason = Self.reason(for: error) { await onFailure(url.lastPathComponent, reason) }
            }
        }
    }

    /// What to tell the user. Nil when they ended the copy themselves, by
    /// signing out or clearing the cache.
    static func reason(for error: Error) -> String? {
        if error is CancellationError { return nil }
        return (error as? CoreError)?.userMessage ?? error.localizedDescription
    }

    private func export(to url: URL) async throws {
        // unit_id, not id: the download endpoint keys on unit_id.
        let download = { [client, space, asset] in
            try await client.downloadOriginal(space: space, unitId: asset.unitId, cacheKey: asset.cacheKey)
        }
        // Detached, because a long video must not hold up the cache.
        let copy = { (source: URL) in
            _ = try await Task.detached(priority: .userInitiated) {
                try CopyFile.write(source, to: url.deletingLastPathComponent(), as: url.lastPathComponent)
            }.value
        }
        if let originalCache {
            try await originalCache.withOriginal(
                cacheKey: asset.cacheKey, preferredFilename: QuickLookFilename.derive(for: asset),
                download: download, copy)
        } else {
            try await copy(URL(fileURLWithPath: try await download()))
        }
    }
}

/// Collects the failures of a drag, so a hundred photos without a connection
/// are one alert and not a hundred.
@MainActor
final class DragExportFailures {
    static let shared = DragExportFailures()

    private var failures: [(filename: String, reason: String)] = []
    private var isWaiting = false
    private let delay: Duration
    private let show: @MainActor (_ title: String, _ text: String) -> Void

    init(
        delay: Duration = .seconds(1),
        show: @escaping @MainActor (_ title: String, _ text: String) -> Void = { title, text in
            let alert = NSAlert()
            alert.messageText = title
            alert.informativeText = text
            alert.runModal()
        }
    ) {
        self.delay = delay
        self.show = show
    }

    func add(_ filename: String, _ reason: String) {
        failures.append((filename, reason))
        guard !isWaiting else { return }
        isWaiting = true
        Task {
            // More can come in while the alert is open.
            while !failures.isEmpty {
                try? await Task.sleep(for: delay)
                let now = failures
                failures = []
                show(
                    now.count == 1 ? "\"\(now[0].filename)\" could not be copied." : "\(now.count) items could not be copied.",
                    now[0].reason)
            }
            isWaiting = false
        }
    }
}
