import Foundation

/// calibrationtest — acceptance for step 2d.6 C (per-model thresholds +
/// calibrate). Two stub embedding models with deliberately different
/// unrelated-text cosine baselines:
///   - "calib-low":  docs on orthogonal axes, out-of-library queries land on
///     a fifth axis → baseline ≈ 0.0;
///   - "calib-high": every doc carries a common 0.7 component, out-of-library
///     queries are pure common direction → baseline ≈ 0.7.
/// Acceptance (spec §2d.6-C):
/// 1. calibrate on both models yields clearly different recommendations;
/// 2. with each model's own thresholds: the 0.7-baseline model still
///    truncates/refuses out-of-library queries; the 0.0-baseline model shows
///    no degradation (in-library recall intact);
/// 3. switching the embedding model switches the thresholds in effect (same
///    store, same index — a mid-cosine query is kept under low's floor and
///    truncated under high's);
/// 4. an uncalibrated model resolves to calibrated=false + conservative
///    defaults (UI 未标定 hint).
/// Plus: calibration embeds are recorded as usage.
private final class CalibEmbed: ModelProvider {
    let capability = "embedding"
    let modelName: String
    var exact: [String: [Float]] = [:]
    var fallback: [Float]
    init(modelName: String, fallback: [Float]) {
        self.modelName = modelName
        self.fallback = fallback
    }
    var baseURL: String { "stub" }
    var model: String { modelName }
    var isConfigured: Bool { true }
    func chat(messages: [[String: Any]], maxTokens: Int,
              completion: @escaping (Result<ChatReply, Error>) -> Void) {
        completion(.failure(GatewayError.notConfigured("chat")))
    }
    func embed(texts: [String], completion: @escaping (Result<[[Float]], Error>) -> Void) {
        completion(.success(texts.map { exact[$0] ?? fallback }))
    }
    func testConnection(completion: @escaping (Result<String, Error>) -> Void) {
        completion(.success("stub"))
    }
}

