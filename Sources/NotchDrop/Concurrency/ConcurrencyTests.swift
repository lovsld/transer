import Foundation

/// concurrencytest — acceptance for step 2d.5 B (concurrency model) AND
/// step 2d.6 A (delete-vs-index races, ghost documents).
///
/// The storm: a background indexer ingests 200 documents continuously while
/// five worker threads each loop 200 times doing search / ask /
/// delete-restore / review ops against the SAME IndexStore connection and
/// the SAME resident vector matrix — PLUS a race thread that deletes
/// documents the moment they are enqueued (cancel-pending path) and
/// documents whose enrich is artificially slowed (30ms stub sleep) so the
/// delete lands MID-PROCESSING (cancel-running path). The 2d.5-B workaround
/// ("wait for the job to settle before deleting") is GONE — deletes now
/// race the indexer for real, and the atomic write phases + job cancellation
/// must keep the index free of ghost rows.
///
/// Requirements (spec §2d.6-A):
/// 1. no crash, no deadlock, no transaction errors (threads awaited with a
///    timeout — a deadlock fails the test instead of hanging the suite);
/// 2. after the storm: every documents row's file exists and is NOT under
///    trash/; deleted (race) documents have no residue in documents/chunks/
///    vectors/resident matrix; no race-doc files in inbox/ or library/;
///    exactly one trash copy per race doc;
/// 3. restoring a batch of race docs re-indexes them and they become
///    searchable;
/// 4. jobs table consistent (no pending/running/failed; cancels exercised);
/// 5. rebuild reproduces the identical document set;
/// 6. Thread Sanitizer build reports zero data races (run separately:
///    swift build --scratch-path .build-tsan -Xswiftc -sanitize=thread).
///
/// Searchable-token note: FTS prefix queries ("opnum*") are used because
/// NLTokenizer's language detection splits latin+digit runs differently
/// inside CJK sentences than standalone — the known tokenizer quirk,
/// unstable in both directions. A hit carrying a docId can only come from
/// that doc's own chunks, so per-doc membership stays sound.
private final class ConcChat: ModelProvider {
    let capability = "chat"
    private let lock = NSLock()
    private var _calls = 0
    var chatCalls: Int { lock.lock(); defer { lock.unlock() }; return _calls }
    /// Titles with this prefix get a 30ms enrich delay — the race thread's
    /// deletes land mid-enrich so the cancel-running path is exercised.
    /// Set before the threads start; read-only afterwards.
    var slowPrefix = "ConcSlow"
    /// Pre-populated before the threads start; read-only afterwards.
    var categories: [String: String] = [:]
    var confidences: [String: Double] = [:]
    var baseURL: String { "stub" }
    var model: String { "stub-chat" }
    var isConfigured: Bool { true }

    func chat(messages: [[String: Any]], maxTokens: Int,
              completion: @escaping (Result<ChatReply, Error>) -> Void) {
        lock.lock(); _calls += 1; lock.unlock()
        let content = (messages.last?["content"] as? String) ?? ""
        if content.contains("title=\"") {   // enrich call from the Indexer
            let title = content.components(separatedBy: "title=\"").dropFirst().first?
                .components(separatedBy: "\"").first ?? "T"
            if title.hasPrefix(slowPrefix) { usleep(30_000) }   // 2d.6 A slow enrich
            let cat = categories[title] ?? "misc"
            var json = "{\"title\":\"\(title)\",\"summary\":\"s\",\"category\":\"\(cat)\","
            json += "\"tags\":[],\"language\":\"zh\""
            if let c = confidences[title] { json += ",\"confidence\":\(c)" }
            json += "}"
            completion(.success(ChatReply(content: json, calls: 1, tokens: 1)))
            return
        }
        completion(.success(ChatReply(
            content: "{\"answer\":\" ok\",\"citations\":[\"S1\"],\"insufficient\":false}",
            calls: 1, tokens: 10)))
    }
    func embed(texts: [String], completion: @escaping (Result<[[Float]], Error>) -> Void) {
        completion(.failure(GatewayError.notConfigured("embedding")))
    }
    func testConnection(completion: @escaping (Result<String, Error>) -> Void) {
        completion(.success("stub"))
    }
}

