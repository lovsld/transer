import SwiftUI

/// Step 2e: the three-column knowledge-base window — sidebar (counts),
/// list (search results / document browser, paginated), detail (SafeMarkdown
/// rendering). Search input is debounced (~250ms) and stale queries are
/// cancelled (KnowledgeBaseModel); the UI never touches the database
/// directly (threading convention, DESIGN_RAG §5.5).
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

    var body: some View {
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
        .background(Color(nsColor: .windowBackgroundColor))
        .onAppear { if !renderSafe { model.refreshCounts(force: true) } }
    }

    // MARK: sidebar — counts (待整理/疑似重复/处理失败/回收站/存储)

    private var sidebarContent: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("概览")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(.secondary)
            countRow("文档", "\(model.counts.docs)")
            countRow("待整理", "\(model.counts.review)")
            countRow("疑似重复", "\(model.counts.duplicates)")
            countRow("处理失败", "\(model.counts.failedJobs)")
            countRow("回收站", "\(model.counts.trash)")
            Divider()
            Text("存储")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(.secondary)
            countRow("库文件", String(format: "%.1f MB", model.counts.libraryMB))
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

    // MARK: list column — search box + results/browse + pagination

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

    private var listColumn: some View {
        VStack(spacing: 0) {
            searchBox
            Divider()
            if model.query.trimmingCharacters(in: .whitespaces).isEmpty {
                browseList
            } else {
                resultList
            }
            Spacer(minLength: 0)
        }
        .frame(maxHeight: .infinity, alignment: .top)
        .background(Color(nsColor: .controlBackgroundColor))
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
                    MarkdownBlocksView(blocks: model.detailBlocks, renderSafe: renderSafe)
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