private final class CalibChat: ModelProvider {
    let capability = "chat"
    var calls = 0
    var baseURL: String { "stub" }
    var model: String { "stub-chat" }
    var isConfigured: Bool { true }
    func chat(messages: [[String: Any]], maxTokens: Int,
              completion: @escaping (Result<ChatReply, Error>) -> Void) {
        calls += 1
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

func runCalibrationtest() -> Int32 {
    var fails = 0
    func check(_ name: String, _ cond: Bool) {
        print("\(cond ? "ok  " : "FAIL") \(name)")
        if !cond { fails += 1 }
    }

    // Dim-8 axes.
    func axis(_ i: Int) -> [Float] { (0..<8).map { $0 == i ? 1 : 0 } }
    let e0 = axis(0), e1 = axis(1), e2 = axis(2), e3 = axis(3), e4 = axis(4)
    let s = Float(sqrt(0.51))          // sqrt(1 − 0.7²)
    func highDoc(_ extra: Int) -> [Float] {   // 0.7·e0 + s·e(extra) → cos(·, e0) = 0.7
        var v = [Float](repeating: 0, count: 8)
        v[0] = 0.7; v[extra] = s
        return v
    }
    func tilted(_ base: [Float], _ extra: Int) -> [Float] {  // 0.7·base + s·e(extra)
        var v = [Float](repeating: 0, count: 8)
        for i in 0..<8 { v[i] = 0.7 * base[i] }
        v[extra] += s
        return v
    }

    // MARK: corpus (manual insert — the calibrator needs documents, FTS and
    // per-model vector rows; the pipeline is covered by other suites).

    let root = URL(fileURLWithPath: "/tmp/notchdrop-calibrationtest-lib")
    try? FileManager.default.removeItem(at: root)
    let lib = LibraryStore(root: root)
    try! lib.ensureDirs()
    let idx = try! IndexStore(path: lib.indexDir.appendingPathComponent("index.sqlite").path)
    let store = CalibrationStore(url: root.appendingPathComponent("calibration.json"))

    let bodies = ["苹果 香蕉 水果 清单", "语法 学习 笔记 重点",
                  "注入 测试 伪造 文档", "回收 操作 归档"]
    let titles = ["CalibA", "CalibB", "CalibC", "CalibD"]
    var chunkIds: [Int] = []
    let now = Int(Date().timeIntervalSince1970)
    try! idx.db.transaction { db in
        for (i, body) in bodies.enumerated() {
            let id = "calib\(i)"
            try db.stmt("""
                INSERT INTO documents(id,path,title,source_type,source,created,content_hash,
                    language,category,status,generated,kind,enriched_by,embedding_model,indexed_at)
                VALUES(?,?,?,?,?,?,?,?,?,?,?,?,?,?,?)
                """)
                .bind(1, id).bind(2, "\(lib.library.path)/2026/12/\(id).md")
                .bind(3, titles[i]).bind(4, "file").bind(5, "/src/calib\(i)")
                .bind(6, now).bind(7, "h\(i)").bind(8, "zh").bind(9, "misc")
                .bind(10, "indexed").bind(11, 0).bind(12, "original")
                .bind(13, "").bind(14, "").bind(15, now).run()
            try db.stmt("INSERT INTO chunks(doc_id,ordinal,text,dim) VALUES(?,?,?,?)")
                .bind(1, id).bind(2, 0).bind(3, body).bind(4, 8).run()
            chunkIds.append(db.lastInsertRowId)
            try db.stmt("INSERT INTO chunks_fts(tokens,doc_id,chunk_id) VALUES(?,?,?)")
                .bind(1, Tokenizer.ftsValue(body)).bind(2, id).bind(3, db.lastInsertRowId).run()
        }
    }
    // Per-model vector rows (hasVectors must be true for both models).
    let lowVecs = [e1, e2, e3, e4]
    let highVecs = (1...4).map { highDoc($0) }
    for model in ["calib-low", "calib-high"] {
        let vecs = model == "calib-low" ? lowVecs : highVecs
        for (i, cid) in chunkIds.enumerated() {
            _ = try? idx.db.stmt("INSERT INTO vectors(chunk_id,model,vec) VALUES(?,?,?)")
                .bind(1, cid).bind(2, model).bind(3, EmbeddingCache.encode(vecs[i])).run()
        }
    }
    idx.embeddingModel = "calib-low"

    // MARK: stub providers + services per model

    let sampleQ = CalibrationSamples.firstSentence(of: bodies[0])   // docA first sentence
    let T = "量子 纠缠 公式 推导"                                    // no FTS match anywhere
    let embedLow = CalibEmbed(modelName: "calib-low", fallback: e0)
    embedLow.exact = [sampleQ: e1, T: tilted(e1, 0)]                 // cos(T, docA) = 0.7
    let embedHigh = CalibEmbed(modelName: "calib-high", fallback: e0)
    embedHigh.exact = [sampleQ: highDoc(1), T: tilted(highDoc(1), 5)] // cos(T, docA) = 0.7
    let chat = CalibChat()

    func makeServices(_ embed: CalibEmbed, _ vs: ResidentVectorStore)
        -> (ModelGateway, SearchService, AskService) {
        let gw = ModelGateway(usageStore: idx)
        gw.setProvider(embed); gw.setProvider(chat)
        let search = SearchService(index: idx, vectors: vs, gateway: gw, calibrationStore: store)
        let ask = AskService(index: idx, search: search, gateway: gw, calibrationStore: store)
        return (gw, search, ask)
    }
    let vsLow = ResidentVectorStore(model: "calib-low", dim: 8)
    for (i, cid) in chunkIds.enumerated() { vsLow.set(chunkId: cid, vector: lowVecs[i]) }
    let vsHigh = ResidentVectorStore(model: "calib-high", dim: 8)
    for (i, cid) in chunkIds.enumerated() { vsHigh.set(chunkId: cid, vector: highVecs[i]) }
    let (gwLow, searchLow, askLow) = makeServices(embedLow, vsLow)
    let (gwHigh, searchHigh, askHigh) = makeServices(embedHigh, vsHigh)

    // MARK: 1. calibrate both models → clearly different recommendations

    let outSamples = CalibrationSamples.outOfLibrary
    let usage0 = idx.usageToday(capability: "embedding").calls
    let repLow = try! Calibrator.run(gateway: gwLow, index: idx, vectors: vsLow,
                                     store: store, inSamples: [sampleQ], outSamples: outSamples)
    let usage1 = idx.usageToday(capability: "embedding").calls
    check("1 usage recorded for calibration", usage1 - usage0 == 1 + outSamples.count)
    let repHigh = try! Calibrator.run(gateway: gwHigh, index: idx, vectors: vsHigh,
                                      store: store, inSamples: [sampleQ], outSamples: outSamples)
    let usage2 = idx.usageToday(capability: "embedding").calls
    check("1 usage recorded (high)", usage2 - usage1 == 1 + outSamples.count)

    check("1 low baseline ≈ 0.0", (repLow.outCosines.max() ?? 9) < 0.05)
    check("1 high baseline ≈ 0.7", abs((repHigh.outCosines.max() ?? 0) - 0.7) < 0.02)
    check("1 in-library best ≈ 1.0 (both)",
          (repLow.inCosines.max() ?? 0) > 0.98 && (repHigh.inCosines.max() ?? 0) > 0.98)
    check("1 recommendations differ clearly",
          repHigh.recommendedSearchMinCosine > repLow.recommendedSearchMinCosine + 0.15
          && repHigh.recommendedAskVectorThreshold > repLow.recommendedAskVectorThreshold + 0.15)
    print(String(format: "calib: low  search=%.3f askVec=%.3f askBM25=%.3f | high search=%.3f askVec=%.3f askBM25=%.3f",
                 repLow.recommendedSearchMinCosine, repLow.recommendedAskVectorThreshold,
                 repLow.recommendedAskBM25Threshold,
                 repHigh.recommendedSearchMinCosine, repHigh.recommendedAskVectorThreshold,
                 repHigh.recommendedAskBM25Threshold))

    // MARK: 4. uncalibrated model → calibrated=false + defaults

    let thUncal = store.thresholds(for: "no-such-model")
    let defaults = AppSettings()
    check("4 uncalibrated flag", !thUncal.calibrated)
    check("4 uncalibrated defaults",
          thUncal.searchMinCosine == defaults.search_min_cosine
          && thUncal.askVectorThreshold == defaults.ask_vector_threshold
          && thUncal.askBM25Threshold == defaults.ask_bm25_threshold)
    let thLow = store.thresholds(for: "calib-low")
    let thHigh = store.thresholds(for: "calib-high")
    check("4 calibrated flags", thLow.calibrated && thHigh.calibrated)
    check("4 resolved values match records",
          thLow.searchMinCosine == repLow.recommendedSearchMinCosine
          && thHigh.searchMinCosine == repHigh.recommendedSearchMinCosine)

    // MARK: 2. each model's own thresholds behave correctly

    // High (baseline 0.7): out-of-library query is TRUNCATED in search…
    let rHighOut = searchHigh.search(query: "今天的天气怎么样")
    check("2 high: out-of-library truncated", rHighOut.total == 0)
    // …and REFUSED in ask with zero chat calls.
    let callsBefore = chat.calls
    let rHighAsk = askHigh.ask("今天的天气怎么样")
    check("2 high: out-of-library refused", rHighAsk.status == .refused)
    check("2 high: no chat call", chat.calls == callsBefore)
    // Low (baseline 0.0): in-library recall intact (no degradation)…
    let rLowIn = searchLow.search(query: sampleQ)
    check("2 low: in-library recalled", rLowIn.total >= 1)
    let rLowAsk = askLow.ask(sampleQ)
    check("2 low: in-library answered", rLowAsk.status == .ok && chat.calls == callsBefore + 1)
    // …and out-of-library still refused.
    let rLowOut = askLow.ask("附近的餐厅有什么推荐")
    check("2 low: out-of-library refused", rLowOut.status == .refused)

    // MARK: 3. switching the embedding model switches the thresholds

    // T has cosine 0.7 to docA under BOTH models and no FTS match anywhere:
    // kept under low's floor (~0.6), truncated under high's floor (~0.88).
    let rLowT = searchLow.search(query: T)
    let rHighT = searchHigh.search(query: T)
    check("3 low floor keeps mid-cosine doc", rLowT.total == 1 && rLowT.hits.first?.docId == "calib0")
    check("3 high floor truncates same doc", rHighT.total == 0)

    return testSummary("CALIBRATIONTEST", fails: fails)
}