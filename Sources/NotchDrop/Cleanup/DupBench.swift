import Foundation

/// Step 2f fix §2 acceptance bench — 10k docs × 768-dim mean vectors, run
/// against the RELEASE build (scripts/test_all.sh):
///   dupbench --dir <path> [--docs 10000] [--dim 768] [--searches 200]
///
/// Measures and prints:
///   1. search p95 idle (baseline),
///   2. full suggestDuplicates build (target < 5s),
///   3. search p95 DURING a full build (the "搜索不受影响" check — searches
///      and the duplicate math share one SQLite connection + CPU),
///   4. incremental rebuild after 10 new docs (target < 200ms).
/// Exit code 0 only when both hard targets hold; the p95 ratio is reported.
enum DupBench {

    /// Keeps the bench offline + deterministic regardless of the machine's
    /// real settings (search stays FTS-only; no embed/chat calls).
    private final class UnconfiguredEmbed: ModelProvider {
        let capability = "embedding"
        var baseURL: String { "" }
        var model: String { "" }
        var isConfigured: Bool { false }
        func chat(messages: [[String: Any]], maxTokens: Int,
                  completion: @escaping (Result<ChatReply, Error>) -> Void) {
            completion(.failure(GatewayError.notConfigured("chat")))
        }
        func embed(texts: [String], completion: @escaping (Result<[[Float]], Error>) -> Void) {
            completion(.failure(GatewayError.notConfigured("embedding")))
        }
        func testConnection(completion: @escaping (Result<String, Error>) -> Void) {
            completion(.failure(GatewayError.notConfigured("embedding")))
        }
    }

