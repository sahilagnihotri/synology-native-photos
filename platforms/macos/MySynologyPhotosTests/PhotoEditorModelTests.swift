import Testing
import AppKit
import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers
import PhotosCore
import SwiftUI
@testable import MySynologyPhotos

/// Exercises the editor view-model's two safety-critical contracts against
/// `FakePhotosCore`: Save renders the edit and calls `saveEditedPhoto` with the
/// rendered bytes under a NEW `<base>-edited-<HHmmss>.jpg` filename, and Cancel
/// (and plain editing) never calls the core at all. The renderer is injected so
/// these assert on exact bytes without depending on real JPEG encoding.
@MainActor
struct PhotoEditorModelTests {
    private func makeImage(width: Int = 8, height: Int = 8) -> CGImage {
        let ctx = CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        return ctx.makeImage()!
    }

    private func makeAsset(filename: String) -> Asset {
        Asset(
            id: 1, unitId: 10, cacheKey: "CK", filename: filename, mediaKind: .photo,
            takenAt: nil, addedAt: nil, width: 100, height: 60, fileSize: nil,
            space: .personal, serverVersion: nil)
    }

    private func makeModel(
        filename: String = "sunset.HEIC",
        render: @escaping (Int, Bool, CGRect) async throws -> Data = { _, _, _ in Data([0x01, 0x02, 0x03]) }
    ) -> (PhotoEditorModel, FakePhotosCore) {
        let fake = FakePhotosCore()
        let model = PhotoEditorModel(
            asset: makeAsset(filename: filename),
            space: .personal,
            client: PhotosCoreClient(core: fake),
            originalCache: OriginalImageCache(
                cacheDir: FileManager.default.temporaryDirectory.appendingPathComponent("editor-unused"),
                ramLimitBytes: 0, diskLimitBytes: 0),
            render: render,
            now: { Date(timeIntervalSince1970: 0) })
        return (model, fake)
    }

    @Test func saveUploadsRenderedBytesUnderANewEditedFilename() async {
        let rendered = Data([0xAA, 0xBB, 0xCC, 0xDD])
        let (model, fake) = makeModel(render: { _, _, _ in rendered })
        model.setSourceImage(makeImage())
        model.rotateRight()

        var refreshed = false
        await model.save { refreshed = true }

        #expect(fake.saveEditedPhotoCallCount == 1)
        #expect(fake.lastSaveEditedPhotoJpeg == rendered)
        // A NEW filename derived from the original, never the original itself.
        let name = fake.lastSaveEditedPhotoFilename
        #expect(name?.hasPrefix("sunset-edited-") == true)
        #expect(name?.hasSuffix(".jpg") == true)
        #expect(name != "sunset.HEIC")
        #expect(refreshed)
        #expect(model.state == .saved)
    }

    @Test func cancelMakesZeroCoreCalls() {
        let (model, fake) = makeModel()
        model.setSourceImage(makeImage())
        model.rotateRight()
        model.rotateLeft()
        model.cancel()
        #expect(fake.saveEditedPhotoCallCount == 0)
    }

    // MARK: - Closing and quitting

    @Test func closingAsksOnlyWhenThereAreUnsavedEdits() {
        let (model, _) = makeModel()
        #expect(model.requestClose(), "nothing to lose while the photo loads")
        model.setSourceImage(makeImage())
        #expect(model.requestClose())
        #expect(!model.isAskingToDiscard)

        model.rotateRight()
        #expect(!model.requestClose())
        #expect(model.isAskingToDiscard)
        #expect(model.hasEdits, "the question itself drops nothing")

        model.isAskingToDiscard = false
        model.cancel()
        #expect(model.requestClose())
    }

    /// Runs `check` in the middle of a save, before the upload.
    private func duringASave(_ check: @escaping @MainActor (PhotoEditorModel) -> Void) async -> PhotoEditorModel {
        let box = ModelBox()
        let (model, _) = makeModel(render: { _, _, _ in
            await MainActor.run { check(box.model!) }
            return Data([1])
        })
        box.model = model
        model.setSourceImage(makeImage())
        model.normalizedCrop = CGRect(x: 0, y: 0, width: 0.5, height: 1)
        model.rotateRight()
        await model.save { }
        return model
    }

    @MainActor private final class ModelBox { var model: PhotoEditorModel? }

    @Test func nothingClosesOrChangesTheEditorDuringASave() async {
        var checked = false
        let model = await duringASave { model in
            checked = true
            let (steps, crop) = (model.rotationSteps, model.normalizedCrop)
            #expect(!model.canEdit)
            #expect(!model.requestClose())
            #expect(!model.isAskingToDiscard)
            model.rotateLeft()
            model.flip()
            model.resetEdits()
            model.cancel()
            #expect(model.rotationSteps == steps && model.normalizedCrop == crop && !model.isFlipped)
        }
        #expect(checked)
        #expect(model.state == .saved)
        #expect(model.requestClose(), "the edits are saved, so there is nothing to ask")
    }

