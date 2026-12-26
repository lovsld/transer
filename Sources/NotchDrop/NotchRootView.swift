import SwiftUI

/// The notch shell: one fixed-size transparent window whose SwiftUI content
/// morphs a single `NotchShape` between states. The black shape carries every
/// state's content; content fades in slightly after the shape has grown.
///
/// Note: this toolchain has no `SwiftUIMacros` plugin, so `@State` is
/// unavailable — the content fade flag lives in a `NotchFade` helper object.
struct NotchRootView: View {
    @Bindable var model: NotchModel
    /// Red ✕N tap → expand the failure list; "清除" button.
    var onOpenFailures: () -> Void
    var onClearFailures: () -> Void
    /// Step S2: engine-failure prompt's 重试 button.
    var onRetryEngine: () -> Void = {}
    /// Fixed panel size (the window never resizes).
    var panelSize: CGSize = NSSize(width: 640, height: 240)

    @ObservationIgnored let fade = NotchFade()
    private var spring: Animation { .spring(response: 0.38, dampingFraction: 0.78) }

    var body: some View {
        let bounds = CGRect(origin: .zero, size: panelSize)
        let rect = model.shapeRect(in: bounds)
        let (topR, botR) = model.radii(for: model.state)
        ZStack(alignment: .top) {
            // The black shape (green rim while a drag hovers it).
            // Note: `strokeBorder` is missing from this SDK's Shape inference
            // path; plain `.stroke` (same effect at these radii) is used.
            NotchShape(topCornerRadius: topR, bottomCornerRadius: botR)
                .fill(Color.black)
                .overlay {
                    NotchShape(topCornerRadius: topR, bottomCornerRadius: botR)
                        .stroke(model.state == .targeted
                                ? Color.green.opacity(0.9)
                                : Color.clear, lineWidth: 2)
                }
                .frame(width: max(rect.width, 0.01), height: max(rect.height, 0.01))
                // shapeRect is AppKit y-up (top = maxY); SwiftUI .position is
                // y-down, so flip to keep the shape flush with the panel top.
                .position(x: rect.midX, y: bounds.height - rect.midY)
                // The window server pins any window's top 33pt below the screen
                // top, so an idle island can never fuse with the hardware notch —
                // it hangs as a black tab under it. Keep the shell invisible while
                // idle; it fades in as soon as a drag or task needs it.
                .opacity(model.state == .idle ? 0 : 1)
                .animation(.easeOut(duration: 0.25), value: model.state)
                .animation(spring, value: shapeKey)

            // State content, laid over the shape's rect.
            content
                .frame(width: max(rect.width, 0.01), height: max(rect.height, 0.01))
                .position(x: rect.midX, y: bounds.height - rect.midY)
                .opacity(fade.visible ? 1 : 0)
                .allowsHitTesting(fade.visible)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .task(id: stateKey) {
            fade.schedule()
        }
    }

    // MARK: shape/content keys

    /// Identity of the current shape geometry; any change re-animates.
    private var shapeKey: String {
        let s = model.shapeSize(for: model.state)
        let r = model.radii(for: model.state)
        return "\(model.state)|\(s.w)x\(s.h)|\(r.top)x\(r.bottom)"
    }
    private var stateKey: String { "\(model.state)" }

    // MARK: content

    @ViewBuilder
    private var content: some View {
        switch model.state {
        case .idle:
            EmptyView()
        case .armed, .targeted:
            VStack(spacing: 6) {
                Image(systemName: "arrow.down.doc.fill")
                    .font(.system(size: 18, weight: .semibold))
                    .foregroundColor(model.state == .targeted ? .green : .white)
                Text(Strings.dropHint)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundColor(.white)
            }
            .frame(maxHeight: .infinity, alignment: .bottom)
            .padding(.bottom, 14)
        case .working, .failed:
            compactContent
        case .done:
            Text(model.failures.isEmpty ? Strings.done : Strings.doneWithFailures(model.failures.count))
                .font(.system(size: 13, weight: .semibold))
                .foregroundColor(.white)
                .frame(maxHeight: .infinity, alignment: .bottom)
                .padding(.bottom, 10)
        case .failureList:
            failureListContent
        case .engineFailed:
            engineFailedContent
        }
    }

    /// Step S2: clear engine-unavailable prompt + 重试 (spec: 明确提示和重试).
    private var engineFailedContent: some View {
        VStack(spacing: 6) {
            Text(Strings.engineFailedTitle)
                .font(.system(size: 12, weight: .semibold))
                .foregroundColor(.white)
            Text(model.engineError ?? "")
                .font(.system(size: 10))
                .foregroundColor(.white.opacity(0.75))
                .lineLimit(3)
                .multilineTextAlignment(.center)
            Button(action: onRetryEngine) {
                Text(Strings.engineRetry)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundColor(.white)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 3)
                    .background(Color.white.opacity(0.15))
                    .clipShape(Capsule())
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 18)
        .padding(.top, model.geometry.notchHeight + 6)
        .frame(maxHeight: .infinity, alignment: .bottom)
        .padding(.bottom, 8)
    }

    /// Compact layout: remaining count to the LEFT of the notch, ring (or red
    /// ✕N) to the RIGHT. The notch column itself emits no light, so nothing is
    /// drawn under it.
    private var compactContent: some View {
        let notchW = model.geometry.notchWidth
        let ringD = max(model.geometry.notchHeight - 10, 14)
        return HStack(spacing: 0) {
            Text("\(model.remaining)")
                .font(.system(size: 13, weight: .semibold).monospacedDigit())
                .foregroundColor(.white)
                .frame(width: notchW / 2 + 20, alignment: .trailing)
                .padding(.trailing, 12)
            Spacer(minLength: notchW)
            if !model.failures.isEmpty {
                Button(action: onOpenFailures) {
                    Text("✕\(model.failures.count)")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundColor(.red)
                }
                .buttonStyle(.plain)
                .padding(.leading, 16)
            } else {
                ProgressRing(progress: model.progress, diameter: ringD)
                    .padding(.leading, 16)
            }
        }
        .padding(.horizontal, 4)
    }

    private var failureListContent: some View {
        VStack(spacing: 6) {
            ScrollView {
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(Array(model.failures.enumerated()), id: \.offset) { _, f in
                        Text("\(f.name) — \(f.reason)")
                            .font(.system(size: 11))
                            .foregroundColor(.white.opacity(0.9))
                            .lineLimit(2)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
            }
            .frame(maxHeight: 4 * 26)
            Button(action: onClearFailures) {
                Text(Strings.clearFailures)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundColor(.white)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 3)
                    .background(Color.white.opacity(0.15))
                    .clipShape(Capsule())
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 18)
        .padding(.top, model.geometry.notchHeight + 6)
        .frame(maxHeight: .infinity, alignment: .bottom)
        .padding(.bottom, 8)
    }

    // MARK: helpers

    private struct ProgressRing: View {
        let progress: Double
        let diameter: CGFloat

        var body: some View {
            ZStack {
                Circle()
                    .stroke(Color.white.opacity(0.2), lineWidth: 2.5)
                Circle()
                    .trim(from: 0, to: max(0, min(1, progress)))
                    .stroke(Color.green, style: StrokeStyle(lineWidth: 2.5, lineCap: .round))
                    .rotationEffect(.degrees(-90))
            }
            .frame(width: diameter, height: diameter)
        }
    }
}

/// Content fade: hidden on state change, fades in 0.10s later so the shape has
/// grown first. A plain class stands in for `@State` (no macro plugin here).
@Observable
final class NotchFade {
    var visible = false
    private var work: DispatchWorkItem?

    func schedule() {
        work?.cancel()
        visible = false
        let w = DispatchWorkItem { [weak self] in
            withAnimation(.easeOut(duration: 0.15)) { self?.visible = true }
        }
        work = w
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.10, execute: w)
    }
}

