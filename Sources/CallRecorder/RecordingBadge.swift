import AppKit
import QuartzCore

/// While a call is recorded: a small red "● REC 12:34" pill in the top-right corner, under the
/// menu bar, so the recording is plain to see without finding the menu-bar icon (which the notch
/// or a crowded menu bar can hide). It shows on every Space and over full-screen meetings, never
/// takes focus and sits above the cards (the brief comes just below it). Like them, macOS is asked
/// to leave it out of screen sharing and screenshots; not every sharing app honours that. A click
/// opens the menu, where Stop recording is; dragged, it stays where it was put for that call.
/// `recordingBadge: false` in the settings turns it off.
final class RecordingBadge: NSPanel {
    static let height: CGFloat = 24
    /// Space between the badge and the first card below it.
    static let gap: CGFloat = 8
    private static var current: RecordingBadge?
    /// How much of the top of the screen the cards leave free for the badge (0 when none shows).
    /// A badge dragged elsewhere leaves the corner to the cards.
    static var reserved: CGFloat {
        guard let b = current, b.isVisible, !b.moved else { return 0 }
        return height + gap
    }

    private let dot = NSView()
    private let label = NSTextField(labelWithString: "")
    private let lockButton = BadgeLockButton()
    private var dir: URL?
    private var lockState = MediaLockState.disabled
    private var onClick: (() -> Void)?
    /// Dragged somewhere else by hand: kept there (not moved back to the corner) for this call.
    private var moved = false
    /// Taken off the screen while the screen is shared (conceal), to come back where it was.
    private var concealed = false
    private var dragging: Bool { (contentView as? ClickView)?.isDragging ?? false }

    /// Shows the badge (or updates the one showing) with `text`, such as "REC 12:34".
    static func show(_ text: String, dir: URL, onClick: @escaping () -> Void) {
        let new = current == nil
        let b = current ?? RecordingBadge()
        current = b
        b.onClick = onClick
        b.dir = dir
        b.update(text)
        if new {
            place(on: NSScreen.main ?? NSScreen.screens.first)
            b.pulse()
            PopupPanel.layout()   // moves the cards below it
        } else if b.concealed {
            b.concealed = false
            place(on: b.screen ?? NSScreen.main ?? NSScreen.screens.first)
            b.pulse()
            PopupPanel.layout()
        }
    }

    /// Off the screen while the screen is shared, without forgetting it: the next `show` brings it
    /// back where it was (a dragged badge stays dragged). `hide` is for the end of the call.
    static func conceal() {
        guard let b = current, !b.concealed else { return }
        b.concealed = true
        b.orderOut(nil)
        PopupPanel.layout()   // the cards take the corner meanwhile
    }

    static func hide() {
        guard let b = current else { return }
        current = nil
        b.dir = nil
        b.dot.layer?.removeAllAnimations()
        b.orderOut(nil)
        PopupPanel.layout()
    }

    /// Top-right of `screen`'s usable area, where the cards' column starts.
    static func place(on screen: NSScreen?) {
        guard let b = current else { return }
        // Dragged onto a display that is gone: back to the corner.
        if b.moved, !b.dragging, !NSScreen.screens.contains(where: { $0.frame.intersects(b.frame) }) { b.moved = false }
        if !b.moved, let vf = screen?.visibleFrame {
            b.setFrameOrigin(NSPoint(x: vf.maxX - b.frame.width - 12, y: vf.maxY - 10 - height))
        }
        if !b.isVisible, !b.concealed { b.orderFrontRegardless() }
    }

