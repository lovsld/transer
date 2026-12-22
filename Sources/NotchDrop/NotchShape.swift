import SwiftUI

/// Dynamic-Notch silhouette: flat top flush with the screen edge, concave
/// "ears" curving outward at the top corners, rounded bottom corners.
///
/// Geometry: the path spans the full bounds; each top corner folds inward by
/// `topCornerRadius`, so the visual body width = width − 2×topCornerRadius.
/// The ears (the fold region) blend into the black menu bar on notched Macs.
struct NotchShape: Shape {
    var topCornerRadius: CGFloat
    var bottomCornerRadius: CGFloat

    var animatableData: AnimatablePair<CGFloat, CGFloat> {
        get { AnimatablePair(topCornerRadius, bottomCornerRadius) }
        set {
            topCornerRadius = newValue.first
            bottomCornerRadius = newValue.second
        }
    }

    func path(in rect: CGRect) -> Path {
        let w = rect.width
        let h = rect.height
        let topR = min(topCornerRadius, w / 2, h)
        let botR = min(bottomCornerRadius, w / 2 - topR, h)
        var p = Path()
        // Top-left, concave: from the flush top edge, curve down-and-inward.
        p.move(to: CGPoint(x: 0, y: 0))
        p.addQuadCurve(to: CGPoint(x: topR, y: topR), control: CGPoint(x: topR, y: 0))
        // Left edge down to the bottom curve.
        p.addLine(to: CGPoint(x: topR, y: h - botR))
        // Bottom-left corner.
        p.addQuadCurve(to: CGPoint(x: topR + botR, y: h), control: CGPoint(x: topR, y: h))
        // Bottom edge.
        p.addLine(to: CGPoint(x: w - topR - botR, y: h))
        // Bottom-right corner.
        p.addQuadCurve(to: CGPoint(x: w - topR, y: h - botR), control: CGPoint(x: w - topR, y: h))
        // Right edge up.
        p.addLine(to: CGPoint(x: w - topR, y: topR))
        // Top-right, concave mirror.
        p.addQuadCurve(to: CGPoint(x: w, y: 0), control: CGPoint(x: w - topR, y: 0))
        p.closeSubpath()
        return p
    }
}