    static func run(args: [String]) -> Int32 {
        func next(_ flag: String) -> String? {
            guard let i = args.firstIndex(of: flag), i + 1 < args.count else { return nil }
            return args[i + 1]
        }
        guard let dir = next("--dir") else {
            print("usage: dupbench --dir <path> [--docs <n>] [--dim <d>] [--searches <n>]")
            return 1
        }
        let nDocs = max(10, Int(next("--docs") ?? "") ?? 10_000)
        let dim = max(2, Int(next("--dim") ?? "") ?? 768)
        let nSearches = max(10, Int(next("--searches") ?? "") ?? 200)

        // ---- seed: documents + chunks + FTS + mean rows, SQL-only (the
        // duplicate math and FTS search never touch the files). Every 20th
        // doc is a near-duplicate of its predecessor (cos ≈ 0.9995 ≥ 0.95)
        // so the full build has real pairs to find.
        let root = URL(fileURLWithPath: dir)
        try? FileManager.default.removeItem(at: root)
        let lib = LibraryStore(root: root)
        try! lib.ensureDirs()
        let idx = try! IndexStore(path: lib.indexDir.appendingPathComponent("index.sqlite").path)
        idx.libraryRoot = lib.root
        let benchModel = "bench-embed"
        idx.embeddingModel = benchModel
        let baseEpoch = Int(Date().timeIntervalSince1970) - 100
        let words = ["苹果 香蕉 水果 清单", "日语 文法 学习 语法", "旅行 计划 京都 寺庙",
                     "机器 学习 笔记 梯度", "english grammar rules syntax"]

        var rng = UInt64(0x2545F4914F6CDD1D)
        func randUnit() -> [Float] {
            // splitmix64-family deterministic expansion, uniform in [-7,7],
            // normalized (same geometry family as searchbench's vectors).
            rng = rng &* 6364136223846793005 &+ 1442695040888963407
            var h = rng &+ 0x9E3779B97F4A7C15
            var v = [Float](repeating: 0, count: dim)
            for d in 0..<dim {
                h = h &* 6364136223846793005 &+ 1442695040888963407
                var z = h
                z = (z ^ (z >> 30)) &* 0xBF58476D1CE4E5B9
                z = (z ^ (z >> 27)) &* 0x94D049BB133111EB
                z = z ^ (z >> 31)
                v[d] = Float(z & 15) - 7
            }
            if v.allSatisfy({ $0 == 0 }) { v[0] = 1 }
            let nrm = sqrt(v.reduce(0) { $0 + $1 * $1 })
            return v.map { $0 / nrm }
        }
        var vectors: [[Float]] = []
        vectors.reserveCapacity(nDocs + 10)
        for i in 0..<nDocs {
            var v = randUnit()
            if i % 20 == 19, i > 0 {
                let b = vectors[i - 1]
                for d in 0..<dim { v[d] = b[d] + (v[d] - b[d]) * 0.03 }
            }
            vectors.append(v)
        }

        func insertDoc(_ i: Int, vec: [Float], updatedAt: Int) throws {
            let id = String(format: "bench%06d", i)
            let body = words[i % words.count] + " 编号 \(i)"
            try idx.db.stmt("""
                INSERT INTO documents(id,path,title,source_type,source,created,content_hash,
                    language,category,status,generated,kind,enriched_by,embedding_model,indexed_at)
                VALUES(?,?,?,?,?,?,?,?,?,?,?,?,?,?,?)
                """)
                .bind(1, id).bind(2, "\(root.path)/library/2026/12/\(id)-bench.md")
                .bind(3, "Bench\(i)").bind(4, "file").bind(5, "/bench/\(i)")
                .bind(6, baseEpoch).bind(7, "h\(i)").bind(8, "zh").bind(9, "misc")
                .bind(10, "indexed").bind(11, 0).bind(12, "original")
                .bind(13, "").bind(14, benchModel).bind(15, updatedAt).run()
            try idx.db.stmt("INSERT INTO chunks(doc_id,ordinal,text,dim) VALUES(?,?,?,?)")
                .bind(1, id).bind(2, 0).bind(3, body).bind(4, 0).run()
            let cid = idx.db.lastInsertRowId
            try idx.db.stmt("INSERT INTO chunks_fts(tokens,doc_id,chunk_id) VALUES(?,?,?)")
                .bind(1, Tokenizer.ftsValue(body)).bind(2, id).bind(3, cid).run()
            try idx.db.stmt("""
                INSERT OR REPLACE INTO doc_mean_vectors(doc_id,model,dim,vec,updated_at)
                VALUES(?,?,?,?,?)
                """)
                .bind(1, id).bind(2, benchModel).bind(3, dim)
                .bind(4, EmbeddingCache.encode(vec)).bind(5, updatedAt).run()
        }

        let tSeed = Date()
        try! idx.db.transaction { db in
            for i in 0..<nDocs { try insertDoc(i, vec: vectors[i], updatedAt: baseEpoch) }
        }
        let seedS = Date().timeIntervalSince(tSeed)

        // ---- search harness (FTS-only; UnconfiguredEmbed keeps it offline).
        let gw = ModelGateway(usageStore: idx)
        gw.setProvider(UnconfiguredEmbed())
        let vs = ResidentVectorStore(model: "none", dim: 1)
        let search = SearchService(index: idx, vectors: vs, gateway: gw, libraryRoot: lib.root)
        let queries = ["苹果", "文法", "京都", "梯度", "grammar", "清单 水果"]
        func runSearches(_ count: Int) -> [Double] {
            var samples: [Double] = []
            samples.reserveCapacity(count)
            for k in 0..<count {
                let q = queries[k % queries.count]
                let t0 = DispatchTime.now()
                _ = search.search(query: q, limit: 50, offset: 0)
                samples.append(Double(DispatchTime.now().rawValue - t0.rawValue) / 1_000_000)
            }
            return samples
        }
        func p95(_ ms: [Double]) -> Double {
            guard !ms.isEmpty else { return 0 }
            let s = ms.sorted()
            return s[min(s.count - 1, Int(Double(s.count) * 0.95))]
        }
        func avg(_ ms: [Double]) -> Double {
            ms.isEmpty ? 0 : ms.reduce(0, +) / Double(ms.count)
        }

        let idle = runSearches(nSearches)
        print(String(format: "dupbench: docs=%d dim=%d seed=%.1fs", nDocs, dim, seedS))
        print(String(format: "search p95 idle (%d): %.2fms  avg %.2fms",
                     nSearches, p95(idle), avg(idle)))

        // ---- 1. clean full build (fresh instance → fullBuild path).
        func freshCleanup() -> CleanupService {
            CleanupService(store: lib, index: idx,
                           trash: TrashService(store: lib, index: idx))
        }
        let clean = freshCleanup()
        let tFull = DispatchTime.now()
        let fullPairs = clean.suggestDuplicates(limit: Int.max)
        let fullMs = Double(DispatchTime.now().rawValue - tFull.rawValue) / 1_000_000
        print(String(format: "full build: %.0fms  pairs≥threshold=%d", fullMs, fullPairs.count))

        // ---- 2. search p95 DURING a full build (separate instance, build
        // on a background thread, searches on this thread until it lands).
        let lock = NSLock()
        var buildDone = false
        let concurrent = freshCleanup()
        let bg = DispatchQueue.global(qos: .userInitiated)
        let tConc = DispatchTime.now()
        bg.async {
            _ = concurrent.suggestDuplicates(limit: Int.max)
            lock.lock(); buildDone = true; lock.unlock()
        }
        var during: [Double] = []
        var rounds = 0
        while rounds < 5_000 {          // safety cap if the build hangs
            lock.lock(); let done = buildDone; lock.unlock()
            if done { break }
            during.append(contentsOf: runSearches(10))
            rounds += 1
        }
        let concMs = Double(DispatchTime.now().rawValue - tConc.rawValue) / 1_000_000
        let ratio = p95(idle) > 0 ? p95(during) / p95(idle) : 0
        print(String(format: "search p95 during full build (%.0fms, %d samples): %.2fms  (%.1f× idle)",
                     concMs, during.count, p95(during), ratio))

        // ---- 3. incremental: 10 new docs (one a near-duplicate of bench
        // doc 0) on the SAME instance → watermark/active-count probe + the
        // changed-rows-only sgemm.
        let incEpoch = Int(Date().timeIntervalSince1970)
        try! idx.db.transaction { db in
            for j in 0..<10 {
                var v = randUnit()
                if j == 0 {
                    let b = vectors[0]
                    for d in 0..<dim { v[d] = b[d] + (v[d] - b[d]) * 0.03 }
                }
                try insertDoc(nDocs + j, vec: v, updatedAt: incEpoch + j)
            }
        }
        let tInc = DispatchTime.now()
        let incPairs = clean.suggestDuplicates(limit: Int.max)
        let incMs = Double(DispatchTime.now().rawValue - tInc.rawValue) / 1_000_000
        // Only doc bench010000 (near-duplicate of bench000000) can pass the
        // 0.95 threshold — the other 9 are random 768-dim vectors (cos ≈ 0).
        let newDocPairs = incPairs.count - fullPairs.count
        print(String(format: "incremental (+10 docs): %.1fms  total pairs now=%d (new=%d, expect 1)",
                     incMs, incPairs.count, newDocPairs))

        let fullOK = fullMs < 5_000
        let incOK = incMs < 200 && newDocPairs == 1
        print(String(format: "ACCEPT: full<5s %@   incremental<200ms+correct %@   (search p95 ratio %.1f× — reported, not gated)",
                     fullOK ? "✓" : "✗", incOK ? "✓" : "✗", ratio))
        return (fullOK && incOK) ? 0 : 1
    }
}