import SwiftUI
import Observation

/// View-local UI state (confirmations + per-row drafts). An @Observable
/// holder instead of @State: this toolchain (CommandLineTools, no Xcode)
/// ships no libSwiftUIMacros.dylib, so the @State macro does not expand.
@Observable
final class KBViewUIState {
    var confirmMerge: CleanupService.DuplicatePair?
    var confirmEmptyTrash = false
    var confirmCleanCache = false
    /// Per-row category input for the review queue (docId → text).
    var categoryDrafts: [String: String] = [:]
}

/// Step 2e: the three-column knowledge-base window — sidebar (counts, each
/// row a section entry from 2f on), list (search results / document browser
/// / section lists), detail (SafeMarkdown rendering). Search input is
/// debounced (~250ms) and stale queries are cancelled (KnowledgeBaseModel);
/// the UI never touches the database or files directly — services only
/// (threading + layering convention, DESIGN_RAG §5.5).
///
/// Step 2f sections: 提问 (ask, SafeMarkdown answer + citation chips),
/// 待整理 (review queue), 疑似重复 (merge/keep-both), 处理失败 (retry),
/// 回收站 (restore / empty with double confirm), 存储 (stats + cache clean
/// with re-cost warning). Destructive actions confirm first; deletes go to
/// trash and are restorable (undoable by design).
///
/// Layout note: plain `HStack` columns instead of `NavigationSplitView` —
/// NavigationSplitView cannot be rendered offscreen (ImageRenderer returns a
/// placeholder), which the screenshot deliverable needs; the HStack gives the
/// same three-column UX in a fixed-size window.
///
/// `renderSafe` (screenshot hook): swaps the scroll/lazy CONTAINERS for plain
/// stacks and the TextField for a static box, so ImageRenderer can render the
/// view offscreen — the headless session cannot capture the screen and
/// ImageRenderer does not materialize ScrollView/LazyVStack content. Row
/// views, colors, fonts and data are IDENTICAL to the live UI; only the
/// containers differ.
struct KnowledgeBaseView: View {
    @Bindable var model: KnowledgeBaseModel
    var renderSafe = false
    @Bindable var ui: KBViewUIState = .init()

