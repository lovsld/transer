import XCTest
@testable import NotchDrop

/// S1 (共用服务与索引调度) acceptance tests — each defect gets its failing
/// test first, then the fix. Production-assembly cases build AppServices
/// itself (no second wiring in the test).
final class ServicesTests: XCTestCase {

    private var root: URL!

    override func setUpWithError() throws {
        root = URL(fileURLWithPath: "/tmp/notchdrop-s1tests-\(UUID().uuidString)")
        // S3: ensureDirs() creates the six directories only on FIRST use — a
        // root that already exists takes the .missing branch and creates
        // nothing. Creating the root here and letting ensureDirs() populate it
        // is what a real first launch looks like; the per-test ensureDirs()
        // calls below then return .alreadyThere.
        _ = try LibraryStore(root: root).ensureDirs()
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    // MARK: A. deleteDocument ordering + orphan cleanup

    /// One document, two chunks, one vector row per chunk. After
    /// deleteDocument the vectors table must hold NOTHING for those chunk
    /// ids — queried DIRECTLY by chunk id (the old JOIN-through-chunks
    /// check always read 0 because the chunks were already gone).
    func testDeleteDocumentLeavesNoOrphanVectors() throws {
        let idx = try IndexStore(path: root.appendingPathComponent("index.sqlite").path)
        let (docId, chunkIds) = try seedDocWithVectors(idx, docId: "orphan-doc",
                                                       vectors: [[1, 0, 0], [0, 1, 0]])
        try idx.deleteDocument(id: docId)
        for cid in chunkIds {
            var n = -1
            _ = try idx.db.stmt("SELECT COUNT(*) FROM vectors WHERE chunk_id=?")
                .bind(1, cid).each { n = $0.int(0) }
            XCTAssertEqual(n, 0, "orphan vector left for chunk \(cid)")
        }
    }

    /// Pre-existing residue (chunks gone, vectors behind) is cleaned at
    /// startup by cleanupOrphanVectors — live vectors survive.
    func testCleanupOrphanVectorsRemovesResidueOnly() throws {
        let idx = try IndexStore(path: root.appendingPathComponent("index.sqlite").path)
        let (docId, chunkIds) = try seedDocWithVectors(idx, docId: "keep-doc",
                                                       vectors: [[1, 0, 0], [0, 1, 0]])
        // Simulate the old bug's residue for the FIRST chunk only: delete
        // its chunk row but leave the vector behind (what deleteDocument
        // used to produce). The second chunk stays live — its vector must
        // SURVIVE the cleanup (the review asked for exactly this guard).
        try idx.db.stmt("DELETE FROM chunks WHERE id=?").bind(1, chunkIds[0]).run()
        // Plus a never-referenced vector row.
        try idx.db.stmt("INSERT INTO vectors(chunk_id,model,vec) VALUES(999999,'m',?)")
            .bind(1, EmbeddingCache.encode([0, 0, 1])).run()
        let removed = try idx.cleanupOrphanVectors()
        XCTAssertEqual(removed, 2, "residue + ghost removed")
        var live = -1
        _ = try idx.db.stmt("SELECT COUNT(*) FROM vectors WHERE chunk_id=?")
            .bind(1, chunkIds[1]).each { live = $0.int(0) }
        XCTAssertEqual(live, 1, "a live chunk's vector must survive cleanup")
        var ghost = -1
        _ = try idx.db.stmt("SELECT COUNT(*) FROM vectors WHERE chunk_id=999999")
            .each { ghost = $0.int(0) }
        XCTAssertEqual(ghost, 0)
    }

    // MARK: B. resident matrix dimension semantics

    /// Empty start: dim is unknown until the FIRST vector defines it; a
    /// later mismatched vector is rejected with an error (never truncated
    /// or zero-padded), and queries of the wrong dim are ignored.
    func testMatrixDimFromFirstVectorMismatchRejected() throws {
        let vs = ResidentVectorStore(model: "m", dim: 0)
        XCTAssertEqual(vs.stats().dim, 0)
        XCTAssertEqual(vs.stats().loaded, 0)
        XCTAssertTrue(vs.set(chunkId: 1, vector: [1, 0, 0]))       // defines dim 3
        XCTAssertEqual(vs.stats().dim, 3)
        XCTAssertEqual(vs.stats().loaded, 1)
        XCTAssertFalse(vs.set(chunkId: 2, vector: [1, 0, 0, 0]))   // mismatch → rejected
        XCTAssertEqual(vs.stats().loaded, 1)
        XCTAssertFalse(vs.contains(chunkId: 2))
        let hits = vs.topK(query: [1, 0, 0], k: 1)
        XCTAssertEqual(hits.first?.chunkId, 1)
        XCTAssertTrue(vs.topK(query: [1, 0, 0, 0], k: 1).isEmpty)  // wrong-dim query ignored
    }

    /// loadAll keeps the same rule: first vector defines dim, mismatched
    /// rows are skipped (not truncated).
    func testLoadAllDimMismatchSkipped() throws {
        let vs = ResidentVectorStore(model: "m", dim: 0)
        vs.loadAll(vectors: [(1, [1, 0, 0]), (2, [1, 0]), (3, [0, 1, 0])])
        XCTAssertEqual(vs.stats().dim, 3)
        XCTAssertEqual(vs.stats().loaded, 2)
        XCTAssertTrue(vs.contains(chunkId: 1))
        XCTAssertFalse(vs.contains(chunkId: 2))
        XCTAssertTrue(vs.contains(chunkId: 3))
    }

    // MARK: C. AppServices production assembly

    /// The acceptance flow, through the PRODUCTION assembly (AppServices —
    /// no second wiring in the test) and driven ONLY through the scheduler
    /// and the KnowledgeBaseModel actions (review #6): empty library →
    /// trigger → onPass refreshes the window → vector search hits WITHOUT a
    /// restart (same matrix instance) → delete → not found + no residue in
    /// the vectors table (direct chunk-id query) and in the matrix →
    /// restoreTrashed (model action → onReindex → scheduler) → auto
    /// re-index → searchable again.
    func testAppServicesAssemblyFlow() throws {
        var s = AppSettings()
        s.library_dir = root.path
        s.output_mode = "library"
        let services = try AppServices(settings: s)
        services.gateway.setProvider(StubEmbed())
        XCTAssertNotNil(services.indexer)
        let model = makeKnowledgeBaseModel(services: services)
        model.dispatchMain = { $0() }   // test seam: synchronous main
        wireIndexingToKB(services: services, model: model)
        let sched = try XCTUnwrap(services.scheduler)

        let url = try services.lib.writeNew(id: "d1", title: "苹果栽培",
                                            sourceType: "file", source: "/src/d1",
                                            body: Data("苹果 水果 清单".utf8))
        XCTAssertTrue(FileManager.default.fileExists(atPath: url.path))
        sched.trigger()
        waitUntil({ model.counts.docs == 1 }, "the scheduler's pass indexed the doc (onPass refresh)")

        // Vector-only hit: "zzq" has no FTS tokens, so the hit can only
        // come from the resident matrix — proving new documents enter
        // vector search without a restart.
        var hits = services.search.search(query: "zzq", limit: 50, offset: 0).hits
        XCTAssertTrue(hits.contains { $0.docId == "d1" }, "vector side missed the new doc")
        // FTS side works too.
        hits = services.search.search(query: "苹果", limit: 50, offset: 0).hits
        XCTAssertTrue(hits.contains { $0.docId == "d1" })

        var chunkIds: [Int] = []
        _ = try services.index.db.stmt("SELECT id FROM chunks WHERE doc_id='d1'")
            .each { chunkIds.append($0.int(0)) }
        XCTAssertEqual(chunkIds.count, 1)

        XCTAssertTrue(services.trash.delete(docId: "d1"))
        hits = services.search.search(query: "zzq", limit: 50, offset: 0).hits
        XCTAssertFalse(hits.contains { $0.docId == "d1" }, "deleted doc still searchable")
        var rows = -1
        _ = try services.index.db.stmt("SELECT COUNT(*) FROM vectors WHERE chunk_id=?")
            .bind(1, chunkIds[0]).each { rows = $0.int(0) }
        XCTAssertEqual(rows, 0, "orphan vector after delete (direct chunk-id query)")
        XCTAssertFalse(services.vectors.contains(chunkId: chunkIds[0]))
        XCTAssertEqual(services.vectors.stats().loaded, 0)

        // Restore through the MODEL action → onReindex → scheduler → the
        // re-enqueued job runs automatically (no manual run() anywhere).
        model.restoreTrashed("d1")
        // Wait on the MATRIX (the pass's own write), not the sidebar count —
        // restoreTrashed's refreshCounts runs concurrently with the
        // scheduler's pass and could land first.
        waitUntil({ services.vectors.stats().loaded == 1 },
                  "restore re-indexed automatically via the scheduler")
        hits = services.search.search(query: "zzq", limit: 50, offset: 0).hits
        XCTAssertTrue(hits.contains { $0.docId == "d1" }, "restored doc not vector-searchable")
        hits = services.search.search(query: "苹果", limit: 50, offset: 0).hits
        XCTAssertTrue(hits.contains { $0.docId == "d1" })
    }

    /// Review #7: a forced refresh arriving while another is in flight is
    /// remembered and re-run after it completes — never dropped.
    func testForcedRefreshDuringInFlightReruns() throws {
        var s = AppSettings()
        s.library_dir = root.path
        let services = try AppServices(settings: s)
        let model = makeKnowledgeBaseModel(services: services)
        model.dispatchMain = { $0() }
        // Seed enough docs that the first assembly is still in flight when
        // the second forced request lands.
        let now = Int(Date().timeIntervalSince1970)
        try services.index.db.transaction { db in
            for i in 0..<3000 {
                try db.stmt("""
                    INSERT INTO documents(id,path,title,source_type,source,created,content_hash,
                        language,category,status,generated,kind,enriched_by,embedding_model,indexed_at)
                    VALUES(?,?,?,?,?,?,?,?,?,?,?,?,?,?,?)
                    """)
                    .bind(1, "f\(i)").bind(2, "/tmp/f\(i).md").bind(3, "F\(i)")
                    .bind(4, "file").bind(5, "/s").bind(6, now).bind(7, "h\(i)")
                    .bind(8, "zh").bind(9, "misc").bind(10, "indexed").bind(11, 0)
                    .bind(12, "original").bind(13, "").bind(14, "").bind(15, now).run()
            }
        }
        model.refreshCounts(force: true)     // in flight on bgQueue
        model.refreshCounts(force: true)     // must be remembered, not dropped
        waitUntil({ model.refreshRuns >= 2 }, "the forced refresh during flight re-ran")
        waitUntil({ model.counts.docs == 3000 }, "counts reflect the seeded library")
    }

    /// Review #5 + S1 review#2 应改 7: a no-op pass refreshes nothing; a
    /// PROCESSED pass keeps the user's loaded browse AND search pages; a
    /// failures-only pass refreshes the counts / 失败 section but never
    /// reloads the list content. The old test only checked the search query
    /// text survived — now it also checks the result PAGE count does.
    func testRefreshAfterIndexingKeepsBrowsePages() throws {
        var s = AppSettings()
        s.library_dir = root.path
        let services = try AppServices(settings: s)
        // A SYNCHRONOUS debouncer: the default fires on DispatchQueue.main,
        // which never runs while waitUntil blocks the main thread in a sleep
        // loop — the search would never start and results stayed empty (the
        // old test's `searching == false` was a false positive on the initial
        // value). delay 0 + immediate body() makes queryChanged run the search
        // inline, exactly like the browse path already does.
        let model = KnowledgeBaseModel(
            lib: services.lib, index: services.index, search: services.search,
            review: services.review, cleanup: services.cleanup, trash: services.trash,
            storage: services.storage, gateway: services.gateway,
            debouncer: QueryDebouncer(delay: 0) { _, body in body() })
        model.dispatchMain = { $0() }
        let now = Int(Date().timeIntervalSince1970)
        try services.index.db.transaction { db in
            for i in 0..<120 {
                try db.stmt("""
                    INSERT INTO documents(id,path,title,source_type,source,created,content_hash,
                        language,category,status,generated,kind,enriched_by,embedding_model,indexed_at)
                    VALUES(?,?,?,?,?,?,?,?,?,?,?,?,?,?,?)
                    """)
                    .bind(1, "b\(i)").bind(2, "/tmp/b\(i).md").bind(3, "B\(i)")
                    .bind(4, "file").bind(5, "/s").bind(6, now).bind(7, "h\(i)")
                    .bind(8, "zh").bind(9, "misc").bind(10, "indexed").bind(11, 0)
                    .bind(12, "original").bind(13, "").bind(14, "").bind(15, now).run()
                // a chunk + FTS row so search("苹果") matches this document
                try db.stmt("INSERT INTO chunks(doc_id,ordinal,text,dim) VALUES(?,?,?,?)")
                    .bind(1, "b\(i)").bind(2, 0).bind(3, "苹果 水果 清单 \(i)").bind(4, 0).run()
                let cid = db.lastInsertRowId
                try db.stmt("INSERT INTO chunks_fts(tokens,doc_id,chunk_id) VALUES(?,?,?)")
                    .bind(1, Tokenizer.ftsValue("苹果 水果 清单")).bind(2, "b\(i)").bind(3, cid).run()
            }
        }
        model.loadSection(.browse)
        waitUntil({ model.browseDocs.count == 50 }, "page 0 loaded")
        model.loadBrowsePage(1)
        waitUntil({ model.browseDocs.count == 100 }, "page 1 loaded")

        // No-op pass (moved == 0): nothing refreshes — the list keeps its pages.
        model.refreshAfterIndexing(IndexerService.Result())
        XCTAssertEqual(model.browseDocs.count, 100)
        XCTAssertEqual(model.browseLoaded, 2)

        // A processed pass: reloads but KEEPS the loaded browse page count.
        var moved = IndexerService.Result(); moved.processed = 1
        model.refreshAfterIndexing(moved)
        waitUntil({ model.browseDocs.count == 100 && model.browseLoaded == 2 },
                  "browse pages preserved across the refresh")

        // Search state: a processed pass re-runs the query and does NOT clear
        // the loaded results (the old queryChanged reset them to empty first).
        // The multi-page preservation claim is covered by
        // testRefreshAfterIndexingPreservesSearchPages below — search()'s FTS
        // candidate cap (50) means a single corpus can't exceed one page.
        model.queryChanged("苹果")
        waitUntil({ model.searching == false && model.results.count == 50 }, "search page 0")
        model.refreshAfterIndexing(moved)
        waitUntil({ model.searching == false && model.query == "苹果"
                    && model.results.count == 50 && model.loadedPages == 1 },
                  "search refresh kept the results (应改 7)")

        // The failures-only round (processed == 0, failed > 0) used to be
        // asserted here, but before and after the refresh the list was the
        // same 50 rows — the assertion held whether or not the reload ran,
        // and nothing waited for the async result. It moved to
        // testFailedPassDoesNotReloadBrowse, which changes the database
        // underneath and then looks at the list.
    }

    /// S1 review#3 应改 6: a failures-only pass must not reload the browse
    /// list. Delete the document BEHIND the model's back, run a failures-only
    /// round, and check the list still shows it; then run a processed round
    /// and check the list really does drop it — so the assertion cannot pass
    /// by comparing two identical lists.
    func testFailedPassDoesNotReloadBrowse() throws {
        var s = AppSettings()
        s.library_dir = root.path
        let services = try AppServices(settings: s)
        services.gateway.setProvider(StubEmbed())
        let model = makeKnowledgeBaseModel(services: services)
        model.dispatchMain = { $0() }
        try services.lib.writeNew(id: "d1", title: "t", sourceType: "file",
                                  source: "/src/d1", body: Data("内容".utf8))
        try services.indexer!.sweepInbox()
        _ = services.indexer!.run()
        model.loadSection(.browse)
        waitUntil({ model.browseDocs.count == 1 }, "browse loaded")
        // change the database underneath the model
        try services.index.deleteDocument(id: "d1")
        var failed = IndexerService.Result(); failed.failed = 1
        model.refreshAfterIndexing(failed)
        Thread.sleep(forTimeInterval: 0.3)
        XCTAssertEqual(model.browseDocs.count, 1,
                       "a failures-only pass must not reload the browse list")
        // and a processed round DOES reload it
        var moved = IndexerService.Result(); moved.processed = 1
        model.refreshAfterIndexing(moved)
        waitUntil({ model.browseDocs.isEmpty }, "a processed pass reloads the browse list")
    }

    /// S1 review#2 应改 7: a search refresh KEEPS the loaded result pages.
    /// The corpus is two disjoint sets — 60 FTS-only docs ("苹果") and 60
    /// vector-only docs — so search("苹果") fuses 50 + 50 = 100 hits (two
    /// pages of 50). After loadMore reaches page 2, a processed pass re-runs
    /// BOTH pages and leaves loadedPages at 2 (the old queryChanged collapsed
    /// the results back to page 1).
    func testRefreshAfterIndexingPreservesSearchPages() throws {
        var s = AppSettings()
        s.library_dir = root.path
        s.embedding.model = "stub-embed"
        s.embedding.base_url = "http://stub.test/v1"
        let services = try AppServices(settings: s)
        services.gateway.setProvider(StubEmbed())
        let model = KnowledgeBaseModel(
            lib: services.lib, index: services.index, search: services.search,
            review: services.review, cleanup: services.cleanup, trash: services.trash,
            storage: services.storage, gateway: services.gateway,
            debouncer: QueryDebouncer(delay: 0) { _, body in body() })
        model.dispatchMain = { $0() }
        let now = Int(Date().timeIntervalSince1970)
        try services.index.db.transaction { db in
            for i in 0..<60 {
                // FTS-only document: matches "苹果", carries no vector.
                try db.stmt("""
                    INSERT INTO documents(id,path,title,source_type,source,created,content_hash,
                        language,category,status,generated,kind,enriched_by,embedding_model,indexed_at)
                    VALUES(?,?,?,?,?,?,?,?,?,?,?,?,?,?,?)
                    """)
                    .bind(1, "f\(i)").bind(2, "/tmp/f\(i).md").bind(3, "F\(i)")
                    .bind(4, "file").bind(5, "/s").bind(6, now).bind(7, "hf\(i)")
                    .bind(8, "zh").bind(9, "misc").bind(10, "indexed").bind(11, 0)
                    .bind(12, "original").bind(13, "").bind(14, "").bind(15, now).run()
                try db.stmt("INSERT INTO chunks(doc_id,ordinal,text,dim) VALUES(?,?,?,?)")
                    .bind(1, "f\(i)").bind(2, 0).bind(3, "苹果 水果 清单 \(i)").bind(4, 0).run()
                let fcid = db.lastInsertRowId
                try db.stmt("INSERT INTO chunks_fts(tokens,doc_id,chunk_id) VALUES(?,?,?)")
                    .bind(1, Tokenizer.ftsValue("苹果 水果 清单")).bind(2, "f\(i)").bind(3, fcid).run()
                // Vector-only document: no "苹果" FTS match, has a stub-embed vector.
                try db.stmt("""
                    INSERT INTO documents(id,path,title,source_type,source,created,content_hash,
                        language,category,status,generated,kind,enriched_by,embedding_model,indexed_at)
                    VALUES(?,?,?,?,?,?,?,?,?,?,?,?,?,?,?)
                    """)
                    .bind(1, "v\(i)").bind(2, "/tmp/v\(i).md").bind(3, "V\(i)")
                    .bind(4, "file").bind(5, "/s").bind(6, now).bind(7, "hv\(i)")
                    .bind(8, "zh").bind(9, "misc").bind(10, "indexed").bind(11, 0)
                    .bind(12, "original").bind(13, "").bind(14, "stub-embed").bind(15, now).run()
                try db.stmt("INSERT INTO chunks(doc_id,ordinal,text,dim) VALUES(?,?,?,?)")
                    .bind(1, "v\(i)").bind(2, 0).bind(3, "无关文本 \(i)").bind(4, 0).run()
                let vcid = db.lastInsertRowId
                try db.stmt("INSERT INTO chunks_fts(tokens,doc_id,chunk_id) VALUES(?,?,?)")
                    .bind(1, Tokenizer.ftsValue("无关文本")).bind(2, "v\(i)").bind(3, vcid).run()
                try db.stmt("INSERT INTO vectors(chunk_id,model,vec) VALUES(?,?,?)")
                    .bind(1, vcid).bind(2, "stub-embed")
                    .bind(3, EmbeddingCache.encode([1, 0, 0, 0, 0, 0, 0, 0])).run()
            }
        }
        // The vectors were seeded AFTER AppServices.init loaded the (empty)
        // matrix — reload it so the vector side of the search can hit them.
        services.reloadMatrix(model: "stub-embed")
        XCTAssertEqual(services.vectors.stats().loaded, 60, "matrix reloaded the stub-embed vectors")
        model.queryChanged("苹果")
        waitUntil({ model.searching == false && model.results.count == 50 && model.total == 100 },
                  "search page 0 of a 100-hit corpus")
        model.loadMore()
        waitUntil({ model.results.count == 100 && model.loadedPages == 2 }, "search page 1 loaded")
        var moved = IndexerService.Result(); moved.processed = 1
        model.refreshAfterIndexing(moved)
        waitUntil({ model.searching == false && model.query == "苹果"
                    && model.results.count == 100 && model.loadedPages == 2 },
                  "search refresh preserved both pages (应改 7)")
    }

    /// S1 遗留 (PLAN S2 建议并入): parked on a NO-RESULT search page, every
    /// indexing round re-searched four times. `reloadSearchPreservingPages`
    /// compared the post-reload count against `max(1, loadedPages)`, which is
    /// 1 when the page is empty, so `0 == 1` never held and the retry budget
    /// burned out before landing. Compare against the value at dispatch time.
    func testNoResultSearchPageIsNotReSearchedFourTimes() throws {
        var s = AppSettings()
        s.library_dir = root.path
        s.embedding.model = "stub-embed"
        s.embedding.base_url = "http://stub.test/v1"
        let services = try AppServices(settings: s)
        services.gateway.setProvider(StubEmbed())
        let model = KnowledgeBaseModel(
            lib: services.lib, index: services.index, search: services.search,
            review: services.review, cleanup: services.cleanup, trash: services.trash,
            storage: services.storage, gateway: services.gateway,
            debouncer: QueryDebouncer(delay: 0) { _, body in body() })
        // Count the reload attempts: refreshAfterIndexing dispatches once, then
        // reloadSearchPreservingPages dispatches once per attempt.
        let box = DispatchCounter()
        model.dispatchMain = { box.bump(); $0() }
        model.queryChanged("zzz-no-such-term")
        waitUntil({ model.searching == false && model.results.isEmpty },
                  "an empty search page")
        XCTAssertEqual(model.loadedPages, 0, "a no-result page loads no pages")
        box.reset()
        var moved = IndexerService.Result(); moved.processed = 1
        model.refreshAfterIndexing(moved)
        waitUntil({ model.searching == false }, "the reload landed")
        // The retry chain runs on searchQueue and leaves no trace on an empty
        // result set, so wait for the count to stop moving.
        let drain = Date().addingTimeInterval(3)
        var last = -1
        while Date() < drain && box.value != last { last = box.value; usleep(20_000) }
        // 3 of these are the model's own refresh dispatches (refreshCounts and
        // refreshAfterIndexing); the 4th is the reload's single attempt. Before
        // the fix the reload burned its whole retry budget and this was 7.
        XCTAssertEqual(box.value, 4,
                       "the no-result page re-searched instead of landing once")
    }

    /// Task 10: the user's saved settings reach every service (the old
    /// assemblies passed none — everything ran on AppSettings() defaults).
    func testAppServicesPassesUserSettings() throws {
        var s = AppSettings()
        s.library_dir = root.path
        s.trash_retention_days = 7
        s.duplicate_similarity_threshold = 0.8
        s.archive_cold_days = 30
        s.review_confidence_threshold = 0.4
        s.search_max_token_df = 0.5
        s.search_fts_hit_budget = 0.2
        let services = try AppServices(settings: s)
        XCTAssertEqual(services.trash.retentionDays, 7)
        XCTAssertEqual(services.cleanup.duplicateThreshold, 0.8)
        XCTAssertEqual(services.cleanup.coldDays, 30)
        XCTAssertEqual(services.review.confidenceThreshold, 0.4)
        XCTAssertEqual(services.search.maxTokenDF, 0.5)
        XCTAssertEqual(services.search.ftsHitBudget, 0.2)
    }

    /// Task 2: "file" mode never auto-indexes (indexer nil) but the KB
    /// window still assembles and opens.
    func testAppServicesFileModeNoAutoIndexButKBOpens() throws {
        var s = AppSettings()
        s.library_dir = root.path
        s.output_mode = "file"
        let services = try AppServices(settings: s)
        XCTAssertNil(services.indexer)
        let model = makeKnowledgeBaseModel(services: services)
        XCTAssertNil(model.indexError)
        XCTAssertEqual(model.counts.docs, 0)
    }

    /// Task 3: an unopenable index THROWS (no silent :memory:) and the
    /// failure model carries the user-visible prompt.
    func testAppServicesIndexOpenFailureThrows() throws {
        var s = AppSettings()
        s.library_dir = root.path
        let lib = LibraryStore(root: root)
        try lib.ensureDirs()
        let idxPath = lib.indexDir.appendingPathComponent("index.sqlite").path
        try Data("this is not a sqlite database".utf8).write(to: URL(fileURLWithPath: idxPath))
        XCTAssertThrowsError(try AppServices(settings: s))
        let m = makeIndexFailureModel("boom")
        XCTAssertNotNil(m.indexError)
        XCTAssertTrue(m.indexError!.contains("boom"))
    }

    /// Task 4: the matrix holds ONLY the current embedding model's vectors.
    func testAppServicesMatrixHoldsOnlyCurrentModel() throws {
        var s = AppSettings()
        s.library_dir = root.path
        s.embedding.model = "m2"
        s.embedding.base_url = "http://example.test/v1"
        let lib = LibraryStore(root: root)
        try lib.ensureDirs()
        let seedIdx = try IndexStore(path: lib.indexDir.appendingPathComponent("index.sqlite").path)
        try seedIdx.db.transaction { db in
            for (model, body) in [("m1", "a"), ("m2", "b"), ("m2", "c")] {
                try db.stmt("INSERT INTO chunks(doc_id,ordinal,text,dim) VALUES(?,?,?,?)")
                    .bind(1, "doc-\(body)").bind(2, 0).bind(3, "t").bind(4, 0).run()
                let cid = db.lastInsertRowId
                try db.stmt("INSERT INTO vectors(chunk_id,model,vec) VALUES(?,?,?)")
                    .bind(1, cid).bind(2, model).bind(3, EmbeddingCache.encode([1, 0, 0])).run()
            }
        }
        let services = try AppServices(settings: s)
        XCTAssertEqual(services.vectors.model, "m2")
        XCTAssertEqual(services.vectors.stats().loaded, 2, "m1 vectors must not enter the matrix")
        XCTAssertEqual(services.vectors.stats().dim, 3)
    }

    /// S1 task 6/10: a settings save pushes into every mutable service
    /// property (and the gateway) without a restart.
    func testAppServicesApplySettingsUpdatesServices() throws {
        var s = AppSettings()
        s.library_dir = root.path
        let services = try AppServices(settings: s)
        var s2 = s
        s2.trash_retention_days = 14
        s2.duplicate_similarity_threshold = 0.7
        s2.archive_cold_days = 45
        s2.review_confidence_threshold = 0.9
        s2.search_max_token_df = 0.15
        s2.search_fts_hit_budget = 0.5
        s2.daily_call_limit = 3
        services.applySettings(s2)
        XCTAssertEqual(services.settings.daily_call_limit, 3)
        XCTAssertEqual(services.gateway.settings.dailyCallLimit, 3)
        XCTAssertEqual(services.trash.retentionDays, 14)
        XCTAssertEqual(services.cleanup.duplicateThreshold, 0.7)
        XCTAssertEqual(services.cleanup.coldDays, 45)
        XCTAssertEqual(services.review.confidenceThreshold, 0.9)
        XCTAssertEqual(services.search.maxTokenDF, 0.15)
        XCTAssertEqual(services.search.ftsHitBudget, 0.5)
    }

    // MARK: D. index scheduler (fake clock)

    /// Embed always fails → the job takes the .retry path (backoff).
    private final class FailingEmbed: ModelProvider {
        let capability = "embedding"
        var baseURL = "stub"
        var model = "stub-embed"
        var isConfigured = true
        var calls = 0
        func chat(messages: [[String: Any]], maxTokens: Int,
                  completion: @escaping (Result<ChatReply, Error>) -> Void) {
            completion(.failure(GatewayError.notConfigured("chat")))
        }
        func embed(texts: [String], completion: @escaping (Result<[[Float]], Error>) -> Void) {
            calls += 1
            completion(.failure(GatewayError.notConfigured("embedding")))
        }
        func testConnection(completion: @escaping (Result<String, Error>) -> Void) {
            completion(.success("stub"))
        }
    }

    /// Review #2: two permanently-failing docs with STAGGERED first failures
    /// must not resurrect each other's failed jobs — over a fake 24h with no
    /// user action, each document attempts exactly its 5-try budget and the
    /// jobs table keeps one row per doc.
    func testSchedulerDoesNotResurrectFailedJobs() throws {
        var s = AppSettings()
        s.library_dir = root.path
        let services = try AppServices(settings: s)
        let embed = FailingEmbed()
        services.gateway.setProvider(embed)
        let sched = try XCTUnwrap(services.scheduler)
        var clock = 1000
        sched.now = { clock }
        services.index.nowEpoch = { clock }
        var wakes: [(epoch: Int, fire: () -> Void)] = []
        sched.wakeScheduler = { epoch, fire in wakes.append((epoch, fire)) }
        let done = DispatchSemaphore(value: 0)
        sched.onPass = { _ in done.signal() }

        try services.lib.writeNew(id: "d1", title: "t1", sourceType: "file",
                                  source: "/src/d1", body: Data("内容一".utf8))
        sched.trigger()
        XCTAssertEqual(done.wait(timeout: .now() + 10), .success)
        clock = 1030                       // d2 lands 30s later → staggered failures
        try services.lib.writeNew(id: "d2", title: "t2", sourceType: "file",
                                  source: "/src/d2", body: Data("内容二".utf8))
        sched.trigger()
        XCTAssertEqual(done.wait(timeout: .now() + 10), .success)

        // Fire wakes in chronological order for 24 fake hours — no user action.
        var rounds = 0
        while rounds < 300, clock < 1000 + 86400 {
            guard let idx = wakes.enumerated()
                .filter({ $0.element.0 > clock })
                .min(by: { $0.element.0 < $1.element.0 })?.offset else { break }
            let (epoch, fire) = wakes.remove(at: idx)
            clock = epoch
            fire()
            _ = done.wait(timeout: .now() + 10)
            rounds += 1
        }
        // d1: attempts at 1000/1060/1180/1420/1900; d2: 1030/1090/1210/1450/1960.
        XCTAssertEqual(rounds, 8)
        XCTAssertEqual(embed.calls, 10, "5 attempts per doc — resurrection would burn more")
        for doc in ["d1", "d2"] {
            var attempts = -1; var state = ""
            _ = try services.index.db.stmt("SELECT attempts,state FROM jobs WHERE doc_id=?")
                .bind(1, doc).each { attempts = $0.int(0); state = $0.string(1) ?? "" }
            XCTAssertEqual(attempts, 5)
            XCTAssertEqual(state, "failed")
        }
        var rows = -1
        _ = try services.index.db.stmt("SELECT COUNT(*) FROM jobs").each { rows = $0.int(0) }
        XCTAssertEqual(rows, 2, "one job row per doc — no resurrection spam")
    }

    /// A doc with an unfinished (pending/running) job is never re-enqueued by
    /// a sweep — and neither is a failed one (review #2).
    func testSweepDoesNotDoubleEnqueue() throws {
        var s = AppSettings()
        s.library_dir = root.path
        let services = try AppServices(settings: s)
        services.gateway.setProvider(StubEmbed())
        try services.lib.writeNew(id: "d1", title: "t", sourceType: "file",
                                  source: "/src/d1", body: Data("内容".utf8))
        try services.indexer!.sweepInbox()
        try services.indexer!.sweepInbox()     // pending → no second row
        var n = -1
        _ = try services.index.db.stmt("SELECT COUNT(*) FROM jobs WHERE doc_id='d1'")
            .each { n = $0.int(0) }
        XCTAssertEqual(n, 1)
        // Drive it to failed, then sweep again — still no resurrection.
        services.gateway.setProvider(FailingEmbed())
        _ = services.indexer!.run()
        try services.indexer!.sweepInbox()
        _ = try services.index.db.stmt("SELECT COUNT(*) FROM jobs WHERE doc_id='d1'")
            .each { n = $0.int(0) }
        XCTAssertEqual(n, 1, "a failed job is resurrected only by user retry / settings change")
    }

    /// After a successful user retry, the doc's OLD failed record must not
    /// linger in the failure list.
    func testFailedJobClearedAfterSuccessfulRetry() throws {
        var s = AppSettings()
        s.library_dir = root.path
        let services = try AppServices(settings: s)
        services.gateway.setProvider(FailingEmbed())
        let wroteURL = try services.lib.writeNew(id: "d1", title: "t", sourceType: "file",
                                                 source: "/src/d1", body: Data("内容".utf8))
        XCTAssertTrue(FileManager.default.fileExists(atPath: wroteURL.path),
                      "writeNew file missing at \(wroteURL.path)")
        let inboxFiles = (try? FileManager.default.contentsOfDirectory(
            at: services.lib.inbox, includingPropertiesForKeys: nil)) ?? []
        XCTAssertEqual(inboxFiles.count, 1, "inbox listing empty though file exists at \(wroteURL.path); inbox=\(services.lib.inbox.path)")
        var clock = 1000
        services.index.nowEpoch = { clock }   // BEFORE the sweep: the job's next_at follows the fake clock
        try services.indexer!.sweepInbox()
        var jobRows = -1
        _ = try services.index.db.stmt("SELECT COUNT(*) FROM jobs").each { jobRows = $0.int(0) }
        XCTAssertEqual(jobRows, 1, "sweepInbox must enqueue the inbox doc")
        var st = ""; var na = -1; var pay = ""
        _ = try services.index.db.stmt("SELECT state,next_at,payload FROM jobs WHERE doc_id='d1'")
            .each { st = $0.string(0) ?? ""; na = $0.int(1); pay = $0.string(2) ?? "" }
        XCTAssertEqual(st, "pending", "job state")
        XCTAssertLessThanOrEqual(na, Int(Date().timeIntervalSince1970), "next_at must be due")
        XCTAssertFalse(pay.isEmpty, "payload path")
        // Burn the 5-attempt budget on the fake clock (each failure backs
        // off; the job only lands in 'failed' after the last attempt).
        for step in [0, 60, 180, 420, 900] {   // backoff 60/120/240/480 → clocks 1060/1180/1420/1900
            clock = 1000 + step
            let r = services.indexer!.run()
            XCTAssertEqual(r.failed, 1, "attempt \(step): embed must fail")
        }
        var st2 = ""; var at2 = -1
        _ = try services.index.db.stmt("SELECT state,attempts FROM jobs WHERE doc_id='d1'")
            .each { st2 = $0.string(0) ?? ""; at2 = $0.int(1) }
        XCTAssertEqual(st2, "failed", "job state after 5 attempts (attempts=\(at2))")
        var manualFailed = -1
        _ = try services.index.db.stmt("SELECT COUNT(*) FROM jobs WHERE state='failed'").each { manualFailed = $0.int(0) }
        XCTAssertEqual(manualFailed, 1, "manual failed count")
        let failedJobs = services.index.failedJobs()
        XCTAssertEqual(failedJobs.count, 1, "failedJobs() returned \(failedJobs.count) despite manual=\(manualFailed)")
        XCTAssertTrue(services.index.retryFailedJob(failedJobs[0].id))
        services.gateway.setProvider(StubEmbed())   // the service recovers
        clock = 2000
        let r2 = services.indexer!.run()
        XCTAssertEqual(r2.processed, 1)
        XCTAssertTrue(services.index.failedJobs().isEmpty,
                      "the old failed record must not linger after a successful retry")
    }

    /// Acceptance (fake clock): after the first failure, with NO new drop,
    /// the scheduler wakes at the backoff expiry and retries by itself; a
    /// posted sleep-wake notification re-checks too; the job's state/attempts/
    /// next_at are asserted directly from the jobs table.
    func testSchedulerAutoRetriesAtBackoffExpiry() throws {
        var s = AppSettings()
        s.library_dir = root.path
        let services = try AppServices(settings: s)
        services.gateway.setProvider(FailingEmbed())
        let sched = try XCTUnwrap(services.scheduler)
        try services.lib.writeNew(id: "d1", title: "t", sourceType: "file",
                                  source: "/src/d1", body: Data("内容".utf8))
        var clock = 1000
        sched.now = { clock }
        services.index.nowEpoch = { clock }   // job timestamps follow the fake clock
        var wakes: [(epoch: Int, fire: () -> Void)] = []
        sched.wakeScheduler = { epoch, fire in wakes.append((epoch, fire)) }
        let done = DispatchSemaphore(value: 0)
        var passes = 0
        sched.onPass = { _ in passes += 1; done.signal() }

        sched.trigger()
        XCTAssertEqual(done.wait(timeout: .now() + 10), .success)
        XCTAssertEqual(passes, 1)
        // First failure: attempts=1 → delay 30·2¹=60 → next_at 1060, wake there.
        var state = ""; var attempts = -1; var nextAt = -1
        _ = try services.index.db.stmt("SELECT state,attempts,next_at FROM jobs WHERE doc_id='d1'")
            .each { state = $0.string(0) ?? ""; attempts = $0.int(1); nextAt = $0.int(2) }
        XCTAssertEqual(state, "pending")
        XCTAssertEqual(attempts, 1)
        XCTAssertEqual(nextAt, 1060)
        XCTAssertEqual(wakes.last?.epoch, 1060)

        // No new trigger: the wake fires at expiry → automatic retry.
        clock = 1060
        wakes.last?.fire()
        XCTAssertEqual(done.wait(timeout: .now() + 10), .success)
        XCTAssertEqual(passes, 2)
        // Second failure: attempts=2 → delay 30·2²=120 → next_at 1180.
        _ = try services.index.db.stmt("SELECT attempts,next_at FROM jobs WHERE doc_id='d1'")
            .each { attempts = $0.int(0); nextAt = $0.int(1) }
        XCTAssertEqual(attempts, 2)
        XCTAssertEqual(nextAt, 1180)
        XCTAssertEqual(wakes.last?.epoch, 1180)

        // Sleep wake: posting the notification re-checks without a trigger.
        clock = 1180
        NSWorkspace.shared.notificationCenter.post(
            name: NSWorkspace.didWakeNotification, object: nil)
        XCTAssertEqual(done.wait(timeout: .now() + 10), .success)
        XCTAssertEqual(passes, 3)
    }

    /// Review #4b: switching the embedding model switches the matrix with
    /// the gateway — old-model rows are cleared, new-model rows reloaded
    /// (same dim: without the switch both would sit mixed in one matrix).
    func testApplySettingsSwitchesMatrixWithGateway() throws {
        var s = AppSettings()
        s.library_dir = root.path
        s.embedding.model = "m1"
        s.embedding.base_url = "http://a.test/v1"
        let services = try AppServices(settings: s)
        XCTAssertEqual(services.vectors.model, "m1")
        var m1Chunk = -1; var m2Chunk = -1
        try services.index.db.transaction { db in
            for (model, doc) in [("m1", "docA"), ("m2", "docB")] {
                try db.stmt("INSERT INTO chunks(doc_id,ordinal,text,dim) VALUES(?,?,?,?)")
                    .bind(1, doc).bind(2, 0).bind(3, "t").bind(4, 0).run()
                let cid = db.lastInsertRowId
                try db.stmt("INSERT INTO vectors(chunk_id,model,vec) VALUES(?,?,?)")
                    .bind(1, cid).bind(2, model).bind(3, EmbeddingCache.encode([1, 0, 0])).run()
                if model == "m1" { m1Chunk = cid } else { m2Chunk = cid }
            }
        }
        var s2 = s
        s2.embedding.model = "m2"
        services.applySettings(s2)
        XCTAssertEqual(services.vectors.model, "m2")
        XCTAssertEqual(services.vectors.stats().loaded, 1)
        XCTAssertFalse(services.vectors.contains(chunkId: m1Chunk),
                       "old-model vector survived the switch")
        XCTAssertTrue(services.vectors.contains(chunkId: m2Chunk))
    }

    /// Review #4a: applySettings hammered while indexing and searching run
    /// — race-free under Thread Sanitizer (gateway lock + service property
    /// locks + matrix rwlock). The doc ends up indexed and FTS-searchable.
    /// 必改 3e: applySettings hammered while indexing and searching run — with
    /// the provider factory injectable, embeddings stay configured across every
    /// model switch. The old test setProvider(StubEmbed()) once, then the first
    /// applySettings dropped it and the rebuilt provider had no base_url, so
    /// embeddings were UNCONFIGURED for the rest of the loop — the matrix
    /// writes, the vectors.model guard and topK barely ran, and its TSan-clean
    /// result proved nothing. Now: assert the vector side actually ran and the
    /// final matrix matches the DB's current-model vectors exactly.
    func testApplySettingsConcurrentWithIndexingAndSearch() throws {
        var s = AppSettings()
        s.library_dir = root.path
        s.embedding.model = "m1"
        s.embedding.base_url = "http://a.test/v1"
        let services = try AppServices(settings: s)
        services.gateway.providerFactory = { cap, settings in
            // only the embedding capability gets the fake; chat stays on the
            // real (unconfigured) provider so enrich is skipped and the doc
            // actually indexes.
            if cap == "embedding" { let p = StubEmbed(); p.model = settings.model; return p }
            return OpenAICompatibleProvider(capability: cap, settings: settings)
        }
        // S1 review#3 必改 1: AppServices.init already cached the REAL
        // provider (base_url http://a.test) before the factory was set, so
        // the first pass could dial out for real. Drop the cached provider.
        services.gateway.updateSettings(services.settings)
        try services.lib.writeNew(id: "d1", title: "苹果", sourceType: "file",
                                  source: "/src/d1", body: Data("苹果 水果".utf8))
        // S1 review#3 必改 1: index ONE document SYNCHRONOUSLY before the
        // storm. The old test let the 200 searches race the first pass, so
        // they could all finish while the library held no vectors — the
        // matrix was empty, search ran full-text only, and "the vector side
        // of search actually ran" failed about 1 run in 10.
        try services.indexer!.sweepInbox()
        XCTAssertEqual(services.indexer!.run().processed, 1)
        XCTAssertGreaterThan(services.vectors.stats().loaded, 0,
                             "precondition: the document is in the matrix")
        let sched = try XCTUnwrap(services.scheduler)
        sched.trigger()
        let queries = BumpCounter()
        let firstHybrid = DispatchSemaphore(value: 0)
        let g = DispatchGroup()
        g.enter()
        DispatchQueue.global().async {
            for _ in 0..<200 {
                if services.search.search(query: "苹果", limit: 10, offset: 0).mode == "hybrid" {
                    queries.bump()
                    firstHybrid.signal()
                }
            }
            g.leave()
        }
        // S1 review#3 必改 1: let the first hybrid search land before the
        // model switches start — the first switch resets the matrix to the
        // empty m2, and a search that never saw the populated m1 matrix
        // reports no vector side at all.
        _ = firstHybrid.wait(timeout: .now() + 10)
        g.enter()
        DispatchQueue.global().async {
            for i in 0..<30 {
                var s2 = services.settings
                s2.embedding.model = i % 2 == 0 ? "m2" : "m1"
                services.applySettings(s2)
                sched.trigger()
            }
            g.leave()
        }
        XCTAssertEqual(g.wait(timeout: .now() + 30), .success)
        // S4 合并前第 1 项：等「全部重建任务结束」再断言，旧的 10 秒
        // settle 不够了。换模型排任务（第 1 轮 必改 1）之后，风暴里被
        // 认领的重建任务会先被 setChunks 抹掉向量、再因矩阵在它脚下
        // 切换而被拒 → .retry 进 30–60 秒退避。旧循环只盯一个任务的
        // 状态、10 秒截止：退避比它长，终查落进「抹掉未嵌回」的空窗，
        // `dbIds.count > 0` 失败（1fe669f 单跑 7/10，main 0/5）。
        // 现在测试自己排空队列：退避未到期的 pending 任务提前到期
        // （测试侧拨钟，断言一条不动），到期的全部跑完，running 的
        // 等到结束——终态断言观察的是重建的「全部结束」。
        let drainDeadline = Date().addingTimeInterval(60)
        while Date() < drainDeadline {
            try? services.index.db.stmt(
                "UPDATE jobs SET next_at=? WHERE stage='process' AND state='pending'")
                .bind(1, Int(Date().timeIntervalSince1970)).run()
            _ = services.indexer?.run()
            var busy = false
            _ = try? services.index.db.stmt(
                "SELECT COUNT(*) FROM jobs WHERE stage='process' AND state IN ('pending','running')")
                .each { busy = $0.int(0) > 0 }
            if !busy { break }
            Thread.sleep(forTimeInterval: 0.02)
        }
        XCTAssertGreaterThan(queries.value, 0, "the vector side of search actually ran")
        let hits = services.search.search(query: "苹果", limit: 10, offset: 0).hits
        XCTAssertTrue(hits.contains { $0.docId == "d1" })
        // the final matrix holds exactly the DB's current-model vectors
        let curModel = services.gateway.provider("embedding").model
        var dbIds = Set<Int>()
        _ = try? services.index.db.stmt("SELECT chunk_id FROM vectors WHERE model=?")
            .bind(1, curModel).each { dbIds.insert($0.int(0)) }
        // S1 review#3 必改 1: the comparison must not be two empty sets — when
        // the document ended up under the other model both sides were 0 and
        // the assertion held vacuously (1 run in 30).
        XCTAssertGreaterThan(dbIds.count, 0,
                             "the matrix/DB comparison must compare real rows")
        XCTAssertEqual(services.vectors.stats().loaded, dbIds.count,
                       "matrix loaded == DB vectors for the current model")
        for id in dbIds { XCTAssertTrue(services.vectors.contains(chunkId: id)) }
    }

    /// 必改 3b/3d: "check model + write" and "check model + query" are atomic
    /// inside the matrix — a set/topK/scores whose expectedModel no longer
    /// matches is rejected, so an in-flight old model's vector never lands in
    /// the new matrix and a search never compares the old query vector against
    /// the new rows. currentModel reads under the lock (no data race).
    func testMatrixModelGuardIsAtomic() throws {
        let vs = ResidentVectorStore(model: "m1", dim: 3)
        XCTAssertTrue(vs.set(chunkId: 1, vector: [1, 0, 0], expectedModel: "m1"))
        vs.reset(model: "m2")                       // the embedding model switched
        vs.loadAll(vectors: [(2, [0, 1, 0])])
        XCTAssertFalse(vs.set(chunkId: 3, vector: [0, 0, 1], expectedModel: "m1"),
                       "a stale m1 write must be rejected")
        XCTAssertFalse(vs.contains(chunkId: 3))
        XCTAssertTrue(vs.topK(query: [1, 0, 0], k: 5, expectedModel: "m1").isEmpty,
                      "a wrong-model query must return nothing")
        XCTAssertEqual(vs.topK(query: [0, 1, 0], k: 5, expectedModel: "m2").first?.chunkId, 2)
        XCTAssertTrue(vs.scores(chunkIds: [2], query: [0, 1, 0], k: 5,
                                expectedModel: "m1").isEmpty)
        XCTAssertEqual(vs.currentModel, "m2")
    }

    /// 必改 4: after a sleep that outran a scheduled wake, the stale (past)
    /// wakeEpoch must not block the new retry time — scheduleWake invalidates
    /// an expired wake and schedules fresh. Fake clock reproduces the review's
    /// 14:00-budget → midnight-wake → next-day-08:00-wake → 08:01-retry case.
    func testSchedulerExpiredWakeDoesNotBlockRetry() throws {
        var s = AppSettings()
        s.library_dir = root.path
        s.daily_call_limit = 1
        let services = try AppServices(settings: s)
        services.gateway.setProvider(FailingEmbed())
        let sched = try XCTUnwrap(services.scheduler)
        var clock = 50400                           // 14:00 — budget exhausted
        sched.now = { clock }
        services.index.nowEpoch = { clock }
        sched.dayBoundary = { 86400 }               // wake parked at midnight
        var wakes: [(epoch: Int, fire: () -> Void)] = []
        sched.wakeScheduler = { epoch, fire in wakes.append((epoch, fire)) }
        let done = DispatchSemaphore(value: 0)
        var passes = 0
        sched.onPass = { _ in passes += 1; done.signal() }
        try services.lib.writeNew(id: "d1", title: "t", sourceType: "file",
                                  source: "/src/d1", body: Data("内容".utf8))
        services.gateway.recordUsage(capability: "embedding", calls: 5, tokens: 0)
        sched.trigger()
        _ = done.wait(timeout: .now() + 10)
        XCTAssertEqual(wakes.last?.epoch, 86400, "budget pause parks at the boundary")
        let midnightFire = try XCTUnwrap(wakes.last).fire
        // 15:00 → next-day 08:00: the machine slept; the midnight timer never fired.
        clock = 115200
        // budget raised → the pending job runs, fails, and retries at 08:01.
        var s2 = s; s2.daily_call_limit = 0
        services.applySettings(s2)
        services.gateway.setProvider(FailingEmbed())
        _ = done.wait(timeout: .now() + 10)
        let retry = try XCTUnwrap(wakes.last)
        XCTAssertEqual(retry.epoch, clock + 60,
                       "the expired midnight wake must not block the 08:01 retry wake")
        // the stale midnight timer firing late must not run an extra round
        let passesBefore = passes
        midnightFire()
        Thread.sleep(forTimeInterval: 0.2)
        XCTAssertEqual(passes, passesBefore, "a superseded wake fires no extra pass")
    }

    /// S5 review 第 1 轮 应改 3：云端转写用量记为 "transcribe"，但
    /// budgetExceeded 的能力列表没有它——每日上限不计转写，用户可以
    /// 无限转写。转写必须计入每日调用上限。
    func testBudgetCountsTranscribeUsage() throws {
        var s = AppSettings()
        s.library_dir = root.path
        s.daily_call_limit = 5
        let services = try AppServices(settings: s)
        let gw = services.gateway
        // 4 次 chat：低于上限。
        gw.recordUsage(capability: "chat", calls: 4, tokens: 0)
        XCTAssertFalse(gw.budgetExceeded(), "4 < 5：未达每日上限")
        // 1 次云端转写：4 + 1 = 5 → 达上限。旧列表不计 transcribe。
        gw.recordUsage(capability: "transcribe", calls: 1, tokens: 0)
        XCTAssertTrue(gw.budgetExceeded(),
                      "云端转写必须计入每日上限（4 chat + 1 transcribe = 5）")
    }

    /// Review #3: a jobs-table write failure stops the pass loop — one
    /// delayed wake, the reason surfaced, and the model called at most once
    /// per trigger (no spin, no storm).
    func testSchedulerStopsOnWriteFailure() throws {
        var s = AppSettings()
        s.library_dir = root.path
        let services = try AppServices(settings: s)
        let embed = FailingEmbed()
        services.gateway.setProvider(embed)
        let sched = try XCTUnwrap(services.scheduler)
        var clock = 1000
        sched.now = { clock }
        services.index.nowEpoch = { clock }
        var wakes: [(epoch: Int, fire: () -> Void)] = []
        sched.wakeScheduler = { epoch, fire in wakes.append((epoch, fire)) }
        let done = DispatchSemaphore(value: 0)
        var errors: [String] = []
        sched.onPass = { _ in done.signal() }
        sched.onError = { errors.append($0); done.signal() }
        try services.lib.writeNew(id: "d1", title: "t", sourceType: "file",
                                  source: "/src/d1", body: Data("内容".utf8))
        // Inject: any UPDATE of jobs.next_at aborts (retryOrFail's write).
        try services.index.db.exec("""
            CREATE TRIGGER fail_next_at BEFORE UPDATE OF next_at ON jobs
            BEGIN SELECT RAISE(ABORT, 'injected write failure'); END
            """)
        sched.trigger()
        _ = done.wait(timeout: .now() + 10)
        XCTAssertEqual(errors.count, 1)
        XCTAssertTrue(errors[0].contains("injected"))
        XCTAssertEqual(wakes.last?.epoch, clock + 30, "delayed retry wake")
        XCTAssertEqual(embed.calls, 1, "the job ran once — no retry storm")
        var st = ""
        _ = try services.index.db.stmt("SELECT state FROM jobs WHERE doc_id='d1'")
            .each { st = $0.string(0) ?? "" }
        // The claim succeeded (state=running); the failed write leaves it
        // there — claimJobs re-claims running jobs whose next_at is past.
        XCTAssertEqual(st, "running")
        // A second trigger must not spin either: one more call, one more
        // surfaced error. (Poll on errors — the first pass's onPass signal
        // is still queued and would satisfy a bare semaphore wait early.)
        sched.trigger()
        let deadline = Date().addingTimeInterval(10)
        while errors.count < 2 && Date() < deadline { Thread.sleep(forTimeInterval: 0.01) }
        XCTAssertEqual(embed.calls, 2)
        XCTAssertEqual(errors.count, 2)
    }

    /// Review #1 scenario 2: a budget-paused scheduler parks its wake at
    /// the day boundary; when a job fails afterwards (budget raised), the
    /// EARLIER wake must replace it — not be dropped behind the boundary.
    func testSchedulerKeepsEarliestWake_budgetReschedule() throws {
        var s = AppSettings()
        s.library_dir = root.path
        s.daily_call_limit = 1
        let services = try AppServices(settings: s)
        services.gateway.setProvider(FailingEmbed())
        let sched = try XCTUnwrap(services.scheduler)
        var clock = 1000
        sched.now = { clock }
        services.index.nowEpoch = { clock }
        sched.dayBoundary = { clock + 86400 }
        var wakes: [(epoch: Int, fire: () -> Void)] = []
        sched.wakeScheduler = { epoch, fire in wakes.append((epoch, fire)) }
        let done = DispatchSemaphore(value: 0)
        sched.onPass = { _ in done.signal() }
        try services.lib.writeNew(id: "d1", title: "t", sourceType: "file",
                                  source: "/src/d1", body: Data("内容".utf8))
        services.gateway.recordUsage(capability: "embedding", calls: 5, tokens: 0)
        sched.trigger()
        _ = done.wait(timeout: .now() + 10)
        XCTAssertEqual(wakes.last?.epoch, clock + 86400, "budget pause parks at the boundary")
        // Budget raised → the pending job runs and fails → its wake (now+60)
        // is EARLIER than the boundary wake and must replace it.
        var s2 = s
        s2.daily_call_limit = 0
        services.applySettings(s2)
        services.gateway.setProvider(FailingEmbed())   // updateSettings drops providers
        _ = done.wait(timeout: .now() + 10)
        XCTAssertEqual(wakes.last?.epoch, clock + 60,
                       "the earlier wake must replace the boundary wake, not hide behind it")
    }

    /// Review #1 scenario 1: staggered first failures keep their own
    /// earliest retries — A (fails 400 → 460 → 580 → 700) and B (fails 430
    /// → 490 → 610 → 730) interleave without either waiting for the other's
    /// later wake; a fired wake must not leave the next one unscheduled.
    func testSchedulerKeepsEarliestWake_staggeredRetries() throws {
        var s = AppSettings()
        s.library_dir = root.path
        let services = try AppServices(settings: s)
        services.gateway.setProvider(FailingEmbed())
        let sched = try XCTUnwrap(services.scheduler)
        var clock = 400
        sched.now = { clock }
        services.index.nowEpoch = { clock }
        var wakes: [(epoch: Int, fire: () -> Void)] = []
        sched.wakeScheduler = { epoch, fire in wakes.append((epoch, fire)) }
        let done = DispatchSemaphore(value: 0)
        sched.onPass = { _ in done.signal() }
        var attemptsA: [Int] = []; var attemptsB: [Int] = []
        var lastA = 0; var lastB = 0
        func record0() {
            var n = -1
            _ = try? services.index.db.stmt("SELECT attempts FROM jobs WHERE doc_id='a'")
                .each { n = $0.int(0) }
            if n > lastA { attemptsA.append(clock); lastA = n }
        }
        func record() {
            var n = -1
            _ = try? services.index.db.stmt("SELECT attempts FROM jobs WHERE doc_id='a'")
                .each { n = $0.int(0) }
            if n > lastA { attemptsA.append(clock); lastA = n }
            _ = try? services.index.db.stmt("SELECT attempts FROM jobs WHERE doc_id='b'")
                .each { n = $0.int(0) }
            if n > lastB { attemptsB.append(clock); lastB = n }
        }
        try services.lib.writeNew(id: "a", title: "ta", sourceType: "file",
                                  source: "/src/a", body: Data("内容一".utf8))
        sched.trigger()
        _ = done.wait(timeout: .now() + 10)          // A fails at 400 → wake 460
        record0()
        clock = 430
        try services.lib.writeNew(id: "b", title: "tb", sourceType: "file",
                                  source: "/src/b", body: Data("内容二".utf8))
        sched.trigger()
        _ = done.wait(timeout: .now() + 10)          // B fails at 430 → wake 490 (460 kept)
        XCTAssertEqual(wakes.last?.epoch, 460)
        // Fire wakes chronologically; record each document's attempt times.
        record()
        var rounds = 0
        while rounds < 12 {
            guard let idx = wakes.enumerated()
                .filter({ $0.element.0 > clock })
                .min(by: { $0.element.0 < $1.element.0 })?.offset else { break }
            let (epoch, fire) = wakes.remove(at: idx)
            clock = epoch
            fire()
            _ = done.wait(timeout: .now() + 10)
            record()
            rounds += 1
        }
        // backoff 30·2^attempts: A 400→460→580→820→1300(failed); B 430→490→610→850→1330
        XCTAssertEqual(attemptsA, [400, 460, 580, 820, 1300])
        XCTAssertEqual(attemptsB, [430, 490, 610, 850, 1330])
    }

    /// S1 review#3 应改 4: the DEFAULT wakeScheduler uses a wall deadline.
    /// Every other wake test injects `wakeScheduler`, so this is the only one
    /// that exercises the production default — it must fire at the wall time
    /// it was given, not before. (Real system sleep is not tested here; the
    /// review derived this item from reading the code.)
    func testDefaultWakeSchedulerFiresAtWallTime() throws {
        var s = AppSettings()
        s.library_dir = root.path
        let services = try AppServices(settings: s)
        let sched = try XCTUnwrap(services.scheduler)
        // The wake epoch is whole seconds, so compare against the truncated
        // deadline — not against the fractional Date it came from.
        let epoch = Int(Date().addingTimeInterval(1).timeIntervalSince1970)
        let started = Date().timeIntervalSince1970
        let fired = DispatchSemaphore(value: 0)
        sched.wakeScheduler(epoch) { fired.signal() }
        _ = fired.wait(timeout: .now() + 10)
        let fireTime = Date().timeIntervalSince1970
        XCTAssertGreaterThanOrEqual(fireTime, Double(epoch) - 0.05,
                                    "fired before its wall deadline")
        XCTAssertLessThan(fireTime - started, 5, "the wall wake never fired")
    }

    /// Budget exhausted → the pass does not spin; the wake is scheduled at
    /// the day boundary and the job stays pending (not failed).
    func testSchedulerBudgetPauseWakesAtDayBoundary() throws {
        var s = AppSettings()
        s.library_dir = root.path
        s.daily_call_limit = 2
        let services = try AppServices(settings: s)
        services.gateway.setProvider(StubEmbed())
        let sched = try XCTUnwrap(services.scheduler)
        try services.lib.writeNew(id: "d1", title: "t", sourceType: "file",
                                  source: "/src/d1", body: Data("内容".utf8))
        var clock = 1000
        sched.now = { clock }
        services.index.nowEpoch = { clock }
        sched.dayBoundary = { clock + 86400 }
        var wakes: [(epoch: Int, fire: () -> Void)] = []
        sched.wakeScheduler = { epoch, fire in wakes.append((epoch, fire)) }
        let done = DispatchSemaphore(value: 0)
        sched.onPass = { _ in done.signal() }
        // Exhaust the budget before the pass: run() pauses immediately.
        services.gateway.recordUsage(capability: "embedding", calls: 5, tokens: 0)
        sched.trigger()
        XCTAssertEqual(done.wait(timeout: .now() + 10), .success)
        XCTAssertEqual(wakes.last?.epoch, clock + 86400)
        var state = ""; var attempts = -1
        _ = try services.index.db.stmt("SELECT state,attempts FROM jobs WHERE doc_id='d1'")
            .each { state = $0.string(0) ?? ""; attempts = $0.int(1) }
        XCTAssertEqual(state, "pending")
        XCTAssertEqual(attempts, 0, "a budget-paused job must not burn attempts")
    }

    // MARK: S1 review#2 必改

    /// 必改 1: the index-offline result writer keeps the conversion (strong
    /// lib capture — the old `[weak lib]` let the store dealloc the moment
    /// wireLibrary returned, so every write threw and the result was lost) and
    /// honours output_mode: library mode writes into the inbox, file mode into
    /// the legacy Output folder.
    ///
    /// S1 review#3 应改 6: NOBODY but the closure owns the store. The old
    /// version kept `lib` in a local for the whole test, so a `[weak lib]`
    /// capture never failed and the test stayed green against the defect.
    func testOfflineWriterOwnsItsStore() throws {
        try LibraryStore(root: root).ensureDirs()
        let writer = NotchController.offlineResultWriter(lib: LibraryStore(root: root),
                                                         outputMode: "library")
        let path = try writer("/src/note.md", "内容")
        XCTAssertTrue(FileManager.default.fileExists(atPath: path))
        let inbox = try FileManager.default.contentsOfDirectory(
            at: LibraryStore(root: root).inbox, includingPropertiesForKeys: nil)
        XCTAssertEqual(inbox.count, 1, "the converted file landed in the inbox")
    }

    func testOfflineResultWriterFileModeGoesToOutputDir() throws {
        let outDir = root.appendingPathComponent("legacy-output")
        setenv("NOTCH_OUTPUT_DIR", outDir.path, 1)
        defer { unsetenv("NOTCH_OUTPUT_DIR") }
        let lib = LibraryStore(root: root)
        try lib.ensureDirs()
        let writer = NotchController.offlineResultWriter(lib: lib, outputMode: "file")
        let path = try writer("/src/note.md", "内容")
        XCTAssertTrue(path.hasPrefix(outDir.path), "file mode wrote to the output dir")
        XCTAssertTrue(FileManager.default.fileExists(atPath: path))
        let inbox = try FileManager.default.contentsOfDirectory(
            at: lib.inbox, includingPropertiesForKeys: nil)
        XCTAssertEqual(inbox.count, 0, "inbox stayed empty in file mode")
    }

    /// 必改 2: a round that ended in a jobs-table write failure keeps the
    /// user-visible banner (the old refreshAfterIndexing cleared it whenever
    /// moved > 0, which a failed retryOrFail/completeJob/markFailed always is);
    /// the next clean round clears it. Driven through the real wireIndexingToKB
    /// wiring and the scheduler, not a hand-rolled callback.
    ///
    /// S1 review#3 应改 6: the production callbacks are WRAPPED, not replaced.
    /// The old version assigned its own onPass/onError after wireIndexingToKB,
    /// so it tested the test's wiring and stayed green with the production
    /// wiring broken.
    func testBannerThroughProductionWiring() throws {
        var s = AppSettings()
        s.library_dir = root.path
        let services = try AppServices(settings: s)
        services.gateway.setProvider(FailingEmbed())
        let model = makeKnowledgeBaseModel(services: services)
        model.dispatchMain = { $0() }
        wireIndexingToKB(services: services, model: model)
        let sched = try XCTUnwrap(services.scheduler)
        try services.lib.writeNew(id: "d1", title: "t", sourceType: "file",
                                  source: "/src/d1", body: Data("内容".utf8))
        // inject: any UPDATE of jobs.next_at aborts (retryOrFail's write fails)
        try services.index.db.exec("""
            CREATE TRIGGER fail_next_at BEFORE UPDATE OF next_at ON jobs
            BEGIN SELECT RAISE(ABORT, 'injected write failure'); END
            """)
        let wiredPass = try XCTUnwrap(sched.onPass)
        let wiredError = try XCTUnwrap(sched.onError)
        let done = DispatchSemaphore(value: 0)
        sched.onPass = { r in wiredPass(r); done.signal() }
        sched.onError = { m in wiredError(m); done.signal() }
        sched.trigger()
        _ = done.wait(timeout: .now() + 10)   // onError
        _ = done.wait(timeout: .now() + 10)   // onPass (writeError round)
        XCTAssertNotNil(model.indexerError, "the write-failure banner must survive the round")
        // restore writes + a working embed → a clean processed round clears it
        try services.index.db.exec("DROP TRIGGER fail_next_at")
        services.gateway.setProvider(StubEmbed())
        let done2 = DispatchSemaphore(value: 0)
        sched.onPass = { r in wiredPass(r); done2.signal() }
        sched.trigger()
        _ = done2.wait(timeout: .now() + 10)
        XCTAssertNil(model.indexerError, "a round without a write error clears the banner")
    }

    /// 应改 6: a settings-change resurrection picks AT MOST ONE failed row per
    /// document and skips a document that already has an unfinished job — the
    /// old version resurrected every stale failed row, so a doc left two old
    /// failed rows by an earlier build was processed twice.
    func testResurrectFailedJobsDedupsPerDocument() throws {
        var s = AppSettings()
        s.library_dir = root.path
        let services = try AppServices(settings: s)
        services.index.nowEpoch = { 1000 }
        try services.index.db.transaction { db in
            for (doc, state) in [("d1", "failed"), ("d1", "failed"),
                                 ("d2", "failed"), ("d3", "pending")] {
                try db.stmt("""
                    INSERT INTO jobs(doc_id,stage,state,attempts,next_at,payload,last_error)
                    VALUES(?,?,?,?,?,?,?)
                    """)
                    .bind(1, doc).bind(2, "process").bind(3, state).bind(4, 5)
                    .bind(5, 1000).bind(6, "/p").bind(7, "old").run()
            }
        }
        let n = services.index.resurrectFailedJobs()
        XCTAssertEqual(n, 2, "one row per failed document (d1 + d2)")
        var d1: [String: Int] = [:]
        _ = try? services.index.db.stmt(
            "SELECT state, COUNT(*) FROM jobs WHERE doc_id='d1' GROUP BY state")
            .each { d1[$0.string(0) ?? "?"] = $0.int(1) }
        XCTAssertEqual(d1["pending"] ?? 0, 1, "exactly one d1 row resurrected")
        XCTAssertEqual(d1["failed"] ?? 0, 1, "the other d1 row stays failed")
        // retryFailedJob skips a doc that already has an unfinished (pending) job
        var d1FailedId = -1
        _ = try? services.index.db.stmt(
            "SELECT id FROM jobs WHERE doc_id='d1' AND state='failed'")
            .each { d1FailedId = $0.int(0) }
        XCTAssertFalse(services.index.retryFailedJob(d1FailedId),
                       "a doc with an unfinished job is not retried again")
    }

    /// 应改 8: the frontmatter records the SAME embedding model the vectors
    /// were written with (captured once at flow start), not a re-fetched
    /// provider that a mid-run settings save may have swapped.
    func testFrontmatterRecordsTheEmbedModelUsedForVectors() throws {
        var s = AppSettings()
        s.library_dir = root.path
        s.embedding.model = "stub-embed"
        s.embedding.base_url = "http://stub.test/v1"
        let services = try AppServices(settings: s)
        services.gateway.setProvider(StubEmbed())   // StubEmbed.model = "stub-embed"
        try services.lib.writeNew(id: "d1", title: "苹果", sourceType: "file",
                                  source: "/src/d1", body: Data("苹果 水果".utf8))
        try services.indexer!.sweepInbox()
        let r = services.indexer!.run()
        XCTAssertEqual(r.processed, 1, "the doc indexed under the captured embed model")
        let doc = try XCTUnwrap(services.indexer!.findDocument("d1"))
        let fm = try XCTUnwrap(Frontmatter.parse(try Data(contentsOf: doc.url)))
        XCTAssertEqual(fm.string("embedding_model"), "stub-embed",
                       "frontmatter uses the captured embed model")
        var vecModel = ""
        _ = try? services.index.db.stmt("""
            SELECT v.model FROM vectors v JOIN chunks c ON c.id = v.chunk_id
            WHERE c.doc_id='d1'
            """).each { vecModel = $0.string(0) ?? "" }
        XCTAssertEqual(vecModel, "stub-embed", "vectors written under the same model")
        XCTAssertEqual(services.index.embeddingModel, "stub-embed")
    }

    /// 小问题: enqueueJob throws instead of swallowing a jobs-table write
    /// failure (disk full), so the scheduler can surface it and retry later.
    func testEnqueueJobSurfacesWriteFailure() throws {
        var s = AppSettings()
        s.library_dir = root.path
        let services = try AppServices(settings: s)
        try services.index.db.exec("""
            CREATE TRIGGER fail_ins BEFORE INSERT ON jobs
            BEGIN SELECT RAISE(ABORT, 'disk full'); END
            """)
        XCTAssertThrowsError(try services.index.enqueueJob(docId: "d1", stage: "process",
                                                           payload: "/p"))
    }

    /// 小问题: only a CONFIRMED-corrupt open is rebuilt — a permission/IO error
    /// must leave the user's file alone.
    func testIsCorruptionDistinguishesOpenErrors() {
        let corrupt = NSError(domain: "sqlite", code: 26,
                              userInfo: [NSLocalizedDescriptionKey: "file is not a database"])
        let denied = NSError(domain: "sqlite", code: 14,
                             userInfo: [NSLocalizedDescriptionKey: "unable to open database file"])
        XCTAssertTrue(AppServices.isCorruption(corrupt))
        XCTAssertFalse(AppServices.isCorruption(denied))
    }

    /// 小问题: a corrupt embedding cache is backed up AND its -wal/-shm
    /// sidecars move with it, so a stale WAL never re-poisons the rebuild.
    func testCorruptCacheRebuildMovesSidecars() throws {
        var s = AppSettings()
        s.library_dir = root.path
        let lib = LibraryStore(root: root)
        try lib.ensureDirs()
        let cachePath = lib.indexDir.appendingPathComponent("embcache.sqlite").path
        try Data("this is not a sqlite database".utf8).write(to: URL(fileURLWithPath: cachePath))
        try Data("wal".utf8).write(to: URL(fileURLWithPath: cachePath + "-wal"))
        // AppServices must not throw — the cache is rebuilt, the index is fine
        _ = try AppServices(settings: s)
        let names = try FileManager.default.contentsOfDirectory(
            at: lib.indexDir, includingPropertiesForKeys: nil).map { $0.lastPathComponent }
        XCTAssertTrue(names.contains { $0.hasPrefix("embcache.sqlite.corrupt-") },
                      "the corrupt main file was backed up")
        XCTAssertTrue(names.contains { $0.hasPrefix("embcache.sqlite.corrupt-") && $0.hasSuffix("-wal") },
                      "the -wal sidecar moved with it")
    }

    // MARK: fixtures

    /// Thread-safe increment counter (the concurrency test's vector-query
    /// counter is bumped from a background queue and read after the group
    /// settles — a plain Int would be a TSan data race).
    private final class BumpCounter {
        private let lock = NSLock()
        private var n = 0
        func bump() { lock.lock(); n += 1; lock.unlock() }
        var value: Int { lock.lock(); defer { lock.unlock() }; return n }
    }

    private func waitUntil(_ cond: () -> Bool, _ message: String,
                           timeout: TimeInterval = 10) {
        let deadline = Date().addingTimeInterval(timeout)
        while !cond() && Date() < deadline { Thread.sleep(forTimeInterval: 0.01) }
        XCTAssertTrue(cond(), message)
    }

    /// Deterministic 8-dim embedding stub (offline; distinct texts →
    /// distinct vectors, unrelated pairs ≈ orthogonal).
    /// Counts dispatchMain calls from whichever thread the model uses.
    private final class DispatchCounter {
        private let lock = NSLock()
        private var n = 0
        func bump() { lock.lock(); n += 1; lock.unlock() }
        func reset() { lock.lock(); n = 0; lock.unlock() }
        var value: Int { lock.lock(); defer { lock.unlock() }; return n }
    }

    private final class StubEmbed: ModelProvider {
        let capability = "embedding"
        var baseURL = "stub"
        var model = "stub-embed"
        var isConfigured = true
        func chat(messages: [[String: Any]], maxTokens: Int,
                  completion: @escaping (Result<ChatReply, Error>) -> Void) {
            completion(.failure(GatewayError.notConfigured("chat")))
        }
        func embed(texts: [String], completion: @escaping (Result<[[Float]], Error>) -> Void) {
            completion(.success(texts.map { t in
                // Near-constant base + tiny per-text perturbation: every
                // query sits at cos ≈ 1 against every document, so the
                // calibration floor (searchMinCosine) never masks the
                // vector side in this test.
                var h: UInt64 = 1469598103934665603
                for b in t.utf8 { h = (h ^ UInt64(b)) &* 1099511628211 }
                var v = [Float](repeating: 0, count: 8)
                for d in 0..<8 {
                    h = h &* 6364136223846793005 &+ 1442695040888963407
                    v[d] = 1.0 + Float(h & 7) * 0.001
                }
                return v
            }))
        }
        func testConnection(completion: @escaping (Result<String, Error>) -> Void) {
            completion(.success("stub"))
        }
    }

    /// One indexed document with one chunk (and vector row) per entry in
    /// `vectors`; returns (docId, chunk ids in insertion order).
    private func seedDocWithVectors(_ idx: IndexStore, docId: String,
                                    vectors: [[Float]]) throws -> (String, [Int]) {
        let now = Int(Date().timeIntervalSince1970)
        try idx.db.transaction { db in
            try db.stmt("""
                INSERT INTO documents(id,path,title,source_type,source,created,content_hash,
                    language,category,status,generated,kind,enriched_by,embedding_model,indexed_at)
                VALUES(?,?,?,?,?,?,?,?,?,?,?,?,?,?,?)
                """)
                .bind(1, docId).bind(2, "\(root.path)/library/2026/12/\(docId).md")
                .bind(3, docId).bind(4, "file").bind(5, "/src/\(docId)")
                .bind(6, now).bind(7, "h\(docId)").bind(8, "zh").bind(9, "misc")
                .bind(10, "indexed").bind(11, 0).bind(12, "original")
                .bind(13, "").bind(14, "m").bind(15, now).run()
            for (i, v) in vectors.enumerated() {
                try db.stmt("INSERT INTO chunks(doc_id,ordinal,text,dim) VALUES(?,?,?,?)")
                    .bind(1, docId).bind(2, i).bind(3, "内容 \(docId) \(i)").bind(4, 0).run()
                let cid = db.lastInsertRowId
                try db.stmt("INSERT INTO chunks_fts(tokens,doc_id,chunk_id) VALUES(?,?,?)")
                    .bind(1, Tokenizer.ftsValue("内容")).bind(2, docId).bind(3, cid).run()
                try db.stmt("INSERT INTO vectors(chunk_id,model,vec) VALUES(?,?,?)")
                    .bind(1, cid).bind(2, "m").bind(3, EmbeddingCache.encode(v)).run()
            }
        }
        var ids: [Int] = []
        _ = try idx.db.stmt("SELECT id FROM chunks WHERE doc_id=? ORDER BY ordinal")
            .bind(1, docId).each { ids.append($0.int(0)) }
        XCTAssertEqual(ids.count, vectors.count)
        return (docId, ids)
    }
}