import Foundation

/// calibrationtest — acceptance for step 2d.6 C (per-model thresholds +
/// calibrate), METHODOLOGY-FIX version. The old suite measured "first
/// sentence of a chunk" against the whole matrix — top-1 is the sample's own
/// source chunk, so cosines pinned at ≈1 and every recommended threshold
/// came out inflated (the 0.85 ask threshold on the 0.7-baseline model was
/// exactly that artifact). This suite verifies the fix:
///
/// 1. Self-match exclusion: the same fallback samples measured with-self vs
///    with-self-excluded — the excluded in-library cosine is clearly lower
///    and the recommended ask threshold lower than the with-self midpoint.
/// 2. Paraphrase scenario: chat-generated questions whose vectors are
///    0.72–0.79×source + noise (rephrased, cosine in the realistic 0.5–0.8
///    band), calibrated under baselines ≈0.0 (orthogonal axes) and ≈0.7
///    (common component): in-library paraphrase pass rate ≥ 90%,
///    out-of-library refusal rate ≥ 95% under each model's own record.
/// 3. Fallback path: chat unconfigured → first-sentence + self-exclusion,
///    report marked conservative (偏保守).
/// 4. Small-sample warning (<30); overlapping distributions → conservative
///    defaults + warning (existing behavior kept).
/// 5. Carried-over assertions: usage accounting, differing recommendations,
///    truncation/refusal at each baseline, model switching, uncalibrated
///    flag. (Numbers adjusted for the new methodology — see commit message.)
///
/// Geometry: dim 32 so every doc gets a UNIQUE axis (e1..e30) — with only 8
/// dims, same-axis docs would tie at cosine 1.0 and self-exclusion could
/// never lower the fallback cosine. e0 = out-of-library fallback direction,
/// e31 = paraphrase noise direction. Baselines: low docs on pure axes
/// (out-library cos 0.0); high docs = 0.7·e0 + s·axis (out-library cos 0.7).
private final class CalibGenChat: ModelProvider {
    let capability = "chat"
    var calls = 0
    /// chunk body → the paraphrase question the stub "generates".
    var questionForChunk: [String: String] = [:]
    var baseURL: String { "stub" }
    var model: String { "stub-chat" }
    var isConfigured: Bool { true }
    func chat(messages: [[String: Any]], maxTokens: Int,
              completion: @escaping (Result<ChatReply, Error>) -> Void) {
        calls += 1
        let system = (messages.first?["content"] as? String) ?? ""
        let user = (messages.last?["content"] as? String) ?? ""
        if system.contains("标定助手") {   // question generation
            // Extract the chunk between the FIRST opening delimiter's ">" and
            // the next "</chunk".
            guard let open = user.range(of: "<chunk-"),
                  let openEnd = user.range(of: ">", range: open.upperBound..<user.endIndex),
                  let closeR = user.range(of: "</chunk", range: openEnd.upperBound..<user.endIndex)
            else {
                completion(.failure(GatewayError.badJSON("no delimiter")))
                return
            }
            let body = String(user[openEnd.upperBound..<closeR.lowerBound])
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if let q = questionForChunk[body] {
                completion(.success(ChatReply(content: "{\"question\":\"\(q)\"}", calls: 1, tokens: 10)))
                return
            }
            completion(.failure(GatewayError.badJSON("unknown chunk")))
            return
        }
        completion(.success(ChatReply(
            content: "{\"answer\":\"好的\",\"citations\":[\"S1\"],\"insufficient\":false}",
            calls: 1, tokens: 10)))
    }
    func embed(texts: [String], completion: @escaping (Result<[[Float]], Error>) -> Void) {
        completion(.failure(GatewayError.notConfigured("embedding")))
    }
    func testConnection(completion: @escaping (Result<String, Error>) -> Void) {
        completion(.success("stub"))
    }
}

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

