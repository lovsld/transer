import Foundation

/// Step 2e/2f: UI-logic acceptance suite — the `kbtest` CLI subcommand.
///
/// Same coverage the spec asked for under `swift test`, in the repo's
/// CLI-suite tradition (searchtest/asktest/…): this toolchain (CommandLine
/// Tools, no Xcode) ships no XCTest.framework and never passes the
/// swift-testing macro plugin to test-target compile jobs, so a SwiftPM
/// test target cannot build here. The model's main-thread dispatcher is
/// injected synchronously (KnowledgeBaseModel.dispatchMain) so every
/// assertion runs without a runloop; background-queue results are polled.
enum KnowledgeBaseTests {
    static func run() throws -> Int32 {
        var fails = 0
        func check(_ name: String, _ cond: Bool) {
            print("\(cond ? "ok  " : "FAIL") \(name)")
            if !cond { fails += 1 }
        }

        // MARK: QueryDebouncer — latest wins, cancelled never fires

        do {
            var pending: [(() -> Void)] = []
            let d = QueryDebouncer(delay: 0.25) { _, body in pending.append(body) }
            var fired: [String] = []
            d.schedule { fired.append("first") }
            d.schedule { fired.append("second") }
            check("debouncer: two schedules pending", pending.count == 2)
            pending.forEach { $0() }; pending = []
            check("debouncer: latest wins", fired == ["second"])
        }
        do {
            var pending: [(() -> Void)] = []
            let d = QueryDebouncer(delay: 0.25) { _, body in pending.append(body) }
            var fired = 0
            d.schedule { fired += 1 }
            d.cancelPending()
            pending.forEach { $0() }
            check("debouncer: cancelled never fires", fired == 0)
        }
        do {
            var pending: [(() -> Void)] = []
            let d = QueryDebouncer(delay: 0.25) { _, body in pending.append(body) }
            var fired = 0
            d.schedule { fired += 1 }
            check("debouncer: not fired synchronously", fired == 0)
            pending.forEach { $0() }
            check("debouncer: fired when window elapses", fired == 1)
        }

        // MARK: model against seeded libraries

        func makeModel(_ name: String, root: URL? = nil,
                       syncDebouncer: Bool = false) -> (KnowledgeBaseModel, LibraryStore, IndexStore) {
            let root = root ?? URL(fileURLWithPath: "/tmp/notchdrop-kbtests-\(name)")
            try? FileManager.default.removeItem(at: root)
            let lib = LibraryStore(root: root)
            try! lib.ensureDirs()
            let idx = try! IndexStore(path: lib.indexDir.appendingPathComponent("index.sqlite").path)
            idx.libraryRoot = lib.root
            let cache = try! EmbeddingCache(
                path: lib.indexDir.appendingPathComponent("embcache.sqlite").path)
            let gw = ModelGateway(usageStore: idx)      // no providers → FTS-only
            let vs = ResidentVectorStore(model: "none", dim: 1)
            let search = SearchService(index: idx, vectors: vs, gateway: gw, libraryRoot: lib.root)
            let review = ReviewService(store: lib, index: idx)
            let trash = TrashService(store: lib, index: idx)
            let cleanup = CleanupService(store: lib, index: idx, trash: trash)
            let storage = StorageService(store: lib, index: idx, embCache: cache)
            let debouncer = syncDebouncer
                ? QueryDebouncer(delay: 0) { _, body in body() }
                : QueryDebouncer(delay: 0)
            let model = KnowledgeBaseModel(lib: lib, index: idx, search: search, review: review,
                                           cleanup: cleanup, trash: trash, storage: storage,
                                           gateway: gw, debouncer: debouncer)
            model.dispatchMain = { $0() }   // synchronous — no runloop here
            return (model, lib, idx)
        }

        func seedDocs(_ idx: IndexStore, bodies: [String],
                      pathPrefix: String = "/tmp/seedtest",
                      baseIndexedAt: Int? = nil) throws {
            let now = baseIndexedAt ?? Int(Date().timeIntervalSince1970)
            try idx.db.transaction { db in
                for (i, body) in bodies.enumerated() {
                    let id = "seedtest\(i)"
                    let at = baseIndexedAt.map { $0 - i } ?? now
                    try db.stmt("""
                        INSERT INTO documents(id,path,title,source_type,source,created,content_hash,
                            language,category,status,generated,kind,enriched_by,embedding_model,indexed_at)
                        VALUES(?,?,?,?,?,?,?,?,?,?,?,?,?,?,?)
                        """)
                        .bind(1, id).bind(2, "\(pathPrefix)\(i).md").bind(3, "Seed\(i)")
                        .bind(4, "file").bind(5, "/src/\(i)")
                        .bind(6, now).bind(7, "h\(i)").bind(8, "zh").bind(9, "misc")
                        .bind(10, "indexed").bind(11, 0).bind(12, "original")
                        .bind(13, "").bind(14, "").bind(15, at).run()
                    try db.stmt("INSERT INTO chunks(doc_id,ordinal,text,dim) VALUES(?,?,?,?)")
                        .bind(1, id).bind(2, 0).bind(3, body).bind(4, 0).run()
                    let cid = db.lastInsertRowId
                    try db.stmt("INSERT INTO chunks_fts(tokens,doc_id,chunk_id) VALUES(?,?,?)")
                        .bind(1, Tokenizer.ftsValue(body)).bind(2, id).bind(3, cid).run()
                }
            }
        }

        func waitUntil(_ cond: () -> Bool, timeout: TimeInterval = 15) {
            let deadline = Date().addingTimeInterval(timeout)
            while !cond() && Date() < deadline { Thread.sleep(forTimeInterval: 0.02) }
        }

        do {
            let (model, lib, idx) = makeModel("counts")
            try seedDocs(idx, bodies: ["苹果 香蕉 水果", "日语 文法 学习", "旅行 计划 京都"])
            try idx.db.stmt("""
                INSERT INTO jobs(doc_id,stage,state,attempts,next_at,payload)
                VALUES('seedtest0','process','failed',1,0,NULL)
                """).run()
            try FileManager.default.createDirectory(at: lib.trash, withIntermediateDirectories: true)
            var fm = Frontmatter()
            fm.set("id", "trashed1"); fm.set("title", "T1")
            fm.body = Data("trashed body".utf8)
            try fm.serialize().write(to: lib.trash.appendingPathComponent("trashed1-1.md"),
                                     options: [.atomic])
            model.refreshCounts(force: true)
            waitUntil({ model.counts.docs == 3 && model.counts.failedJobs == 1
                        && model.counts.trash == 1 })
            check("counts: docs/failed/trash", model.counts.docs == 3
                  && model.counts.failedJobs == 1 && model.counts.trash == 1)
            check("counts: no vectors → no duplicates", model.counts.duplicates == 0)
        }

        do {
            let (model, _, idx) = makeModel("browse")
            try seedDocs(idx, bodies: ["苹果 香蕉 水果", "日语 文法 学习", "旅行 计划 京都"])
            model.queryChanged("")
            waitUntil({ model.browseDocs.count == 3 })
            check("browse: lists all docs", model.browseTotal == 3
                  && Set(model.browseDocs.map(\.id)) ==
                     ["seedtest0", "seedtest1", "seedtest2"])
        }

        do {
            let (model, _, idx) = makeModel("search", syncDebouncer: true)
            try seedDocs(idx, bodies: ["苹果 香蕉 水果", "日语 文法 学习", "旅行 计划 京都"])
            model.queryChanged("苹果")
            waitUntil({ !model.results.isEmpty })
            check("search: FTS hit + total", model.results.first?.docId == "seedtest0"
                  && model.total == 1 && !model.hasMore)
        }

        do {
            let (model, _, idx) = makeModel("detail")
            let body = "# 标题\n\n正文内容 苹果 香蕉\n\n- 项目一\n- 项目二\n"
            try seedDocs(idx, bodies: [body])
            let file = URL(fileURLWithPath: "/tmp/notchdrop-kbtests-detail-seedtest0.md")
            var fm = Frontmatter()
            fm.set("id", "seedtest0"); fm.set("title", "Seed0")
            fm.body = Data(body.utf8)
            try fm.serialize().write(to: file, options: [.atomic])
            try idx.db.stmt("UPDATE documents SET path=? WHERE id='seedtest0'")
                .bind(1, file.path).run()
            model.selectDoc("seedtest0")
            waitUntil({ !model.detailBlocks.isEmpty })
            let kinds = model.detailBlocks.map { block -> String in
                switch block.kind {
                case .heading(let l): return "h\(l)"
                case .paragraph: return "p"
                case .listItem: return "li"
                case .code: return "code"
                case .quote: return "quote"
                case .rule: return "rule"
                }
            }
            check("detail: markdown blocks", model.detailTitle == "Seed0"
                  && kinds == ["h1", "p", "li", "li"])
        }

        // Step 2e fix 1 — browse pagination appends, no duplicates, stable order.
        do {
            let (model, _, idx) = makeModel("page120")
            try seedDocs(idx, bodies: Array(repeating: "苹果 香蕉 水果", count: 120),
                         baseIndexedAt: 2_000_000_000)
            model.queryChanged("")
            waitUntil({ model.browseDocs.count == 50 })
            check("browse120: first page 50 of 120", model.browseTotal == 120)
            let firstPage = model.browseDocs.map(\.id)
            model.loadBrowseMore()
            waitUntil({ model.browseDocs.count == 100 })
            check("browse120: page 2 appends to 100", model.browseDocs.count == 100)
            check("browse120: no duplicates, order stable",
                  Set(model.browseDocs.map(\.id)).count == 100
                  && Array(model.browseDocs.prefix(50).map(\.id)) == firstPage)
            model.loadBrowseMore()
            waitUntil({ model.browseDocs.count == 120 })
            check("browse120: page 3 completes, hasMore false",
                  Set(model.browseDocs.map(\.id)).count == 120 && !model.hasMoreBrowse)
        }

        // Step 2e fix 2 — selectDoc race: a slow older selection never wins.
        do {
            let (model, _, _) = makeModel("race")
            model.docLoader = { id in
                if id == "slow" {
                    Thread.sleep(forTimeInterval: 0.4)
                    return ("", "SlowTitle", "slow body")
                }
                return ("", "FastTitle", "fast body")
            }
            model.selectDoc("slow")
            model.selectDoc("fast")
            waitUntil({ model.detailTitle == "FastTitle" })
            Thread.sleep(forTimeInterval: 0.6)   // let the slow read land
            check("select race: slow loses to fast",
                  model.detailTitle == "FastTitle"
                  && model.detailBlocks.map(\.text) == ["fast body"])
        }

        // Step 2e fix 3 — searching resets on clear; last input wins.
        do {
            let (model, _, idx) = makeModel("searching", syncDebouncer: true)
            try seedDocs(idx, bodies: ["苹果 香蕉 水果"])
            model.queryChanged("苹果")
            check("searching: true while in flight", model.searching)
            model.queryChanged("")
            check("searching: cleared branch resets", !model.searching)
            waitUntil({ model.browseDocs.count == 1 })
            check("searching: browse list shown after clear", model.results.isEmpty)
        }
        do {
            let (model, _, idx) = makeModel("rapid", syncDebouncer: true)
            try seedDocs(idx, bodies: ["苹果 香蕉 水果", "日语 文法 学习", "旅行 计划 京都"])
            for q in ["一", "二", "三", "四", "五", "六", "七", "八", "九", "京都"] {
                model.queryChanged(q)
            }
            waitUntil({ !model.results.isEmpty })
            check("rapid input: only last generation lands",
                  model.results.map(\.docId) == ["seedtest2"] && model.total == 1)
        }

        // Step 2e fix 6 — library root itself under archive/ still works.
        do {
            let root = URL(fileURLWithPath: "/tmp/notchdrop-kbtests-archroot/archive/Library")
            let (model, _, idx) = makeModel("archroot", root: root, syncDebouncer: true)
            try seedDocs(idx, bodies: ["苹果 香蕉 水果", "日语 文法 学习"],
                         pathPrefix: root.appendingPathComponent("library/2026/12").path)
            model.queryChanged("")
            waitUntil({ model.browseDocs.count == 2 })
            check("archive-named root: browse sees docs", model.browseTotal == 2)
            model.queryChanged("苹果")
            waitUntil({ !model.results.isEmpty })
            check("archive-named root: search sees docs",
                  model.results.first?.docId == "seedtest0")
        }

        // Step 2f — section loads go through services.
        do {
            let (model, lib, idx) = makeModel("sections")
            try seedDocs(idx, bodies: ["苹果 香蕉 水果"])
            try FileManager.default.createDirectory(at: lib.trash, withIntermediateDirectories: true)
            var fm = Frontmatter()
            fm.set("id", "trashed9"); fm.set("title", "T9")
            fm.body = Data("x".utf8)
            try fm.serialize().write(to: lib.trash.appendingPathComponent("t9.md"),
                                     options: [.atomic])
            model.loadSection(.review)
            waitUntil({ !model.reviewItems.isEmpty })
            check("sections: review queue", model.reviewItems.first?.docId == "seedtest0")
            model.loadSection(.trash)
            waitUntil({ model.trashItems.count == 1 })
            check("sections: trash list + section switch",
                  model.trashItems.first?.docId == "trashed9" && model.section == .trash)
        }

        print(fails == 0 ? "kbtest OK" : "kbtest FAILURES: \(fails)")
        return fails == 0 ? 0 : 1
    }
}