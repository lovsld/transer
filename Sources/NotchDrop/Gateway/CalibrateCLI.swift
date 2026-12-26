import Foundation

/// `NotchDrop calibrate [--in <file>] [--out <file>] [--yes]` — step 2d.6 C
/// CLI (methodology-fix version). Shows the estimated chat + embedding call
/// cost FIRST and asks for confirmation (spec: 需用户确认; `--yes` skips the
/// prompt for scripting), then measures in-library vs out-of-library
/// questions for the CURRENT embedding model on the CURRENT library, prints
/// the distributions/percentiles/recommendations/warnings, and persists the
/// record for that model.
///
/// In-library samples: ~30 random chunks → chat-generated paraphrase
/// questions (default), or first-sentence + self-exclusion when chat is
/// unconfigured (report marked 偏保守). `--in file` (one question per line)
/// replaces the generated samples entirely. Out-of-library: the built-in
/// ≥30-question list plus any `--out file` lines.
enum CalibrateCLI {
    static func run(args: [String]) -> Int32 {
        func nextArg(_ flag: String) -> String? {
            guard let i = args.firstIndex(of: flag), i + 1 < args.count else { return nil }
            return args[i + 1]
        }
        let inPath = nextArg("--in")
        let outPath = nextArg("--out")
        let assumeYes = args.contains("--yes")

        let settings = SettingsStore.load()
        let lib = LibraryStore()
        let idx: IndexStore
        do { idx = try IndexStore(path: lib.indexDir.appendingPathComponent("index.sqlite").path) }
        catch {
            print("calibrate: 无法打开索引 — \(error.localizedDescription)")
            return 1
        }
        let gateway = ModelGateway(settings: settings, usageStore: idx)
        let embModel = gateway.provider("embedding").model
        guard gateway.isConfigured("embedding"), !embModel.isEmpty else {
            print("calibrate: embedding 未配置 — 先在设置里填 base_url 与 model")
            return 1
        }

        // Resident matrix for the current model (loaded from the index DB).
        var dim = 0
        var vecs: [(id: Int, vec: [Float])] = []
        _ = try? idx.db.stmt("SELECT chunk_id, vec FROM vectors WHERE model=?")
            .bind(1, embModel).each { row in
                guard let blob = row.data(1) else { return }
                let d = blob.count / 4
                if dim == 0 { dim = d }
                vecs.append((row.int(0), EmbeddingCache.decode(blob, dim: d)))
            }
        guard dim > 0, !vecs.isEmpty else {
            print("calibrate: 索引里没有 \(embModel) 的向量 — 先完成入库(或更换已入库的嵌入模型)")
            return 1
        }
        let vs = ResidentVectorStore(model: embModel, dim: dim)
        vs.loadAll(vectors: vecs)

        // In-library sample source.
        let inSource: InSampleSource
        var inCount = 0
        if let inPath, let text = try? String(contentsOfFile: inPath, encoding: .utf8) {
            let qs = text.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }
                .filter { $0.count >= 6 }
            guard !qs.isEmpty else {
                print("calibrate: --in 文件里没有有效问题(每行一条,≥6 字)")
                return 1
            }
            inSource = .questions(qs)
            inCount = qs.count
        } else {
            var chunks: [(docId: String, chunkId: Int, text: String)] = []
            _ = try? idx.db.stmt("SELECT doc_id, id, text FROM chunks ORDER BY RANDOM() LIMIT 30")
                .each { chunks.append(($0.string(0) ?? "", $0.int(1), $0.string(2) ?? "")) }
            guard !chunks.isEmpty else {
                print("calibrate: 库内样本为空 — 先入库文档")
                return 1
            }
            inSource = .chunks(chunks)
            inCount = chunks.count
        }

        var outSamples = CalibrationSamples.outOfLibrary
        if let outPath, let text = try? String(contentsOfFile: outPath, encoding: .utf8) {
            outSamples += text.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }
                .filter { $0.count >= 6 }
        }

        // Estimated cost FIRST (spec: 先显示预估成本,需用户确认).
        let chatConfigured = gateway.isConfigured("chat")
        let est = Calibrator.estimatedCalls(inCount: inCount, outCount: outSamples.count,
                                            chatConfigured: chatConfigured)
        print("calibrate: 模型 \(embModel) — 库内样本 \(inCount) 条,库外样本 \(outSamples.count) 条")
        if chatConfigured {
            print("calibrate: 库内问题将由 chat 生成(模拟真实提问,措辞不同于原文)")
        } else {
            print("calibrate: chat 未配置 — 回退为首句+排除来源文档的近邻相似度(结果偏保守)")
        }
        print("calibrate: 预估调用 chat \(est.chat) 次 + embed \(est.embed) 次(计入用量;费用取决于你的服务商定价)")
        if !assumeYes {
            print("calibrate: 确认继续? [y/N] ", terminator: "")
            let line = readLine(strippingNewline: true) ?? ""
            guard line.trimmingCharacters(in: .whitespaces).lowercased() == "y" else {
                print("calibrate: 已取消")
                return 0
            }
        }

        do {
            let report = try Calibrator.run(gateway: gateway, index: idx, vectors: vs,
                                            store: .shared,
                                            inSource: inSource, outSamples: outSamples)
            func fmt(_ v: Double) -> String { String(format: "%.3f", v) }
            print(String(format: "库内最佳余弦: P10=%@  min=%@ max=%@ (n=%d)",
                         fmt(report.inP10), fmt(report.inCosines.min().map(Double.init) ?? 0),
                         fmt(report.inCosines.max().map(Double.init) ?? 0), report.inCosines.count))
            print(String(format: "库外最佳余弦: P95=%@  min=%@ max=%@ (n=%d)",
                         fmt(report.outP95), fmt(report.outCosines.min().map(Double.init) ?? 0),
                         fmt(report.outCosines.max().map(Double.init) ?? 0), report.outCosines.count))
            print(String(format: "分离间隔(inP10−outP95)=%@", fmt(report.separationGap)))
            if !report.inBM25.isEmpty {
                print(String(format: "库内最佳 BM25: 最弱=%@ (n=%d 条命中)",
                             fmt(report.inBM25.max() ?? 0), report.inBM25.count))
            }
            print(String(format: "推荐: search_min_cosine=%@  ask_vector_threshold=%@  ask_bm25_threshold=%@",
                         fmt(report.recommendedSearchMinCosine), fmt(report.recommendedAskVectorThreshold),
                         fmt(report.recommendedAskBM25Threshold)))
            if report.conservative { print("标注: 近邻相似度(回退路径),结果偏保守") }
            for w in report.warnings { print("警告: \(w)") }
            print("calibrate: 已为模型 \(embModel) 保存校准记录(库规模 \(report.libraryChunks) chunk)")
            return 0
        } catch {
            print("calibrate: 失败 — \(error.localizedDescription)")
            return 1
        }
    }
}