import XCTest
@testable import NotchDrop

/// S1 (共用服务与索引调度) acceptance tests — each defect gets its failing
/// test first, then the fix. Production-assembly cases build AppServices
/// itself (no second wiring in the test).
final class ServicesTests: XCTestCase {

    private var root: URL!

    override func setUpWithError() throws {
        root = URL(fileURLWithPath: "/tmp/notchdrop-s1tests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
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
        // Simulate the old bug's residue: delete the chunk rows but leave
        // their vectors (what deleteDocument used to produce).
        try idx.db.exec("DELETE FROM chunks WHERE doc_id='\(docId)'")
        // Plus a never-referenced vector row.
        try idx.db.stmt("INSERT INTO vectors(chunk_id,model,vec) VALUES(999999,'m',?)")
            .bind(1, EmbeddingCache.encode([0, 0, 1])).run()
        let removed = try idx.cleanupOrphanVectors()
        XCTAssertEqual(removed, chunkIds.count + 1)
        var live = -1
        _ = try idx.db.stmt("SELECT COUNT(*) FROM vectors WHERE chunk_id=?")
            .bind(1, chunkIds[0]).each { live = $0.int(0) }
        XCTAssertEqual(live, 0, "the residue for a live chunk id must be gone")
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
    /// no second wiring in the test): empty library → index a document →
    /// vector search hits WITHOUT a restart (same matrix instance) → delete
    /// → not found + no residue in the vectors table (direct chunk-id
    /// query) and in the matrix → restore → re-index → searchable again.
    func testAppServicesAssemblyFlow() throws {
        var s = AppSettings()
        s.library_dir = root.path
        s.output_mode = "library"
        let services = try AppServices(settings: s)
        services.gateway.setProvider(StubEmbed())
        XCTAssertNotNil(services.indexer)

        let url = try services.lib.writeNew(id: "d1", title: "苹果栽培",
                                            sourceType: "file", source: "/src/d1",
                                            body: Data("苹果 水果 清单".utf8))
        XCTAssertTrue(FileManager.default.fileExists(atPath: url.path))
        services.indexer!.sweepInbox()   // writeNew doesn't enqueue; the drop path sweeps
        let r = services.indexer!.run()
        XCTAssertEqual(r.processed, 1)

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

        XCTAssertTrue(services.trash.restore(docId: "d1"))
        let r2 = services.indexer!.run()   // restore re-enqueued; the scheduler auto-triggers this in S1d
        XCTAssertEqual(r2.processed, 1)
        hits = services.search.search(query: "zzq", limit: 50, offset: 0).hits
        XCTAssertTrue(hits.contains { $0.docId == "d1" }, "restored doc not vector-searchable")
        hits = services.search.search(query: "苹果", limit: 50, offset: 0).hits
        XCTAssertTrue(hits.contains { $0.docId == "d1" })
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

    // MARK: fixtures

    /// Deterministic 8-dim embedding stub (offline; distinct texts →
    /// distinct vectors, unrelated pairs ≈ orthogonal).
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