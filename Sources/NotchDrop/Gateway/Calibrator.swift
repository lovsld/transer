import Foundation

/// Built-in calibration samples (step 2d.6 C). The out-of-library list is
/// deliberately everyday small talk (weather / cooking / directions ...) —
/// topics a personal knowledge base should not hold answers for. Users can
/// pass their own examples (`calibrate --in … --out …`); the report always
/// shows the measured distributions, so a bad assumption is visible.
enum CalibrationSamples {
    static let outOfLibrary: [String] = [
        "今天的天气怎么样",
        "明天会下雨吗 适合洗車 吗",
        "附近 的 餐 厅 有 什么 推荐",
        "鸡蛋 怎么 煮 十分钟",
        "从 这里 到 机场 打车 要 多久",
        "How do I boil an egg for exactly ten minutes",
        "What is the weather like tomorrow",
        "Which restaurant nearby is open late tonight",
        "今日の天気は怎样 ですか",
        "明日 是 雨 吗 携带 傘",
        "最寄 的 駅 から 空港 まで どのくらい",
    ]

    /// First sentence of a chunk, used as an in-library sample question:
    /// split on 。/. ! ? newlines; first segment with ≥6 characters, else
    /// the first 40 characters.
    static func firstSentence(of chunk: String) -> String {
        for sep in ["。", ".", "！", "?", "\n", "？"] {
            if let r = chunk.range(of: sep) {
                let head = String(chunk[chunk.startIndex..<r.lowerBound])
                    .trimmingCharacters(in: .whitespaces)
                if head.count >= 6 { return head }
            }
        }
        return String(chunk.prefix(40))
    }
}

/// The `NotchDrop calibrate` routine (step 2d.6 C): measure the cosine and
/// BM25 distributions of in-library vs out-of-library sample questions for
/// ONE embedding model on the CURRENT library, recommend thresholds, and
/// persist them for that model. Pure function over injected dependencies —
/// the CLI wrapper and the tests share it.
enum Calibrator {
    struct Report {
        var model: String
        /// Best (max) cosine per in-library sample question.
        var inCosines: [Float]
        /// Best (max) cosine per out-of-library sample question.
        var outCosines: [Float]
        /// Best (most-negative, SQLite polarity) BM25 per sample that had a
        /// lexical hit; samples without a hit contribute nothing.
        var inBM25: [Double]
        var outBM25: [Double]
        var recommendedSearchMinCosine: Double
        var recommendedAskVectorThreshold: Double
        var recommendedAskBM25Threshold: Double
        var libraryChunks: Int
        var warnings: [String]
    }

    /// Estimated embedding calls for a sample set (shown BEFORE spending).
    static func estimatedCalls(inCount: Int, outCount: Int) -> Int {
        inCount + outCount
    }

