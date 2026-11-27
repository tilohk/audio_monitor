import AppKit
import MetalKit

/// Borderless, always-on-top, non-activating panel: floats over Ableton (also in full screen)
/// and clicking it never takes keyboard focus away from Ableton.
final class MeterPanel: NSPanel {
    init(contentRect: NSRect) {
        super.init(contentRect: contentRect,
                   styleMask: [.borderless, .nonactivatingPanel, .resizable],
                   backing: .buffered, defer: false)
        level = .floating
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        isFloatingPanel = true
        hidesOnDeactivate = false
        becomesKeyOnlyIfNeeded = true
        isMovableByWindowBackground = false
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        minSize = NSSize(width: 24, height: 24)
        isReleasedWhenClosed = false
    }

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

final class MeterView: MTKView {
    var onDoubleClick: (() -> Void)?
    /// Esc (only reaches the view in window / full-screen mode; the bar panel never becomes key).
    var onEscape: (() -> Void)?

    /// Settings button that fades in while the mouse moves (window and full-screen mode only,
    /// where there may be no menu bar to reach the status item).
    private lazy var settingsButton: NSButton = {
        let b = NSButton(image: NSImage(systemSymbolName: "gearshape.fill", accessibilityDescription: "Settings")!,
                         target: self, action: #selector(showSettingsMenu(_:)))
        b.isBordered = false
        b.contentTintColor = NSColor(white: 1, alpha: 0.8)
        b.wantsLayer = true
        b.layer?.backgroundColor = NSColor(white: 0.22, alpha: 0.9).cgColor
        b.layer?.cornerRadius = 15
        b.frame = NSRect(x: 12, y: 12, width: 30, height: 30)
        b.toolTip = "audio_monitor Settings (or right-click anywhere)"
        b.alphaValue = 0
        b.isHidden = true
        addSubview(b)
        return b
    }()
    private var hideButtonWork: DispatchWorkItem?

    /// Enables the hover settings button (window / full-screen mode).
    var showsSettingsButton = false {
        didSet {
            if !showsSettingsButton { settingsButton.isHidden = true; settingsButton.alphaValue = 0 }
            updateTrackingAreas()
        }
    }

    override var acceptsFirstResponder: Bool { true }
    override func keyDown(with event: NSEvent) {
        if event.keyCode == 53 { onEscape?() } else { super.keyDown(with: event) }
    }

    override var mouseDownCanMoveWindow: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    // Drag anywhere to move; double-click resets integrated loudness; Control-click opens the menu.
    override func mouseDown(with event: NSEvent) {
        if event.modifierFlags.contains(.control) { popUpMenu(event); return }
        if event.clickCount == 2 { onDoubleClick?() }
        else if window?.styleMask.contains(.fullScreen) != true { window?.performDrag(with: event) }
    }

    override func rightMouseDown(with event: NSEvent) { popUpMenu(event) }

    private func popUpMenu(_ event: NSEvent) {
        guard let menu else { return }
        NSMenu.popUpContextMenu(menu, with: event, for: self)
    }

    @objc private func showSettingsMenu(_ sender: NSButton) {
        guard let menu else { return }
        menu.popUp(positioning: nil, at: NSPoint(x: sender.frame.minX, y: sender.frame.maxY + 4), in: self)
    }

    // MARK: Hover settings button

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        guard showsSettingsButton else { return }
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseMoved, .mouseEnteredAndExited, .activeAlways, .inVisibleRect],
                                       owner: self, userInfo: nil))
    }

    override func mouseMoved(with event: NSEvent) { revealSettingsButton() }
    override func mouseEntered(with event: NSEvent) { revealSettingsButton() }
    override func mouseExited(with event: NSEvent) { scheduleHide(after: 0.3) }

    private func revealSettingsButton() {
        guard showsSettingsButton else { return }
        if settingsButton.isHidden || settingsButton.alphaValue < 1 {
            settingsButton.isHidden = false
            NSAnimationContext.runAnimationGroup { $0.duration = 0.15; settingsButton.animator().alphaValue = 1 }
        }
        scheduleHide(after: 2.5)
    }

    private func scheduleHide(after seconds: Double) {
        hideButtonWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            if let w = self.window, self.settingsButton.frame.contains(self.convert(w.mouseLocationOutsideOfEventStream, from: nil)) {
                self.scheduleHide(after: 1) // keep it while the pointer rests on it
                return
            }
            NSAnimationContext.runAnimationGroup({ $0.duration = 0.3; self.settingsButton.animator().alphaValue = 0 },
                                                 completionHandler: { [weak self] in
                guard let self, self.settingsButton.alphaValue == 0 else { return }
                self.settingsButton.isHidden = true
            })
        }
        hideButtonWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds, execute: work)
    }
}

/// Regular, resizable window for the dashboard (window and full-screen modes, e.g. on a second monitor).
final class MeterWindow: NSWindow {
    init() {
        super.init(contentRect: NSRect(x: 0, y: 0, width: 1200, height: 700),
                   styleMask: [.titled, .closable, .miniaturizable, .resizable],
                   backing: .buffered, defer: false)
        title = "audio_monitor"
        appearance = NSAppearance(named: .darkAqua)
        backgroundColor = NSColor(red: 0.055, green: 0.058, blue: 0.066, alpha: 1)
        collectionBehavior = [.fullScreenPrimary]
        minSize = NSSize(width: 360, height: 220)
        isReleasedWhenClosed = false
        tabbingMode = .disallowed
        acceptsMouseMovedEvents = true
    }
}
