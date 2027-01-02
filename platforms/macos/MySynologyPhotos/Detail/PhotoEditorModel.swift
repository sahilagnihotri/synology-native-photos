import AppKit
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

    /// Whether left and right are swapped, after the turns.
    private(set) var isFlipped = false

    /// The crop rectangle in NORMALIZED, rotated-image space (each axis 0...1,
    /// top-left origin). The full unit square means "no crop".
    var normalizedCrop: CGRect = CropRotateMath.fullCrop

    /// The shape that the crop frame keeps. Not an edit by itself.
    private(set) var aspect: CropAspect = .free

    /// The decoded original for the screen, at most 8192 pixels on its long
    /// side. Save renders from the file instead. Editing controls are only
    /// meaningful once this is present.
    private(set) var sourceImage: CGImage?

    let asset: Asset
    let space: Space
    private let client: PhotosCoreClient
    private let originalCache: OriginalImageCache
    private let render: ((Int, Bool, CGRect) async throws -> Data)?
    private let now: () -> Date

    /// `render` and `now` are injectable so a test can pin the rendered bytes
    /// and the timestamp without touching real pixels or the wall clock.
    init(
        asset: Asset,
        space: Space,
        client: PhotosCoreClient,
        originalCache: OriginalImageCache,
        render: ((Int, Bool, CGRect) async throws -> Data)? = nil,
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
    /// "edit" (no rotation, no flip, full crop) should not upload a needless duplicate,
    /// so the UI disables Save when this is false.
    var hasEdits: Bool {
        CropRotateMath.normalizedSteps(rotationSteps) != 0 || isFlipped || normalizedCrop != CropRotateMath.fullCrop
    }

    /// The pixel size of the image as currently rotated (before crop), for the
    /// crop overlay's aspect ratio. Nil until the original has loaded.
    var rotatedImageSize: CGSize? {
        guard let sourceImage else { return nil }
        let size = CGSize(width: sourceImage.width, height: sourceImage.height)
        return CropRotateMath.rotatedPixelSize(size, steps: rotationSteps)
    }

    /// `aspect` in the terms of `normalizedCrop`. Nil for a free crop.
    var cropAspect: CGFloat? { rotatedImageSize.flatMap(aspect.fraction(of:)) }

    /// Holds the crop to `newAspect` and frames as much as fits. Free leaves
    /// the frame as it is.
    func setAspect(_ newAspect: CropAspect) {
        guard canEdit else { return }
        aspect = newAspect
        if let cropAspect { normalizedCrop = CropRotateMath.largest(aspect: cropAspect, near: normalizedCrop) }
    }

    /// Downloads (at most once, see `OriginalImageCache`) and decodes the
    /// original. Only reads. The 8192 cap is the one of the zoomed viewer, so
    /// the two share one decoded image.
    func load() async {
        if sourceImage == nil { state = .loading }
        do {
            let image = try await originalCache.fullImage(
                cacheKey: OriginalKey.of(asset, in: space), preferredFilename: QuickLookFilename.derive(for: asset), download: download)
            setSourceImage(image?.cgImage(forProposedRect: nil, context: nil, hints: nil))
        } catch {
            setSourceImage(nil, reason: (error as? CoreError)?.userMessage)
        }
    }

    private var download: () async throws -> String {
        { [client, space, asset] in
            try await client.downloadOriginal(space: space, unitId: asset.unitId, cacheKey: asset.cacheKey)
        }
    }

    /// Renders the full size original off the main thread. The cache keeps the
    /// file while it is read, and downloads it again if it is gone.
    private func renderOriginal(steps: Int, flipped: Bool, crop: CGRect) async throws -> Data {
        let takenAt = asset.takenAt
        return try await originalCache.withOriginal(
            cacheKey: OriginalKey.of(asset, in: space), preferredFilename: QuickLookFilename.derive(for: asset), download: download
        ) { url in
            try await Task.detached(priority: .userInitiated) {
                try PhotoTransformRenderer.renderJPEG(
                    fileURL: url, steps: steps, flipped: flipped, normalizedCrop: crop, takenAt: takenAt)
            }.value
        }
    }

    /// Records the decoded original (or a load failure when `image` is nil) and
    /// moves out of `.loading`.
    func setSourceImage(_ image: CGImage?, reason: String? = nil) {
        if let image {
            sourceImage = image
            state = .ready
        } else {
            state = .failed(reason ?? "This photo could not be opened for editing.")
        }
    }

    /// False while there is no photo yet and during a save, so what is on
    /// screen stays what is being saved.
    var canEdit: Bool { sourceImage != nil && state != .saving && state != .saved }

    /// Rotate 90 degrees counter-clockwise. The crop turns with the photo.
    func rotateLeft() { rotate(clockwise: false) }

    /// Rotate 90 degrees clockwise. The crop turns with the photo.
    func rotateRight() { rotate(clockwise: true) }

    private func rotate(clockwise: Bool) {
        guard canEdit else { return }
        // The turns come before the flip, and in a mirror they run backwards.
        rotationSteps += clockwise != isFlipped ? 1 : -1
        aspect = aspect.turned
        normalizedCrop = CropRotateMath.turned(normalizedCrop, clockwise: clockwise)
    }

    /// Swaps left and right of what is on screen. The crop goes with the photo.
    func flip() {
        guard canEdit else { return }
        isFlipped.toggle()
        normalizedCrop = CropRotateMath.flipped(normalizedCrop)
    }

    /// Discard all edits back to the loaded original. Local only.
    func resetEdits() {
        guard canEdit else { return }
        rotationSteps = 0
        isFlipped = false
        normalizedCrop = CropRotateMath.fullCrop
        aspect = .free
    }

    /// Edits that closing the editor would lose.
    var hasUnsavedEdits: Bool { hasEdits && state != .saved }

    static let discardText = "Your changes to this photo are not saved. The original is unchanged."

    /// True while the "Discard Changes?" question is on screen.
    var isAskingToDiscard = false

    /// Cancel or Escape. True when the editor may close now. Unsaved edits
    /// raise the question instead, and a save in progress is never left.
    func requestClose() -> Bool {
        if state == .saving { return false }
        isAskingToDiscard = hasUnsavedEdits
        return !isAskingToDiscard
    }

    /// The user gave the edits up. Purely local: it never uploads, never
    /// touches the core, and never touches the original.
    func cancel() {
        resetEdits()
    }

    /// Renders the edit to JPEG and uploads it as a NEW photo via
    /// `saveEditedPhoto`, then runs `onSaved` (the caller's library refresh)
    /// ONLY on success. The original is never touched. A no-op that makes no
    /// core call when there is no loaded image.
    func save(onSaved: @escaping () async -> Void) async {
        guard canEdit else { return }
        state = .saving
        let filename = Self.editedFilename(originalFilename: asset.filename, date: now())
        // Another account may have signed in by the time the photo is rendered.
        let epoch = client.sessionWatch.epoch
        do {
            let jpeg = try await (render ?? renderOriginal)(rotationSteps, isFlipped, normalizedCrop)
            try await client.saveEditedPhoto(filename: filename, jpeg: jpeg, epoch: epoch)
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

/// Asks before Quit drops the edits of an editor.
@MainActor
final class EditorQuitGuard: NSObject, NSApplicationDelegate {
    /// The editor on screen, if any.
    static weak var openEditor: PhotoEditorModel?

    /// Editors that are not on screen now, but whose edits still exist.
    static var keptEditors: () -> [PhotoEditorModel] = { [] }

    /// For whatever would take the editor away. Only the one on screen counts,
    /// because no other could show its question. False while it saves, and when
    /// it has unsaved edits, which then raises its question.
    static func mayCloseEditor() -> Bool { openEditor?.requestClose() ?? true }

    /// Whether the app uses this delegate.
    private(set) static var isInstalled = false

    func applicationDidFinishLaunching(_ notification: Notification) {
        Self.isInstalled = true
    }

    /// Shows the alert and returns whether its first button was chosen.
    var ask: (_ title: String, _ text: String, _ buttons: [String]) -> Bool = { title, text, buttons in
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = text
        buttons.forEach { alert.addButton(withTitle: $0) }
        return alert.runModal() == .alertFirstButtonReturn
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        let editors = [Self.openEditor].compactMap { $0 } + Self.keptEditors()
        guard let editor = editors.first(where: { $0.state == .saving || $0.hasUnsavedEdits }) else {
            return .terminateNow
        }
        if editor.state == .saving {
            _ = ask("The edited photo is still being saved.", "Quit again when it is done.", ["OK"])
            return .terminateCancel
        }
        let keep = ask(
            "Quit without saving your changes?", PhotoEditorModel.discardText, ["Keep Editing", "Discard and Quit"])
        return keep ? .terminateCancel : .terminateNow
    }
}

/// AppKit refuses to quit while a sheet is open, without asking the delegate.
/// Placed in the editor, this lets the question through, and changes nothing
/// when there is no one to ask it.
struct EditorQuitAccess: NSViewRepresentable {
    var isGuarded = EditorQuitGuard.isInstalled

    func makeNSView(context: Context) -> NSView { WindowView(isGuarded: isGuarded) }
    func updateNSView(_ view: NSView, context: Context) {}

    private final class WindowView: NSView {
        let isGuarded: Bool
        init(isGuarded: Bool) {
            self.isGuarded = isGuarded
            super.init(frame: .zero)
        }
        @available(*, unavailable) required init?(coder: NSCoder) { nil }

        override func viewDidMoveToWindow() {
            if isGuarded { window?.preventsApplicationTerminationWhenModal = false }
        }
    }
}
