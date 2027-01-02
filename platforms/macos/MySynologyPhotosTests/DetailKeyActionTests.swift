import Testing
import AppKit
import SwiftUI
import PhotosCore
@testable import MySynologyPhotos

/// Exercises the pure key-event-to-action mapping behind the detail viewer's
/// keyboard map, independent of any live `NSResponder`. Mirrors
/// `GridKeyActionTests`; the case that matters most for this pass is that
/// Delete reaches the viewer at all, so full-photo delete works.
struct DetailKeyActionTests {
    private func event(
        keyCode: UInt16, command: Bool = false, characters: String = "", repeated: Bool = false
    ) -> NSEvent {
        var flags: NSEvent.ModifierFlags = []
        if command { flags.insert(.command) }
        return NSEvent.keyEvent(
            with: .keyDown,
            location: .zero,
            modifierFlags: flags,
            timestamp: 0,
            windowNumber: 0,
            context: nil,
            characters: characters,
            charactersIgnoringModifiers: characters,
            isARepeat: repeated,
            keyCode: keyCode
        )!
    }

    @Test func deleteAndForwardDeleteMapToDeleteRegardlessOfCommand() {
        #expect(DetailKeyMapper.action(for: event(keyCode: KeyCode.delete)) == .delete)
        #expect(DetailKeyMapper.action(for: event(keyCode: KeyCode.forwardDelete)) == .delete)
        #expect(DetailKeyMapper.action(for: event(keyCode: KeyCode.delete, command: true)) == .delete)
    }

    @Test func escapeSpaceAndCmdUpAllClose() {
        #expect(DetailKeyMapper.action(for: event(keyCode: KeyCode.escape)) == .close)
        #expect(DetailKeyMapper.action(for: event(keyCode: KeyCode.space)) == .close)
        #expect(DetailKeyMapper.action(for: event(keyCode: KeyCode.upArrow, command: true)) == .close)
    }

    @Test func leftAndRightPage() {
        #expect(DetailKeyMapper.action(for: event(keyCode: KeyCode.leftArrow)) == .previous)
        #expect(DetailKeyMapper.action(for: event(keyCode: KeyCode.rightArrow)) == .next)
    }

    @Test func cmdITogglesInfoButPlainIDoesNot() {
        #expect(DetailKeyMapper.action(for: event(keyCode: KeyCode.i, command: true)) == .toggleInfo)
        #expect(DetailKeyMapper.action(for: event(keyCode: KeyCode.i)) == nil)
    }

    @Test func spaceBelongsToAVideoThatCanPlay() {
        #expect(DetailKeyMapper.action(for: event(keyCode: KeyCode.space), isVideoReady: true) == .playOrPause)
        #expect(DetailKeyMapper.action(for: event(keyCode: KeyCode.escape), isVideoReady: true) == .close)
    }

    /// Space opens a photo in the grid. Held a little too long it must not
    /// close the viewer again.
    @Test(arguments: [true, false]) func spaceStillHeldDoesNothing(isVideoReady: Bool) {
        let held = event(keyCode: KeyCode.space, repeated: true)
        #expect(DetailKeyMapper.action(for: held, isVideoReady: isVideoReady) == .ignore)
    }

    /// The key codes are those of a US keyboard and of its number pad. Only
    /// the character counts.
    @Test(arguments: [true, false]) func plusAndMinusZoom(command: Bool) {
        for (character, code, expected) in [
            ("=", 0x18, DetailKeyAction.zoomIn), ("+", 0x18, .zoomIn), ("+", 0x45, .zoomIn), ("+", 0x1B, .zoomIn),
            ("-", 0x1B, .zoomOut), ("_", 0x1B, .zoomOut), ("-", 0x4E, .zoomOut), ("-", 0x2C, .zoomOut),
        ] as [(String, UInt16, DetailKeyAction)] {
            #expect(DetailKeyMapper.action(
                for: event(keyCode: code, command: command, characters: character)) == expected)
        }
    }

    @Test func unrecognizedKeyMapsToNil() {
        #expect(DetailKeyMapper.action(for: event(keyCode: 0xFF)) == nil)
    }
}