    /// A display added, removed or resized during the call: back into the corner.
    private static let screens: Void = {
        _ = NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { PopupPanel.layout() }
        }
    }()

    private init() {
        _ = Self.screens
        super.init(contentRect: NSRect(x: 0, y: 0, width: 96, height: Self.height),
                   styleMask: [.nonactivatingPanel, .borderless], backing: .buffered, defer: false)
        isFloatingPanel = true
        level = .statusBar
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        hidesOnDeactivate = false
        isReleasedWhenClosed = false
        backgroundColor = .clear
        hasShadow = true
        sharingType = .none   // like the cards: left out of screen sharing (where the sharing app honours it)

        let bg = ClickView()
        bg.toolTip = "Call Recorder is recording this call. Click for the menu (Stop recording is there); drag to move it."
        bg.onClick = { [weak self] in self?.onClick?() }
        bg.onMove = { [weak self] in
            guard let self, !self.moved else { return }
            self.moved = true
            PopupPanel.layout()   // the cards take the corner back
        }
        bg.wantsLayer = true
        bg.layer?.backgroundColor = NSColor.systemRed.withAlphaComponent(0.92).cgColor
        bg.layer?.cornerRadius = Self.height / 2
        bg.layer?.masksToBounds = true
        contentView = bg

        dot.wantsLayer = true
        dot.layer?.backgroundColor = NSColor.white.cgColor
        dot.layer?.cornerRadius = 4
        dot.translatesAutoresizingMaskIntoConstraints = false
        label.font = .monospacedDigitSystemFont(ofSize: 12, weight: .semibold)
        label.textColor = .white
        label.translatesAutoresizingMaskIntoConstraints = false
        bg.addSubview(dot)
        bg.addSubview(label)
        lockButton.isBordered = false
        lockButton.imagePosition = .imageOnly
        lockButton.contentTintColor = .white
        lockButton.target = self
        lockButton.action = #selector(toggleLock)
        lockButton.isHidden = true
        lockButton.translatesAutoresizingMaskIntoConstraints = false
        bg.addSubview(lockButton)
        NotificationCenter.default.addObserver(self, selector: #selector(lockChanged(_:)), name: .mediaPolicyChanged, object: nil)
        NSLayoutConstraint.activate([
            lockButton.widthAnchor.constraint(equalToConstant: Self.height),
            lockButton.heightAnchor.constraint(equalToConstant: Self.height),
            lockButton.trailingAnchor.constraint(equalTo: bg.trailingAnchor, constant: -4),
            lockButton.centerYAnchor.constraint(equalTo: bg.centerYAnchor),
            dot.widthAnchor.constraint(equalToConstant: 8),
            dot.heightAnchor.constraint(equalToConstant: 8),
            dot.leadingAnchor.constraint(equalTo: bg.leadingAnchor, constant: 10),
            dot.centerYAnchor.constraint(equalTo: bg.centerYAnchor),
            label.leadingAnchor.constraint(equalTo: dot.trailingAnchor, constant: 6),
            label.centerYAnchor.constraint(equalTo: bg.centerYAnchor),
        ])
    }

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    @objc private func toggleLock() {
        guard let dir, Self.current === self else { return }
        lockState.toggle(dir)
    }

    @objc private func lockChanged(_ notification: Notification) {
        update(label.stringValue)
    }

    private func update(_ text: String) {
        guard let dir else { return }
        let state = MediaLockState(dir)
        guard label.stringValue != text || state != lockState else { return }
        if state != lockState {
            lockState = state
            lockButton.isHidden = state == .disabled
            lockButton.isEnabled = state != .sealed
            lockButton.image = state == .disabled ? nil : NSImage(systemSymbolName: state.symbol, accessibilityDescription: state.action)
            lockButton.setAccessibilityLabel(state.action)
            lockButton.toolTip = state.help
        }
        label.stringValue = text
        let w = ceil(label.intrinsicContentSize.width) + 10 + 8 + 6 + 12 + (lockButton.isHidden ? 0 : Self.height)
        guard abs(frame.width - w) > 0.5 else { return }
        // Grown from the right edge, so it stays put (12:59 -> 13:00, 59:59 -> 60:00).
        let right = frame.maxX
        setFrame(NSRect(x: right - w, y: frame.minY, width: w, height: Self.height), display: true)
        invalidateShadow()
    }

    /// The dot fades in and out slowly, unless the Mac is set to reduce motion.
    private func pulse() {
        guard !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion, let layer = dot.layer else { return }
        let a = CABasicAnimation(keyPath: "opacity")
        a.fromValue = 1
        a.toValue = 0.25
        a.duration = 0.9
        a.autoreverses = true
        a.repeatCount = .infinity
        layer.add(a, forKey: "pulse")
    }
}

private final class BadgeLockButton: NSButton {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

/// A click opens the menu; a drag (more than a few points) moves the badge instead.
private final class ClickView: NSView {
    var onClick: (() -> Void)?
    var onMove: (() -> Void)?
    private var start: NSPoint?
    private var origin: NSPoint = .zero
    private var dragging = false
    var isDragging: Bool { dragging }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func mouseDown(with event: NSEvent) {
        start = NSEvent.mouseLocation
        origin = window?.frame.origin ?? .zero
        dragging = false
    }
    override func mouseDragged(with event: NSEvent) {
        guard let s = start, let w = window else { return }
        let p = NSEvent.mouseLocation
        let dx = p.x - s.x, dy = p.y - s.y
        if !dragging && hypot(dx, dy) < 3 { return }
        if !dragging { dragging = true; onMove?() }   // at once, so a layout meanwhile doesn't put it back
        w.setFrameOrigin(NSPoint(x: origin.x + dx, y: origin.y + dy))
    }
    override func mouseUp(with event: NSEvent) {
        defer { start = nil; dragging = false }
        if dragging {
            // Dropped off every screen: back to the corner (place's rescue).
            DispatchQueue.main.async { MainActor.assumeIsolated { PopupPanel.layout() } }
            return
        }
        guard start != nil, bounds.contains(convert(event.locationInWindow, from: nil)) else { return }
        // Opened after the click is over, so the menu isn't closed again by the same mouse-up; through
        // the run loop rather than the main queue, so queued main-thread work isn't held up while it is open.
        RunLoop.main.perform(inModes: [.common]) { [onClick] in onClick?() }
    }
}
