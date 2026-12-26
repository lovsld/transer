import Foundation

/// concurrencytest — acceptance for step 2d.5 B (concurrency model):
/// a background indexer ingests 200 documents continuously while four
/// threads each loop 200 times doing search / ask / delete-restore /
/// review operations against the SAME IndexStore connection and the SAME
/// resident vector matrix. Requirements (spec §2d.5-B):
/// 1. no crash, no deadlock, no "cannot start a transaction within a
///    transaction"-class errors (each thread is awaited with a timeout —
///    a deadlock fails the test instead of hanging the suite);
/// 2. after the storm: every committed document is searchable, the jobs
///    table is consistent (no pending/running/failed), and a full
///    rebuild reproduces the same document set;
/// 3. Thread Sanitizer build must report zero data races (run separately:
///    swift build --scratch-path .build-tsan -Xswiftc -sanitize=thread).
///
/// Trash-thread discipline: a delete is only attempted once the document's
/// process job has settled ('done'), so the trash op never interleaves with
/// the indexer's frontmatter write for the same file (that TOCTOU is a
/// service-layer file-race, orthogonal to the DB/vector locks under test).
private final class ConcChat: ModelProvider {
    let capability = "chat"
    private let lock = NSLock()
    private var _calls = 0
    var chatCalls: Int { lock.lock(); defer { lock.unlock() }; return _calls }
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

func runConcurrencytest() -> Int32 {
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
    indexer.sweepInbox()
    let rPre = indexer.run(limit: 200)
    check("0 pre-corpus processed 80", rPre.processed == 80)
    check("0 review queue non-empty", !review.reviewQueue().isEmpty)

    // MARK: the storm — ingest in background, 4 worker threads

    let N = 200
    let ingestBox = IdBox()
    let ingestSem = DispatchSemaphore(value: 0)
    let searchSem = DispatchSemaphore(value: 0)
    let askSem = DispatchSemaphore(value: 0)
    let trashSem = DispatchSemaphore(value: 0)
    let reviewSem = DispatchSemaphore(value: 0)
    let trashRestoreFails = IdBox()

    DispatchQueue.global(qos: .utility).async {
        for i in 0..<N {
            let id = addDoc(title: "ConcDoc\(i)", body: "并发入库 测试 docnum\(i) 文档", source: "/src/conc\(i)")
            ingestBox.append(id)
            if i % 10 == 9 {
                indexer.sweepInbox()
                _ = indexer.run(limit: 30)
            }
        }
        indexer.sweepInbox()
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

    DispatchQueue.global().async {
        for it in 0..<N {
            let id = opIds[it % opIds.count]
            // Wait until any in-flight process job for this doc has settled,
            // so the delete never interleaves with the indexer's frontmatter
            // write for the same file (see header comment).
            for _ in 0..<500 {
                let st = idx.jobState(docId: id, stage: "process")
                if st == nil || st == "done" { break }
                usleep(2000)
            }
            if trash.delete(docId: id), !trash.restore(docId: id) {
                trashRestoreFails.append(id)
            }
        }
        trashSem.signal()
    }

    let revSet = Set(revIds)
    DispatchQueue.global().async {
        for it in 0..<N {
            // Only the thread's OWN doc pool — never confirm a doc the
            // indexer is still processing (that would race frontmatter
            // writes on the same file; pool discipline keeps the test about
            // the locks, not about service-layer file TOCTOU).
            if let q = review.reviewQueue().first(where: { revSet.contains($0.docId) }) {
                _ = review.confirm(docId: q.docId)
            }
            if it % 25 == 24 {
                _ = review.changeCategory(docId: revIds[it % revIds.count], new: "复核/已整理")
            }
        }
        reviewSem.signal()
    }

    // Await every thread with a timeout: a deadlock FAILS here instead of
    // hanging the whole suite.
    for (name, sem) in [("ingest", ingestSem), ("search", searchSem), ("ask", askSem),
                        ("trash", trashSem), ("review", reviewSem)] {
        if sem.wait(timeout: .now() + 300) == .timedOut {
            check("1 no deadlock: \(name) thread finished within 300s", false)
            return testSummary("CONCURRENCYTEST", fails: fails)
        }
    }
    check("1 all five threads finished (no crash/deadlock)", true)
    check("1 trash restore never failed", trashRestoreFails.all().isEmpty)

    // MARK: 2. post-storm consistency

    // Drain anything left (restore jobs enqueued near the end).
    for _ in 0..<10 {
        indexer.sweepInbox()
        let r = indexer.run(limit: 300)
        if r.processed == 0 && r.failed == 0 && r.skipped == 0 { break }
    }

    let ingestedIds = ingestBox.all()
    check("2 ingested 200 docs", ingestedIds.count == N)
    let allIds = opIds + revIds + ingestedIds
    var searchable = 0
    for (i, id) in allIds.enumerated() {
        // FTS5 PREFIX query, not an exact token: NLTokenizer's language
        // detection is context-dependent and splits a latin+digit run
        // differently inside a CJK sentence ("revnum 0") than standalone
        // ("revnum0") — the known tokenizer quirk, unstable in BOTH
        // directions ("opnum0" may also be stored whole). "opnum*" matches
        // either form. A doc_id in the result can only come from that
        // doc's own chunks, so per-doc membership stays sound.
        let token = i < 60 ? "opnum" : (i < 80 ? "revnum" : "docnum")
        var docIds = Set<String>()
        _ = try? idx.db.stmt("SELECT doc_id FROM chunks_fts WHERE chunks_fts MATCH ?")
            .bind(1, token + "*").each { docIds.insert($0.string(0) ?? "") }
        if docIds.contains(id) { searchable += 1 }
    }
    check("2 all 280 docs searchable", searchable == allIds.count)

    var jobStates: [String: Int] = [:]
    _ = try? idx.db.stmt("SELECT state, COUNT(*) FROM jobs GROUP BY state")
        .each { jobStates[$0.string(0) ?? "?"] = $0.int(1) }
    check("2 no pending jobs", jobStates["pending"] == nil)
    check("2 no running jobs", jobStates["running"] == nil)
    check("2 no failed jobs", jobStates["failed"] == nil)

    // Rebuild reproduces the same document set.
    let snapshot = Set(idx.allDocumentIds())
    check("2 snapshot is 280 docs", snapshot.count == 280)
    try! idx.clearForRebuild()
    for dir in [lib.library, lib.inbox] {
        guard let en = FileManager.default.enumerator(at: dir, includingPropertiesForKeys: nil) else { continue }
        for case let f as URL in en where f.pathExtension == "md" {
            guard let data = try? Data(contentsOf: f), let fm = Frontmatter.parse(data),
                  let id = fm.string("id") else { continue }
            idx.enqueueJob(docId: id, stage: "process", payload: f.path)
        }
    }
    let rRe = indexer.run(limit: 500)
    check("2 rebuild processed 280", rRe.processed == 280)
    check("2 rebuild doc set identical", Set(idx.allDocumentIds()) == snapshot)

    return testSummary("CONCURRENCYTEST", fails: fails)
}