    var body: some View {
        Group {
            if let err = model.indexError {
                // S1: index open failure — explicit prompt, no content.
                // S4 A9: plus the way out — open settings, or point the
                // library at a new location / create one right here.
                VStack(spacing: 8) {
                    Text(Strings.indexOpenFailedTitle)
                        .font(.system(size: 14, weight: .semibold))
                    Text(err)
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                    if let recErr = model.recoveryError {
                        Text(recErr)
                            .font(.system(size: 12))
                            .foregroundStyle(.red)
                            .multilineTextAlignment(.center)
                    }
                    HStack(spacing: 12) {
                        Button(Strings.openSettings) { model.onOpenSettings?() }
                        Button(Strings.chooseLibraryLocation) { model.onChooseLibrary?() }
                        Button(Strings.newLibrary) { model.onNewLibrary?() }
                    }
                    .padding(.top, 8)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .padding(24)
            } else {
                VStack(spacing: 0) {
                    if let notice = model.settingsNotice {
                        // S3 review 第 1 轮 必改 1: settings unreadable —
                        // defaults in use, auto-clean paused. Stays visible
                        // until the file decodes again.
                        Text(notice)
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 4)
                    }
                    if let notice = model.libraryNotice {
                        // S3 review 第 1 轮 必改 4: subdirectories missing,
                        // not recreated — the window says which ones.
                        Text(notice)
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 4)
                    }
                    if let notice = model.reembedNotice {
                        // S4 review 第 2 轮 应改 3: the rebuild enqueue after
                        // a model switch failed — stays until a save re-queues
                        // it successfully.
                        Text(notice)
                            .font(.system(size: 11))
                            .foregroundStyle(.orange)
                            .multilineTextAlignment(.center)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 4)
                    }
                    if let err = model.indexerError {
                        // Review #3: the indexer stopped on a write failure —
                        // the reason stays visible until the next good pass.
                        Text(err)
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 4)
                    }
                    HStack(spacing: 0) {
                        sidebarColumn
                            .frame(width: 220)
                        Divider()
                        listColumn
                            .frame(width: 380)
                        Divider()
                        detailColumn
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                    }
                    .frame(minWidth: 860, minHeight: 520)
                }
            }
        }
        .background(Color(nsColor: .windowBackgroundColor))
        .onAppear { if !renderSafe { model.refreshCounts(force: true) } }
        .confirmationDialog("合并重复?", isPresented: Binding(
            get: { ui.confirmMerge != nil },
            set: { if !$0 { ui.confirmMerge = nil } }
        ), presenting: ui.confirmMerge) { pair in
            Button("保留《\(pair.titleA)》,将《\(pair.titleB)》移到回收站") {
                model.mergePair(keepId: pair.docIdA, trashId: pair.docIdB)
                ui.confirmMerge = nil
            }
            Button("取消", role: .cancel) { ui.confirmMerge = nil }
        } message: { pair in
            Text("相似度 \(String(format: "%.3f", pair.similarity))。被合并的一篇进入回收站,可随时恢复。")
        }
        .confirmationDialog(Strings.trashConfirmEmpty(model.trashItems.count),
                            isPresented: $ui.confirmEmptyTrash) {
            Button(Strings.trashConfirmEmptyAgain, role: .destructive) {
                model.emptyTrash(confirmed: true)
            }
            Button("取消", role: .cancel) {}
        }
        .confirmationDialog(Strings.cacheCleanWarning(
                                model.storageStats?.chunksToReembed ?? 0),
                            isPresented: $ui.confirmCleanCache) {
            Button("清理缓存", role: .destructive) { model.cleanEmbeddingCache() }
            Button("取消", role: .cancel) {}
        }
    }

    // MARK: sidebar — counts (待整理/疑似重复/处理失败/回收站/存储)

    private var sidebarContent: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("概览")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(.secondary)
            sectionRow(.browse, "文档", "\(model.counts.docs)")
            sectionRow(.ask, "提问", "")
            sectionRow(.review, "待整理", "\(model.counts.review)")
            sectionRow(.duplicates, "疑似重复", "\(model.counts.duplicates)")
            sectionRow(.failed, "处理失败", "\(model.counts.failedJobs)")
            sectionRow(.trash, "回收站", "\(model.counts.trash)")
            Divider()
            Text("存储")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(.secondary)
            sectionRow(.storage, "库文件", String(format: "%.1f MB", model.counts.libraryMB))
            countRow("索引", String(format: "%.1f MB", model.counts.indexMB))
            countRow("嵌入缓存", String(format: "%.1f MB", model.counts.cacheMB))
            Spacer(minLength: 0)
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var sidebarColumn: some View {
        Group {
            if renderSafe {
                sidebarContent
            } else {
                ScrollView { sidebarContent }
            }
        }
        .background(Color(nsColor: .windowBackgroundColor))
    }

    private func sectionRow(_ s: KnowledgeBaseModel.Section,
                            _ label: String, _ value: String) -> some View {
        Button {
            model.loadSection(s)
        } label: {
            HStack {
                Text(label).font(.system(size: 12))
                Spacer()
                if !value.isEmpty {
                    Text(value)
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                }
            }
            .padding(.vertical, 2)
            .padding(.horizontal, 6)
            .background(model.section == s
                        ? Color.accentColor.opacity(0.18) : Color.clear)
            .clipShape(RoundedRectangle(cornerRadius: 4))
        }
        .buttonStyle(.plain)
    }

    private func countRow(_ label: String, _ value: String) -> some View {
        HStack {
            Text(label).font(.system(size: 12))
            Spacer()
            Text(value)
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
                .monospacedDigit()
        }
    }

    // MARK: list column — per section

    private var listColumn: some View {
        VStack(spacing: 0) {
            switch model.section {
            case .browse:
                searchBox
                Divider()
                if model.query.trimmingCharacters(in: .whitespaces).isEmpty {
                    browseList
                } else {
                    resultList
                }
            case .ask:
                askSection
            case .review:
                sectionHeader("待整理")
                reviewList
            case .duplicates:
                sectionHeader("疑似重复")
                duplicateList
            case .failed:
                sectionHeader("处理失败")
                failedList
            case .trash:
                sectionHeader("回收站")
                trashList
            case .storage:
                sectionHeader("存储")
                storagePanel
            }
            Spacer(minLength: 0)
        }
        .frame(maxHeight: .infinity, alignment: .top)
        .background(Color(nsColor: .controlBackgroundColor))
    }

    private func sectionHeader(_ title: String) -> some View {
        HStack {
            Text(title).font(.system(size: 13, weight: .semibold))
            Spacer()
        }
        .padding(8)
    }

    private var searchBox: some View {
        HStack {
            Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
            if renderSafe {
                // Static replica of the search field (TextField does not
                // render offscreen); shows the live query.
                Text(model.query.isEmpty ? "搜索知识库…" : model.query)
                    .font(.system(size: 13))
                    .foregroundStyle(model.query.isEmpty ? .secondary : .primary)
                    .frame(maxWidth: .infinity, alignment: .leading)
            } else {
                TextField("搜索知识库…", text: Binding(
                    get: { model.query },
                    set: { model.queryChanged($0) }
                ))
                .textFieldStyle(.plain)
            }
            if model.searching {
                ProgressView().controlSize(.small)
            }
        }
        .padding(8)
    }

    private func resultRow(_ hit: SearchHit) -> some View {
        rowButton(selected: model.selectedDocId == hit.docId) {
            model.selectDoc(hit.docId)
        } content: {
            VStack(alignment: .leading, spacing: 2) {
                HStack {
                    Text(hit.title)
                        .font(.system(size: 13, weight: .medium))
                        .lineLimit(1)
                    Spacer()
                    Text(hit.matchedBy == "both" ? "FTS+向量"
                         : hit.matchedBy == "fts" ? "FTS" : "向量")
                        .font(.system(size: 10))
                        .foregroundStyle(.secondary)
                }
                Text(hit.snippet)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }
        }
    }

    private var resultList: some View {
        let rows = VStack(alignment: .leading, spacing: 0) {
            ForEach(Array(model.results.enumerated()), id: \.offset) { _, hit in
                resultRow(hit)
            }
            if model.hasMore {
                Button("加载更多(\(model.results.count)/\(model.total))") {
                    model.loadMore()
                }
                .frame(maxWidth: .infinity)
                .padding(8)
            }
            if model.results.isEmpty && !model.searching {
                Text(Strings.askNoContext)
                    .foregroundStyle(.secondary)
                    .padding(12)
            }
        }
        return Group {
            if renderSafe {
                rows
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) { rows }
                }
            }
        }
    }

    private var browseList: some View {
        let rows = VStack(alignment: .leading, spacing: 0) {
            ForEach(Array(model.browseDocs.enumerated()), id: \.offset) { _, doc in
                rowButton(selected: model.selectedDocId == doc.id) {
                    model.selectDoc(doc.id)
                } content: {
                    Text(doc.title)
                        .font(.system(size: 13))
                        .lineLimit(1)
                }
            }
            if model.hasMoreBrowse {
                Button("加载更多(\(model.browseDocs.count)/\(model.browseTotal))") {
                    model.loadBrowseMore()
                }
                .frame(maxWidth: .infinity)
                .padding(8)
            }
        }
        return Group {
            if renderSafe {
                rows
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) { rows }
                }
            }
        }
    }

    /// Action button that renders as static text offscreen (ImageRenderer
    /// draws live Buttons as a placeholder glyph).
    @ViewBuilder
    private func actionChip(_ title: String, _ action: @escaping () -> Void) -> some View {
        if renderSafe {
            Text(title)
                .font(.system(size: 12))
                .foregroundColor(.accentColor)
                .padding(.horizontal, 8)
                .padding(.vertical, 3)
                .overlay(RoundedRectangle(cornerRadius: 5).stroke(Color.accentColor.opacity(0.5)))
        } else {
            Button(title, action: action)
        }
    }

    private func rowButton<Content: View>(selected: Bool,
                                          _ action: @escaping () -> Void,
                                          @ViewBuilder content: () -> Content) -> some View {
        Button(action: action) {
            content()
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(selected ? Color.accentColor.opacity(0.18) : Color.clear)
        }
        .buttonStyle(.plain)
    }

    // MARK: 2f — ask section

    private var askSection: some View {
        VStack(spacing: 0) {
            HStack {
                if renderSafe {
                    Text(model.askQuestion.isEmpty ? "向知识库提问…" : model.askQuestion)
                        .font(.system(size: 13))
                        .foregroundStyle(model.askQuestion.isEmpty ? .secondary : .primary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                } else {
                    TextField("向知识库提问…", text: Binding(
                        get: { model.askQuestion },
                        set: { model.askQuestion = $0 }
                    ))
                    .textFieldStyle(.plain)
                    .onSubmit { model.ask(model.askQuestion) }
                }
                if renderSafe {
                    // Static replica (ImageRenderer draws live Buttons as a
                    // placeholder glyph offscreen).
                    Text("提问")
                        .font(.system(size: 13))
                        .foregroundStyle(model.askQuestion.isEmpty ? .secondary : .primary)
                } else {
                    Button("提问") { model.ask(model.askQuestion) }
                        .disabled(model.asking || model.askQuestion.isEmpty)
                }
                if model.asking { ProgressView().controlSize(.small) }
            }
            .padding(8)
            Divider()
            askAnswer
        }
    }

    @ViewBuilder
    private var askAnswer: some View {
        if let r = model.askResult {
            Group {
                if renderSafe { answerContent(r) } else { ScrollView { answerContent(r) } }
            }
        } else {
            Text("提问后,答案与引用会显示在这里。答案只来自检索到的片段,无证据时拒答。")
                .foregroundStyle(.secondary)
                .font(.system(size: 12))
                .padding(12)
        }
    }

    @ViewBuilder
    private func answerContent(_ r: AskService.AskResult) -> some View {
        VStack(alignment: .leading, spacing: 10) {
                    if r.status == .ok {
                        MarkdownBlocksView(blocks: SafeMarkdown.blocks(r.answer),
                                           renderSafe: renderSafe)
                        if !r.citations.isEmpty {
                            Text("引用")
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundStyle(.secondary)
                            ForEach(Array(r.citations.enumerated()), id: \.offset) { _, c in
                                Button {
                                    model.openCitation(c)
                                } label: {
                                    HStack(spacing: 4) {
                                        Text(c.label)
                                            .font(.system(size: 10, weight: .semibold))
                                            .padding(.horizontal, 4)
                                            .padding(.vertical, 1)
                                            .background(Color.accentColor.opacity(0.2))
                                            .clipShape(RoundedRectangle(cornerRadius: 4))
                                        Text(c.title)
                                            .font(.system(size: 11))
                                            .lineLimit(1)
                                    }
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    } else {
                        Text(askStatusText(r))
                            .foregroundStyle(.secondary)
                            .padding(12)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func askStatusText(_ r: AskService.AskResult) -> String {
        switch r.status {
        case .ok: return r.answer
        case .refused: return r.detail.isEmpty ? Strings.askNoContext : r.detail
        case .chatNotConfigured: return Strings.notConfigured
        case .budgetExceeded: return Strings.askBudgetExceeded
        case .networkFailure: return Strings.askNetwork(r.detail)
        case .badReply: return Strings.askBadReply(r.detail)
        }
    }

    // MARK: 2f — review section

    private var reviewList: some View {
        let rows = VStack(alignment: .leading, spacing: 0) {
            if model.reviewItems.isEmpty {
                Text("没有待整理的文档")
                    .foregroundStyle(.secondary).padding(12)
            }
            ForEach(Array(model.reviewItems.enumerated()), id: \.element.docId) { _, item in
                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Text(item.title).font(.system(size: 13)).lineLimit(1)
                        Spacer()
                        Text(item.reason == "empty_category" ? "无分类" : "低置信")
                            .font(.system(size: 10))
                            .foregroundStyle(.secondary)
                    }
                    if let conf = item.confidence {
                        Text(String(format: "置信度 %.2f", conf))
                            .font(.system(size: 10)).foregroundStyle(.tertiary)
                    }
                    HStack(spacing: 6) {
                        if renderSafe {
                            Text(item.category ?? "")
                                .font(.system(size: 11)).foregroundStyle(.secondary)
                        } else {
                            TextField(item.category ?? "新分类", text: Binding(
                                get: { ui.categoryDrafts[item.docId] ?? "" },
                                set: { ui.categoryDrafts[item.docId] = $0 }
                            ))
                            .textFieldStyle(.roundedBorder)
                            .frame(width: 120)
                        }
                        actionChip("确认") { model.confirmReview(item.docId) }
                        actionChip("应用分类") {
                            let v = ui.categoryDrafts[item.docId] ?? ""
                            if !v.isEmpty { model.changeReviewCategory(item.docId, to: v) }
                        }
                    }
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                Divider()
            }
        }
        return Group {
            if renderSafe { rows } else { ScrollView { LazyVStack(alignment: .leading, spacing: 0) { rows } } }
        }
    }

    // MARK: 2f — duplicates section

    private var duplicateList: some View {
        let rows = VStack(alignment: .leading, spacing: 0) {
            if model.dupPairs.isEmpty {
                Text("没有疑似重复")
                    .foregroundStyle(.secondary).padding(12)
            }
            ForEach(Array(model.dupPairs.enumerated()), id: \.offset) { _, pair in
                VStack(alignment: .leading, spacing: 4) {
                    Text("\(pair.titleA)  ↔  \(pair.titleB)")
                        .font(.system(size: 12)).lineLimit(2)
                    Text(String(format: "相似度 %.3f", pair.similarity))
                        .font(.system(size: 10)).foregroundStyle(.secondary)
                    HStack {
                        actionChip("合并") { ui.confirmMerge = pair }
                        actionChip("都保留") { model.keepBoth(pair.docIdA, pair.docIdB) }
                    }
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                Divider()
            }
        }
        return Group {
            if renderSafe { rows } else { ScrollView { LazyVStack(alignment: .leading, spacing: 0) { rows } } }
        }
    }

    // MARK: 2f — failed section

    private var failedList: some View {
        let rows = VStack(alignment: .leading, spacing: 0) {
            if model.failedJobs.isEmpty {
                Text("没有处理失败的文档")
                    .foregroundStyle(.secondary).padding(12)
            }
            ForEach(Array(model.failedJobs.enumerated()), id: \.element.id) { _, job in
                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Text(job.docId).font(.system(size: 12)).lineLimit(1)
                        Spacer()
                        Text(job.stage).font(.system(size: 10)).foregroundStyle(.secondary)
                    }
                    if !job.lastError.isEmpty {
                        Text(job.lastError)
                            .font(.system(size: 10)).foregroundStyle(.secondary).lineLimit(2)
                    }
                    actionChip("重试") { model.retryFailedJob(job.id) }
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                Divider()
            }
        }
        return Group {
            if renderSafe { rows } else { ScrollView { LazyVStack(alignment: .leading, spacing: 0) { rows } } }
        }
    }

    // MARK: 2f — trash section

    private var trashList: some View {
        let rows = VStack(alignment: .leading, spacing: 0) {
            if model.trashItems.isEmpty {
                Text("回收站是空的")
                    .foregroundStyle(.secondary).padding(12)
            }
            ForEach(Array(model.trashItems.enumerated()), id: \.element.docId) { _, item in
                VStack(alignment: .leading, spacing: 4) {
                    Text(item.title).font(.system(size: 12)).lineLimit(1)
                    if let at = item.trashedAt {
                        Text(at.formatted(date: .abbreviated, time: .shortened))
                            .font(.system(size: 10)).foregroundStyle(.secondary)
                    }
                    actionChip("恢复") { model.restoreTrashed(item.docId) }
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                Divider()
            }
            if !model.trashItems.isEmpty {
                actionChip("清空回收站…") { ui.confirmEmptyTrash = true }
                    .frame(maxWidth: .infinity)
                    .padding(8)
            }
        }
        return Group {
            if renderSafe { rows } else { ScrollView { LazyVStack(alignment: .leading, spacing: 0) { rows } } }
        }
    }

    // MARK: 2f — storage section

    private var storagePanel: some View {
        let rows = VStack(alignment: .leading, spacing: 8) {
            if let s = model.storageStats {
                countRow("文档数", "\(s.docCount)")
                ForEach(Array(s.byZone.keys.sorted()), id: \.self) { zone in
                    countRow(zone, "\(s.byZone[zone] ?? 0)")
                }
                countRow("库文件", String(format: "%.1f MB",
                                          Double(s.libraryBytes) / 1_048_576))
                countRow("索引", String(format: "%.1f MB",
                                        Double(s.indexBytes) / 1_048_576))
                countRow("嵌入缓存", String(format: "%.1f MB",
                                            Double(s.cacheBytes) / 1_048_576))
                countRow("缓存条目", "\(s.embCacheEntries)")
                ForEach(Array(s.monthlyGrowth.keys.sorted()), id: \.self) { ym in
                    countRow(ym, "\(s.monthlyGrowth[ym] ?? 0)")
                }
                actionChip("清理嵌入缓存…") { ui.confirmCleanCache = true }
                    .padding(.top, 6)
            } else {
                Text("加载中…").foregroundStyle(.secondary).padding(12)
            }
        }
        return Group {
            if renderSafe { rows } else { ScrollView { rows } }
        }
        .padding(.horizontal, 10)
    }

    // MARK: detail column

    private var detailColumn: some View {
        Group {
            if model.selectedDocId == nil {
                Text("选择一篇文档查看内容")
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                VStack(alignment: .leading, spacing: 0) {
                    Text(model.detailTitle)
                        .font(.system(size: 16, weight: .semibold))
                        .padding(.horizontal, 16)
                        .padding(.top, 12)
                    if model.citationNotFound {
                        // Step 2f fix §3 fallback: the cited chunk couldn't
                        // be located in the body — open + prompt, no scroll.
                        Text("未能定位引用片段——已打开文档全文")
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 16)
                            .padding(.top, 2)
                    }
                    if model.detailTruncated {
                        Button("显示全部(正文超过 \(KnowledgeBaseModel.detailBodyCap / 1000)KB)") {
                            model.showAllDetail()
                        }
                        .padding(.horizontal, 16)
                        .padding(.top, 4)
                    }
                    MarkdownBlocksView(blocks: model.detailBlocks,
                                       renderSafe: renderSafe,
                                       scrollRange: model.detailScrollRange,
                                       scrollToken: model.detailScrollToken)
                    Divider()
                    Text(model.detailPath)
                        .font(.system(size: 10))
                        .foregroundStyle(.tertiary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .padding(.horizontal, 16)
                        .padding(.vertical, 6)
                }
            }
        }
        .background(Color(nsColor: .textBackgroundColor))
    }
}