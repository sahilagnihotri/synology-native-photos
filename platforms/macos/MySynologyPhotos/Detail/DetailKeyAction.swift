import AppKit

/// The detail viewer's keyboard vocabulary, kept as a plain enum so the
/// "which key means what" mapping is a pure function testable without any
/// live `NSEvent`/`NSResponder`, exactly like the grid's own `GridKeyMapper`.
enum DetailKeyAction: Equatable {
    /// Return to the grid (Escape, Cmd+Up, or Space unless a video plays).
    case close
    /// Page to the previous photo (Left).
    case previous
    /// Page to the next photo (Right).
    case next
    /// Toggle the info panel (Cmd+I).
    case toggleInfo
    /// Delete the currently shown photo (Delete / Forward-Delete, with or
    /// without Command, matching Finder's "Delete or Cmd-Delete"). Routes
    /// into the SAME `DeleteController` confirm the grid uses.
    case delete
    /// Zoom the photo (+ and -, with or without Command).
    case zoomIn, zoomOut
    /// Play or pause the video on screen (Space).
    case playOrPause
    /// A key of the viewer that must do nothing this time.
    case ignore
}

enum DetailKeyMapper {
    /// Maps a raw key event to the detail-viewer action it represents, or
    /// `nil` if the event is not one the viewer handles (callers let it fall
    /// through to the normal responder chain in that case).
    ///
    /// Space and Cmd+Up both close, mirroring the grid's Cmd+Down "open into
    /// detail". Delete is accepted as the plain Delete/Forward-Delete key and
    /// as Cmd-Delete alike, matching the grid's own delete mapping and
    /// Finder's convention of accepting either.
    ///
    /// `isVideoReady`: a video is on screen that can play, so Space is its.
    static func action(for event: NSEvent, isVideoReady: Bool = false) -> DetailKeyAction? {
        let command = event.modifierFlags.contains(.command)
        switch event.keyCode {
        case KeyCode.escape: return .close
        // Still held down from opening the photo in the grid.
        case KeyCode.space where event.isARepeat: return .ignore
        case KeyCode.space: return isVideoReady ? .playOrPause : .close
        case KeyCode.upArrow where command: return .close
        case KeyCode.leftArrow: return .previous
        case KeyCode.rightArrow: return .next
        case KeyCode.i where command: return .toggleInfo
        case KeyCode.delete, KeyCode.forwardDelete: return .delete
        default: break
        }
        // By character, because these keys are elsewhere on other keyboards.
        switch event.charactersIgnoringModifiers {
        case "+", "=": return .zoomIn
        case "-", "_": return .zoomOut
        default: return nil
        }
    }
}