    @Test func aSecondSaveDuringASaveUploadsNothing() async {
        let box = ModelBox()
        let (model, fake) = makeModel(render: { steps, _, _ in
            if steps == 1, let model = box.model {
                box.model = nil
                await model.save { }
            }
            return Data([1])
        })
        box.model = model
        model.setSourceImage(makeImage())
        model.rotateRight()
        await model.save { }
        #expect(fake.saveEditedPhotoCallCount == 1)
    }

    /// The delegate with its alert replaced: records the questions and answers
    /// each with `firstButton`.
    private func quit(_ editor: PhotoEditorModel?, firstButton: Bool) -> (reply: NSApplication.TerminateReply, asked: [String]) {
        let quitGuard = EditorQuitGuard()
        var asked: [String] = []
        quitGuard.ask = { _, _, buttons in
            asked.append(buttons[0])
            return firstButton
        }
        let before = EditorQuitGuard.openEditor
        EditorQuitGuard.openEditor = editor
        defer { EditorQuitGuard.openEditor = before }
        return (quitGuard.applicationShouldTerminate(NSApplication.shared), asked)
    }

    @Test func quittingAsksOnlyWhenThereAreUnsavedEdits() {
        #expect(quit(nil, firstButton: true) == (.terminateNow, []))
        let (model, _) = makeModel()
        model.setSourceImage(makeImage())
        #expect(quit(model, firstButton: true) == (.terminateNow, []))
        model.rotateRight()
        #expect(quit(model, firstButton: true) == (.terminateCancel, ["Keep Editing"]))
        #expect(quit(model, firstButton: false) == (.terminateNow, ["Keep Editing"]))
    }

    /// After a lost session the editor is not on screen, but Quit would still
    /// drop its edits. Nothing else may wait for it.
    @Test func quittingAlsoAsksForAnEditorThatIsNotOnScreen() async {
        // Set only without an `await`: other tests look at it too.
        let before = EditorQuitGuard.keptEditors
        let (untouched, _) = makeModel()
        untouched.setSourceImage(makeImage())
        EditorQuitGuard.keptEditors = { [untouched] }
        #expect(quit(nil, firstButton: true) == (.terminateNow, []))
        let (edited, _) = makeModel()
        edited.setSourceImage(makeImage())
        edited.rotateRight()
        EditorQuitGuard.keptEditors = { [untouched, edited] }
        #expect(quit(nil, firstButton: true) == (.terminateCancel, ["Keep Editing"]))
        #expect(quit(untouched, firstButton: false) == (.terminateNow, ["Keep Editing"]))

        let open = EditorQuitGuard.openEditor
        EditorQuitGuard.openEditor = nil
        #expect(EditorQuitGuard.mayCloseEditor())
        EditorQuitGuard.openEditor = open
        #expect(!edited.isAskingToDiscard)

        EditorQuitGuard.keptEditors = before

        var reply: NSApplication.TerminateReply?
        _ = await duringASave { saving in
            EditorQuitGuard.keptEditors = { [saving] }
            reply = self.quit(nil, firstButton: false).reply
            EditorQuitGuard.keptEditors = before
        }
        #expect(reply == .terminateCancel)
    }

    /// Another sign in while the photo is still being rendered: it must not
    /// land in that account, and the edits stay.
    @Test func anEditIsNotUploadedAfterAnotherSignIn() async {
        let fake = FakePhotosCore()
        let client = PhotosCoreClient(core: fake)
        let model = PhotoEditorModel(
            asset: makeAsset(filename: "sunset.HEIC"), space: .personal, client: client,
            originalCache: OriginalImageCache(
                cacheDir: FileManager.default.temporaryDirectory.appendingPathComponent("editor-unused"),
                ramLimitBytes: 0, diskLimitBytes: 0),
            render: { _, _, _ in
                client.sessionWatch.advance()
                return Data([1])
            })
        model.setSourceImage(makeImage())
        model.rotateRight()
        await model.save { }
        #expect(fake.saveEditedPhotoCallCount == 0)
        #expect(model.saveFailureMessage != nil)
        #expect(model.hasUnsavedEdits)
    }

    /// The test host is the real app, so this is its real delegate.
    @Test func theAppUsesTheQuitGuard() {
        #expect(EditorQuitGuard.isInstalled)
    }

    /// What the sidebar asks before it takes the viewer and editor away.
    @Test func anotherSidebarRowWaitsForUnsavedEdits() {
        let before = EditorQuitGuard.openEditor
        defer { EditorQuitGuard.openEditor = before }
        EditorQuitGuard.openEditor = nil
        #expect(EditorQuitGuard.mayCloseEditor())
        let (model, _) = makeModel()
        model.setSourceImage(makeImage())
        EditorQuitGuard.openEditor = model
        #expect(EditorQuitGuard.mayCloseEditor())
        model.rotateRight()
        #expect(!EditorQuitGuard.mayCloseEditor())
        #expect(model.isAskingToDiscard)
    }

    @Test func quittingWaitsForASave() async {
        var result: (reply: NSApplication.TerminateReply, asked: [String])?
        let model = await duringASave { result = self.quit($0, firstButton: false) }
        #expect(result?.reply == .terminateCancel)
        #expect(result?.asked == ["OK"])
        #expect(quit(model, firstButton: true) == (.terminateNow, []))
    }

