import XCTest
@testable import NotchDrop

/// Step 2f fix (§0): UI-logic tests migrated back from the `kbtest` CLI
/// subcommand to a real SwiftPM test target — Xcode 27.3 is installed, so
/// the toolchain ships XCTest and `swift test` works. Cases migrate
/// incrementally; `kbtest` stays in test_all.sh (running both suites) until
/// the migration finishes.
///
/// The model's main-thread dispatcher is injected synchronously
/// (KnowledgeBaseModel.dispatchMain) so every assertion runs without a
/// runloop; background-queue results are polled with `waitUntil`.
final class KnowledgeBaseLogicTests: XCTestCase {

    // MARK: fixtures

    private func makeModel(_ name: String, root: URL? = nil,
                           syncDebouncer: Bool = false)
        -> (KnowledgeBaseModel, LibraryStore, IndexStore) {
        let root = root ?? URL(fileURLWithPath: "/tmp/notchdrop-xctests-\(name)")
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
        model.dispatchMain = { $0() }   // synchronous — no runloop in tests
        return (model, lib, idx)
    }

    private func seedDocs(_ idx: IndexStore, bodies: [String],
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

    /// Polls a condition (model callbacks land via the injected synchronous
    /// dispatcher on background queues).
    private func waitUntil(_ cond: () -> Bool, timeout: TimeInterval = 15,
                           _ message: String = "") {
        let deadline = Date().addingTimeInterval(timeout)
        while !cond() && Date() < deadline { Thread.sleep(forTimeInterval: 0.02) }
        XCTAssertTrue(cond(), message.isEmpty ? "condition not met within \(timeout)s" : message)
    }

    // MARK: QueryDebouncer — latest wins, cancelled never fires

    func testDebouncerLatestWins() {
        var pending: [(() -> Void)] = []
        let d = QueryDebouncer(delay: 0.25) { _, body in pending.append(body) }
        var fired: [String] = []
        d.schedule { fired.append("first") }
        d.schedule { fired.append("second") }
        XCTAssertEqual(pending.count, 2)
        pending.forEach { $0() }; pending = []
        // The first schedule was cancelled by the second → only "second" ran.
        XCTAssertEqual(fired, ["second"])
    }

    func testDebouncerCancelPending() {
        var pending: [(() -> Void)] = []
        let d = QueryDebouncer(delay: 0.25) { _, body in pending.append(body) }
        var fired = 0
        d.schedule { fired += 1 }
        d.cancelPending()
        pending.forEach { $0() }
        XCTAssertEqual(fired, 0)
    }

    func testDebouncerFiresAfterDelayAlone() {
        var pending: [(() -> Void)] = []
        let d = QueryDebouncer(delay: 0.25) { _, body in pending.append(body) }
        var fired = 0
        d.schedule { fired += 1 }
        XCTAssertEqual(fired, 0)          // not fired synchronously
        pending.forEach { $0() }
        XCTAssertEqual(fired, 1)          // fired when the window elapsed
    }

    // MARK: sidebar counts

    func testSidebarCounts() throws {
        let (model, lib, idx) = makeModel("counts")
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
        waitUntil({ model.counts.docs == 3 && model.counts.failedJobs == 1
                    && model.counts.trash == 1 },
                  "docs=3 failedJobs=1 trash=1")
        XCTAssertEqual(model.counts.docs, 3)
        XCTAssertEqual(model.counts.failedJobs, 1)
        XCTAssertEqual(model.counts.trash, 1)
        XCTAssertEqual(model.counts.duplicates, 0)   // no vectors → no duplicate pairs
    }

    // MARK: browse

    func testBrowseListsAllDocs() throws {
        let (model, _, idx) = makeModel("browse")
        try seedDocs(idx, bodies: ["苹果 香蕉 水果", "日语 文法 学习", "旅行 计划 京都"])
        model.queryChanged("")
        waitUntil({ model.browseDocs.count == 3 }, "3 docs listed")
        XCTAssertEqual(model.browseTotal, 3)
        XCTAssertEqual(Set(model.browseDocs.map(\.id)),
                       ["seedtest0", "seedtest1", "seedtest2"])
    }

    /// Step 2e fix 1 — browse pagination appends, no duplicates, stable order.
    func testBrowsePaginationAppends() throws {
        let (model, _, idx) = makeModel("page120")
        try seedDocs(idx, bodies: Array(repeating: "苹果 香蕉 水果", count: 120),
                     baseIndexedAt: 2_000_000_000)
        model.queryChanged("")
        waitUntil({ model.browseDocs.count == 50 }, "first page 50")
        XCTAssertEqual(model.browseTotal, 120)
        let firstPage = model.browseDocs.map(\.id)
        model.loadBrowseMore()
        waitUntil({ model.browseDocs.count == 100 }, "page 2 appends to 100")
        XCTAssertEqual(model.browseDocs.count, 100)
        model.loadBrowseMore()
        waitUntil({ model.browseDocs.count == 120 }, "page 3 completes")
        XCTAssertEqual(Set(model.browseDocs.map(\.id)).count, 120)
        XCTAssertEqual(Array(model.browseDocs.prefix(50).map(\.id)), firstPage)
        XCTAssertFalse(model.hasMoreBrowse)
    }

    // MARK: search

    func testSearchFTS() throws {
        let (model, _, idx) = makeModel("search", syncDebouncer: true)
        try seedDocs(idx, bodies: ["苹果 香蕉 水果", "日语 文法 学习", "旅行 计划 京都"])
        model.queryChanged("苹果")
        waitUntil({ !model.results.isEmpty }, "FTS hit lands")
        XCTAssertEqual(model.results.first?.docId, "seedtest0")
        XCTAssertEqual(model.total, 1)
        XCTAssertFalse(model.hasMore)
    }

    /// Step 2e fix 3 — searching resets on clear; last input wins.
    func testSearchingResetOnClear() throws {
        let (model, _, idx) = makeModel("searching", syncDebouncer: true)
        try seedDocs(idx, bodies: ["苹果 香蕉 水果"])
        model.queryChanged("苹果")
        XCTAssertTrue(model.searching, "searching true while in flight")
        model.queryChanged("")
        XCTAssertFalse(model.searching, "cleared branch resets searching")
        waitUntil({ model.browseDocs.count == 1 }, "browse list shown after clear")
        XCTAssertTrue(model.results.isEmpty)
    }

    func testRapidInputLastGenerationWins() throws {
        let (model, _, idx) = makeModel("rapid", syncDebouncer: true)
        try seedDocs(idx, bodies: ["苹果 香蕉 水果", "日语 文法 学习", "旅行 计划 京都"])
        for q in ["一", "二", "三", "四", "五", "六", "七", "八", "九", "京都"] {
            model.queryChanged(q)
        }
        waitUntil({ !model.results.isEmpty }, "last query lands")
        XCTAssertEqual(model.results.map(\.docId), ["seedtest2"])
        XCTAssertEqual(model.total, 1)
    }

    // MARK: detail

    func testDetailRendersMarkdown() throws {
        let (model, _, idx) = makeModel("detail")
        let body = "# 标题\n\n正文内容 苹果 香蕉\n\n- 项目一\n- 项目二\n"
        try seedDocs(idx, bodies: [body])
        let file = URL(fileURLWithPath: "/tmp/notchdrop-xctests-detail-seedtest0.md")
        var fm = Frontmatter()
        fm.set("id", "seedtest0"); fm.set("title", "Seed0")
        fm.body = Data(body.utf8)
        try fm.serialize().write(to: file, options: [.atomic])
        try idx.db.stmt("UPDATE documents SET path=? WHERE id='seedtest0'")
            .bind(1, file.path).run()

        model.selectDoc("seedtest0")
        waitUntil({ !model.detailBlocks.isEmpty }, "detail blocks render")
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

    /// Step 2e fix 2 — selectDoc race: a slow older selection never wins.
    func testSelectDocRace() throws {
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
        waitUntil({ model.detailTitle == "FastTitle" }, "fast wins")
        Thread.sleep(forTimeInterval: 0.6)   // let the slow read land
        XCTAssertEqual(model.detailTitle, "FastTitle")
        XCTAssertEqual(model.detailBlocks.map(\.text), ["fast body"])
    }

    // MARK: library root edge cases

    /// Step 2e fix 6 — library root itself under archive/ still works.
    func testArchiveNamedRoot() throws {
        let root = URL(fileURLWithPath: "/tmp/notchdrop-xctests-archroot/archive/Library")
        let (model, _, idx) = makeModel("archroot", root: root, syncDebouncer: true)
        try seedDocs(idx, bodies: ["苹果 香蕉 水果", "日语 文法 学习"],
                     pathPrefix: root.appendingPathComponent("library/2026/12").path)
        model.queryChanged("")
        waitUntil({ model.browseDocs.count == 2 }, "browse sees docs")
        XCTAssertEqual(model.browseTotal, 2)
        model.queryChanged("苹果")
        waitUntil({ !model.results.isEmpty }, "search sees docs")
        XCTAssertEqual(model.results.first?.docId, "seedtest0")
    }

    // MARK: step 2f — section loads go through services

    func testSectionLoads() throws {
        let (model, lib, idx) = makeModel("sections")
        try seedDocs(idx, bodies: ["苹果 香蕉 水果"])
        try FileManager.default.createDirectory(at: lib.trash, withIntermediateDirectories: true)
        var fm = Frontmatter()
        fm.set("id", "trashed9"); fm.set("title", "T9")
        fm.body = Data("x".utf8)
        try fm.serialize().write(to: lib.trash.appendingPathComponent("t9.md"),
                                 options: [.atomic])
        model.loadSection(.review)
        waitUntil({ !model.reviewItems.isEmpty }, "review queue loads")
        XCTAssertEqual(model.reviewItems.first?.docId, "seedtest0")
        model.loadSection(.trash)
        waitUntil({ model.trashItems.count == 1 }, "trash list loads")
        XCTAssertEqual(model.trashItems.first?.docId, "trashed9")
        XCTAssertEqual(model.section, .trash)
    }

    // MARK: step 2f fix §1 — ask never blocks search; a new ask cancels the
    // previous network request (stop the spend), not just its callback

    func testAskDoesNotBlockSearch() throws {
        let (model, _, idx) = makeModel("askblock", syncDebouncer: true)
        try seedDocs(idx, bodies: ["苹果 水果 清单 颜色 知识", "香蕉 颜色 笔记",
                                   "日语 文法 学习", "旅行 计划 京都", "语法 文档 重点"])
        let chat = DelayedChatStub(delay: 2.0)
        model.gateway.setProvider(chat)
        model.gateway.setProvider(NoEmbedStub())
        model.ask("苹果 水果 有哪些")
        waitUntil({ chat.started == 1 }, "chat call started")
        XCTAssertTrue(model.asking)
        // Five searches while the ask is in flight: each must land < 300ms —
        // the search queue is no longer shared with ask.
        for q in ["苹果", "香蕉", "日语", "旅行", "京都"] {
            model.results = []
            model.total = 0
            let t0 = Date()
            model.queryChanged(q)
            waitUntil({ !model.results.isEmpty }, "search \"\(q)\" lands")
            let ms = Date().timeIntervalSince(t0)
            XCTAssertLessThan(ms, 0.3,
                              "search \"\(q)\" took \(Int(ms * 1000))ms while ask in flight")
            XCTAssertEqual(chat.started, 1, "the ask is still the only chat call")
        }
        XCTAssertTrue(model.asking, "ask still in flight (stub delay 2s)")
    }

    func testNewAskCancelsInFlightChatRequest() throws {
        let (model, _, idx) = makeModel("askcancel", syncDebouncer: true)
        try seedDocs(idx, bodies: ["苹果 水果 清单 颜色 知识", "香蕉 颜色 笔记",
                                   "日语 文法 学习", "旅行 计划 京都"])
        let chat = DelayedChatStub(delay: 30)
        model.gateway.setProvider(chat)
        model.gateway.setProvider(NoEmbedStub())
        model.ask("苹果 水果")
        waitUntil({ chat.started == 1 }, "first chat call started")
        chat.delay = 0.2                        // the second ask completes fast
        model.ask("水果 清单")                   // supersedes → cancels request #1
        waitUntil({ chat.cancelled == 1 }, "first request CANCELLED, not just dropped")
        waitUntil({ model.askResult?.status == .ok }, "second ask lands")
        XCTAssertEqual(chat.started, 2)
    }

    // MARK: step 2f fix §2 — mean-vector cache: full build, keep-both
    // read-time filter, active-count probe catching same-second additions,
    // and pair removal when a document is trashed

    func testDuplicateMeanVectorCache() throws {
        let (model, _, idx) = makeModel("dupcache")
        let cleanup = model.cleanup
        idx.embeddingModel = "m1"
        try idx.db.transaction { db in
            // a and b: identical 8-dim vectors → cosine 1.0 ≥ 0.95.
            try seedDocWithVector(db, id: "dupa", vec: [1, 0, 0, 0, 0, 0, 0, 0])
            try seedDocWithVector(db, id: "dupb", vec: [1, 0, 0, 0, 0, 0, 0, 0])
        }
        try idx.refreshMeanVector(docId: "dupa", model: "m1")
        try idx.refreshMeanVector(docId: "dupb", model: "m1")

        let pairs1 = cleanup.suggestDuplicates(limit: 50)
        XCTAssertEqual(pairs1.count, 1)
        XCTAssertEqual([pairs1[0].docIdA, pairs1[0].docIdB].sorted(), ["dupa", "dupb"])

        // keep-both: the dismissed pair never reappears (read-time filter).
        cleanup.keepBoth("dupa", "dupb")
        XCTAssertTrue(cleanup.suggestDuplicates(limit: 50).isEmpty)

        // c: near-duplicate of a (cos ≈ 0.9996); d: orthogonal (never pairs).
        // Both land AFTER the first build within the same epoch second, so
        // the watermark alone cannot see them — the active-count probe must.
        try idx.db.transaction { db in
            try seedDocWithVector(db, id: "dupc", vec: [1, 0.03, 0, 0, 0, 0, 0, 0])
            try seedDocWithVector(db, id: "dupd", vec: [0, 1, 0, 0, 0, 0, 0, 0])
        }
        try idx.refreshMeanVector(docId: "dupc", model: "m1")
        try idx.refreshMeanVector(docId: "dupd", model: "m1")

        let pairs2 = cleanup.suggestDuplicates(limit: 50)
        // dupb carries the SAME vector as dupa — c pairs with both; d stays
        // orthogonal (no pair), and the dismissed a–b pair stays filtered.
        XCTAssertEqual(pairs2.count, 2)
        XCTAssertEqual(Set(pairs2.map { Set([$0.docIdA, $0.docIdB]) }),
                       [Set(["dupa", "dupc"]), Set(["dupb", "dupc"])])

        // Trash c → its pair disappears on the next incremental pass.
        try idx.deleteDocument(id: "dupc")
        XCTAssertTrue(cleanup.suggestDuplicates(limit: 50).isEmpty)
    }

    /// One indexed document + chunk + FTS row + a single 8-dim vector, for
    /// the mean-cache tests (refreshMeanVector aggregates from `vectors`).
    private func seedDocWithVector(_ db: DB, id: String, vec: [Float]) throws {
        let now = Int(Date().timeIntervalSince1970)
        try db.stmt("""
            INSERT INTO documents(id,path,title,source_type,source,created,content_hash,
                language,category,status,generated,kind,enriched_by,embedding_model,indexed_at)
            VALUES(?,?,?,?,?,?,?,?,?,?,?,?,?,?,?)
            """)
            .bind(1, id).bind(2, "/tmp/\(id).md").bind(3, id.uppercased()).bind(4, "file")
            .bind(5, "/src/\(id)").bind(6, now).bind(7, "h\(id)").bind(8, "zh").bind(9, "misc")
            .bind(10, "indexed").bind(11, 0).bind(12, "original")
            .bind(13, "").bind(14, "m1").bind(15, now).run()
        try db.stmt("INSERT INTO chunks(doc_id,ordinal,text,dim) VALUES(?,?,?,?)")
            .bind(1, id).bind(2, 0).bind(3, "内容 \(id)").bind(4, 0).run()
        let cid = db.lastInsertRowId
        try db.stmt("INSERT INTO chunks_fts(tokens,doc_id,chunk_id) VALUES(?,?,?)")
            .bind(1, Tokenizer.ftsValue("内容")).bind(2, id).bind(3, cid).run()
        try db.stmt("INSERT INTO vectors(chunk_id,model,vec) VALUES(?,?,?)")
            .bind(1, cid).bind(2, "m1").bind(3, EmbeddingCache.encode(vec)).run()
    }

    // MARK: step 2f fix §3 — citation positioning by source range (the old
    // snippet-prefix string match broke on any Markdown markup)

    /// Character-offset slice of `s` — the test-side inverse of the block
    /// source ranges.
    private func slice(_ s: String, _ r: Range<Int>) -> String {
        let start = s.index(s.startIndex, offsetBy: r.lowerBound)
        let end = s.index(s.startIndex, offsetBy: min(r.upperBound, s.count))
        return String(s[start..<end])
    }

    func testBlockSourceRangesTrackRawLines() {
        let body = "# 标题\n\n**加粗** 正文 [链](http://x.test)\n\n- 项目一\n\n"
            + "> 引用行\n\n```swift\nlet a = 1\n```\n\n---\n"
        let blocks = SafeMarkdown.blocks(body)
        XCTAssertEqual(blocks.count, 6)
        // kinds: h1, paragraph, listItem, quote, code, rule
        XCTAssertEqual(slice(body, blocks[0].srcStart..<blocks[0].srcEnd), "# 标题")
        XCTAssertEqual(slice(body, blocks[1].srcStart..<blocks[1].srcEnd),
                       "**加粗** 正文 [链](http://x.test)")
        XCTAssertEqual(slice(body, blocks[2].srcStart..<blocks[2].srcEnd), "- 项目一")
        XCTAssertEqual(slice(body, blocks[3].srcStart..<blocks[3].srcEnd), "> 引用行")
        XCTAssertEqual(slice(body, blocks[4].srcStart..<blocks[4].srcEnd),
                       "```swift\nlet a = 1\n```")
        XCTAssertEqual(slice(body, blocks[5].srcStart..<blocks[5].srcEnd), "---")
        // the stripped `text` behavior is unchanged (markup gone, ranges raw)
        XCTAssertEqual(blocks[0].text, "标题")
        XCTAssertEqual(blocks[4].text, "let a = 1")
    }

    func testBlockIndexOverlapFindsCodeBlock() {
        let body = "para one\n\n# Head\n\n```js\ncode\n```\n\nlast"
        let blocks = SafeMarkdown.blocks(body)
        let r = AskService.locateChunk("code\n```", in: body)
        XCTAssertNotNil(r)
        guard let r else { return }
        let idx = SafeMarkdown.blockIndex(overlapping: r, in: blocks)
        XCTAssertNotNil(idx)
        if let idx {
            guard case .code = blocks[idx].kind else { XCTFail("expected code block"); return }
        }
    }

    func testLocateChunkHandlesMarkdown() {
        let body = "# 标题\n\n**粗** 正文 `code` [链](http://x.test)\n"
        let chunk = "**粗** 正文 `code` [链](http://x.test)"
        let r = AskService.locateChunk(chunk, in: body)
        XCTAssertNotNil(r)
        if let r { XCTAssertEqual(slice(body, r), chunk) }
        XCTAssertNil(AskService.locateChunk("不存在的片段", in: body))
        XCTAssertNil(AskService.locateChunk("", in: body))
    }

    func testOpenCitationScrollsAndFallsBack() throws {
        let (model, _, _) = makeModel("citation")
        let body = "# 标题\n\n**粗** 正文\n\n```swift\nlet x = 1\n```\n"
        model.docLoader = { _ in ("", "CiteDoc", body) }

        // Locatable chunk → scroll request rides with the selection; the
        // token bumps when the blocks land and the range overlaps the code
        // block (raw markup included — the point of §3).
        let r = AskService.locateChunk("```swift\nlet x = 1\n```", in: body)!
        let c = AskService.Citation(label: "S1", docId: "d1", title: "CiteDoc",
                                    chunkId: 1, ordinal: 0, snippet: "let x",
                                    bodyStart: r.lowerBound, bodyEnd: r.upperBound)
        model.openCitation(c)
        waitUntil({ model.detailScrollToken > 0 }, "citation scroll consumed")
        XCTAssertEqual(model.detailScrollRange, r)
        XCTAssertFalse(model.citationNotFound)
        XCTAssertEqual(model.detailTitle, "CiteDoc")
        let idx = SafeMarkdown.blockIndex(overlapping: model.detailScrollRange!,
                                          in: model.detailBlocks)
        XCTAssertNotNil(idx)
        if let idx {
            guard case .code = model.detailBlocks[idx].kind else {
                XCTFail("lands on the code block"); return
            }
        }

        // Unlocatable chunk (nil offsets) → document opens + prompt, no scroll.
        let c2 = AskService.Citation(label: "S1", docId: "d1", title: "CiteDoc",
                                     chunkId: 1, ordinal: 0, snippet: "x",
                                     bodyStart: nil, bodyEnd: nil)
        model.openCitation(c2)
        waitUntil({ model.citationNotFound }, "miss prompt set")
        XCTAssertNil(model.detailScrollRange)

        // A plain browse selection clears the citation state (synchronously —
        // selectDoc resets the scroll fields before the async load).
        let tokenBefore = model.detailScrollToken
        model.selectDoc("d2")
        XCTAssertFalse(model.citationNotFound)
        XCTAssertNil(model.detailScrollRange)
        XCTAssertEqual(model.detailScrollToken, tokenBefore)
    }
}

/// §1 test stub: chat provider with a configurable delay. Its cancellation
/// token fires the completion with a cancellation error immediately (like
/// URLSession does) and the delayed success becomes a no-op — so a test can
/// assert the request was really cancelled, not merely unreferenced.
private final class DelayedChatStub: ModelProvider {
    let capability = "chat"
    var baseURL = "stub"
    var model = "stub-chat"
    var isConfigured = true
    var delay: TimeInterval

    init(delay: TimeInterval = 2.0) { self.delay = delay }

    private let lock = NSLock()
    private var _started = 0
    private var _cancelled = 0
    var started: Int { lock.lock(); defer { lock.unlock() }; return _started }
    var cancelled: Int { lock.lock(); defer { lock.unlock() }; return _cancelled }

    /// Fires at most once: the delayed success or the cancel, never both.
    private final class OnceFlag {
        private let lock = NSLock()
        private var fired = false
        func testAndSet() -> Bool {
            lock.lock(); defer { lock.unlock() }
            let old = fired; fired = true; return old
        }
    }

    func chat(messages: [[String: Any]], maxTokens: Int,
              completion: @escaping (Result<ChatReply, Error>) -> Void) {
        _ = chatCancellable(messages: messages, maxTokens: maxTokens, completion: completion)
    }

    func chatCancellable(messages: [[String: Any]], maxTokens: Int,
                         completion: @escaping (Result<ChatReply, Error>) -> Void) -> CancelToken? {
        lock.lock(); _started += 1; lock.unlock()
        let d = delay
        let once = OnceFlag()
        DispatchQueue.global().asyncAfter(deadline: .now() + d) {
            guard !once.testAndSet() else { return }
            completion(.success(ChatReply(
                content: "{\"answer\":\"苹果是水果。\",\"citations\":[\"S1\"],\"insufficient\":false}",
                calls: 1, tokens: 10)))
        }
        return ClosureCancelToken {
            guard !once.testAndSet() else { return }
            self.lock.lock(); self._cancelled += 1; self.lock.unlock()
            completion(.failure(URLError(.cancelled)))
        }
    }

    func embed(texts: [String], completion: @escaping (Result<[[Float]], Error>) -> Void) {
        completion(.failure(GatewayError.notConfigured("embedding")))
    }
    func testConnection(completion: @escaping (Result<String, Error>) -> Void) {
        completion(.success("stub"))
    }

    private final class ClosureCancelToken: CancelToken {
        let onCancel: () -> Void
        init(_ onCancel: @escaping () -> Void) { self.onCancel = onCancel }
        func cancel() { onCancel() }
    }
}

/// Deterministic "no embeddings" stub — keeps ask tests FTS-only and
/// offline regardless of the machine's real settings.
private final class NoEmbedStub: ModelProvider {
    let capability = "embedding"
    var baseURL = "stub"
    var model = "stub-embed"
    var isConfigured = false
    func chat(messages: [[String: Any]], maxTokens: Int,
              completion: @escaping (Result<ChatReply, Error>) -> Void) {
        completion(.failure(GatewayError.notConfigured("chat")))
    }
    func embed(texts: [String], completion: @escaping (Result<[[Float]], Error>) -> Void) {
        completion(.failure(GatewayError.notConfigured("embedding")))
    }
    func testConnection(completion: @escaping (Result<String, Error>) -> Void) {
        completion(.success("stub"))
    }
}