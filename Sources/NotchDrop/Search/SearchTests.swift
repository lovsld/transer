import Foundation

/// searchtest — spec §5.1 acceptance for SearchService (step 2a):
/// 1. zh two-char / ja / en lexical hits
/// 2. vector-only recall under hybrid, absent under FTS-only
/// 3. embed unconfigured / embed failure → mode fts + correct degraded
/// 4. filter correctness incl. strict-filter no-miss
/// 5. trash/archive hidden by default, shown when opted in
/// 6. snippet from raw text (contains match, no pretokenization spaces)
/// 7. bench (step 2d.5 C): 10k docs × 10 chunks = 100k chunks, 768-dim,
///    no network — plain hybrid + strict-filter(<1%) masked-scan p50/p95
///    < 300ms, resident memory, gibberish truncation ≈ 0
/// 4b. relevance truncation: vector-only docs below search_min_cosine are
///    cut; FTS-hit docs never are
/// Plus: query-vector LRU + usage accounting (spec §3.1).
func runSearchtest() throws -> Int32 {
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

    try indexer.sweepInbox()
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

    // MARK: 4b. relevance truncation (step 2d.5 C)

    // Garbage query: no content-word FTS hits anywhere in the corpus, so
    // only the vector side could recall — the floor must cut everything
    // below search_min_cosine instead of returning the whole library.
    // (8-dim stub geometry gives random pairs a wide cosine spread; the
    // 768-dim bench below measures the representative ~0 case.)
    let rGarbage = search.search(query: "zzzqqq 乱码 不存在")
    print("truncation: garbage query total=\(rGarbage.total) (corpus 69 docs, floor 0.25)")
    check("4b garbage query strictly truncated", rGarbage.total < 69)
    // FTS-hit docs are never truncated by the floor:
    check("4b FTS doc unaffected by floor", hitIds(rZh).contains(ids["zh"] ?? "?"))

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

    // 2d.6 B: dynamic df drop — 内容 sits in 60+ of ~69 docs (> 30%), so a
    // multi-token query drops it and keeps the rare token; pure-stopword
    // queries plan to no FTS query at all.
    let planB = search.ftsPlan("内容 语法")
    check("planner: broad token dropped, rare kept",
          planB.q == "\"语法\"" && planB.mode == .or)
    let planStop = search.ftsPlan("的 是 了")
    check("planner: pure stopwords → no query", planStop.q == "" && planStop.mode == .none)

    return testSummary("SEARCHTEST", fails: fails)
}

