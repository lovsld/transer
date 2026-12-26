import Foundation

/// Per-embedding-model thresholds (step 2d.6 C). Different embedding models
/// have very different cosine baselines for unrelated text — a global
/// constant either never truncates or never recalls on some model. Records
/// are keyed by the model id in a settings-file JSON (NOT the index DB:
/// calibration is machine/user state and must survive index rebuilds), and
/// carry `calibrated` so the UI can show "未标定" (step 2f).
///
/// IMPORTANT: there are deliberately NO per-model presets for real models —
/// a record exists only after `NotchDrop calibrate` measured the user's own
/// library with that model. Uncalibrated models fall back to the conservative
/// AppSettings constants and report `calibrated = false`.
struct ModelThresholds {
    var searchMinCosine: Double
    var askVectorThreshold: Double
    var askBM25Threshold: Double
    /// True only when a measured record exists for the model.
    var calibrated: Bool
}

final class CalibrationStore {
    static let shared = CalibrationStore()

    struct Record: Codable {
        var search_min_cosine: Double
        var ask_vector_threshold: Double
        var ask_bm25_threshold: Double
        var calibrated: Bool
        var calibrated_at: String?
        /// Library size (chunk count) the calibration was measured on —
        /// BM25 magnitudes grow with corpus size, so the record is only
        /// directly comparable to a similar-sized library.
        var library_chunks: Int?
    }

    let url: URL

    init(url: URL? = nil) {
        self.url = url ?? FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/NotchDrop/calibration.json")
    }

    // MARK: persistence (lenient: missing/corrupt → empty)

    private func loadAll() -> [String: Record] {
        guard let data = try? Data(contentsOf: url),
              let obj = try? JSONDecoder().decode([String: Record].self, from: data) else {
            return [:]
        }
        return obj
    }

    func record(for model: String) -> Record? {
        guard !model.isEmpty else { return nil }
        return loadAll()[model]
    }

    func save(_ record: Record, for model: String) throws {
        var all = loadAll()
        all[model] = record
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(),
                                                withIntermediateDirectories: true)
        try enc.encode(all).write(to: url, options: [.atomic])
    }

    // MARK: resolution

    /// Thresholds for the CURRENT embedding model: the measured record when
    /// one exists and is calibrated; otherwise the conservative AppSettings
    /// defaults with `calibrated = false` (UI hint: 未标定 → 立即标定).
    func thresholds(for model: String) -> ModelThresholds {
        let s = AppSettings()
        guard let r = record(for: model), r.calibrated else {
            return ModelThresholds(searchMinCosine: s.search_min_cosine,
                                   askVectorThreshold: s.ask_vector_threshold,
                                   askBM25Threshold: s.ask_bm25_threshold,
                                   calibrated: false)
        }
        return ModelThresholds(searchMinCosine: r.search_min_cosine,
                               askVectorThreshold: r.ask_vector_threshold,
                               askBM25Threshold: r.ask_bm25_threshold,
                               calibrated: true)
    }
}