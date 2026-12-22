import AppKit

/// Borderless panel glued to the notch area, **fixed size** for the whole run
/// (640×240, top-centered on the tracked screen). All expansion/collapse is
/// SwiftUI shape morphing inside this window — `setFrame` is never animated.
final class NotchPanel: NSPanel {
    static let size = NSSize(width: 640, height: 240)

    init(screen: NSScreen) {
        super.init(contentRect: NSRect(origin: .zero, size: Self.size),
                   styleMask: [.borderless, .nonactivatingPanel],
                   backing: .buffered, defer: false)
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        level = NSWindow.Level.statusBar + 2
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        hidesOnDeactivate = false
        isFloatingPanel = true
        position(on: screen)
    }

    /// Top-center of the given screen.
    func position(on screen: NSScreen) {
        setFrameOrigin(NSPoint(x: screen.frame.midX - Self.size.width / 2,
                               y: screen.frame.maxY - Self.size.height))
    }

    override var canBecomeKey: Bool { true }

    override func setFrame(_ newFrame: NSRect, display flag: Bool) {
        debugLog("panel setFrame -> \(newFrame.size)")
        super.setFrame(newFrame, display: flag)
    }
}