    /// Run the calibration. Embedding calls go through `gateway` and are
    /// recorded as usage (spec: 计入用量). `persist` writes the record to
    /// the store (the CLI does; tests can pass false... they pass true with
    /// an isolated store path).
    static func run(gateway: ModelGateway, index: IndexStore, vectors: ResidentVectorStore,
                    store: CalibrationStore,
                    inSamples: [String], outSamples: [String],
                    persist: Bool = true) throws -> Report {
        let model = gateway.provider("embedding").model
        guard !model.isEmpty, gateway.isConfigured("embedding") else {
            throw NSError(domain: "Calibrator", code: 1,
                          userInfo: [NSLocalizedDescriptionKey: "embedding 未配置"])
        }
        guard !inSamples.isEmpty, !outSamples.isEmpty else {
            throw NSError(domain: "Calibrator", code: 2,
                          userInfo: [NSLocalizedDescriptionKey: "样本为空"])
        }

        var inCosines: [Float] = []
        var outCosines: [Float] = []
        var inBM25: [Double] = []
        var outBM25: [Double] = []

        func measure(_ question: String) -> (cos: Float, bm25: Double?) {
            // Embed + usage accounting (same ledger as search/ask).
            let qv: [Float]
            do {
                let r = try embedOne(gateway: gateway, text: question, model: model)
                qv = r
            } catch {
                return (-1, nil)   // failed embed → worst-case cosine, no BM25
            }
            let cos = vectors.topK(query: qv, k: 1).first?.score ?? -1
            var best: Double?
            let q = Tokenizer.contentFtsQuery(question)
            if !q.isEmpty {
                _ = try? index.db.stmt("""
                SELECT bm25(chunks_fts) AS s FROM chunks_fts
                WHERE chunks_fts MATCH ? ORDER BY s LIMIT 1
                """).bind(1, q).each { best = $0.double(0) }
            }
            return (cos, best)
        }

        for q in inSamples {
            let m = measure(q)
            inCosines.append(m.cos)
            if let b = m.bm25 { inBM25.append(b) }
        }
        for q in outSamples {
            let m = measure(q)
            outCosines.append(m.cos)
            if let b = m.bm25 { outBM25.append(b) }
        }

        // --- recommendations (see plan: separators between the two
        // distributions; BM25 from the weakest in-library match, scaled by
        // the measured corpus) ---
        var warnings: [String] = []
        let inMin = inCosines.min() ?? 0
        let outMax = outCosines.max() ?? 0
        let recVec: Double
        let recSearch: Double
        if inMin > outMax {
            // Clean separation: ask gate at the midpoint (pass real, reject
            // noise); search floor biased 60/40 toward cutting noise.
            recVec = Double((outMax + inMin) / 2)
            recSearch = Double(outMax + 0.6 * (inMin - outMax))
        } else {
            // Distributions overlap — no honest separator exists; keep the
            // conservative defaults and say so.
            let s = AppSettings()
            recVec = s.ask_vector_threshold
            recSearch = s.search_min_cosine
            warnings.append("库内外余弦分布重叠(库内最弱 \(String(format: "%.3f", inMin)) ≤ 库外最强 \(String(format: "%.3f", outMax)))——保留保守默认值,建议补充更典型的库内样本")
        }
        let recBM25: Double
        if let weakest = inBM25.max() {           // closest to zero = weakest match
            recBM25 = min(5.0, max(0.3, abs(weakest) * 0.75))
        } else {
            recBM25 = AppSettings().ask_bm25_threshold
            warnings.append("库内样本没有全文命中——BM25 阈值保留默认值")
        }
        if !outBM25.isEmpty {
            warnings.append("库外样本有 \(outBM25.count) 条全文命中(库内词表重叠?)——检查库外样本是否真的无关")
        }

        let report = Report(model: model,
                            inCosines: inCosines, outCosines: outCosines,
                            inBM25: inBM25, outBM25: outBM25,
                            recommendedSearchMinCosine: recSearch,
                            recommendedAskVectorThreshold: recVec,
                            recommendedAskBM25Threshold: recBM25,
                            libraryChunks: index.documentCount(),
                            warnings: warnings)
        if persist {
            try store.save(CalibrationStore.Record(
                search_min_cosine: recSearch,
                ask_vector_threshold: recVec,
                ask_bm25_threshold: recBM25,
                calibrated: true,
                calibrated_at: ISO8601DateFormatter().string(from: Date()),
                library_chunks: report.libraryChunks), for: model)
        }
        return report
    }

    /// One embed call through the gateway + usage recording (the ledger
    /// search/ask use). Throws on failure.
    private static func embedOne(gateway: ModelGateway, text: String,
                                 model: String) throws -> [Float] {
        var out: [Float]?
        let sem = DispatchSemaphore(value: 0)
        gateway.provider("embedding").embed(texts: [text]) { r in
            defer { sem.signal() }
            if case .success(let vs) = r { out = vs.first }
        }
        if sem.wait(timeout: .now() + 30) == .timedOut {
            throw NSError(domain: "Calibrator", code: 3,
                          userInfo: [NSLocalizedDescriptionKey: "embed 超时"])
        }
        guard let v = out else {
            throw NSError(domain: "Calibrator", code: 4,
                          userInfo: [NSLocalizedDescriptionKey: "embed 失败"])
        }
        gateway.recordUsage(capability: "embedding", calls: 1, tokens: text.count)
        _ = model
        return v
    }
}