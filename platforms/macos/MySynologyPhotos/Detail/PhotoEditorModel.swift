import CoreGraphics
import Foundation
import PhotosCore
import SwiftUI

/// Drives the non-destructive photo editor: holds the current rotation and
/// crop, renders the edit to JPEG on Save, and uploads it as a BRAND-NEW photo
/// via `PhotosCoreClient.saveEditedPhoto`.
///
/// SAFETY (the whole point): Save NEVER modifies or deletes the original. It
/// renders a fresh JPEG and hands it to `saveEditedPhoto`, which uploads it as
/// a new file in a dedicated Edited folder and reindexes; the original NAS
/// asset is never named in any write. Cancel/dismiss does nothing remote at
/// all. Kept out of the SwiftUI view so both contracts ("Save uploads the
/// rendered bytes under a new filename", "Cancel makes zero core calls") are
/// directly unit-testable against `FakePhotosCore`.
@MainActor
@Observable
final class PhotoEditorModel {
    /// The editor's lifecycle. `.failed` carries a user-facing line.
    enum State: Equatable {
        /// Downloading/decoding the original for editing.
        case loading
        /// Original loaded; the user is editing.
        case ready
        /// Rendering + uploading the new photo.
        case saving
        /// Upload succeeded; the view dismisses and refreshes.
        case saved
        /// A load, render, or upload failure, with a message to show.
        case failed(String)
    }

    private(set) var state: State = .loading

    /// Running count of 90-degree CLOCKWISE rotations. Kept as a plain Int (not
    /// pre-normalized) so repeated left presses feel natural; callers normalize
    /// via `CropRotateMath` when they need 0...3.
    private(set) var rotationSteps: Int = 0

    /// The crop rectangle in NORMALIZED, rotated-image space (each axis 0...1,
    /// top-left origin). The full unit square means "no crop".
    var normalizedCrop: CGRect = CropRotateMath.fullCrop

    /// The decoded original for the screen, at most 8192 pixels on its long
    /// side. Save renders from the file instead. Editing controls are only
    /// meaningful once this is present.
    private(set) var sourceImage: CGImage?

    let asset: Asset
    let space: Space
    private let client: PhotosCoreClient
    private let originalCache: OriginalImageCache
    private let render: ((Int, CGRect) async throws -> Data)?
    private let now: () -> Date

    /// `render` and `now` are injectable so a test can pin the rendered bytes
    /// and the timestamp without touching real pixels or the wall clock.
    init(
        asset: Asset,
        space: Space,
        client: PhotosCoreClient,
        originalCache: OriginalImageCache,
        render: ((Int, CGRect) async throws -> Data)? = nil,
        now: @escaping () -> Date = { Date() }
    ) {
        self.asset = asset
        self.space = space
        self.client = client
        self.originalCache = originalCache
        self.render = render
        self.now = now
    }

    /// Whether the current edit would actually change the photo. An unchanged
    /// "edit" (no rotation, full crop) should not upload a needless duplicate,
    /// so the UI disables Save when this is false.
    var hasEdits: Bool {
        CropRotateMath.normalizedSteps(rotationSteps) != 0 || normalizedCrop != CropRotateMath.fullCrop
    }

    /// The pixel size of the image as currently rotated (before crop), for the
    /// crop overlay's aspect ratio. Nil until the original has loaded.
    var rotatedImageSize: CGSize? {
        guard let sourceImage else { return nil }
        let size = CGSize(width: sourceImage.width, height: sourceImage.height)
        return CropRotateMath.rotatedPixelSize(size, steps: rotationSteps)
    }

    /// Downloads (at most once, see `OriginalImageCache`) and decodes the
    /// original. Only reads. The 8192 cap is the one of the zoomed viewer, so
    /// the two share one decoded image.
    func load() async {
        let image = try? await originalCache.fullImage(
            cacheKey: asset.cacheKey, preferredFilename: QuickLookFilename.derive(for: asset), download: download)
        setSourceImage(image?.cgImage(forProposedRect: nil, context: nil, hints: nil))
    }

    private var download: () async throws -> String {
        { [client, space, asset] in
            try await client.downloadOriginal(space: space, unitId: asset.unitId, cacheKey: asset.cacheKey)
        }
    }