    /// Without this AppKit refuses to quit and the question never comes. With
    /// no delegate to ask it, the refusal is what protects the edits.
    @Test(arguments: [true, false]) func theEditorLetsQuitThroughOnlyWhenItIsGuarded(guarded: Bool) {
        let window = NSWindow(
            contentRect: CGRect(x: 0, y: 0, width: 50, height: 50), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        #expect(window.preventsApplicationTerminationWhenModal)
        window.contentView = NSHostingView(rootView: EditorQuitAccess(isGuarded: guarded))
        window.contentView?.layoutSubtreeIfNeeded()
        #expect(window.preventsApplicationTerminationWhenModal == !guarded)
    }

    // MARK: - Turning

    @Test func aTurnKeepsTheCropAndTurningBackRestoresIt() {
        let (model, _) = makeModel()
        model.setSourceImage(makeImage())
        let crop = CGRect(x: 0, y: 0, width: 0.25, height: 0.5)
        model.normalizedCrop = crop
        model.rotateRight()
        #expect(model.normalizedCrop == CGRect(x: 0.5, y: 0, width: 0.5, height: 0.25))
        model.rotateLeft()
        #expect(model.normalizedCrop == crop)
        model.rotateLeft()
        #expect(model.normalizedCrop == CGRect(x: 0, y: 0.75, width: 0.5, height: 0.25))
    }

    // MARK: - Flipping

    @Test func aFlipIsAnEditThatTakesTheCropAlongAndASecondOneUndoesIt() {
        let (model, _) = makeModel()
        model.flip()
        #expect(!model.isFlipped, "there is no photo yet")
        model.setSourceImage(makeImage())
        model.flip()
        #expect(model.hasEdits)
        model.flip()
        #expect(!model.hasEdits)
        model.normalizedCrop = CGRect(x: 0, y: 0.25, width: 0.25, height: 0.5)
        model.flip()
        #expect(model.normalizedCrop == CGRect(x: 0.75, y: 0.25, width: 0.25, height: 0.5))
        model.resetEdits()
        #expect(!model.hasEdits && !model.isFlipped)
    }

    /// Each button acts on what is on screen, in any order.
    @Test(arguments: [
        "F", "RF", "FR", "FL", "RFR", "FRR", "RRF", "LFRF", "RFLFR", "FRFL",
    ]) func anyOrderOfButtonsShowsWhatEachOneDid(buttons: String) throws {
        var expected: [[UInt8]] = [[10, 50, 90], [130, 170, 210]]
        let source = try pixelImage(expected)
        let (model, _) = makeModel()
        model.setSourceImage(source)
        func turn() { let old = expected; expected = (0..<old[0].count).map { x in old.reversed().map { $0[x] } } }
        for button in buttons {
            switch button {
            case "R": model.rotateRight(); turn()
            case "L": model.rotateLeft(); turn(); turn(); turn()
            default: model.flip(); expected = expected.map { $0.reversed() }
            }
        }
        let shown = try #require(PhotoTransformRenderer.rotate(
            source, steps: model.rotationSteps, flipped: model.isFlipped))
        #expect(try pixelRows(shown) == expected)
        #expect(model.rotatedImageSize == CGSize(width: expected[0].count, height: expected.count))
    }

    // MARK: - Crop shape

    private func pixels(_ model: PhotoEditorModel) -> CGSize {
        CropRotateMath.pixelCropRect(normalized: model.normalizedCrop, in: model.rotatedImageSize!).size
    }

    @Test func aShapeFramesAsMuchAsFitsAndFreeKeepsTheFrame() {
        let (model, _) = makeModel()
        model.setAspect(.ratio(1, 1))
        #expect(model.aspect == .free, "there is no photo yet")
        model.setSourceImage(makeImage(width: 120, height: 80))
        #expect(model.cropAspect == nil)
        model.setAspect(.original)
        #expect(!model.hasEdits)
        model.setAspect(.ratio(1, 1))
        #expect(pixels(model) == CGSize(width: 80, height: 80))
        #expect(model.hasEdits)
        model.setAspect(.ratio(16, 9))
        #expect(pixels(model) == CGSize(width: 120, height: 68))
        model.setAspect(.ratio(9, 16))
        #expect(pixels(model) == CGSize(width: 45, height: 80))
        let crop = model.normalizedCrop
        model.setAspect(.free)
        #expect(model.normalizedCrop == crop)
        #expect(model.cropAspect == nil)
        model.setAspect(.ratio(4, 3))
        model.resetEdits()
        #expect(model.aspect == .free && !model.hasEdits)
    }

    /// A 3:2 frame on a photo that is turned is a 2:3 frame around the same
    /// pixels, and a corner keeps it. Chosen after the turn, 3:2 is 3:2 on screen.
    @Test func aShapeIsRightOnATurnedPhoto() throws {
        let (model, _) = makeModel()
        model.setSourceImage(makeImage(width: 400, height: 300))
        model.setAspect(.ratio(3, 2))
        #expect(pixels(model) == CGSize(width: 400, height: 267))
        model.rotateRight()
        #expect(model.aspect == .ratio(2, 3))
        #expect(pixels(model) == CGSize(width: 267, height: 400))
        model.normalizedCrop = CropRotateMath.moved(
            model.normalizedCrop, edges: [.right, .bottom], dx: -0.25, dy: -0.25, aspect: model.cropAspect)
        let size = pixels(model)
        #expect(size.height < 400 && abs(size.width * 3 - size.height * 2) <= 2.5, "\(size)")
        model.setAspect(.ratio(3, 2))
        #expect(pixels(model) == CGSize(width: 300, height: 200))
        model.rotateLeft()
        #expect(pixels(model) == CGSize(width: 200, height: 300))
        model.setAspect(.original)
        #expect(model.normalizedCrop == CropRotateMath.fullCrop)
    }

    // MARK: - Keyboard

    /// Puts the overlay in a window, goes to each part and presses the right
    /// and the down arrow there. Every part must move its own edges.
    @Test func everyPartOfTheCropFrameMovesWithTheArrowKeys() async throws {
        struct Host: View {
            @Bindable var model: PhotoEditorModel
            var body: some View {
                CropOverlay(displayRect: CGRect(x: 0, y: 0, width: 400, height: 400), crop: $model.normalizedCrop)
            }
        }
        let (model, _) = makeModel()
        let start = CGRect(x: 0.2, y: 0.2, width: 0.5, height: 0.5)
        model.normalizedCrop = start
        let window = NSWindow(
            contentRect: CGRect(x: 0, y: 0, width: 400, height: 400), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: Host(model: model))
        window.orderFront(nil)
        defer { window.close() }

        func press(_ character: Int, _ code: UInt16) async throws {
            let text = String(UnicodeScalar(character)!)
            for type in [NSEvent.EventType.keyDown, .keyUp] {
                let made = NSEvent.keyEvent(
                    with: type, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                    windowNumber: window.windowNumber, context: nil, characters: text,
                    charactersIgnoringModifiers: text, isARepeat: false, keyCode: code)
                let event = try #require(made)
                window.sendEvent(event)
            }
            try await Task.sleep(for: .milliseconds(50))
        }

        try await Task.sleep(for: .milliseconds(100))
        var moved: Set<String> = []
        for _ in 0..<5 {
            // What Tab does. SwiftUI ignores a made up Tab event, in text fields too.
            window.selectNextKeyView(nil)
            model.normalizedCrop = start
            try await Task.sleep(for: .milliseconds(50))
            try await press(NSRightArrowFunctionKey, 124)
            try await press(NSDownArrowFunctionKey, 125)
            func side(_ now: CGFloat, _ before: CGFloat) -> Int { Int(((now - before) * 100).rounded()) }
            moved.insert([
                side(model.normalizedCrop.minX, start.minX), side(model.normalizedCrop.minY, start.minY),
                side(model.normalizedCrop.maxX, start.maxX), side(model.normalizedCrop.maxY, start.maxY),
            ].map(String.init).joined(separator: " "))
        }
        #expect(moved == ["1 1 1 1", "1 1 0 0", "0 1 1 0", "1 0 0 1", "0 0 1 1"])
    }

    @Test func editingWithoutSavingMakesZeroCoreCalls() {
        // Loading the original and adjusting crop/rotation must never reach the
        // core: only an explicit Save uploads anything.
        let (model, fake) = makeModel()
        model.setSourceImage(makeImage())
        model.normalizedCrop = CGRect(x: 0.1, y: 0.1, width: 0.8, height: 0.8)
        model.rotateRight()
        #expect(fake.saveEditedPhotoCallCount == 0)
    }

    @Test func saveWithoutALoadedImageMakesNoCoreCall() async {
        let (model, fake) = makeModel()
        // No setSourceImage → still loading.
        await model.save { }
        #expect(fake.saveEditedPhotoCallCount == 0)
    }

    @Test func saveSurfacesCoreErrorAndDoesNotRefresh() async {
        let (model, fake) = makeModel()
        fake.saveEditedPhotoResult = .failure(.Network(message: "dropped"))
        model.setSourceImage(makeImage())
        model.rotateRight()

        var refreshed = false
        await model.save { refreshed = true }

        #expect(fake.saveEditedPhotoCallCount == 1)
        #expect(!refreshed)
        if case .failed = model.state {} else {
            Issue.record("expected .failed state, got \(model.state)")
        }
    }

    /// R4-11: a failed Save while an image is loaded must expose a message the
    /// view can show (the canvas only showed one for a failed LOAD), and
    /// dismissing it returns to the editable state.
    @Test func aFailedSaveExposesAUserVisibleMessageUntilDismissed() async {
        let (model, fake) = makeModel()
        fake.saveEditedPhotoResult = .failure(.Network(message: "dropped"))
        model.setSourceImage(makeImage())
        model.rotateRight()
        #expect(model.saveFailureMessage == nil)

        await model.save { }

        #expect(model.saveFailureMessage?.contains("dropped") == true)
        model.dismissSaveFailure()
        #expect(model.saveFailureMessage == nil)
        #expect(model.state == .ready, "the user can retry after dismissing")
    }

    /// 465d445: the alert binding is true exactly while a failed Save is
    /// showing, and writing false acknowledges it.
    @Test func theSaveFailureAlertBindingTracksTheFailureAndDismisses() async {
        let (model, fake) = makeModel()
        fake.saveEditedPhotoResult = .failure(.Network(message: "dropped"))
        model.setSourceImage(makeImage())
        model.rotateRight()
        #expect(model.isShowingSaveFailure == false)
        await model.save { }
        #expect(model.isShowingSaveFailure == true)
        model.isShowingSaveFailure = true
        #expect(model.isShowingSaveFailure == true, "writing true must not dismiss")
        model.isShowingSaveFailure = false
        #expect(model.isShowingSaveFailure == false)
        #expect(model.state == .ready)
    }

    /// R4-12: the edited name carries the date as well as the time, so two
    /// edits of the same photo on different days cannot collide.
    @Test func editedFilenameIncludesTheDate() {
        var parts = DateComponents()
        parts.year = 2026; parts.month = 11; parts.day = 26
        parts.hour = 10; parts.minute = 10; parts.second = 10
        let day1 = Calendar.current.date(from: parts)!
        parts.day = 27
        let day2 = Calendar.current.date(from: parts)!
        let a = PhotoEditorModel.editedFilename(originalFilename: "IMG_1.heic", date: day1)
        let b = PhotoEditorModel.editedFilename(originalFilename: "IMG_1.heic", date: day2)
        #expect(a == "IMG_1-edited-20261126-101010.jpg")
        #expect(a != b)
    }

    @Test func hasEditsIsFalseUntilRotatedOrCropped() {
        let (model, _) = makeModel()
        model.setSourceImage(makeImage())
        #expect(!model.hasEdits)
        model.rotateRight()
        #expect(model.hasEdits)
        model.resetEdits()
        #expect(!model.hasEdits)
        model.normalizedCrop = CGRect(x: 0, y: 0, width: 0.5, height: 1)
        #expect(model.hasEdits)
    }

    @Test func editedFilenameStructureAndSanitization() {
        let name = PhotoEditorModel.editedFilename(originalFilename: "IMG_1234.JPG", date: Date(timeIntervalSince1970: 0))
        #expect(name.hasPrefix("IMG_1234-edited-"))
        #expect(name.hasSuffix(".jpg"))
        // The stamp between the prefix and ".jpg" is yyyyMMdd-HHmmss: date and
        // time, fifteen characters, digits around one hyphen (R4-12 changed this
        // from a bare six digit time of day).
        let stamp = String(name.dropFirst("IMG_1234-edited-".count).dropLast(".jpg".count))
        #expect(stamp.count == 15)
        let digits = stamp.filter { $0 != "-" }
        #expect(digits.count == 14)
        let allDigits = digits.allSatisfy { $0.isNumber }
        #expect(allDigits)
        // An empty original name falls back to a safe placeholder base.
        let fallback = PhotoEditorModel.editedFilename(originalFilename: "", date: Date(timeIntervalSince1970: 0))
        #expect(fallback.hasPrefix("photo-edited-"))
    }
}

