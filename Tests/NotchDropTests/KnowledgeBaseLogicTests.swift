import XCTest
@testable import NotchDrop

/// Step 2e: UI-logic tests via `swift test` (the spec's new home for
/// interface-logic tests; the CLI suites stay in test_all.sh and migrate
/// piece by piece). Covers the testable core of the knowledge-base window:
/// debounce + stale cancellation, sidebar count aggregation, document
/// browsing, FTS search, and SafeMarkdown detail rendering.
final class KnowledgeBaseLogicTests: XCTestCase {

    // MARK: QueryDebouncer — latest wins, cancelled never fires

    final class FakeClock {
        var pending: [(() -> Void)] = []
        func runAll() {
            let items = pending
            pending = []
            items.forEach { $0() }
        }
    }

    func testDebouncerLatestWins() {
        let clock = FakeClock()
        let d = QueryDebouncer(delay: 0.25) { _, body in clock.pending.append(body) }
        var fired: [String] = []
        d.schedule { fired.append("first") }
        d.schedule { fired.append("second") }
        XCTAssertEqual(clock.pending.count, 2)
        clock.runAll()
        // The first schedule was cancelled by the second → only "second" ran.
        XCTAssertEqual(fired, ["second"])
    }

    func testDebouncerCancelPending() {
        let clock = FakeClock()
        let d = QueryDebouncer(delay: 0.25) { _, body in clock.pending.append(body) }
        var fired = 0
        d.schedule { fired += 1 }
        d.cancelPending()
        clock.runAll()
        XCTAssertEqual(fired, 0)
    }

    func testDebouncerFiresAfterDelayAlone() {
        let clock = FakeClock()
        let d = QueryDebouncer(delay: 0.25) { _, body in clock.pending.append(body) }
        var fired = 0
        d.schedule { fired += 1 }
        XCTAssertEqual(fired, 0)          // not fired synchronously
        clock.runAll()
        XCTAssertEqual(fired, 1)          // fired when the window elapsed
    }

    // MARK: model against a small seeded library

    private func makeModel() -> (KnowledgeBaseModel, LibraryStore, IndexStore) {
        let root = URL(fileURLWithPath: "/tmp/notchdrop-kbtests-lib")
        try? FileManager.default.removeItem(at: root)
        let lib = LibraryStore(root: root)
        try! lib.ensureDirs()
        let idx = try! IndexStore(path: lib.indexDir.appendingPathComponent("index.sqlite").path)
        let cache = try! EmbeddingCache(
            path: lib.indexDir.appendingPathComponent("embcache.sqlite").path)
        let gw = ModelGateway(usageStore: idx)      // no providers → FTS-only
        let vs = ResidentVectorStore(model: "none", dim: 1)
        let search = SearchService(index: idx, vectors: vs, gateway: gw)
        let review = ReviewService(store: lib, index: idx)
        let trash = TrashService(store: lib, index: idx)
        let cleanup = CleanupService(store: lib, index: idx, trash: trash)
        let storage = StorageService(store: lib, index: idx, embCache: cache)
        let model = KnowledgeBaseModel(lib: lib, index: idx, search: search, review: review,
                                       cleanup: cleanup, trash: trash, storage: storage,
                                       debouncer: QueryDebouncer(delay: 0))
        return (model, lib, idx)
    }

