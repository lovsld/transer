import Foundation

/// searchtest — spec §5.1 acceptance for SearchService (step 2a):
/// 1. zh two-char / ja / en lexical hits
/// 2. vector-only recall under hybrid, absent under FTS-only
/// 3. embed unconfigured / embed failure → mode fts + correct degraded
/// 4. filter correctness incl. strict-filter no-miss
/// 5. trash/archive hidden by default, shown when opted in
/// 6. snippet from raw text (contains match, no pretokenization spaces)
/// 7. bench: 10k docs, hybrid, no network — p50/p95 < 300ms
/// Plus: query-vector LRU + usage accounting (spec §3.1).
func runSearchtest() -> Int32 {
    var fails = 0
    func check(_ name: String, _ cond: Bool) {
        print("\(cond ? "ok  " : "FAIL") \(name)")
        if !cond { fails += 1 }
    }

    // MARK: stubs

    final class StubChat: ModelProvider {
        let capability = "chat"
        var chatCalls = 0
        var categories: [String: String] = [:]   // title → category
        var tagsByTitle: [String: [String]] = [:]
        var baseURL: String { "stub" }
        var model: String { "stub-chat" }
        var isConfigured: Bool { true }
        func chat(messages: [[String: Any]], maxTokens: Int,
                  completion: @escaping (Result<ChatReply, Error>) -> Void) {
            chatCalls += 1
            let content = (messages.last?["content"] as? String) ?? ""
            let title = content.components(separatedBy: "title=\"").dropFirst().first?
                .components(separatedBy: "\"").first ?? "T"
            let cat = categories[title] ?? "misc"
            let tags = tagsByTitle[title] ?? []
            let tagJSON = tags.map { "\"\($0)\"" }.joined(separator: ",")
            let json = "{\"title\":\"\(title)\",\"summary\":\"s\",\"category\":\"\(cat)\",\"tags\":[\(tagJSON)],\"language\":\"zh\"}"
            completion(.success(ChatReply(content: json, calls: 1, tokens: 1)))
        }
        func embed(texts: [String], completion: @escaping (Result<[[Float]], Error>) -> Void) {
            completion(.failure(GatewayError.notConfigured("embedding")))
        }
        func testConnection(completion: @escaping (Result<String, Error>) -> Void) {
            completion(.success("stub"))
        }
    }

    final class StubEmbed: ModelProvider {
        let capability = "embedding"
        var embedCalls = 0
        var failEmbed = false
        /// Exact-text → vector overrides (crafted similarity for tests 2/4).
        var exact: [String: [Float]] = [:]
        var baseURL: String { "stub" }
        var model: String { "stub-embedding" }
        var isConfigured: Bool { true }
        func chat(messages: [[String: Any]], maxTokens: Int,
                  completion: @escaping (Result<ChatReply, Error>) -> Void) {
            completion(.failure(GatewayError.notConfigured("chat")))
        }
        func embed(texts: [String], completion: @escaping (Result<[[Float]], Error>) -> Void) {
            embedCalls += 1
            if failEmbed {
                completion(.failure(GatewayError.http(500, "stub embed down")))
                return
            }
            completion(.success(texts.map { Self.vector(for: $0, exact: exact) }))
        }
        func testConnection(completion: @escaping (Result<String, Error>) -> Void) {
            completion(.success("stub"))
        }

        /// Crafted geometry (all L2 directions in 8-d):
        ///  - exact overrides (query "banana"/"内容", VecDoc, StressDoc)
        ///  - "重复 内容…" prefix → [1, 0.05, 0…]  cos≈0.9988 vs e0
        ///  - otherwise deterministic hash vector, never parallel to e0
        static func vector(for text: String, exact: [String: [Float]]) -> [Float] {
            if let v = exact[text] { return v }
            if text.hasPrefix("重复 内容") { return [1, 0.05, 0, 0, 0, 0, 0, 0] }
            var h: UInt64 = 1469598103934665603
            for b in text.utf8 { h = (h ^ UInt64(b)) &* 1099511628211 }
            var v = (0..<8).map { i in Float((h >> UInt64(i * 5)) & 15) - 7 }
            if v.allSatisfy({ $0 == 0 }) { v[1] = 1 }   // never zero
            return v
        }
    }

    // MARK: corpus through the real pipeline

    let root = URL(fileURLWithPath: "/tmp/notchdrop-searchtest-lib")
    try? FileManager.default.removeItem(at: root)
    let lib = LibraryStore(root: root)
    try! lib.ensureDirs()
    let idx = try! IndexStore(path: lib.indexDir.appendingPathComponent("index.sqlite").path)
    let embCache = try! EmbeddingCache(path: lib.indexDir.appendingPathComponent("embcache.sqlite").path)

    let chat = StubChat()
    chat.categories = ["ZhDoc": "学习/语法", "JaDoc": "学习/日语", "StressDoc": "学习/水果"]
    chat.tagsByTitle = ["ZhDoc": ["语法要点"], "JaDoc": ["日语"], "EnDoc": ["english"]]
    let emb = StubEmbed()
    let e0: [Float] = [1, 0, 0, 0, 0, 0, 0, 0]
    emb.exact = ["banana": e0, "内容": e0,
                 "苹果 香蕉 水果 清单": e0,          // VecDoc chunk == query → cos 1.0
                 "苹果 雪梨 水果": [1, 0.15, 0, 0, 0, 0, 0, 0]]  // cos≈0.989 → rank > 50
    let gw = ModelGateway(usageStore: idx)
    gw.setProvider(chat); gw.setProvider(emb)
    let vs = ResidentVectorStore(model: idx.embeddingModel, dim: 8)
    let indexer = IndexerService(store: lib, index: idx, cache: embCache, gateway: gw, vectors: vs)

    let zhBody = String(repeating: "备", count: 300) + " 语法 " + String(repeating: "注", count: 300)
    var ids: [String: String] = [:]   // name → docId
    func addDoc(_ name: String, title: String, body: String, sourceType: String = "file") {
        let url = try! lib.writeNew(id: ULID.make(), title: title, sourceType: sourceType,
                                    source: "/src/\(name)", body: Data(body.utf8))
        ids[name] = url.deletingPathExtension().lastPathComponent
            .components(separatedBy: "-").first ?? "?"
    }
    addDoc("zh", title: "ZhDoc", body: zhBody)
    addDoc("ja", title: "JaDoc", body: "日语 文法 学习 资料")
    addDoc("en", title: "EnDoc", body: "english grammar rules and syntax overview 资料")
    addDoc("vec", title: "VecDoc", body: "苹果 香蕉 水果 清单")
    addDoc("stress", title: "StressDoc", body: "苹果 雪梨 水果")
    var miscIds: Set<String> = []
    for i in 0..<60 {
        addDoc("misc\(i)", title: "Misc\(i)", body: "重复 内容 相同 文本 \(i)")
        miscIds.insert(ids["misc\(i)"] ?? "?")
    }
    addDoc("trash", title: "TrashDoc", body: "语法 回收站 测试")
    addDoc("arch", title: "ArchDoc", body: "语法 归档 测试")
    addDoc("url", title: "UrlDoc", body: "语法 网页 收集", sourceType: "url")
    addDoc("gen", title: "GenDoc", body: "语法 生成 文档")

    indexer.sweepInbox()
    let r0 = indexer.run(limit: 500)
    check("pipeline processed all", r0.processed == ids.count)

    // Post-pipeline state tweaks (zones / kind / time / status).
    func docPath(_ name: String) -> String {
        var p = ""
        _ = try? idx.db.stmt("SELECT path FROM documents WHERE id=?")
            .bind(1, ids[name] ?? "?").each { p = $0.string(0) ?? "" }
        return p
    }
    func moveToZone(_ name: String, _ zone: URL) {
        let src = URL(fileURLWithPath: docPath(name))
        let dst = zone.appendingPathComponent(src.lastPathComponent)
        try? FileManager.default.moveItem(at: src, to: dst)
        _ = try? idx.db.stmt("UPDATE documents SET path=? WHERE id=?")
            .bind(1, dst.path).bind(2, ids[name] ?? "?").run()
    }
    moveToZone("trash", lib.trash)
    moveToZone("arch", lib.archiveDir)
    _ = try? idx.db.stmt("UPDATE documents SET kind='generated' WHERE id=?")
        .bind(1, ids["gen"] ?? "?").run()
    let now = Int(Date().timeIntervalSince1970)
    _ = try? idx.db.stmt("UPDATE documents SET created=?, status='failed' WHERE id=?")
        .bind(1, now - 10 * 86400).bind(2, ids["en"] ?? "?").run()

    let search = SearchService(index: idx, vectors: vs, gateway: gw)
    func hitIds(_ r: SearchResult) -> Set<String> { Set(r.hits.map(\.docId)) }

    // MARK: 1. lexical hits (zh two-char / ja / en)

    let rZh = search.search(query: "语法")
    check("1 zh 语法 hits ZhDoc", hitIds(rZh).contains(ids["zh"] ?? "?"))
    let rJa = search.search(query: "文法")
    check("1 ja 文法 hits JaDoc", hitIds(rJa).contains(ids["ja"] ?? "?"))
    let rEn = search.search(query: "grammar")
    check("1 en grammar hits EnDoc", hitIds(rEn).contains(ids["en"] ?? "?"))

    // MARK: 2. vector-only recall: hybrid yes, FTS-only no

    let rBanana = search.search(query: "banana")
    check("2 hybrid mode", rBanana.mode == "hybrid")
    check("2 vector-close doc recalled", hitIds(rBanana).contains(ids["vec"] ?? "?"))
    check("2 recalled via vector only",
          rBanana.hits.first { $0.docId == ids["vec"] }?.matchedBy == "vector")
    let gwFts = ModelGateway(usageStore: idx)
    gwFts.setProvider(chat)
    let searchFts = SearchService(index: idx, vectors: vs, gateway: gwFts)
    let rBananaFts = searchFts.search(query: "banana")
    check("2 fts-only mode", rBananaFts.mode == "fts")
    check("2 fts-only does NOT recall it", !hitIds(rBananaFts).contains(ids["vec"] ?? "?"))

    // MARK: 3. embed failure → degraded; unconfigured → not degraded

    // Fresh query: "语法" was already searched in test 1, so its vector sits
    // in the LRU and would never reach the (failed) embed call.
    emb.failEmbed = true
    let rFail = search.search(query: "语法 降级 演练")
    emb.failEmbed = false
    check("3 embed failure: mode fts", rFail.mode == "fts")
    check("3 embed failure: degraded true", rFail.degraded)
    check("3 embed failure: results still usable", hitIds(rFail).contains(ids["zh"] ?? "?"))
    check("3 unconfigured: degraded false", !rBananaFts.degraded)

    // MARK: 4. filters (incl. strict-filter no-miss)

    var f = SearchFilters()
    f.categoryPrefix = "学习"
    let rCat = search.search(query: "语法", filters: f)
    check("4 categoryPrefix keeps 学习 docs", hitIds(rCat).contains(ids["zh"] ?? "?"))
    check("4 categoryPrefix drops others",
          rCat.hits.allSatisfy { ($0.category ?? "").hasPrefix("学习") })

    // No-miss: 60 misc docs own the vector top-50 (cos≈0.9988); StressDoc
    // (学习/水果, cos≈0.989, no lexical overlap) would be cut by plain
    // top-K — the masked-scan fallback must still surface it.
    f = SearchFilters()
    f.categoryPrefix = "学习"
    let rStress = search.search(query: "内容", filters: f)
    check("4 strict filter: no-miss via masked scan",
          hitIds(rStress).contains(ids["stress"] ?? "?"))
    check("4 strict filter: misc docs excluded",
          rStress.hits.allSatisfy { !miscIds.contains($0.docId) })

    f = SearchFilters(); f.tagsAny = ["english"]
    let rTag = search.search(query: "资料", filters: f)
    check("4 tagsAny keeps EnDoc", hitIds(rTag).contains(ids["en"] ?? "?"))
    check("4 tagsAny drops JaDoc", !hitIds(rTag).contains(ids["ja"] ?? "?"))

    f = SearchFilters(); f.sourceTypes = ["url"]
    let rSrc = search.search(query: "语法", filters: f)
    check("4 sourceTypes keeps UrlDoc", hitIds(rSrc).contains(ids["url"] ?? "?"))
    check("4 sourceTypes drops ZhDoc", !hitIds(rSrc).contains(ids["zh"] ?? "?"))

    f = SearchFilters(); f.kind = "generated"
    let rKind = search.search(query: "语法", filters: f)
    check("4 kind keeps GenDoc", hitIds(rKind).contains(ids["gen"] ?? "?"))
    check("4 kind drops ZhDoc", !hitIds(rKind).contains(ids["zh"] ?? "?"))

    f = SearchFilters(); f.createdAfter = Date(timeIntervalSinceNow: -5 * 86400)
    let rTime = search.search(query: "资料", filters: f)
    check("4 createdAfter drops old EnDoc", !hitIds(rTime).contains(ids["en"] ?? "?"))
    check("4 createdAfter keeps JaDoc", hitIds(rTime).contains(ids["ja"] ?? "?"))

    f = SearchFilters(); f.status = "indexed"
    let rStatus = search.search(query: "资料", filters: f)
    check("4 status drops failed EnDoc", !hitIds(rStatus).contains(ids["en"] ?? "?"))

    f = SearchFilters(); f.categoryPrefix = "学习"; f.tagsAny = ["english"]
    let rBoth = search.search(query: "语法", filters: f)
    check("4 combined strict filters: no false positives", rBoth.hits.isEmpty)

    // MARK: 5. trash / archive hidden by default

    check("5 trash hidden", !hitIds(search.search(query: "回收站")).contains(ids["trash"] ?? "?"))
    f = SearchFilters(); f.includeTrash = true
    check("5 trash shown when included",
          hitIds(search.search(query: "回收站", filters: f)).contains(ids["trash"] ?? "?"))
    check("5 archive hidden", !hitIds(search.search(query: "归档")).contains(ids["arch"] ?? "?"))
    f = SearchFilters(); f.includeArchive = true
    check("5 archive shown when included",
          hitIds(search.search(query: "归档", filters: f)).contains(ids["arch"] ?? "?"))

    // MARK: 6. snippet from raw text

    if let h = rZh.hits.first(where: { $0.docId == ids["zh"] }) {
        check("6 snippet contains match word", h.snippet.contains("语法"))
        check("6 snippet is raw substring (no pretokenization spaces)", zhBody.contains(h.snippet))
        check("6 snippet ≤ 200 chars", h.snippet.count <= 200)
    } else {
        check("6 ZhDoc hit exists for snippet", false)
    }

    // MARK: query-vector LRU + usage accounting

    let u0 = idx.usageToday(capability: "embedding").calls
    _ = search.search(query: "LRU 第一 次 查询")
    let u1 = idx.usageToday(capability: "embedding").calls
    _ = search.search(query: "LRU 第一 次 查询")
    let u2 = idx.usageToday(capability: "embedding").calls
    _ = search.search(query: "LRU 第二 次 查询")
    let u3 = idx.usageToday(capability: "embedding").calls
    check("usage: miss charges 1", u1 == u0 + 1)
    check("usage: LRU hit charges 0", u2 == u1)
    check("usage: new query charges 1", u3 == u2 + 1)

    // 2d.5 A: a pure-stopword query carries no lexical evidence at all
    // (content-word gate) — the ask refusal gate can then fire on vectors.
    let rcStop = search.retrieveChunks(query: "的 是 了")
    check("stopwords: no FTS evidence", rcStop.ftsHitCount == 0 && rcStop.bestFTSBM25 == nil)
    check("stopwords: two-char content words kept",
          Tokenizer.contentTokens("语法 文档 的 了") == ["语法", "文档"])

    // MARK: 7. bench — 10k docs, hybrid, no network

    let bRoot = URL(fileURLWithPath: "/tmp/notchdrop-searchtest-bench")
    try? FileManager.default.removeItem(at: bRoot)
    let bLib = LibraryStore(root: bRoot)
    try! bLib.ensureDirs()
    let bIdx = try! IndexStore(path: bLib.indexDir.appendingPathComponent("index.sqlite").path)
    let bEmbed = StubEmbed()
    let bGw = ModelGateway(usageStore: bIdx)
    bGw.setProvider(StubChat()); bGw.setProvider(bEmbed)
    let bVs = ResidentVectorStore(model: "stub-embedding", dim: 8)

    let N = 10_000
    var benchVecs: [(id: Int, vec: [Float])] = []
    let tIns = DispatchTime.now()
    try! bIdx.db.transaction { db in
        for i in 0..<N {
            let body = "文档 \(i) 内容 要点 行 \(i)"
            let vec = StubEmbed.vector(for: body, exact: [:])
            try db.stmt("""
                INSERT INTO documents(id,path,title,source_type,source,created,content_hash,
                    language,category,status,generated,kind,enriched_by,embedding_model,indexed_at)
                VALUES(?,?,?,?,?,?,?,?,?,?,?,?,?,?,?)
                """)
                .bind(1, "b\(i)").bind(2, "\(bLib.library.path)/2026/12/b\(i).md")
                .bind(3, "B\(i)").bind(4, "file").bind(5, "bench")
                .bind(6, now).bind(7, "h\(i)").bind(8, "zh").bind(9, "misc")
                .bind(10, "indexed").bind(11, 0).bind(12, "original")
                .bind(13, "stub-chat").bind(14, "stub-embedding").bind(15, now).run()
            try db.stmt("INSERT INTO chunks(doc_id,ordinal,text,dim) VALUES(?,?,?,?)")
                .bind(1, "b\(i)").bind(2, 0).bind(3, body).bind(4, 8).run()
            let cid = db.lastInsertRowId
            try db.stmt("INSERT INTO chunks_fts(tokens,doc_id,chunk_id) VALUES(?,?,?)")
                .bind(1, Tokenizer.ftsValue(body)).bind(2, "b\(i)").bind(3, cid).run()
            try db.stmt("INSERT INTO vectors(chunk_id,model,vec) VALUES(?,?,?)")
                .bind(1, cid).bind(2, "stub-embedding")
                .bind(3, EmbeddingCache.encode(vec)).run()
            benchVecs.append((cid, vec))
        }
    }
    let insMs = Double(DispatchTime.now().uptimeNanoseconds - tIns.uptimeNanoseconds) / 1e6
    bIdx.embeddingModel = "stub-embedding"
    bVs.loadAll(vectors: benchVecs)
    print("bench: inserted \(N) docs in \(Int(insMs))ms")

    let bSearch = SearchService(index: bIdx, vectors: bVs, gateway: bGw)
    var times: [Double] = []
    var lastTotal = -1
    for _ in 0..<30 {
        let t0 = DispatchTime.now()
        let rb = bSearch.search(query: "要点", limit: 20)
        let ms = Double(DispatchTime.now().uptimeNanoseconds - t0.uptimeNanoseconds) / 1e6
        times.append(ms)
        lastTotal = rb.total
    }
    check("bench: hybrid mode", bSearch.search(query: "要点", limit: 20).mode == "hybrid")
    check("bench: results found", lastTotal > 0)
    times.sort()
    let p50 = times[times.count / 2]
    let p95 = times[Int(Double(times.count) * 0.95) - 1]
    print(String(format: "bench: p50=%.1fms p95=%.1fms (limit 300ms)", p50, p95))
    check("bench: p50 < 300ms", p50 < 300)
    check("bench: p95 < 300ms", p95 < 300)

    return testSummary("SEARCHTEST", fails: fails)
}

/// Suite summary, kept at file scope: inside a big test func the frontend's
/// constant propagation wrongly proves the captured `fails` counter is still
/// 0 at the tail ("condition always evaluates to true" on the OK branch).
/// A plain parameter here is opaque to that analysis.
func testSummary(_ name: String, fails: Int) -> Int32 {
    print(fails == 0 ? "\(name) OK" : "\(name) FAILS=\(fails)")
    return fails == 0 ? 0 : 14
}