/// The editor must read its source through the shared `OriginalImageCache`, so a
/// second editor open for the same asset never downloads again, and it must
/// never alter the cached original (edits are non destructive).
struct PhotoEditorSourceLoadTests {
    private func writePNG() throws -> String {
        let ctx = CGContext(
            data: nil, width: 16, height: 12, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        ctx.setFillColor(CGColor(red: 1, green: 0, blue: 0, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: 16, height: 12))
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("editor-src-\(UUID()).png")
        let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil)!
        CGImageDestinationAddImage(dest, ctx.makeImage()!, nil)
        CGImageDestinationFinalize(dest)
        return url.path
    }

    private func asset(filename: String = "sunset.png", takenAt: Int64? = nil) -> Asset {
        Asset(
            id: 1, unitId: 10, cacheKey: "CK-editor", filename: filename, mediaKind: .photo,
            takenAt: takenAt, addedAt: nil, width: 16, height: 12, fileSize: nil,
            space: .personal, serverVersion: nil)
    }

    /// An editor on a cache of its own in a temporary folder. The fake NAS
    /// serves the file at `src`.
    @MainActor
    private func editor(
        _ asset: Asset, src: String, diskLimitBytes: Int = 100_000_000
    ) -> (model: PhotoEditorModel, fake: FakePhotosCore, cache: OriginalImageCache, dir: URL) {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("editor-cache-\(UUID().uuidString)", isDirectory: true)
        let cache = OriginalImageCache(cacheDir: dir, ramLimitBytes: 100_000_000, diskLimitBytes: diskLimitBytes)
        let fake = FakePhotosCore()
        fake.downloadResult = .success(src)
        let model = PhotoEditorModel(
            asset: asset, space: .personal, client: PhotosCoreClient(core: fake), originalCache: cache)
        return (model, fake, cache, dir)
    }

