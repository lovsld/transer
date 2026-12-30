import SwiftUI
import Observation

/// Step 2e: renders SafeMarkdown blocks without ever loading remote
/// resources (no WKWebView, no images). Links follow the SafeMarkdown
/// verdict contract: http/https open ONLY after a confirmation dialog
/// showing the full URL; mailto opens directly; everything else renders as
/// plain text (never clickable).
///
/// UI state lives in an @Observable holder instead of @State: this
/// toolchain (CommandLineTools, no Xcode) ships no libSwiftUIMacros.dylib,
/// so the @State macro does not expand here. Observation macros do.
@Observable
final class MarkdownUIState {
    var confirmURL: String?
}

struct MarkdownBlocksView: View {
    let blocks: [SafeMarkdown.Block]
    /// Step 2e screenshot hook: plain stack instead of ScrollView so
    /// ImageRenderer can render the content offscreen (see KnowledgeBaseView).
    var renderSafe = false
    /// Step 2f fix §3: citation chip clicked — scroll to the first block
    /// whose SOURCE range overlaps this body range (Character offsets into
    /// the same markdown the blocks were parsed from). `scrollToken` bumps
    /// per request so re-clicking the same chip still re-scrolls; nil range
    /// = nothing requested. Overlap matching works with markup in the
    /// snippet — the old stripped-text `contains` did not.
    var scrollRange: Range<Int>? = nil
    var scrollToken: Int = 0
    @Bindable var ui: MarkdownUIState = .init()

    var body: some View {
        Group {
            if renderSafe {
                content
            } else {
                ScrollViewReader { proxy in
                    ScrollView { content }
                        .onChange(of: scrollToken) { _, _ in
                            guard let range = scrollRange else { return }
                            if let idx = SafeMarkdown.blockIndex(overlapping: range,
                                                                 in: blocks) {
                                withAnimation { proxy.scrollTo(idx, anchor: .top) }
                            }
                        }
                }
            }
        }
        .confirmationDialog("打开链接?", isPresented: Binding(
            get: { ui.confirmURL != nil },
            set: { if !$0 { ui.confirmURL = nil } }
        ), presenting: ui.confirmURL) { url in
            Button("打开 \(url)") {
                if let u = URL(string: url) { NSWorkspace.shared.open(u) }
                ui.confirmURL = nil
            }
            Button("取消", role: .cancel) { ui.confirmURL = nil }
        } message: { url in
            Text("即将打开外部链接:\n\(url)")
        }
    }

    private var content: some View {
        VStack(alignment: .leading, spacing: 10) {
            ForEach(Array(blocks.enumerated()), id: \.offset) { idx, block in
                blockView(block)
                    .id(idx)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(16)
    }

    @ViewBuilder
    private func blockView(_ block: SafeMarkdown.Block) -> some View {
        switch block.kind {
        case .heading(let level):
            Text(block.text)
                .font(.system(size: headingSize(level), weight: .bold))
                .foregroundColor(.primary)
                .padding(.top, 4)
        case .paragraph:
            inlineView(block.text, links: block.links, size: 13)
        case .code:
            Text(block.text)
                .font(.system(size: 12, design: .monospaced))
                .padding(8)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.gray.opacity(0.12))
                .clipShape(RoundedRectangle(cornerRadius: 6))
        case .quote:
            HStack(spacing: 8) {
                RoundedRectangle(cornerRadius: 2)
                    .fill(Color.gray.opacity(0.4))
                    .frame(width: 3)
                inlineView(block.text, links: block.links, size: 13)
                    .foregroundColor(.secondary)
            }
        case .listItem(let indent):
            HStack(alignment: .top, spacing: 6) {
                Text("•").foregroundColor(.secondary)
                inlineView(block.text, links: block.links, size: 13)
            }
            .padding(.leading, CGFloat(max(indent, 0)) * 16)
        case .rule:
            Divider()
        }
    }

    private func headingSize(_ level: Int) -> CGFloat {
        switch level {
        case 1: return 20
        case 2: return 16
        default: return 14
        }
    }

    /// Text with link chips appended below (links render as buttons; the
    /// verdict decides confirm-dialog vs direct-open vs plain text).
    private func inlineView(_ text: String, links: [SafeMarkdown.Link], size: CGFloat) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(text)
                .font(.system(size: size))
                .foregroundColor(.primary)
                .fixedSize(horizontal: false, vertical: true)
            ForEach(Array(links.enumerated()), id: \.offset) { _, link in
                Button {
                    open(link)
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "link")
                        Text(link.title.isEmpty ? link.href : link.title)
                            .lineLimit(1)
                    }
                    .font(.system(size: size - 1))
                }
                .buttonStyle(.plain)
                .foregroundColor(isClickable(link.verdict) ? .accentColor : .secondary)
            }
        }
    }

    private func open(_ link: SafeMarkdown.Link) {
        switch link.verdict {
        case .confirm(let url):
            ui.confirmURL = url         // dialog shows the FULL url first
        case .mailto(let url):
            if let u = URL(string: url) { NSWorkspace.shared.open(u) }
        case .reject:
            break                        // never clickable
        }
    }

    private func isClickable(_ v: SafeMarkdown.LinkVerdict) -> Bool {
        if case .reject = v { return false }
        return true
    }
}