/// The whole viewer in a window of its own, with photos that are in the cache
/// already, so nothing is downloaded.
@MainActor
final class ViewerHarness {
    @Observable final class Shown {
        var index = 0
        var isShowingInfo = false
        var closed = 0
    }

    private struct Root: View {
        @Bindable var shown: Shown
        let assets: [Asset]
        let client: PhotosCoreClient
        let originals: OriginalImageCache
        let thumbnails: ThumbnailCache

        var body: some View {
            DetailViewerHost(
                assetCount: assets.count, assetAt: { assets.indices.contains($0) ? assets[$0] : nil },
                space: .personal, client: client, cache: TempFileCache(), originalCache: originals,
                thumbnailCache: thumbnails, synoToken: nil, currentIndex: $shown.index,
                onClose: { shown.closed += 1 }, onDelete: { _ in }, onEdit: { _ in },
                isShowingInfo: $shown.isShowingInfo)
        }
    }

    let shown = Shown()
    let core = FakePhotosCore()
    let window: NSWindow
    private let folder: URL

    /// Every one of `assets` gets the file made by `write`.
    init(_ assets: [Asset], write: (URL) throws -> Void) async throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("viewer-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let originals = OriginalImageCache(
            cacheDir: folder.appendingPathComponent("cache"), ramLimitBytes: 50_000_000, diskLimitBytes: 50_000_000)
        for asset in assets {
            let source = folder.appendingPathComponent(asset.filename)
            try write(source)
            let name = asset.mediaKind == .video ? VideoTempFilename.derive(for: asset) : QuickLookFilename.derive(for: asset)
            try await originals.ingest(cacheKey: OriginalKey.of(asset, in: .personal), preferredFilename: name, sourcePath: source.path)
        }
        let client = PhotosCoreClient(core: core)
        window = NSWindow(
            contentRect: CGRect(x: 0, y: 0, width: 600, height: 400), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: Root(
            shown: shown, assets: assets, client: client, originals: originals,
            thumbnails: ThumbnailCache(client: client)))
        window.orderFront(nil)
    }

    static func photos(_ count: Int) async throws -> ViewerHarness {
        try await ViewerHarness((0..<count).map { testPhoto(Int64($0) + 1, "p\($0).png") }) { url in
            let context = CGContext(
                data: nil, width: 60, height: 40, bitsPerComponent: 8, bytesPerRow: 0,
                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
            try NSBitmapImageRep(cgImage: context.makeImage()!).representation(using: .png, properties: [:])!.write(to: url)
        }
    }

    func close() {
        window.contentView = nil
        window.close()
        try? FileManager.default.removeItem(at: folder)
    }

    func find<V: NSView>(_ type: V.Type) -> V? {
        func search(_ view: NSView?) -> V? {
            guard let view else { return nil }
            return view as? V ?? view.subviews.lazy.compactMap { search($0) }.first
        }
        return search(window.contentView)
    }

    /// Waits for `condition`, for five seconds at most.
    func wait(_ condition: () -> Bool) async throws {
        for _ in 0..<500 where !condition() { try await Task.sleep(for: .milliseconds(10)) }
        try #require(condition())
    }

    /// The type of the view that gets the keys.
    private var focus: String { window.firstResponder.map { "\(type(of: $0))" } ?? "nothing" }

    /// A key press, once the viewer listens for keys.
    func press(_ characters: String, _ keyCode: UInt16, repeated: Bool = false) async throws {
        for _ in 0..<500 where focus != "KeyCatcherView" { try await Task.sleep(for: .milliseconds(10)) }
        #expect(focus == "KeyCatcherView", "the keys go to \(focus)")
        window.sendEvent(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: window.windowNumber, context: nil, characters: characters,
            charactersIgnoringModifiers: characters, isARepeat: repeated, keyCode: keyCode)!)
    }

    /// Time for SwiftUI to act on an event that should do nothing.
    func settle() async throws { try await Task.sleep(for: .milliseconds(150)) }
}

