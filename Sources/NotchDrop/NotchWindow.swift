import AppKit

/// Borderless panel glued to the notch area, **fixed size** for the whole run
/// (640×240, top-centered on the tracked screen). All expansion/collapse is
/// SwiftUI shape morphing inside this window — `setFrame` is never animated.
///
/// S1 (notch top-clamp diagnosis, recorded in the commit message):
/// the default `constrainFrameRect(_:to:)` clamps a window's frame to the
/// screen's `visibleFrame` — which EXCLUDES the menu bar (33pt on the
/// affected display). A panel positioned flush with `screen.frame.maxY`
/// therefore gets pushed DOWN by the menu-bar height after every
/// setFrame/setFrameOrigin — the "黑块在刘海下方 33pt" symptom. Window level
/// does not influence this clamp (verified: same push-down at
/// statusBar+2 and statusBar+4). The fix overrides the clamp: X stays
/// constrained (off-screen safety), Y is the caller's — the panel is BY
/// DESIGN glued to the physical screen top, overlapping the menu-bar band.
final class NotchPanel: NSPanel {
    static let size = NSSize(width: 640, height: 240)

    init(screen: NSScreen) {
        super.init(contentRect: NSRect(origin: .zero, size: Self.size),
                   styleMask: [.borderless, .nonactivatingPanel],
                   backing: .buffered, defer: false)
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        hidesOnDeactivate = false
        isFloatingPanel = true
        // S1: level MUST be assigned AFTER `isFloatingPanel = true` — that
        // setter silently resets the window level to .floating (3), which is
        // why the old `statusBar + 2` never took effect (diagnostic logs:
        // level 29 after assignment → 3 after isFloatingPanel). Raised to
        // statusBar+4 per the diagnosis brief (stacking margin); note the
        // level does NOT influence the vertical clamp — that is
        // constrainFrameRect's job (fixed below).
        level = NSWindow.Level(rawValue: NSWindow.Level.statusBar.rawValue + 4)
        debugLog("panel init: final level = \(level.rawValue)")
        position(on: screen)
    }

    /// Top-center of the given screen. Logs target vs actual frame and the
    /// level (S1 diagnostics: NOTCH_DEBUG_LOG).
    func position(on screen: NSScreen) {
        let target = NSRect(x: screen.frame.midX - Self.size.width / 2,
                            y: screen.frame.maxY - Self.size.height,
                            width: Self.size.width, height: Self.size.height)
        debugLog("panel position: target=\(target) actual(before)=\(frame) "
            + "level=\(level.rawValue) visibleFrame=\(screen.visibleFrame) "
            + "menubarBand=\(screen.frame.maxY - screen.visibleFrame.maxY)")
        setFrameOrigin(target.origin)
        debugLog("panel position: after setFrameOrigin frame=\(frame) "
            + "topDelta(target.maxY-actual.maxY)=\(target.maxY - frame.maxY)")
    }

    override var canBecomeKey: Bool { true }

    /// S1 FIX + diagnostic: the default implementation clamps to
    /// visibleFrame (menu-bar-excluded), pushing the top-glued panel down by
    /// the menu-bar height (~33pt). Keep the horizontal constraint, keep the
    /// caller's Y — the panel must overlap the menu-bar band by design.
    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect {
        let constrained = super.constrainFrameRect(frameRect, to: screen)
        if constrained.origin.y != frameRect.origin.y || constrained.size != frameRect.size {
            debugLog("panel constrainFrameRect: clamp seen in=\(frameRect) out=\(constrained) "
                + "-> keeping Y (fix), level=\(level.rawValue)")
        }
        var fixed = frameRect
        fixed.origin.x = constrained.origin.x
        return fixed
    }

    override func setFrame(_ newFrame: NSRect, display flag: Bool) {
        debugLog("panel setFrame -> \(newFrame)")
        super.setFrame(newFrame, display: flag)
    }
}