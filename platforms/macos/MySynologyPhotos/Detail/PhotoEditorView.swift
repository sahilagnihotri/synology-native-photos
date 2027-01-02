import SwiftUI
import AppKit
import CoreGraphics
import PhotosCore

/// Non-destructive photo editor: crop, 90-degree rotate and flip, saved as a BRAND-NEW
/// photo. Presented as a sheet over the library from the detail viewer's Edit
/// button.
///
/// SAFETY, made explicit in the UI: the original is downloaded READ-ONLY, all
/// editing happens locally, and Save uploads the result as a NEW file
/// (`PhotoEditorModel.save` -> `PhotosCoreClient.saveEditedPhoto`). The original
/// NAS asset is never modified, moved, or deleted. The footer copy says so, and
/// the button reads "Save as New Photo" so there is no chance of a user thinking
/// this overwrites the original.
struct PhotoEditorView: View {
    /// Dismisses the editor sheet.
    let onClose: () -> Void
    /// Refreshes the library after a successful save so the new photo shows up
    /// (may lag until the NAS finishes re-indexing; that is expected).
    let onSaved: () async -> Void

    @State private var model: PhotoEditorModel
    /// The source as turned and flipped now, shown as the live preview.
    /// Recomputed off-main whenever that changes.
    @State private var previewImage: NSImage?

    init(
        asset: Asset,
        space: Space,
        client: PhotosCoreClient,
        originalCache: OriginalImageCache,
        onClose: @escaping () -> Void,
        onSaved: @escaping () async -> Void
    ) {
        self.init(
            model: PhotoEditorModel(asset: asset, space: space, client: client, originalCache: originalCache),
            onClose: onClose, onSaved: onSaved)
    }

    init(model: PhotoEditorModel, onClose: @escaping () -> Void, onSaved: @escaping () async -> Void) {
        self.onClose = onClose
        self.onSaved = onSaved
        _model = State(initialValue: model)
    }

    var body: some View {
        @Bindable var model = model
        VStack(spacing: 0) {
            header
            Divider()
            canvas
            Divider()
            controls
        }
        .frame(minWidth: 720, minHeight: 520)
        .background(Color(nsColor: .windowBackgroundColor))
        // Load the original READ-ONLY, decode it, and hand it to the model.
        .task { await load() }
        // Escape is the Cancel button's. Nothing else may close the sheet.
        .interactiveDismissDisabled()
        .background(EditorQuitAccess())
        .onAppear { EditorQuitGuard.openEditor = model }
        .onDisappear { EditorQuitGuard.openEditor = nil }
        // Re-render the preview whenever the photo is turned or flipped.
        .onChange(of: model.rotationSteps) { Task { await updatePreview() } }
        .onChange(of: model.isFlipped) { Task { await updatePreview() } }
        // Dismiss once a save has fully completed (the model has already run
        // `onSaved`).
        .onChange(of: model.state) { _, newValue in
            if newValue == .saved { onClose() }
        }
        // A failed Save used to show nothing: surface it and let the user retry.
        .alert(
            "Could Not Save",
            isPresented: Binding(
                get: { model.isShowingSaveFailure },
                set: { model.isShowingSaveFailure = $0 })
        ) {
            Button("OK") { model.dismissSaveFailure() }
        } message: {
            Text(model.saveFailureMessage ?? "")
        }
    }

    // MARK: - Header

