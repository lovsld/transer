import Foundation

/// `NotchDrop calibrate [--in <file>] [--out <file>]` — step 2d.6 C CLI.
/// Measures the cosine/BM25 distributions of in-library vs out-of-library
/// questions for the CURRENT embedding model on the CURRENT library, shows
/// the estimated embedding-call cost FIRST (calls are recorded as usage),
/// prints the recommendations, and persists them for that model.
///
/// In-library samples: random chunks' first sentences (or --in file, one
/// question per line). Out-of-library: the built-in everyday-topics list
/// (CalibrationSamples) plus any --out file lines.
enum CalibrateCLI {
    static func run(args: [String]) -> Int32 {
        func nextArg(_ flag: String) -> String? {
            guard let i = args.firstIndex(of: flag), i + 1 < args.count else { return nil }
            return args[i + 1]
        }
        let inPath = nextArg("--in")
        let outPath = nextArg("--out")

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

        // Samples.
        var inSamples: [String] = []
        if let inPath, let text = try? String(contentsOfFile: inPath, encoding: .utf8) {
            inSamples = text.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }
                .filter { $0.count >= 6 }
        } else {
            var chunks: [String] = []
            _ = try? idx.db.stmt("SELECT text FROM chunks ORDER BY RANDOM() LIMIT 20")
                .each { chunks.append($0.string(0) ?? "") }
            var seen = Set<String>()
            for c in chunks {
                let q = CalibrationSamples.firstSentence(of: c)
                guard q.count >= 6, !seen.contains(q) else { continue }
                seen.insert(q)
                inSamples.append(q)
            }
        }
        var outSamples = CalibrationSamples.outOfLibrary
        if let outPath, let text = try? String(contentsOfFile: outPath, encoding: .utf8) {
            outSamples += text.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }
                .filter { $0.count >= 6 }
        }
        guard !inSamples.isEmpty, !outSamples.isEmpty else {
            print("calibrate: 样本为空 — 库内需要已入库的文档,库外可用内置清单")
            return 1
        }

        // Estimated cost FIRST (spec: 先显示预估成本; calls hit the usage ledger).
        let calls = Calibrator.estimatedCalls(inCount: inSamples.count, outCount: outSamples.count)
        print("calibrate: 模型 \(embModel) — 库内样本 \(inSamples.count) 条,库外样本 \(outSamples.count) 条")
        print("calibrate: 预估嵌入调用 \(calls) 次(计入用量;费用取决于你的服务商定价)")

        do {
            let report = try Calibrator.run(gateway: gateway, index: idx, vectors: vs,
                                            store: .shared,
                                            inSamples: inSamples, outSamples: outSamples)
            print(String(format: "库内最佳余弦: min=%.3f max=%.3f (n=%zu)",
                         report.inCosines.min() ?? 0, report.inCosines.max() ?? 0, report.inCosines.count))
            print(String(format: "库外最佳余弦: min=%.3f max=%.3f (n=%zu)",
                         report.outCosines.min() ?? 0, report.outCosines.max() ?? 0, report.outCosines.count))
            if !report.inBM25.isEmpty {
                print(String(format: "库内最佳 BM25: 最弱=%.3f (n=%zu 条命中)",
                             report.inBM25.max() ?? 0, report.inBM25.count))
            }
            print(String(format: "推荐: search_min_cosine=%.3f  ask_vector_threshold=%.3f  ask_bm25_threshold=%.3f",
                         report.recommendedSearchMinCosine, report.recommendedAskVectorThreshold,
                         report.recommendedAskBM25Threshold))
            for w in report.warnings { print("警告: \(w)") }
            print("calibrate: 已为模型 \(embModel) 保存校准记录(库规模 \(report.libraryChunks) chunk)")
            return 0
        } catch {
            print("calibrate: 失败 — \(error.localizedDescription)")
            return 1
        }
    }
}