/// searchbench — step 2d.5 C performance bench: 10k docs × 10 chunks =
/// 100k chunks, 768-dim resident int16 matrix (~154MB). Runs against the
/// RELEASE build (test_all.sh builds it): the 300ms target is a production
/// target, and a debug build's unoptimized scalar loops measure ~10× slower
/// on the same data (measured: topK alone ≈ 2.0s in debug, the full query
/// ≈ 2.1s). Reports: plain hybrid p50/p95; strict-filter (<1% of docs)
/// masked-scan p50/p95; resident memory; gibberish truncation count.
///
/// Query design (realistic, not adversarial): the rare term 稀土 occurs in
/// exactly 1% of docs (i % 100 == 0) — a normal topic query, FTS matches
/// ~1000 chunks. A match-EVERYTHING query ("要点" in all docs) was measured
/// at p50 ≈ 2.1s even in release-scale terms because FTS5 must bm25-score
/// all 100k matches before LIMIT — that is a property of the query, not of
/// the index; noted here so the number is not mistaken for the normal case.
func runSearchbench() -> Int32 {
    var fails = 0
    func check(_ name: String, _ cond: Bool) {
        print("\(cond ? "ok  " : "FAIL") \(name)")
        if !cond { fails += 1 }
    }

    final class BenchEmbed768: ModelProvider {
        let capability = "embedding"
        var baseURL: String { "stub" }
        var model: String { "stub-embedding-768" }
        var isConfigured: Bool { true }
        func chat(messages: [[String: Any]], maxTokens: Int,
                  completion: @escaping (Result<ChatReply, Error>) -> Void) {
            completion(.failure(GatewayError.notConfigured("chat")))
        }
        func embed(texts: [String], completion: @escaping (Result<[[Float]], Error>) -> Void) {
            completion(.success(texts.map { Self.vector(for: $0, dim: 768) }))
        }
        func testConnection(completion: @escaping (Result<String, Error>) -> Void) {
            completion(.success("stub"))
        }
        /// splitmix64-style per-dimension expansion of an FNV seed — uniform
        /// in [-7,7], so unrelated pairs concentrate near cosine 0 (the
        /// property real 768-dim embeddings have and 8-dim stubs lack).
        static func vector(for text: String, dim: Int) -> [Float] {
            var h: UInt64 = 1469598103934665603
            for b in text.utf8 { h = (h ^ UInt64(b)) &* 1099511628211 }
            var v = [Float](repeating: 0, count: dim)
            for d in 0..<dim {
                h &+= 0x9E3779B97F4A7C15
                var z = h
                z = (z ^ (z >> 30)) &* 0xBF58476D1CE4E5B9
                z = (z ^ (z >> 27)) &* 0x94D049BB133111EB
                z = z ^ (z >> 31)
                v[d] = Float(z & 15) - 7
            }
            if v.allSatisfy({ $0 == 0 }) { v[0] = 1 }
            return v
        }
    }

    let now = Int(Date().timeIntervalSince1970)
    let bRoot = URL(fileURLWithPath: "/tmp/notchdrop-searchtest-bench")
    try? FileManager.default.removeItem(at: bRoot)
    let bLib = LibraryStore(root: bRoot)
    try! bLib.ensureDirs()
    let bIdx = try! IndexStore(path: bLib.indexDir.appendingPathComponent("index.sqlite").path)
    let bEmbed = BenchEmbed768()
    let bGw = ModelGateway(usageStore: bIdx)
    bGw.setProvider(bEmbed)
    let benchDim = 768
    let bVs = ResidentVectorStore(model: "stub-embedding-768", dim: benchDim)

    let N = 10_000
    let chunksPerDoc = 10
    let tIns = DispatchTime.now()
    try! bIdx.db.transaction { db in
        for i in 0..<N {
            // category buckets "c000".."c127": prefix "c000" selects the
            // i%128==0 bucket = 79 docs = 0.79% of the library (<1%).
            let cat = String(format: "c%03d", i % 128)
            try db.stmt("""
                INSERT INTO documents(id,path,title,source_type,source,created,content_hash,
                    language,category,status,generated,kind,enriched_by,embedding_model,indexed_at)
                VALUES(?,?,?,?,?,?,?,?,?,?,?,?,?,?,?)
                """)
                .bind(1, "b\(i)").bind(2, "\(bLib.library.path)/2026/12/b\(i).md")
                .bind(3, "B\(i)").bind(4, "file").bind(5, "bench")
                .bind(6, now).bind(7, "h\(i)").bind(8, "zh").bind(9, cat)
                .bind(10, "indexed").bind(11, 0).bind(12, "original")
                .bind(13, "stub-chat").bind(14, "stub-embedding-768").bind(15, now).run()
            for j in 0..<chunksPerDoc {
                // 稀土 in exactly the i%100==0 docs (1% of the library);
                // 常见词 in the i%5∈{0,1} docs (40% — the broad-query bench);
                // 桶词 in the i%128==0 == "c000" bucket docs (the strict-filter
                // bench query — every one of its 790 matches is inside the
                // allowed set, so the FTS side deterministically finds docs).
                let body = "文档 \(i) 章节 \(j) 行 \(i)-\(j) 内容 \(i)-\(j)"
                    + (i % 100 == 0 ? " 稀土" : "")
                    + (i % 5 < 2 ? " 常见词" : "")
                    + (i % 128 == 0 ? " 桶词" : "")
                let vec = BenchEmbed768.vector(for: body, dim: benchDim)
                try db.stmt("INSERT INTO chunks(doc_id,ordinal,text,dim) VALUES(?,?,?,?)")
                    .bind(1, "b\(i)").bind(2, j).bind(3, body).bind(4, benchDim).run()
                let cid = db.lastInsertRowId
                try db.stmt("INSERT INTO chunks_fts(tokens,doc_id,chunk_id) VALUES(?,?,?)")
                    .bind(1, Tokenizer.ftsValue(body)).bind(2, "b\(i)").bind(3, cid).run()
                try db.stmt("INSERT INTO vectors(chunk_id,model,vec) VALUES(?,?,?)")
                    .bind(1, cid).bind(2, "stub-embedding-768")
                    .bind(3, EmbeddingCache.encode(vec)).run()
                bVs.set(chunkId: cid, vector: vec)
            }
        }
    }
    let insMs = Double(DispatchTime.now().uptimeNanoseconds - tIns.uptimeNanoseconds) / 1e6
    bIdx.embeddingModel = "stub-embedding-768"
    print("bench: inserted \(N) docs × \(chunksPerDoc) chunks = \(N * chunksPerDoc) chunks "
        + "(\(benchDim)-dim) in \(Int(insMs))ms")

    let bSearch = SearchService(index: bIdx, vectors: bVs, gateway: bGw)
    func benchTimed(_ query: String, filters: SearchFilters) -> (p50: Double, p95: Double, total: Int) {
        var times: [Double] = []
        var lastTotal = -1
        for _ in 0..<30 {
            let t0 = DispatchTime.now()
            let rb = bSearch.search(query: query, filters: filters, limit: 20)
            times.append(Double(DispatchTime.now().uptimeNanoseconds - t0.uptimeNanoseconds) / 1e6)
            lastTotal = rb.total
        }
        times.sort()
        return (times[times.count / 2], times[Int(Double(times.count) * 0.95) - 1], lastTotal)
    }

    // 7a. plain hybrid — rare-term query hitting 1% of docs.
    let plain = benchTimed("稀土", filters: SearchFilters())
    check("bench: hybrid mode", bSearch.search(query: "稀土", limit: 20).mode == "hybrid")
    check("bench: results found", plain.total > 0)
    print(String(format: "bench: plain hybrid p50=%.1fms p95=%.1fms (limit 300ms)", plain.p50, plain.p95))
    check("bench: plain p50 < 300ms", plain.p50 < 300)
    check("bench: plain p95 < 300ms", plain.p95 < 300)

    // 7b. strict filter (<1% of docs) — 桶词 occurs only inside the c000
    // bucket (79 docs, 790 chunks): the FTS side finds bucket docs directly
    // (deterministic — no sampling luck against the 200-chunk overfetch),
    // and the vector side's top-K is dominated by EXCLUDED chunks, so the
    // masked scan over the allowed 790 chunks is the path under measurement.
    var fStrict = SearchFilters()
    fStrict.categoryPrefix = "c000"
    let strict = benchTimed("桶词", filters: fStrict)
    check("bench: strict filter returns bucket docs", strict.total >= 1 && strict.total <= 20)
    print(String(format: "bench: strict-filter(<1%%) masked p50=%.1fms p95=%.1fms (limit 300ms)",
                 strict.p50, strict.p95))
    check("bench: strict p50 < 300ms", strict.p50 < 300)
    check("bench: strict p95 < 300ms", strict.p95 < 300)

    // 7c-b. broad query (step 2d.6 B): 常见词 occurs in ~40% of chunks
    // (~40k matches). BEFORE (2d.5-C behavior) the OR was bm25-scored over
    // every match — the probe measures that raw cost. AFTER: the planner's
    // hit-budget probe skips FTS scoring entirely (the vector side carries
    // the query) — the timed full-query numbers are the assertion. (The stub
    // query vector is near-orthogonal to doc vectors, so `total` is expected
    // ~0 here; this bench asserts latency, not recall — with real embeddings
    // topic-similar docs clear the floor.)
    let tBef = DispatchTime.now()
    _ = try? bIdx.db.stmt("""
        SELECT doc_id, bm25(chunks_fts) AS s FROM chunks_fts
        WHERE chunks_fts MATCH ? ORDER BY s LIMIT 20
        """).bind(1, Tokenizer.contentFtsQuery("常见词")).each { _ in () }
    let beforeMs = Double(DispatchTime.now().uptimeNanoseconds - tBef.uptimeNanoseconds) / 1e6
    let broad = benchTimed("常见词", filters: SearchFilters())
    print(String(format: "bench: common-word(40%%) BEFORE raw-bm25=%.1fms  AFTER p50=%.1fms p95=%.1fms total=%d (limit 300ms)",
                 beforeMs, broad.p50, broad.p95, broad.total))
    check("bench: common-word p50 < 300ms", broad.p50 < 300)
    check("bench: common-word p95 < 300ms", broad.p95 < 300)

    // 7c. gibberish at 768 dims: no FTS hits, vector cosines concentrate near
    // 0 → the floor truncates to ~nothing (spec §2d.5-C acceptance #1).
    let tG = DispatchTime.now()
    let rBenchGarbage = bSearch.search(query: "zzzqqq 乱码 不存在", limit: 20)
    let gMs = Double(DispatchTime.now().uptimeNanoseconds - tG.uptimeNanoseconds) / 1e6
    print(String(format: "bench: gibberish query total=%d took %.1fms (100k chunks, 768-dim)",
                 rBenchGarbage.total, gMs))
    check("bench: gibberish truncated to ≤5", rBenchGarbage.total <= 5)

    // 7d. resident memory of the vector matrix.
    let st = bVs.stats()
    let matrixMB = Double(st.loaded * st.dim * 2) / 1_048_576      // int16 rows
    let idMB = Double(st.loaded * 8) / 1_048_576                   // [Int] ids
    print(String(format: "bench: resident matrix %.1fMB (%d rows × %d dim int16) + %.1fMB ids",
                 matrixMB, st.loaded, st.dim, idMB))
    check("bench: resident rows == 100k chunks", st.loaded == N * chunksPerDoc)

    return testSummary("SEARCHBENCH", fails: fails)
}

/// Suite summary, kept at file scope: inside a big test func the frontend's
/// constant propagation wrongly proves the captured `fails` counter is still
/// 0 at the tail ("condition always evaluates to true" on the OK branch).
/// A plain parameter here is opaque to that analysis.
func testSummary(_ name: String, fails: Int) -> Int32 {
    print(fails == 0 ? "\(name) OK" : "\(name) FAILS=\(fails)")
    return fails == 0 ? 0 : 14
}