/// Deterministic hash vectors (dim 8) — same construction as the other
/// suites' stubs; stateless, safe under concurrency.
private final class ConcEmbed: ModelProvider {
    let capability = "embedding"
    var baseURL: String { "stub" }
    var model: String { "stub-embedding" }
    var isConfigured: Bool { true }
    func chat(messages: [[String: Any]], maxTokens: Int,
              completion: @escaping (Result<ChatReply, Error>) -> Void) {
        completion(.failure(GatewayError.notConfigured("chat")))
    }
    func embed(texts: [String], completion: @escaping (Result<[[Float]], Error>) -> Void) {
        completion(.success(texts.map { text in
            var h: UInt64 = 1469598103934665603
            for b in text.utf8 { h = (h ^ UInt64(b)) &* 1099511628211 }
            var v = (0..<8).map { i in Float((h >> UInt64(i * 5)) & 15) - 7 }
            if v.allSatisfy({ $0 == 0 }) { v[1] = 1 }
            return v
        }))
    }
    func testConnection(completion: @escaping (Result<String, Error>) -> Void) {
        completion(.success("stub"))
    }
}

private final class IdBox {
    private let lock = NSLock()
    private var xs: [String] = []
    func append(_ x: String) { lock.lock(); xs.append(x); lock.unlock() }
    func all() -> [String] { lock.lock(); defer { lock.unlock() }; return xs }
}