@MainActor
@Suite(.serialized)
struct DetailViewerKeyTests {
    @Test func plusAndMinusZoomThePhotoOnScreen() async throws {
        let viewer = try await ViewerHarness.photos(1)
        defer { viewer.close() }
        try await viewer.wait { viewer.find(ZoomableImageScrollView.self)?.imageView.image != nil }
        let scroll = try #require(viewer.find(ZoomableImageScrollView.self))
        let fitted = scroll.imageView.image
        try await viewer.press("+", 0x18)
        try await viewer.wait { abs(scroll.magnification - 1.25) < 0.001 }
        // The sharp one comes from the cache too.
        try await viewer.wait { scroll.imageView.image !== fitted }
        #expect(viewer.core.downloadOriginalCallCount == 0)
        try await viewer.press("-", 0x1B)
        try await viewer.press("-", 0x1B)
        try await viewer.wait { scroll.magnification == 1 }
    }

    /// On a busy Mac the view gets its window after its only update.
    @Test func theKeysComeWithTheWindow() async throws {
        let window = NSWindow(
            contentRect: CGRect(x: 0, y: 0, width: 50, height: 50), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let view = KeyCatcherView()
        view.takeKeys()
        try await Task.sleep(for: .milliseconds(50))
        window.contentView?.addSubview(view)
        try await Task.sleep(for: .milliseconds(200))
        #expect(window.firstResponder === view)
    }

    /// The search field stays in reach while a photo is open.
    @Test func theViewerLeavesTheKeysToATextThatIsBeingEdited() async throws {
        let viewer = try await ViewerHarness.photos(2)
        defer { viewer.close() }
        try await viewer.wait { viewer.window.firstResponder is KeyCatcherView }
        let field = NSTextField(string: "beach")
        field.frame = CGRect(x: 0, y: 0, width: 100, height: 22)
        viewer.window.contentView?.superview?.addSubview(field)
        #expect(viewer.window.makeFirstResponder(field))
        try #require(viewer.window.firstResponder is NSText)
        let catcher = try #require(viewer.find(KeyCatcherView.self))
        // Another photo updates the view, which then asks for the keys.
        viewer.shown.index = 1
        catcher.takeKeys()
        try await viewer.settle()
        #expect(viewer.window.firstResponder is NSText)
        #expect(field.currentEditor() != nil)

        // Once the text is done, the next request gets them.
        viewer.window.makeFirstResponder(nil)
        catcher.takeKeys()
        try await viewer.wait { viewer.window.firstResponder === catcher }
    }

    @Test func spaceClosesAPhotoButNotWhileItIsStillHeld() async throws {
        let viewer = try await ViewerHarness.photos(1)
        defer { viewer.close() }
        try await viewer.press(" ", KeyCode.space, repeated: true)
        #expect(viewer.shown.closed == 0)
        try await viewer.press(" ", KeyCode.space)
        #expect(viewer.shown.closed == 1)
    }

    @Test func spacePausesAndPlaysAVideoAndPlusLeavesItAlone() async throws {
        let viewer = try await ViewerHarness([testPhoto(1, "v.mp4", kind: .video)]) { try writeSilence(to: $0) }
        defer { viewer.close() }
        // The rate alone says nothing: it is 1 before the file is found good or bad.
        try await viewer.wait {
            let player = viewer.find(VideoPlayerContainerView.self)?.playerView.player
            return player?.currentItem?.status == .readyToPlay && player?.rate == 1
        }
        let player = try #require(viewer.find(VideoPlayerContainerView.self)?.playerView.player)
        try await viewer.press(" ", KeyCode.space)
        #expect(player.rate == 0)
        try await viewer.press("+", 0x18)
        try await viewer.press(" ", KeyCode.space)
        #expect(player.rate > 0)
        #expect(viewer.shown.closed == 0)
        #expect(viewer.core.videoPlaybackSourceCallCount == 0, "it was in the cache")
    }
}