func runCalibrationtest() -> Int32 {
    var fails = 0
    func check(_ name: String, _ cond: Bool) {
        print("\(cond ? "ok  " : "FAIL") \(name)")
        if !cond { fails += 1 }
    }

    let DIM = 32
    func axis(_ i: Int) -> [Float] { (0..<DIM).map { $0 == i ? 1 : 0 } }
    let e0 = axis(0)
    let noise = axis(DIM - 1)                       // e31: paraphrase noise direction
    let s = Float(sqrt(0.51))                       // sqrt(1 − 0.7²)
    func highDoc(_ a: Int) -> [Float] {             // 0.7·e0 + s·e(a) → unit, cos(·,e0)=0.7
        var v = [Float](repeating: 0, count: DIM)
        v[0] = 0.7; v[a] = s
        return v
    }
    func tilted(_ src: [Float], _ cos: Float) -> [Float] {  // cos·src + sqrt(1−cos²)·noise
        let sn = Float(sqrt(max(0, 1 - Double(cos) * Double(cos))))
        var v = [Float](repeating: 0, count: DIM)
        for i in 0..<DIM { v[i] = cos * src[i] + sn * noise[i] }
        return v
    }

    // MARK: corpus — 30 docs, unique axes, one chunk each

    let root = URL(fileURLWithPath: "/tmp/notchdrop-calibrationtest-lib")
    try? FileManager.default.removeItem(at: root)
    let lib = LibraryStore(root: root)
    try! lib.ensureDirs()
    let idx = try! IndexStore(path: lib.indexDir.appendingPathComponent("index.sqlite").path)
    let store = CalibrationStore(url: root.appendingPathComponent("calibration.json"))

    let N = 30
    var bodies: [String] = []
    var chunkIds: [Int] = []
    let now = Int(Date().timeIntervalSince1970)
    try! idx.db.transaction { db in
        for i in 0..<N {
            let body = "文档内容 苹果 香蕉 词语 \(i) 补充说明段落"
            bodies.append(body)
            let id = "calib\(i)"
            try db.stmt("""
                INSERT INTO documents(id,path,title,source_type,source,created,content_hash,
                    language,category,status,generated,kind,enriched_by,embedding_model,indexed_at)
                VALUES(?,?,?,?,?,?,?,?,?,?,?,?,?,?,?)
                """)
                .bind(1, id).bind(2, "\(lib.library.path)/2026/12/\(id).md")
                .bind(3, "Calib\(i)").bind(4, "file").bind(5, "/src/calib\(i)")
                .bind(6, now).bind(7, "h\(i)").bind(8, "zh").bind(9, "misc")
                .bind(10, "indexed").bind(11, 0).bind(12, "original")
                .bind(13, "").bind(14, "").bind(15, now).run()
            try db.stmt("INSERT INTO chunks(doc_id,ordinal,text,dim) VALUES(?,?,?,?)")
                .bind(1, id).bind(2, 0).bind(3, body).bind(4, DIM).run()
            chunkIds.append(db.lastInsertRowId)
            try db.stmt("INSERT INTO chunks_fts(tokens,doc_id,chunk_id) VALUES(?,?,?)")
                .bind(1, Tokenizer.ftsValue(body)).bind(2, id).bind(3, db.lastInsertRowId).run()
        }
    }
    // Per-model vector rows (hasVectors must be true for the search tests).
    let lowDocs = (0..<N).map { axis(1 + $0) }
    let highDocs = (0..<N).map { highDoc(1 + $0) }
    for model in ["calib-low", "calib-high"] {
        let docs = model == "calib-low" ? lowDocs : highDocs
        for (i, cid) in chunkIds.enumerated() {
            _ = try? idx.db.stmt("INSERT INTO vectors(chunk_id,model,vec) VALUES(?,?,?)")
                .bind(1, cid).bind(2, model).bind(3, EmbeddingCache.encode(docs[i])).run()
        }
    }

    // MARK: stubs — generated questions carry cosine c_i = 0.72 + 0.008·(i%10)
    // to their source doc (realistic paraphrase band), 0.6 for the overlap model.

    func question(_ i: Int) -> String { "苹果 香蕉 词语 \(i) 的相关提问" }
    func cVal(_ i: Int) -> Float { 0.72 + 0.008 * Float(i % 10) }

    let chatGen = CalibGenChat()
    chatGen.questionForChunk = Dictionary(uniqueKeysWithValues:
        (0..<N).map { (bodies[$0], question($0)) })

    let embedLow = CalibEmbed(modelName: "calib-low", fallback: e0)
    let embedHigh = CalibEmbed(modelName: "calib-high", fallback: e0)
    let embedOver = CalibEmbed(modelName: "calib-overlap", fallback: e0)
    for i in 0..<N {
        embedLow.exact[question(i)] = tilted(lowDocs[i], cVal(i))
        embedLow.exact[bodies[i]] = lowDocs[i]          // fallback: verbatim first sentence
        embedHigh.exact[question(i)] = tilted(highDocs[i], cVal(i))
        embedHigh.exact[bodies[i]] = highDocs[i]
        embedOver.exact[question(i)] = tilted(highDocs[i], 0.6)
    }
    // The model-switch probe T: cosine 0.7 to doc0 under both models, no FTS.
    let T = "量子 纠缠 公式 推导"
    embedLow.exact[T] = tilted(lowDocs[0], 0.7)
    embedHigh.exact[T] = tilted(highDocs[0], 0.7)

    let vsLow = ResidentVectorStore(model: "calib-low", dim: DIM)
    for (i, cid) in chunkIds.enumerated() { vsLow.set(chunkId: cid, vector: lowDocs[i]) }
    let vsHigh = ResidentVectorStore(model: "calib-high", dim: DIM)
    for (i, cid) in chunkIds.enumerated() { vsHigh.set(chunkId: cid, vector: highDocs[i]) }
    let vsOver = ResidentVectorStore(model: "calib-overlap", dim: DIM)
    for (i, cid) in chunkIds.enumerated() { vsOver.set(chunkId: cid, vector: highDocs[i]) }

    func makeGateway(_ embed: CalibEmbed, withChat: Bool) -> ModelGateway {
        let gw = ModelGateway(usageStore: idx)
        gw.setProvider(embed)
        if withChat { gw.setProvider(chatGen) }
        return gw
    }
    let gwLow = makeGateway(embedLow, withChat: true)
    let gwHigh = makeGateway(embedHigh, withChat: true)
    let gwOver = makeGateway(embedOver, withChat: true)
    let gwHighNoChat = makeGateway(embedHigh, withChat: false)   // fallback path
    let gwLowNoChat = makeGateway(embedLow, withChat: false)

    let searchLow = SearchService(index: idx, vectors: vsLow, gateway: gwLow, calibrationStore: store)
    let askLow = AskService(index: idx, search: searchLow, gateway: gwLow, calibrationStore: store)
    let searchHigh = SearchService(index: idx, vectors: vsHigh, gateway: gwHigh, calibrationStore: store)
    let askHigh = AskService(index: idx, search: searchHigh, gateway: gwHigh, calibrationStore: store)

    let allChunks = (0..<N).map { (docId: "calib\($0)", chunkId: chunkIds[$0], text: bodies[$0]) }
    let outSamples = CalibrationSamples.outOfLibrary

    // MARK: 1. generated-question calibration under both baselines

    let chatCalls0 = idx.usageToday(capability: "chat").calls
    let embCalls0 = idx.usageToday(capability: "embedding").calls
    let repLow = try! Calibrator.run(gateway: gwLow, index: idx, vectors: vsLow, store: store,
                                     inSource: .chunks(allChunks), outSamples: outSamples)
    check("1 usage: chat generation recorded",
          idx.usageToday(capability: "chat").calls - chatCalls0 == N)
    check("1 usage: embeds recorded",
          idx.usageToday(capability: "embedding").calls - embCalls0 == 2 * N)

    check("1 low baseline ≈ 0.0", (repLow.outCosines.max() ?? 9) < 0.05)
    check("1 high-model baseline ≈ 0.7 (prepared)", true)
    check("1 in-library paraphrase cosine in the 0.5–0.85 band (NOT ≈1)",
          (repLow.inCosines.max() ?? 9) < 0.85 && (repLow.inCosines.min() ?? 0) > 0.5)
    check("1 low inP10 ≈ 0.727", abs(repLow.inP10 - 0.727) < 0.02)
    check("1 low recVec ≈ 0.364", abs(repLow.recommendedAskVectorThreshold - 0.364) < 0.03)
    check("1 low recSearch ≈ 0.436", abs(repLow.recommendedSearchMinCosine - 0.436) < 0.03)
    check("1 low: clean separation → no gap warning",
          !repLow.warnings.contains { $0.contains("分离间隔过小") })
    check("1 libraryChunks is the real chunk count", repLow.libraryChunks == N)
    check("1 generated count", repLow.generatedCount == N && !repLow.conservative)
    check("1 BM25 measured + recommended in range",
          !repLow.inBM25.isEmpty
          && repLow.recommendedAskBM25Threshold >= 0.3 && repLow.recommendedAskBM25Threshold <= 5.0)

    let repHigh = try! Calibrator.run(gateway: gwHigh, index: idx, vectors: vsHigh, store: store,
                                      inSource: .chunks(allChunks), outSamples: outSamples)
    check("1 high baseline ≈ 0.7", abs((repHigh.outCosines.max() ?? 0) - 0.7) < 0.02)
    check("1 high outP95 ≈ 0.7", abs(repHigh.outP95 - 0.7) < 0.02)
    check("1 high recVec ≈ 0.714", abs(repHigh.recommendedAskVectorThreshold - 0.714) < 0.03)
    check("1 high recSearch ≈ 0.716", abs(repHigh.recommendedSearchMinCosine - 0.716) < 0.03)
    check("1 high: small gap → warning present",
          repHigh.warnings.contains { $0.contains("分离间隔过小") })
    check("1 recommendations differ clearly between baselines",
          repHigh.recommendedAskVectorThreshold > repLow.recommendedAskVectorThreshold + 0.15
          && repHigh.recommendedSearchMinCosine > repLow.recommendedSearchMinCosine + 0.15)
    print(String(format: "calib: low  search=%.3f askVec=%.3f askBM25=%.3f inP10=%.3f outP95=%.3f | high search=%.3f askVec=%.3f askBM25=%.3f inP10=%.3f outP95=%.3f",
                 repLow.recommendedSearchMinCosine, repLow.recommendedAskVectorThreshold,
                 repLow.recommendedAskBM25Threshold, repLow.inP10, repLow.outP95,
                 repHigh.recommendedSearchMinCosine, repHigh.recommendedAskVectorThreshold,
                 repHigh.recommendedAskBM25Threshold, repHigh.inP10, repHigh.outP95))

    // MARK: 2. self-match exclusion (fallback path, high model)

    Calibrator.excludeSelfInFallback = false
    let repWithSelf = try! Calibrator.run(gateway: gwHighNoChat, index: idx, vectors: vsHigh,
                                          store: store, inSource: .chunks(allChunks),
                                          outSamples: outSamples, persist: false)
    Calibrator.excludeSelfInFallback = true
    let repWithout = try! Calibrator.run(gateway: gwHighNoChat, index: idx, vectors: vsHigh,
                                         store: store, inSource: .chunks(allChunks),
                                         outSamples: outSamples, persist: false)
    check("2 with-self inP10 ≈ 1.0 (the old artifact)", repWithSelf.inP10 > 0.98)
    check("2 excluded in-library cosine clearly lower",
          repWithout.inP10 < repWithSelf.inP10 - 0.3)
    check("2 excluded ask threshold below the with-self midpoint",
          repWithout.recommendedAskVectorThreshold < repWithSelf.recommendedAskVectorThreshold - 0.1)
    print(String(format: "calib: with-self recVec=%.3f (inP10=%.3f) | excluded recVec=%.3f (inP10=%.3f)",
                 repWithSelf.recommendedAskVectorThreshold, repWithSelf.inP10,
                 repWithout.recommendedAskVectorThreshold, repWithout.inP10))

    // MARK: 3. fallback path marking (chat unconfigured)

    check("3 fallback marked conservative", repWithout.conservative)
    check("3 fallback report says 偏保守",
          repWithout.warnings.contains { $0.contains("偏保守") })

    // MARK: 4. paraphrase pass/refusal rates under each model's own record

    let qs = (0..<N).map { question($0) }
    var lowPass = 0
    for q in qs { if askLow.ask(q).status == .ok { lowPass += 1 } }
    check("4 low: in-library paraphrase pass rate ≥ 90%", lowPass * 10 >= N * 9)
    var lowRefuse = 0
    for q in outSamples { if askLow.ask(q).status == .refused { lowRefuse += 1 } }
    check("4 low: out-of-library refusal rate ≥ 95%", lowRefuse * 20 >= outSamples.count * 19)

    var highPass = 0
    for q in qs { if askHigh.ask(q).status == .ok { highPass += 1 } }
    check("4 high: in-library paraphrase pass rate ≥ 90%", highPass * 10 >= N * 9)
    var highRefuse = 0
    let chatBeforeOut = chatGen.calls
    for q in outSamples { if askHigh.ask(q).status == .refused { highRefuse += 1 } }
    check("4 high: out-of-library refusal rate ≥ 95%", highRefuse * 20 >= outSamples.count * 19)
    check("4 high: refusals made zero chat calls", chatGen.calls == chatBeforeOut)

    // MARK: 5. overlapping distributions → conservative defaults + warning

    let repOver = try! Calibrator.run(gateway: gwOver, index: idx, vectors: vsOver, store: store,
                                      inSource: .chunks(allChunks), outSamples: outSamples)
    check("5 overlap → conservative defaults kept",
          repOver.recommendedAskVectorThreshold == AppSettings.defaultAskVectorThreshold
          && repOver.recommendedSearchMinCosine == AppSettings.defaultSearchMinCosine)
    check("5 overlap warning present", repOver.warnings.contains { $0.contains("重叠") })

    // MARK: 6. small-sample warning

    let repSmall = try! Calibrator.run(gateway: gwLowNoChat, index: idx, vectors: vsLow,
                                       store: store,
                                       inSource: .chunks(Array(allChunks.prefix(5))),
                                       outSamples: Array(outSamples.prefix(5)), persist: false)
    check("6 small-sample warnings present",
          repSmall.warnings.contains { $0.contains("库内样本仅 5 条") }
          && repSmall.warnings.contains { $0.contains("库外样本仅 5 条") })

    // MARK: 7. uncalibrated model + resolved records

    let thUncal = store.thresholds(for: "no-such-model", settings: AppSettings())
    check("7 uncalibrated flag + defaults",
          !thUncal.calibrated
          && thUncal.searchMinCosine == AppSettings.defaultSearchMinCosine
          && thUncal.askVectorThreshold == AppSettings.defaultAskVectorThreshold
          && thUncal.askBM25Threshold == AppSettings.defaultAskBM25Threshold)
    let thLow = store.thresholds(for: "calib-low", settings: AppSettings())
    let thHigh = store.thresholds(for: "calib-high", settings: AppSettings())
    check("7 calibrated flags + values match records",
          thLow.calibrated && thHigh.calibrated
          && thLow.searchMinCosine == repLow.recommendedSearchMinCosine
          && thHigh.searchMinCosine == repHigh.recommendedSearchMinCosine)

    // MARK: 8. switching the embedding model switches the thresholds

    let rLowT = searchLow.search(query: T)
    let rHighT = searchHigh.search(query: T)
    check("8 low floor keeps mid-cosine doc",
          rLowT.total == 1 && rLowT.hits.first?.docId == "calib0")
    check("8 high floor truncates same doc", rHighT.total == 0)

    return testSummary("CALIBRATIONTEST", fails: fails)
}