    private func properties(_ jpeg: Data?) throws -> [CFString: Any] {
        let data = try #require(jpeg)
        let out = try #require(CGImageSourceCreateWithData(data as CFData, nil))
        return try #require(CGImageSourceCopyPropertiesAtIndex(out, 0, nil) as? [CFString: Any])
    }

    @Test func theShapesHaveTheirUsualNames() {
        #expect(CropAspect.all.map(\.title)
            == ["Free", "Original", "Square", "4:3", "3:2", "16:9", "3:4", "2:3", "9:16"])
    }

    /// The editor comes back after a sign in, with its edits. Another load
    /// could fail, and would look like a failed save.
    @MainActor
    @Test func anEditorShownAgainDoesNotLoadItsPhotoAgain() async throws {
        let src = FileManager.default.temporaryDirectory.appendingPathComponent("editor-again-\(UUID()).png")
        let dest = try #require(CGImageDestinationCreateWithURL(
            src as CFURL, UTType.png.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(dest, try pixelImage(Array(repeating: Array(repeating: 255, count: 64), count: 48)), nil)
        #expect(CGImageDestinationFinalize(dest))
        let (model, fake, cache, dir) = editor(asset(), src: src.path)
        let before = EditorQuitGuard.openEditor
        let window = NSWindow(
            contentRect: CGRect(x: 0, y: 0, width: 800, height: 600), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer {
            window.contentView = nil
            window.close()
            EditorQuitGuard.openEditor = before
            try? FileManager.default.removeItem(at: dir)
            try? FileManager.default.removeItem(at: src)
        }
        await model.load()
        model.rotateRight()
        await cache.clear()
        fake.downloadResult = .failure(.Network(message: "gone"))
        let host = NSHostingView(rootView: PhotoEditorView(model: model, onClose: {}, onSaved: {}))
        window.contentView = host
        window.orderFront(nil)
        // The photo is drawn only after the view is done with loading.
        func isShown() -> Bool {
            guard let bitmap = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { return false }
            host.cacheDisplay(in: host.bounds, to: bitmap)
            let color = bitmap.colorAt(x: bitmap.pixelsWide / 2, y: bitmap.pixelsHigh * 2 / 5)
            return (color?.usingColorSpace(.sRGB)?.redComponent ?? 0) > 0.5
        }
        await waitUntil { isShown() }
        #expect(isShown())
        #expect(model.state == .ready)
        #expect(model.rotationSteps == 1)
        #expect(fake.downloadOriginalCallCount == 1)
    }

    /// The real editor in a window: an arrow key on a corner keeps the shape.
    @MainActor
    @Test func theFrameOnScreenKeepsItsShape() async throws {
        let src = try writePNG()
        let (model, _, _, dir) = editor(asset(), src: src)
        let before = EditorQuitGuard.openEditor
        let window = NSWindow(
            contentRect: CGRect(x: 0, y: 0, width: 800, height: 600), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer {
            window.contentView = nil
            window.close()
            EditorQuitGuard.openEditor = before
            try? FileManager.default.removeItem(at: dir)
            try? FileManager.default.removeItem(atPath: src)
        }
        window.contentView = NSHostingView(rootView: PhotoEditorView(model: model, onClose: {}, onSaved: {}))
        window.orderFront(nil)
        for _ in 0..<500 where !model.canEdit { try await Task.sleep(for: .milliseconds(10)) }
        try #require(model.canEdit)
        model.setAspect(.ratio(1, 1))
        try await Task.sleep(for: .milliseconds(300))
        let square = model.normalizedCrop

        // Every part of the frame in turn; only the corners change its size.
        var sizes: Set<CGFloat> = []
        for _ in 0..<12 {
            window.selectNextKeyView(nil)
            model.normalizedCrop = square
            try await Task.sleep(for: .milliseconds(50))
            let left = String(UnicodeScalar(NSLeftArrowFunctionKey)!)
            for type in [NSEvent.EventType.keyDown, .keyUp] {
                window.sendEvent(try #require(NSEvent.keyEvent(
                    with: type, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                    windowNumber: window.windowNumber, context: nil, characters: left,
                    charactersIgnoringModifiers: left, isARepeat: false, keyCode: 123)))
            }
            try await Task.sleep(for: .milliseconds(50))
            let crop = model.normalizedCrop
            #expect(abs(crop.width * 16 - crop.height * 12) < 1e-6, "still square: \(crop)")
            sizes.insert(crop.width)
        }
        #expect(sizes.count > 1, "a corner was among them")
    }

    @MainActor
    @Test func openingAndSavingDownloadsOnceAndOnlyReadsTheOriginal() async throws {
        let src = try writePNG()
        let before = try Data(contentsOf: URL(fileURLWithPath: src))
        let (model, fake, cache, dir) = editor(asset(), src: src)
        defer {
            try? FileManager.default.removeItem(at: dir)
            try? FileManager.default.removeItem(atPath: src)
        }
        await model.load()
        await model.load()
        #expect(model.sourceImage?.width == 16 && model.sourceImage?.height == 12)
        model.rotateRight()
        await model.save { }
        #expect(model.state == .saved)
        #expect(fake.downloadOriginalCallCount == 1)
        let cachedURL = try #require(await cache.cachedFileURL(cacheKey: OriginalKey.of(asset(), in: .personal), preferredFilename: "sunset.png"))
        #expect(try Data(contentsOf: cachedURL) == before)
        #expect(try Data(contentsOf: URL(fileURLWithPath: src)) == before)
    }

    /// A photo that did not open says why, and opens on the next try.
    @MainActor
    @Test func aFailedLoadSaysWhyAndCanBeRetried() async throws {
        let src = try writePNG()
        let (model, fake, _, dir) = editor(asset(), src: src)
        defer {
            try? FileManager.default.removeItem(at: dir)
            try? FileManager.default.removeItem(atPath: src)
        }
        fake.downloadResult = .failure(.Network(message: "dropped"))
        await model.load()
        #expect(model.state == .failed(CoreError.Network(message: "dropped").userMessage))
        #expect(model.saveFailureMessage == nil)
        fake.downloadResult = .success(src)
        await model.load()
        #expect(model.state == .ready)
        #expect(model.sourceImage != nil)
    }

    /// A 40x20 Display P3 JPEG as a phone writes it: orientation 6, a capture
    /// date, a location and an embedded thumbnail.
    private func writePhoneJPEG(width: Int = 40, height: Int = 20) throws -> String {
        let ctx = CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpace(name: CGColorSpace.displayP3)!,
            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
        ctx.setFillColor(CGColor(red: 1, green: 0, blue: 0, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("editor-phone-\(UUID()).jpg")
        let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.jpeg.identifier as CFString, 1, nil)!
        CGImageDestinationAddImage(dest, ctx.makeImage()!, [
            kCGImagePropertyOrientation: 6,
            kCGImagePropertyExifDictionary: [kCGImagePropertyExifDateTimeOriginal: "2019:07:08 09:10:11"],
            kCGImagePropertyGPSDictionary: [
                kCGImagePropertyGPSLatitude: 59.5, kCGImagePropertyGPSLatitudeRef: "N",
            ],
            kCGImageDestinationEmbedThumbnail: true,
        ] as CFDictionary)
        #expect(CGImageDestinationFinalize(dest))
        return url.path
    }

    /// R4-9, the whole path: cache, decode, rotate, save. The upload must carry
    /// the original's profile, date and place, at the original's pixel count.
    @MainActor
    @Test func savedCopyKeepsProfileDateAndPlaceOfTheOriginal() async throws {
        let src = try writePhoneJPEG()
        let (model, fake, _, dir) = editor(asset(filename: "phone.jpg"), src: src)
        defer {
            try? FileManager.default.removeItem(at: dir)
            try? FileManager.default.removeItem(atPath: src)
        }
        await model.load()
        // Orientation 6 makes the 40x20 file a 20x40 picture, and it is not upscaled.
        #expect(model.sourceImage?.width == 20 && model.sourceImage?.height == 40)
        model.rotateRight()
        await model.save { }

        let props = try properties(fake.lastSaveEditedPhotoJpeg)
        #expect(props[kCGImagePropertyProfileName] as? String == "Display P3")
        #expect(props[kCGImagePropertyPixelWidth] as? Int == 40)
        #expect(props[kCGImagePropertyPixelHeight] as? Int == 20)
        #expect((props[kCGImagePropertyOrientation] as? Int ?? 1) == 1)
        let exif = props[kCGImagePropertyExifDictionary] as? [CFString: Any]
        #expect(exif?[kCGImagePropertyExifDateTimeOriginal] as? String == "2019:07:08 09:10:11")
        let gps = props[kCGImagePropertyGPSDictionary] as? [CFString: Any]
        #expect(gps?[kCGImagePropertyGPSLatitude] as? Double == 59.5)
    }

    /// The whole path of a flip: what is uploaded is the mirrored photo, and the
    /// original file stays as it was.
    @MainActor
    @Test func aFlippedPhotoIsUploadedMirroredAndTheOriginalStays() async throws {
        // Black on the left, white on the right.
        let space = try #require(CGColorSpace(name: CGColorSpace.genericGrayGamma2_2))
        func context(_ width: Int, _ height: Int) throws -> CGContext {
            try #require(CGContext(
                data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width, space: space,
                bitmapInfo: CGImageAlphaInfo.none.rawValue))
        }
        let ctx = try context(64, 32)
        ctx.setFillColor(gray: 1, alpha: 1)
        ctx.fill(CGRect(x: 32, y: 0, width: 32, height: 32))
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("editor-flip-\(UUID()).png")
        let dest = try #require(CGImageDestinationCreateWithURL(
            url as CFURL, UTType.png.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(dest, try #require(ctx.makeImage()), nil)
        #expect(CGImageDestinationFinalize(dest))
        let before = try Data(contentsOf: url)
        let (model, fake, _, dir) = editor(asset(), src: url.path)
        defer {
            try? FileManager.default.removeItem(at: dir)
            try? FileManager.default.removeItem(at: url)
        }
        await model.load()
        model.flip()
        await model.save { }

        #expect(fake.saveEditedPhotoCallCount == 1)
        #expect(fake.lastSaveEditedPhotoFilename != "sunset.png")
        let data = try #require(fake.lastSaveEditedPhotoJpeg)
        let source = try #require(CGImageSourceCreateWithData(data as CFData, nil))
        let out = try context(64, 32)
        out.draw(try #require(CGImageSourceCreateImageAtIndex(source, 0, nil)), in: CGRect(x: 0, y: 0, width: 64, height: 32))
        let bytes = try #require(out.data).assumingMemoryBound(to: UInt8.self)
        #expect(bytes[16 * 64 + 8] > 240 && bytes[16 * 64 + 56] < 15, "white is on the left now")
        #expect(try Data(contentsOf: url) == before)
    }

    /// What the editor draws: black on the left and white on the right, and the
    /// other way round after the button.
    @MainActor
    @Test func theEditorShowsTheFlip() async throws {
        let row = [UInt8](repeating: 0, count: 32) + [UInt8](repeating: 255, count: 32)
        let src = FileManager.default.temporaryDirectory.appendingPathComponent("editor-shown-\(UUID()).png")
        let dest = try #require(CGImageDestinationCreateWithURL(
            src as CFURL, UTType.png.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(dest, try pixelImage(Array(repeating: row, count: 32)), nil)
        #expect(CGImageDestinationFinalize(dest))
        let (model, _, _, dir) = editor(asset(), src: src.path)
        let before = EditorQuitGuard.openEditor
        let window = NSWindow(
            contentRect: CGRect(x: 0, y: 0, width: 800, height: 600), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer {
            window.contentView = nil
            window.close()
            EditorQuitGuard.openEditor = before
            try? FileManager.default.removeItem(at: dir)
            try? FileManager.default.removeItem(at: src)
        }
        let host = NSHostingView(rootView: PhotoEditorView(model: model, onClose: {}, onSaved: {}))
        window.contentView = host
        window.orderFront(nil)
        // A quarter from the left and from the right, above the middle.
        func sides() -> [Bool] {
            guard let bitmap = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { return [] }
            host.cacheDisplay(in: host.bounds, to: bitmap)
            return [1, 3].map {
                let color = bitmap.colorAt(x: bitmap.pixelsWide * $0 / 4, y: bitmap.pixelsHigh * 2 / 5)
                return (color?.usingColorSpace(.sRGB)?.redComponent ?? 0) > 0.5
            }
        }
        await waitUntil { sides() == [false, true] }
        #expect(sides() == [false, true])
        model.flip()
        await waitUntil { sides() == [true, false] }
        #expect(sides() == [true, false])
    }

    /// The screen shows a panorama at 8192 pixels. The copy must not.
    @MainActor
    @Test func aPanoramaIsSavedAtItsFullSize() async throws {
        let src = try writePhoneJPEG(width: 9000, height: 40)
        let (model, fake, _, dir) = editor(asset(filename: "phone.jpg"), src: src)
        defer {
            try? FileManager.default.removeItem(at: dir)
            try? FileManager.default.removeItem(atPath: src)
        }
        await model.load()
        #expect(model.sourceImage?.height == 8192)
        model.rotateRight()
        model.normalizedCrop = CGRect(x: 0.5, y: 0, width: 0.5, height: 1)
        await model.save { }
        let props = try properties(fake.lastSaveEditedPhotoJpeg)
        #expect(props[kCGImagePropertyPixelWidth] as? Int == 4500)
        #expect(props[kCGImagePropertyPixelHeight] as? Int == 40)
    }

    /// The cache may drop the file while the user edits.
    @MainActor
    @Test func saveDownloadsTheOriginalAgainWhenTheCacheDroppedIt() async throws {
        let src = try writePhoneJPEG()
        // One byte of disk budget: the next file pushes the first one out.
        let (model, fake, cache, dir) = editor(asset(filename: "phone.jpg"), src: src, diskLimitBytes: 1)
        defer {
            try? FileManager.default.removeItem(at: dir)
            try? FileManager.default.removeItem(atPath: src)
        }
        await model.load()
        try await cache.ingest(cacheKey: "other", preferredFilename: "o.jpg", sourcePath: src)
        model.rotateRight()
        await model.save { }
        #expect(model.state == .saved)
        #expect(fake.downloadOriginalCallCount == 2)
    }

    /// A source without a capture date gets the library's date, or the copy
    /// would jump to today.
    @MainActor
    @Test func aSourceWithoutADateGetsTheLibraryDate() async throws {
        let src = try writePNG()
        let (model, fake, _, dir) = editor(asset(takenAt: 1_577_934_245), src: src)
        defer {
            try? FileManager.default.removeItem(at: dir)
            try? FileManager.default.removeItem(atPath: src)
        }
        await model.load()
        model.rotateRight()
        await model.save { }
        let exif = try properties(fake.lastSaveEditedPhotoJpeg)[kCGImagePropertyExifDictionary] as? [CFString: Any]
        #expect(exif?[kCGImagePropertyExifDateTimeOriginal] as? String == "2020:01:02 03:04:05")
    }
}