    /// Renders the full size original off the main thread. The cache keeps the
    /// file while it is read, and downloads it again if it is gone.
    private func renderOriginal(steps: Int, crop: CGRect) async throws -> Data {
        let takenAt = asset.takenAt
        return try await originalCache.withOriginal(
            cacheKey: asset.cacheKey, preferredFilename: QuickLookFilename.derive(for: asset), download: download
        ) { url in
            try await Task.detached(priority: .userInitiated) {
                try PhotoTransformRenderer.renderJPEG(
                    fileURL: url, steps: steps, normalizedCrop: crop, takenAt: takenAt)
            }.value
        }
    }

    /// Records the decoded original (or a load failure when `image` is nil) and
    /// moves out of `.loading`.
    func setSourceImage(_ image: CGImage?) {
        if let image {
            sourceImage = image
            state = .ready
        } else {
            state = .failed("This photo could not be opened for editing.")
        }
    }

    /// Rotate 90 degrees counter-clockwise. Resets the crop to full so the
    /// crop rect never refers to a stale orientation (matching Photos, whose
    /// crop is always relative to the current orientation).
    func rotateLeft() {
        rotationSteps -= 1
        normalizedCrop = CropRotateMath.fullCrop
    }

    /// Rotate 90 degrees clockwise. Resets the crop to full (see `rotateLeft`).
    func rotateRight() {
        rotationSteps += 1
        normalizedCrop = CropRotateMath.fullCrop
    }

    /// Discard all edits back to the loaded original. Local only.
    func resetEdits() {
        rotationSteps = 0
        normalizedCrop = CropRotateMath.fullCrop
    }

    /// The user dismissed the editor. Purely local: it never uploads, never
    /// touches the core, and never touches the original. Present so the
    /// "Cancel does nothing remote" contract is explicit and unit-testable.
    func cancel() {
        resetEdits()
    }

    /// Renders the edit to JPEG and uploads it as a NEW photo via
    /// `saveEditedPhoto`, then runs `onSaved` (the caller's library refresh)
    /// ONLY on success. The original is never touched. A no-op that makes no
    /// core call when there is no loaded image.
    func save(onSaved: @escaping () async -> Void) async {
        guard sourceImage != nil else { return }
        state = .saving
        let filename = Self.editedFilename(originalFilename: asset.filename, date: now())
        do {
            let jpeg = try await (render ?? renderOriginal)(rotationSteps, normalizedCrop)
            try await client.saveEditedPhoto(filename: filename, jpeg: jpeg)
            state = .saved
            await onSaved()
        } catch {
            state = .failed((error as? CoreError)?.userMessage ?? (error as? PhotoTransformRenderer.RenderError)?.errorDescription
                ?? "Could not save the edited photo.")
        }
    }

    /// The message to show after a failed Save while an image is still loaded.
    /// A failed LOAD (no source image) is shown by the canvas instead.
    var saveFailureMessage: String? {
        if case .failed(let message) = state, sourceImage != nil { return message }
        return nil
    }

    /// Binding target for the "Could Not Save" alert: true while a failed Save
    /// message is showing, and setting it false acknowledges the failure.
    var isShowingSaveFailure: Bool {
        get { saveFailureMessage != nil }
        set { if !newValue { dismissSaveFailure() } }
    }

    /// The user acknowledged a failed Save; back to the editable state.
    func dismissSaveFailure() {
        if saveFailureMessage != nil { state = .ready }
    }

    /// Pure filename builder (static so it is directly unit-testable): derives
    /// `<originalBasename>-edited-<yyyyMMdd-HHmmss>.jpg` from the original filename and a
    /// timestamp. The base is sanitized to a single safe path component so a
    /// hostile NAS-supplied filename can never smuggle a path separator into
    /// the upload destination. The output always ends in `.jpg` because the
    /// edit is always re-encoded as JPEG.
    static func editedFilename(originalFilename: String, date: Date) -> String {
        let raw = (originalFilename as NSString).lastPathComponent
        let base = (raw as NSString).deletingPathExtension
        let safeBase = sanitize(base)
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        let stamp = formatter.string(from: date)
        return "\(safeBase)-edited-\(stamp).jpg"
    }

    private static func sanitize(_ raw: String) -> String {
        let cleaned = raw
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "..", with: "_")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return cleaned.isEmpty ? "photo" : cleaned
    }
}
