import CoreGraphics
import Observation

/// UI state machine for the notch shell. Written only by `NotchController` on
/// the main thread; observed by the SwiftUI root view.
@Observable
final class NotchModel {
    enum State: Equatable {
        /// No task, no drag. On notched Macs: flush with the hardware notch.
        case idle
        /// A valid drag was detected and the pointer entered the hot zone.
        case armed
        /// The drag pointer is over the receive zone.
        case targeted
        /// `queue.remaining > 0`: remaining count + progress ring.
        case working
        /// Queue drained with no failures; auto-collapses to idle after 2s.
        case done
        /// `queue.failures` non-empty; the red ✕N opens the list.
        case failed
        /// The failure list is expanded.
        case failureList
        /// Step S2: the conversion engine is unavailable (launch failure or
        /// restart budget exhausted). Clear prompt + 重试 button.
        case engineFailed
    }

    var state: State = .idle {
        didSet {
            guard state != oldValue else { return }
            debugLog("state: \(oldValue) -> \(state)")
        }
    }
    var remaining: Int = 0
    var progress: Double = 0
    var failures: [(name: String, reason: String)] = []
    /// Step S2: engine failure detail shown under the prompt title.
    var engineError: String?
    /// Geometry for the current screen; drives shape sizing and hit rects.
    var geometry: NotchGeometry

    init(geometry: NotchGeometry) {
        self.geometry = geometry
    }

    // MARK: shape metrics

    /// The shape's total bounding box inside the fixed-size panel, per state.
    /// Because the shape folds `topR` inward at each top corner, the *visual
    /// body* width = w − 2×topR; idle therefore returns notchWidth + 2×topR so
    /// the body is exactly the hardware notch width and fuses with it.
    func shapeSize(for state: State) -> (w: CGFloat, h: CGFloat) {
        let g = geometry
        let topR = radii(for: state).top
        switch state {
        case .idle:
            if g.hasNotch { return (g.notchWidth + 2 * topR, g.notchHeight) }
            return (0, 0) // invisible on no-notch Macs
        case .armed, .targeted:
            return (g.notchWidth + 120 + 2 * topR, g.notchHeight + 70)
        case .working, .failed:
            return (g.notchWidth + 112 + 2 * topR, g.notchHeight + 10)
        case .done:
            return (g.notchWidth + 112 + 2 * topR, g.notchHeight + 40)
        case .failureList:
            let rows = CGFloat(min(failures.count, 4))
            return (g.notchWidth + 112 + 2 * topR, g.notchHeight + 34 + rows * 26 + 40)
        case .engineFailed:
            // title + up to 3 error lines + retry button
            return (g.notchWidth + 112 + 2 * topR, g.notchHeight + 96)
        }
    }

    /// Corner radii for the current shape. Notched Macs: top = the concave ear
    /// fold (constant, so the silhouette matches the hardware notch at idle);
    /// bottom varies by state. No-notch fallback: top == bottom (capsule).
    func radii(for state: State) -> (top: CGFloat, bottom: CGFloat) {
        let g = geometry
        if g.hasNotch {
            let top = min(12.0, g.notchHeight / 2)
            let bottom: CGFloat
            switch state {
            case .idle: bottom = 8 // matches the hardware notch's bottom corners
            case .working, .failed, .done, .failureList, .engineFailed:
                bottom = min(20.0, g.notchHeight)
            default: bottom = min(24.0, g.notchHeight)
            }
            return (top, bottom)
        }
        let r = min(g.notchHeight / 2, g.notchWidth / 2)
        return (r, r)
    }

    /// Rect of the current shape, in the hosting view's coordinate space
    /// (origin bottom-left, y up). Drives hit testing and the drop region.
    func shapeRect(in bounds: CGRect) -> CGRect {
        let (w, h) = shapeSize(for: state)
        guard w > 0, h > 0 else { return .zero }
        return CGRect(x: bounds.midX - w / 2, y: bounds.maxY - h, width: w, height: h)
    }

    var isReceivingDrag: Bool { state == .armed || state == .targeted }
}