func runConcurrencytest() throws -> Int32 {
    var fails = 0
    func check(_ name: String, _ cond: Bool) {
        print("\(cond ? "ok  " : "FAIL") \(name)")
        if !cond { fails += 1 }
    }

    let root = URL(fileURLWithPath: "/tmp/notchdrop-concurrency-lib")
    try? FileManager.default.removeItem(at: root)
    let lib = LibraryStore(root: root)
    try! lib.ensureDirs()
    let idx = try! IndexStore(path: lib.indexDir.appendingPathComponent("index.sqlite").path)
    let embCache = try! EmbeddingCache(path: lib.indexDir.appendingPathComponent("embcache.sqlite").path)

    let chat = ConcChat()
    for i in 0..<200 { chat.categories["ConcDoc\(i)"] = "学习/并发" }
    for i in 0..<60 { chat.categories["ConcOp\(i)"] = "生活/杂项" }
    for i in 0..<60 { chat.categories[i < 40 ? "ConcDel\(i)" : "ConcSlow\(i - 40)"] = "生活/杂项" }
    for i in 0..<20 {
        chat.categories["ConcRev\(i)"] = "待整理"
        chat.confidences["ConcRev\(i)"] = 0.3   // below 0.6 → review queue
    }
    let emb = ConcEmbed()
    let gw = ModelGateway(usageStore: idx)
    gw.setProvider(chat); gw.setProvider(emb)
    let vs = ResidentVectorStore(model: idx.embeddingModel, dim: 8)
    let indexer = IndexerService(store: lib, index: idx, cache: embCache, gateway: gw, vectors: vs)
    let search = SearchService(index: idx, vectors: vs, gateway: gw)
    let ask = AskService(index: idx, search: search, gateway: gw)
    let trash = TrashService(store: lib, index: idx, vectors: vs)
    let review = ReviewService(store: lib, index: idx)

    func addDoc(title: String, body: String, source: String) -> String {
        let url = try! lib.writeNew(id: ULID.make(), title: title, sourceType: "file",
                                    source: source, body: Data(body.utf8))
        return url.deletingPathExtension().lastPathComponent
            .components(separatedBy: "-").first ?? "?"
    }
    func dbPath(_ docId: String) -> String? {
        var path: String?
        _ = try? idx.db.stmt("SELECT path FROM documents WHERE id=?")
            .bind(1, docId).each { path = $0.string(0) }
        return path
    }

    // MARK: pre-corpus (trash playground + review queue)

    var opIds: [String] = []
    var revIds: [String] = []
    for i in 0..<60 { opIds.append(addDoc(title: "ConcOp\(i)", body: "回收 操作 测试 opnum\(i) 文档", source: "/src/op\(i)")) }
    for i in 0..<20 { revIds.append(addDoc(title: "ConcRev\(i)", body: "待整理 复核 测试 revnum\(i) 文档", source: "/src/rev\(i)")) }
    try indexer.sweepInbox()
    let rPre = indexer.run(limit: 200)
    check("0 pre-corpus processed 80", rPre.processed == 80)
    check("0 review queue non-empty", !review.reviewQueue().isEmpty)

    // MARK: the storm

    let N = 200
    let RACE_DEL = 40     // deleted the moment they are enqueued (cancel-pending)
    let RACE_SLOW = 20    // deleted mid-enrich via the 30ms stub sleep (cancel-running)
    let ingestBox = IdBox()
    let raceBox = IdBox()         // successfully deleted race doc ids
    let raceFailBox = IdBox()     // race deletes that unexpectedly failed
    let restoreFailBox = IdBox()  // op-thread restores that failed
    let ingestSem = DispatchSemaphore(value: 0)
    let searchSem = DispatchSemaphore(value: 0)
    let askSem = DispatchSemaphore(value: 0)
    let trashSem = DispatchSemaphore(value: 0)
    let reviewSem = DispatchSemaphore(value: 0)
    let raceSem = DispatchSemaphore(value: 0)

    // Ingest: 200 normal docs, processed continuously in the background.
    DispatchQueue.global(qos: .utility).async {
        for i in 0..<N {
            let id = addDoc(title: "ConcDoc\(i)", body: "并发入库 测试 docnum\(i) 文档", source: "/src/conc\(i)")
            ingestBox.append(id)
            if i % 10 == 9 {
                try? indexer.sweepInbox()
                _ = indexer.run(limit: 30)
            }
        }
        try? indexer.sweepInbox()
        _ = indexer.run(limit: 500)
        ingestSem.signal()
    }

    let searchQueries = ["并发入库", "回收 操作", "待整理 复核", "的 是 了",
                         "docnum7", "水果 清单", "zzz 乱码 查询", "opnum3"]
    DispatchQueue.global().async {
        for it in 0..<N {
            _ = search.search(query: searchQueries[it % searchQueries.count])
            if it % 20 == 0 {
                _ = search.retrieveChunks(query: searchQueries[(it + 3) % searchQueries.count])
            }
        }
        searchSem.signal()
    }

    DispatchQueue.global().async {
        for it in 0..<N {
            let q = it % 2 == 0 ? "回收 操作 文档" : "今天的天气是什么"
            _ = ask.ask(q)
        }
        askSem.signal()
    }

    // Trash playground: delete → restore cycles with NO waiting — deletes
    // race the indexer's write phases for real (2d.6 A). A delete that
    // finds neither an index row nor an inbox file (file already moved back
    // to library by a pending restore) legitimately returns false.
    DispatchQueue.global().async {
        for it in 0..<N {
            let id = opIds[it % opIds.count]
            if trash.delete(docId: id), !trash.restore(docId: id) {
                restoreFailBox.append(id)
            }
        }
        trashSem.signal()
    }

    let revSet = Set(revIds)
    DispatchQueue.global().async {
        for it in 0..<N {
            // Only the thread's OWN doc pool — never confirm a doc the
            // indexer is still processing (pool discipline keeps the test
            // about the locks and the cancel protocol, not unrelated
            // frontmatter write races).
            if let q = review.reviewQueue().first(where: { revSet.contains($0.docId) }) {
                _ = review.confirm(docId: q.docId)
            }
            if it % 25 == 24 {
                _ = review.changeCategory(docId: revIds[it % revIds.count], new: "复核/已整理")
            }
        }
        reviewSem.signal()
    }

    /// The race docs' inbox file path (written by writeNew, not yet moved).
    func raceFilePath(_ docId: String) -> String? {
        guard let entries = try? FileManager.default.contentsOfDirectory(
            at: lib.inbox, includingPropertiesForKeys: nil) else { return nil }
        for url in entries where url.pathExtension == "md" {
            guard let data = try? Data(contentsOf: url),
                  let fm = Frontmatter.parse(data), fm.string("id") == docId else { continue }
            return url.path
        }
        return nil
    }

    // Race thread (2d.6 A): the ghost-document scenarios.
    DispatchQueue.global().async {
        // (1) cancel-pending: delete the moment the job is enqueued.
        for i in 0..<RACE_DEL {
            let id = addDoc(title: "ConcDel\(i)", body: "并发竞赛 racenum\(i) 文档", source: "/src/race\(i)")
            // enqueue directly (no sweep needed), then delete immediately.
            if let p = raceFilePath(id) { try? idx.enqueueJob(docId: id, stage: "process", payload: p) }
            if trash.delete(docId: id) { raceBox.append(id) } else { raceFailBox.append(id) }
        }
        // (2) cancel-running: wait until the job is claimed and enrich is
        //     mid-sleep (30ms stub), then delete.
        for i in 0..<RACE_SLOW {
            let n = RACE_DEL + i
            let id = addDoc(title: "ConcSlow\(i)", body: "并发慢跑 racenum\(n) 文档", source: "/src/race\(n)")
            if let p = raceFilePath(id) { try? idx.enqueueJob(docId: id, stage: "process", payload: p) }
            // Wait for the ingest thread's run() to claim the job (≤500ms;
            // on timeout the delete cancels a pending job — still valid).
            for _ in 0..<500 {
                if idx.jobState(docId: id, stage: "process") == "running" { break }
                usleep(1000)
            }
            usleep(10_000)   // enrich sleeps 30ms — we are inside it
            if trash.delete(docId: id) { raceBox.append(id) } else { raceFailBox.append(id) }
        }
        raceSem.signal()
    }

    // Await every thread with a timeout: a deadlock FAILS here instead of
    // hanging the whole suite.
    for (name, sem) in [("ingest", ingestSem), ("search", searchSem), ("ask", askSem),
                        ("trash", trashSem), ("review", reviewSem), ("race", raceSem)] {
        if sem.wait(timeout: .now() + 300) == .timedOut {
            check("1 no deadlock: \(name) thread finished within 300s", false)
            return testSummary("CONCURRENCYTEST", fails: fails)
        }
    }
    check("1 all six threads finished (no crash/deadlock)", true)
    check("1 op-thread restores never failed", restoreFailBox.all().isEmpty)
    check("1 race deletes all succeeded", raceFailBox.all().isEmpty)

    // MARK: 2. post-storm consistency

    // Drain anything left (restore jobs enqueued near the end).
    for _ in 0..<10 {
        try indexer.sweepInbox()
        let r = indexer.run(limit: 300)
        if r.processed == 0 && r.failed == 0 && r.skipped == 0 { break }
    }

    let ingestedIds = ingestBox.all()
    check("2 ingested 200 docs", ingestedIds.count == N)
    let liveIds = opIds + revIds + ingestedIds
    var searchable = 0
    for (i, id) in liveIds.enumerated() {
        let prefix = i < 60 ? "opnum" : (i < 80 ? "revnum" : "docnum")
        var docIds = Set<String>()
        _ = try? idx.db.stmt("SELECT doc_id FROM chunks_fts WHERE chunks_fts MATCH ?")
            .bind(1, prefix + "*").each { docIds.insert($0.string(0) ?? "") }
        if docIds.contains(id) { searchable += 1 }
    }
    check("2 all 280 live docs searchable", searchable == liveIds.count)

    // Every documents row points at an existing file outside trash/.
    var rowsOk = 0, rowsTotal = 0
    _ = try? idx.db.stmt("SELECT id, path FROM documents").each { row in
        rowsTotal += 1
        let p = row.string(1) ?? ""
        if FileManager.default.fileExists(atPath: p) && !p.contains("/trash/") { rowsOk += 1 }
    }
    check("2 every documents row has a live non-trash file",
          rowsTotal == liveIds.count && rowsOk == rowsTotal)

    // Race docs: zero residue anywhere.
    let raceIds = raceBox.all()
    check("2 60 race docs deleted", raceIds.count == RACE_DEL + RACE_SLOW)
    var raceClean = true
    for id in raceIds {
        if dbPath(id) != nil { raceClean = false; continue }
        var chunks = 1
        _ = try? idx.db.stmt("SELECT COUNT(*) FROM chunks WHERE doc_id=?")
            .bind(1, id).each { chunks = $0.int(0) }
        if chunks != 0 { raceClean = false }
        // No file for this doc in inbox/ or library/ (stem starts with the id).
        for dir in [lib.inbox, lib.library] {
            guard let en = FileManager.default.enumerator(at: dir, includingPropertiesForKeys: nil) else { continue }
            for case let f as URL in en where f.pathExtension == "md" {
                if f.deletingPathExtension().lastPathComponent.hasPrefix("\(id)-") { raceClean = false }
            }
        }
    }
    check("2 race docs: no index/chunks residue, no inbox/library files", raceClean)

    // Exactly one trash copy per race doc (and nothing else in trash).
    let trashItems = trash.trashList()
    let raceInTrash = trashItems.filter { raceIds.contains($0.docId) }
    check("2 exactly one trash copy per race doc",
          raceInTrash.count == raceIds.count
          && Set(raceInTrash.map(\.docId)).count == raceIds.count
          && trashItems.count == raceIds.count)

    // Resident matrix: every row corresponds to a live chunk (no residue).
    let chunkTotal: Int = {
        var n = -1
        _ = try? idx.db.stmt("SELECT COUNT(*) FROM chunks").each { n = $0.int(0) }
        return n
    }()
    let vstats = vs.stats()
    check("2 resident matrix has no residue (loaded == live chunks)",
          vstats.loaded == chunkTotal && chunkTotal == liveIds.count)

    // Jobs: cancels exercised; nothing pending/running/failed.
    var jobStates: [String: Int] = [:]
    _ = try? idx.db.stmt("SELECT state, COUNT(*) FROM jobs GROUP BY state")
        .each { jobStates[$0.string(0) ?? "?"] = $0.int(1) }
    check("2 cancel path exercised", (jobStates["canceled"] ?? 0) > 0)
    check("2 no pending jobs", jobStates["pending"] == nil)
    check("2 no running jobs", jobStates["running"] == nil)
    check("2 no failed jobs", jobStates["failed"] == nil)

    // MARK: 3. restore a batch of race docs → re-indexed + searchable

    let restoreBatch = Array(raceIds.prefix(10))
    var restored = 0
    for id in restoreBatch { if trash.restore(docId: id) { restored += 1 } }
    check("3 restore batch ok", restored == restoreBatch.count)
    for _ in 0..<10 {
        try indexer.sweepInbox()
        let r = indexer.run(limit: 300)
        if r.processed == 0 && r.failed == 0 && r.skipped == 0 { break }
    }
    var raceDocIds = Set<String>()
    _ = try? idx.db.stmt("SELECT doc_id FROM chunks_fts WHERE chunks_fts MATCH ?")
        .bind(1, "racenum*").each { raceDocIds.insert($0.string(0) ?? "") }
    check("3 restored race docs searchable",
          restoreBatch.allSatisfy { raceDocIds.contains($0) })

    // MARK: 5. rebuild reproduces the same document set

    let snapshot = Set(idx.allDocumentIds())
    check("5 snapshot is 290 docs", snapshot.count == liveIds.count + restoreBatch.count)
    try! idx.clearForRebuild()
    for dir in [lib.library, lib.inbox] {
        guard let en = FileManager.default.enumerator(at: dir, includingPropertiesForKeys: nil) else { continue }
        for case let f as URL in en where f.pathExtension == "md" {
            guard let data = try? Data(contentsOf: f), let fm = Frontmatter.parse(data),
                  let id = fm.string("id") else { continue }
            try idx.enqueueJob(docId: id, stage: "process", payload: f.path)
        }
    }
    let rRe = indexer.run(limit: 500)
    check("5 rebuild processed all", rRe.processed == snapshot.count)
    check("5 rebuild doc set identical", Set(idx.allDocumentIds()) == snapshot)

    return testSummary("CONCURRENCYTEST", fails: fails)
}