    private func seedDocs(_ idx: IndexStore, bodies: [String]) throws {
        let now = Int(Date().timeIntervalSince1970)
        try idx.db.transaction { db in
            for (i, body) in bodies.enumerated() {
                let id = "seedtest\(i)"
                try db.stmt("""
                    INSERT INTO documents(id,path,title,source_type,source,created,content_hash,
                        language,category,status,generated,kind,enriched_by,embedding_model,indexed_at)
                    VALUES(?,?,?,?,?,?,?,?,?,?,?,?,?,?,?)
                    """)
                    .bind(1, id).bind(2, "/tmp/seedtest\(i).md").bind(3, "Seed\(i)")
                    .bind(4, "file").bind(5, "/src/\(i)")
                    .bind(6, now).bind(7, "h\(i)").bind(8, "zh").bind(9, "misc")
                    .bind(10, "indexed").bind(11, 0).bind(12, "original")
                    .bind(13, "").bind(14, "").bind(15, now).run()
                try db.stmt("INSERT INTO chunks(doc_id,ordinal,text,dim) VALUES(?,?,?,?)")
                    .bind(1, id).bind(2, 0).bind(3, body).bind(4, 0).run()
                let cid = db.lastInsertRowId
                try db.stmt("INSERT INTO chunks_fts(tokens,doc_id,chunk_id) VALUES(?,?,?)")
                    .bind(1, Tokenizer.ftsValue(body)).bind(2, id).bind(3, cid).run()
            }
        }
    }

    /// Polls a condition on the main run loop (model callbacks land on main).
    private func waitMain(_ cond: @escaping () -> Bool, timeout: TimeInterval = 15) {
        let exp = expectation(description: "cond")
        let deadline = Date().addingTimeInterval(timeout)
        func tick() {
            if cond() || Date() > deadline { exp.fulfill(); return }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { tick() }
        }
        tick()
        wait(for: [exp], timeout: timeout + 5)
    }

    func testSidebarCounts() throws {
        let (model, lib, idx) = makeModel()
        try seedDocs(idx, bodies: ["苹果 香蕉 水果", "日语 文法 学习", "旅行 计划 京都"])
        // One failed job + one trashed file.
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
        waitMain({ model.counts.docs == 3 && model.counts.failedJobs == 1
                   && model.counts.trash == 1 })
        XCTAssertEqual(model.counts.docs, 3)
        XCTAssertEqual(model.counts.failedJobs, 1)
        XCTAssertEqual(model.counts.trash, 1)
        XCTAssertEqual(model.counts.duplicates, 0)   // no vectors → no duplicate pairs
    }

    func testBrowseListsAllDocs() throws {
        let (model, _, idx) = makeModel()
        try seedDocs(idx, bodies: ["苹果 香蕉 水果", "日语 文法 学习", "旅行 计划 京都"])
        model.queryChanged("")
        waitMain({ model.browseDocs.count == 3 })
        XCTAssertEqual(model.browseTotal, 3)
        XCTAssertEqual(Set(model.browseDocs.map(\.id)),
                       ["seedtest0", "seedtest1", "seedtest2"])
    }

    func testSearchFTS() throws {
        let (model, _, idx) = makeModel()
        try seedDocs(idx, bodies: ["苹果 香蕉 水果", "日语 文法 学习", "旅行 计划 京都"])
        model.queryChanged("苹果")
        waitMain({ !model.results.isEmpty })
        XCTAssertEqual(model.results.first?.docId, "seedtest0")
        XCTAssertEqual(model.total, 1)
        XCTAssertFalse(model.hasMore)
    }

    func testDetailRendersMarkdown() throws {
        let (model, _, idx) = makeModel()
        // seedtest0 with a real file + markdown body (heading/list/paragraph).
        let body = "# 标题\n\n正文内容 苹果 香蕉\n\n- 项目一\n- 项目二\n"
        try seedDocs(idx, bodies: [body])
        let file = URL(fileURLWithPath: "/tmp/seedtest0.md")
        var fm = Frontmatter()
        fm.set("id", "seedtest0"); fm.set("title", "Seed0")
        fm.body = Data(body.utf8)
        try fm.serialize().write(to: file, options: [.atomic])
        try idx.db.stmt("UPDATE documents SET path=? WHERE id='seedtest0'")
            .bind(1, file.path).run()

        model.selectDoc("seedtest0")
        waitMain({ !model.detailBlocks.isEmpty })
        XCTAssertEqual(model.detailTitle, "Seed0")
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
        XCTAssertEqual(kinds, ["h1", "p", "li", "li"])
    }
}