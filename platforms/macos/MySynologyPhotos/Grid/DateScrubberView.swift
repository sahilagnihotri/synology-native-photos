import AppKit

/// A small floating date indicator ("2016 / 11") that appears near the right
/// scroll edge of the library grid while it scrolls and fades out when
/// scrolling stops, matching Synology's date scrubber.
///
/// Dragging it scrolls through the whole library, and its date tells where that is.
final class DateScrubberView: NSView {
    /// Gets where its edge should go, in the superview, while it is dragged.
    var onDrag: ((CGFloat) -> Void)?
    var onDragEnd: (() -> Void)?
    /// How far from that edge the mouse took hold of it.
    private var grip: CGFloat?
    var isDragging: Bool { grip != nil }

    /// Also transparent views get clicks, and those are for the photo below.
    override func hitTest(_ point: NSPoint) -> NSView? {
        alphaValue > 0 && frame.contains(point) ? self : nil
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    private func height(of event: NSEvent) -> CGFloat {
        superview?.convert(event.locationInWindow, from: nil).y ?? 0
    }

    override func mouseDown(with event: NSEvent) { grip = height(of: event) - frame.minY }

    override func mouseDragged(with event: NSEvent) {
        if let grip { onDrag?(height(of: event) - grip) }
    }

    override func mouseUp(with event: NSEvent) {
        grip = nil
        onDragEnd?()
    }

    var isUnderMouse: Bool {
        guard let window, let superview else { return false }
        return frame.contains(superview.convert(window.mouseLocationOutsideOfEventStream, from: nil))
    }

    private let label = NSTextField(labelWithString: "")
    private let background = NSVisualEffectView()

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true

        background.translatesAutoresizingMaskIntoConstraints = false
        background.material = .hudWindow
        background.blendingMode = .withinWindow
        background.state = .active
        background.wantsLayer = true
        background.layer?.cornerRadius = 7
        background.layer?.masksToBounds = true
        addSubview(background)

        label.translatesAutoresizingMaskIntoConstraints = false
        label.font = .systemFont(ofSize: 12, weight: .semibold)
        label.textColor = .labelColor
        label.alignment = .center
        addSubview(label)

        // The label's trailing/bottom insets are the ones that define the
        // view's size (leading/top only pin its origin). This view is a
        // frame-positioned floating overlay, so it exists at a 0x0 frame for a
        // beat before it is sized, during which those two required insets can't
        // fit and AppKit logs a constraint conflict against the autoresizing
        // width==0/height==0. Making just those two non-required lets AppKit
        // yield them silently during that transient; once the real frame lands
        // the label sits at its full 10/5 insets exactly as before.
        let trailingInset = label.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -10)
        let bottomInset = label.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -5)
        trailingInset.priority = .defaultHigh
        bottomInset.priority = .defaultHigh
        NSLayoutConstraint.activate([
            background.leadingAnchor.constraint(equalTo: leadingAnchor),
            background.trailingAnchor.constraint(equalTo: trailingAnchor),
            background.topAnchor.constraint(equalTo: topAnchor),
            background.bottomAnchor.constraint(equalTo: bottomAnchor),
            label.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 10),
            trailingInset,
            label.topAnchor.constraint(equalTo: topAnchor, constant: 5),
            bottomInset,
        ])
        setAccessibilityIdentifier("grid.scrubber")
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) not used") }

    func setText(_ text: String) { label.stringValue = text }
    var text: String { label.stringValue }
}