    private var header: some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text("Edit Photo")
                    .font(.headline)
                Text("Saves a new photo. Your original stays unchanged.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Picker("Crop Shape", selection: Binding(get: { model.aspect }, set: { model.setAspect($0) })) {
                ForEach(CropAspect.all, id: \.self) { Text($0.title).tag($0) }
            }
            .fixedSize()
            .disabled(!model.canEdit)
            .accessibilityIdentifier("editor.aspect")
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
    }

    // MARK: - Canvas (image + crop overlay)

    @ViewBuilder
    private var canvas: some View {
        ZStack {
            Color.black
            switch model.state {
            case .loading:
                ProgressView()
                    .controlSize(.large)
                    .tint(.white)
                    .accessibilityIdentifier("editor.loading")
            case .failed(let message) where model.sourceImage == nil:
                // A load failure (no image to edit): show the reason.
                failureView(message)
            default:
                if let previewImage, let imageSize = model.rotatedImageSize {
                    GeometryReader { geo in
                        let displayRect = Self.fittedRect(imageSize: imageSize, in: geo.size)
                        ZStack(alignment: .topLeading) {
                            Image(nsImage: previewImage)
                                .resizable()
                                .interpolation(.high)
                                .frame(width: displayRect.width, height: displayRect.height)
                                .position(x: displayRect.midX, y: displayRect.midY)
                                .accessibilityIdentifier("editor.image")
                            CropOverlay(displayRect: displayRect, crop: $model.normalizedCrop, aspect: model.cropAspect)
                                .disabled(!model.canEdit)
                        }
                        .frame(width: geo.size.width, height: geo.size.height)
                    }
                } else {
                    ProgressView().controlSize(.large).tint(.white)
                }
            }
            if model.state == .saving {
                savingOverlay
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var savingOverlay: some View {
        ZStack {
            Color.black.opacity(0.5)
            VStack(spacing: 10) {
                ProgressView().controlSize(.large).tint(.white)
                Text("Saving new photo…")
                    .foregroundStyle(.white)
                    .font(.callout)
            }
        }
        .accessibilityIdentifier("editor.saving")
    }

    private func failureView(_ message: String) -> some View {
        VStack(spacing: 12) {
            Image(systemName: "exclamationmark.triangle")
                .font(.system(size: 36))
                .foregroundStyle(.yellow)
            Text(message)
                .font(.callout)
                .foregroundStyle(.white.opacity(0.85))
                .multilineTextAlignment(.center)
                .accessibilityIdentifier("editor.failed")
            Button("Try Again") { Task { await load() } }
                .accessibilityIdentifier("editor.retry")
        }
        .padding(32)
    }

    // MARK: - Controls

    private var controls: some View {
        @Bindable var model = model
        return HStack(spacing: 12) {
            Button {
                model.rotateLeft()
            } label: {
                Label("Rotate Left", systemImage: "rotate.left")
            }
            .accessibilityIdentifier("editor.rotateLeft")
            .disabled(!model.canEdit)

            Button {
                model.rotateRight()
            } label: {
                Label("Rotate Right", systemImage: "rotate.right")
            }
            .accessibilityIdentifier("editor.rotateRight")
            .disabled(!model.canEdit)

            Button {
                model.flip()
            } label: {
                Label("Flip", systemImage: "arrow.left.and.right.righttriangle.left.righttriangle.right")
            }
            .help("Swap left and right")
            .accessibilityIdentifier("editor.flip")
            .disabled(!model.canEdit)

            Button {
                model.resetEdits()
            } label: {
                Label("Reset", systemImage: "arrow.uturn.backward")
            }
            .accessibilityIdentifier("editor.reset")
            .disabled(!model.canEdit || !model.hasEdits)

            Spacer()

            Button("Cancel", role: .cancel) {
                if model.requestClose() { onClose() }
            }
            .keyboardShortcut(.cancelAction)
            .disabled(model.state == .saving)
            .accessibilityIdentifier("editor.cancel")
            // Here and not beside the "Could Not Save" alert: one view shows
            // only one of its alerts.
            .alert("Discard your changes?", isPresented: $model.isAskingToDiscard) {
                Button("Discard Changes", role: .destructive) {
                    model.cancel()
                    onClose()
                }
                Button("Keep Editing", role: .cancel) {}
            } message: {
                Text(PhotoEditorModel.discardText)
            }

            Button("Save as New Photo") {
                Task { await model.save(onSaved: onSaved) }
            }
            .buttonStyle(.borderedProminent)
            .keyboardShortcut(.defaultAction)
            .disabled(!model.canEdit || !model.hasEdits)
            .accessibilityIdentifier("editor.save")
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
    }

    // MARK: - Loading + preview

    /// Opens the photo, first time or again after a failure. An editor that is
    /// back after a sign in has its photo already.
    private func load() async {
        if model.sourceImage == nil { await model.load() }
        await updatePreview()
    }

    /// Recomputes `previewImage` from the source, off the main thread.
    private func updatePreview() async {
        guard let source = model.sourceImage else { return }
        let (steps, flipped) = (model.rotationSteps, model.isFlipped)
        let rotated = await Task.detached(priority: .userInitiated) {
            PhotoTransformRenderer.rotate(source, steps: steps, flipped: flipped)
        }.value
        // A later turn or flip may have finished first.
        if let rotated, steps == model.rotationSteps, flipped == model.isFlipped {
            previewImage = NSImage(cgImage: rotated, size: NSSize(width: rotated.width, height: rotated.height))
        }
    }

    /// Aspect-fit `imageSize` centered inside `container`, returning the
    /// displayed image rect in the container's coordinate space.
    static func fittedRect(imageSize: CGSize, in container: CGSize) -> CGRect {
        guard imageSize.width > 0, imageSize.height > 0, container.width > 0, container.height > 0 else {
            return CGRect(origin: .zero, size: container)
        }
        let scale = min(container.width / imageSize.width, container.height / imageSize.height)
        let w = imageSize.width * scale
        let h = imageSize.height * scale
        return CGRect(x: (container.width - w) / 2, y: (container.height - h) / 2, width: w, height: h)
    }
}

/// An adjustable crop rectangle drawn over the fitted image: a bright border
/// with four corner handles and an interior that moves the whole frame, by
/// dragging or with Tab and the arrow keys, plus a dimmed surround. The
/// selection is kept as a NORMALIZED rect (0...1, top-left origin) in the bound
/// `crop`, which is exactly what `CropRotateMath.pixelCropRect` consumes at
/// render time, so what the user frames is what gets saved.
struct CropOverlay: View {
    /// The displayed image rect (container coordinates) the crop sits within.
    let displayRect: CGRect
    @Binding var crop: CGRect
    /// The shape a corner keeps, see `CropAspect.fraction`.
    var aspect: CGFloat?

    /// The crop at the start of a drag.
    @State private var dragStart: CGRect?
    @Environment(\.isEnabled) private var isEnabled

    private let handleSize: CGFloat = 22
    /// One arrow key press, as a fraction of the photo's side.
    static let keyStep: CGFloat = 0.01

    /// The crop rectangle in container coordinates.
    private var pixelRect: CGRect {
        CGRect(
            x: displayRect.minX + crop.minX * displayRect.width,
            y: displayRect.minY + crop.minY * displayRect.height,
            width: crop.width * displayRect.width,
            height: crop.height * displayRect.height)
    }

    var body: some View {
        let pr = pixelRect
        ZStack(alignment: .topLeading) {
            dimming(around: pr)

            Rectangle()
                .stroke(Color.white, lineWidth: 1.5)
                .frame(width: pr.width, height: pr.height)
                .position(x: pr.midX, y: pr.midY)

            // Transparent hit area for moving the whole selection.
            movable(
                Rectangle().fill(Color.white.opacity(0.001)).frame(width: pr.width, height: pr.height),
                .all, "Crop area")
                .accessibilityIdentifier("editor.crop")
                .position(x: pr.midX, y: pr.midY)

            handle([.left, .top], "Upper left corner of the crop", at: CGPoint(x: pr.minX, y: pr.minY))
            handle([.right, .top], "Upper right corner of the crop", at: CGPoint(x: pr.maxX, y: pr.minY))
            handle([.left, .bottom], "Lower left corner of the crop", at: CGPoint(x: pr.minX, y: pr.maxY))
            handle([.right, .bottom], "Lower right corner of the crop", at: CGPoint(x: pr.maxX, y: pr.maxY))
        }
        .frame(width: displayRect.width, height: displayRect.height)
        // The ZStack is sized to the display rect, but its children are placed
        // in container coordinates; offset the whole thing back so those
        // positions land correctly relative to the parent.
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        // A drag that is cut off never reports its end.
        .onChange(of: isEnabled) { dragStart = nil }
    }

    /// Four dim bands filling the area inside `displayRect` but outside `pr`.
    private func dimming(around pr: CGRect) -> some View {
        let d = displayRect
        return ZStack(alignment: .topLeading) {
            dimBand(CGRect(x: d.minX, y: d.minY, width: d.width, height: max(pr.minY - d.minY, 0)))
            dimBand(CGRect(x: d.minX, y: pr.maxY, width: d.width, height: max(d.maxY - pr.maxY, 0)))
            dimBand(CGRect(x: d.minX, y: pr.minY, width: max(pr.minX - d.minX, 0), height: pr.height))
            dimBand(CGRect(x: pr.maxX, y: pr.minY, width: max(d.maxX - pr.maxX, 0), height: pr.height))
        }
    }

    private func dimBand(_ rect: CGRect) -> some View {
        Rectangle()
            .fill(Color.black.opacity(0.45))
            .frame(width: rect.width, height: rect.height)
            .position(x: rect.midX, y: rect.midY)
    }

    private func handle(_ edges: CropRotateMath.Edges, _ name: String, at point: CGPoint) -> some View {
        movable(
            Circle()
                .fill(Color.white)
                .frame(width: 12, height: 12)
                .overlay(Circle().stroke(Color.black.opacity(0.25), lineWidth: 1))
                // A larger invisible hit target than the visible dot.
                .frame(width: handleSize, height: handleSize),
            edges, name)
            .position(x: point.x, y: point.y)
    }

    /// Makes `part` move `edges` of the crop, by mouse and by arrow keys.
    private func movable(_ part: some View, _ edges: CropRotateMath.Edges, _ name: String) -> some View {
        part
            .contentShape(Rectangle())
            .focusable(interactions: .edit)
            .onKeyPress(
                keys: [.leftArrow, .rightArrow, .upArrow, .downArrow], phases: [.down, .repeat]
            ) { press in
                let (x, y): (CGFloat, CGFloat) = switch press.key {
                case .leftArrow: (-1, 0)
                case .rightArrow: (1, 0)
                case .upArrow: (0, -1)
                default: (0, 1)
                }
                crop = CropRotateMath.moved(
                    crop, edges: edges, dx: x * Self.keyStep, dy: y * Self.keyStep, aspect: aspect)
                return .handled
            }
            // Global, because the part moves under the pointer.
            .gesture(DragGesture(coordinateSpace: .global)
                .onChanged { value in
                    guard displayRect.width > 0, displayRect.height > 0 else { return }
                    let start = dragStart ?? crop
                    dragStart = start
                    crop = CropRotateMath.moved(
                        start, edges: edges, dx: value.translation.width / displayRect.width,
                        dy: value.translation.height / displayRect.height, aspect: aspect)
                }
                .onEnded { _ in dragStart = nil })
            .accessibilityElement()
            .accessibilityLabel(name)
            .accessibilityHint("Move it with the arrow keys.")
    }
}
