import AppKit

/// Screen selection, notch dimensions and window placement. Recomputed on
/// `didChangeScreenParameters` (plug/unplug, resolution change, space switch).
struct NotchGeometry {
    /// Screen we follow: prefer the one with a notch (safeAreaInsets.top > 0),
    /// fall back to main. `NSScreen.main` follows focus, which may be an
    /// external display — that's fine, we reselect on parameter changes.
    static func activeScreen() -> NSScreen {
        NSScreen.screens.first { $0.safeAreaInsets.top > 0 }
            ?? NSScreen.main
            ?? NSScreen.screens[0]
    }

    let hasNotch: Bool
    /// Physical cutout height (= safeAreaInsets.top).
    let notchHeight: CGFloat
    /// Visual width of the hardware notch. The shape's total width is this plus
    /// 2×topCornerRadius (the concave ears fold into the menu bar area).
    let notchWidth: CGFloat

    /// Fallback capsule dimensions for no-notch Macs (top corner radius == bottom).
    static let fallbackWidth: CGFloat = 180
    static let fallbackHeight: CGFloat = 24

    static func compute(for screen: NSScreen) -> NotchGeometry {
        let inset = screen.safeAreaInsets.top
        let auxL = screen.auxiliaryTopLeftArea?.width ?? 0
        let auxR = screen.auxiliaryTopRightArea?.width ?? 0
        let derived = screen.frame.width - auxL - auxR
        let hasNotch = inset > 0 && derived > 60
        debugLog("geometry: screen=\(screen.localizedName) notch=\(hasNotch) h=\(hasNotch ? inset : Self.fallbackHeight) w=\(hasNotch ? derived : Self.fallbackWidth) auxL=\(auxL) auxR=\(auxR)")
        return NotchGeometry(
            hasNotch: hasNotch,
            notchHeight: hasNotch ? inset : Self.fallbackHeight,
            notchWidth: hasNotch ? derived : Self.fallbackWidth)
    }
}