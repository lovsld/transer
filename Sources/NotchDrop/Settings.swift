import Foundation

/// Non-secret settings on disk (no keys here); keys live in the keychain.
struct CapabilitySettings: Codable {
    // S4 A8: 默认统一 local——与「没有设置文件」一致，也更符合「数据留在本机」。
    var mode: String = "local"      // local | cloud
    var base_url: String = ""
    var model: String = ""

    init() {}

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        mode = try c.decodeIfPresent(String.self, forKey: .mode) ?? "local"
        base_url = try c.decodeIfPresent(String.self, forKey: .base_url) ?? ""
        model = try c.decodeIfPresent(String.self, forKey: .model) ?? ""
    }
}

struct AppSettings: Codable {
    // Conversion-time capabilities (Python engine reads the same file).
    var vision = CapabilitySettings()
    var transcribe = CapabilitySettings()
    var summary = CapabilitySettings()
    var summarize = false
    var output_dir = ""
    // Model Gateway capabilities (DESIGN_RAG.md §6): Swift side.
    var chat = CapabilitySettings()
    var embedding = CapabilitySettings()
    var search = CapabilitySettings()
    var library_dir = ""
    /// Conversion output: "library" (default, → inbox → Indexer) or
    /// "file" (legacy Output folder only).
    var output_mode = "library"
    /// Daily budget: 0 = unlimited. Background tasks pause when exceeded.
    var daily_call_limit = 0
    var daily_token_limit = 0
    /// Ask refusal gate (spec §3.2): when FTS finds nothing AND the best
    /// vector cosine is below this, AskService refuses without a chat call.
    /// Calibration: with common embedding models unrelated pairs typically
    /// score < 0.2 and related pairs > 0.4 on cosine similarity; 0.35 sits
    /// in between, biased toward refusing (a wasted answer costs more than
    /// a missed one). Tunable in settings.
    /// S4 A8: nil = 没写（解析时用标定值或 defaultAskVectorThreshold）；
    /// 「写了默认值」≠「没写」，解析顺序：设置 > 标定 > 内置默认。
    var ask_vector_threshold: Double?
    /// Ask lexical gate (step 2d.5 A): content-word FTS evidence passes the
    /// refusal gate when the best BM25 is at least this strong. SQLite bm25
    /// is negative-is-better, so the gate checks score ≤ −threshold.
    /// Calibrated on the asktest stub corpus: real content matches measured
    /// −1.087 ("香蕉怎么保存") and −1.182 ("日语语法怎么学"); 0.8 keeps a
    /// ~0.3 margin under the weakest observed pass while still rejecting
    /// pure-stopword queries (which have no FTS evidence at all — the
    /// threshold only guards weak incidental matches in large corpora).
    /// S4 A8: nil = 没写，见 ask_vector_threshold。
    var ask_bm25_threshold: Double?
    /// Review queue gate (spec §3.4): documents whose enrich confidence is
    /// below this (or whose category is empty) show up in 待整理 until the
    /// user confirms or edits them. Missing confidence counts as 0 → queued.
    var review_confidence_threshold = 0.6
    /// Trash retention (spec §3.5): trashed documents are purged permanently
    /// after this many days. 0 = never auto-clean.
    var trash_retention_days = 30
    /// Cold-document gate (spec §3.5): never opened (or opened) AND zero hits
    /// for this many days → suggested for archiving.
    var archive_cold_days = 90
    /// Suspected-duplicate gate (spec §3.5): doc-level mean-vector cosine at
    /// or above this → suggested as a duplicate pair.
    var duplicate_similarity_threshold = 0.95
    /// Broad-query df gate (step 2d.6 B): when a query has other words
    /// besides it, drop a token whose document frequency exceeds this
    /// fraction of chunks (default 30%). The last token is never dropped.
    var search_max_token_df = 0.3
    /// Broad-query hit budget (step 2d.6 B): if the content-word OR query
    /// would match more than this fraction of chunks, do NOT bm25-score all
    /// hits — the vector side carries the query when embeddings are
    /// configured, otherwise the query narrows to AND (default 10%).
    var search_fts_hit_budget = 0.1
    /// Search relevance floor (step 2d.5 C): a document with NO content-word
    /// FTS hit whose best vector cosine is below this is truncated out of
    /// search results — the masked scan exists for "strict filter must not
    /// miss", not for "return everything". Calibrated at 0.25: with real
    /// 768-dim embeddings unrelated pairs concentrate near 0±0.05 (the 768-d
    /// bench measures a gibberish query at ~0.05-0.15 max cosine), related
    /// pairs typically exceed 0.4; 0.25 sits between, biased toward cutting
    /// noise (a noisy result page costs more than a missed vector-only doc
    /// that has no lexical overlap at all).
    /// S4 A8: nil = 没写，见 ask_vector_threshold。
    var search_min_cosine: Double?

    /// S4 A8: 内置保守默认值。设置里写了就优先使用，没写才用标定值或这里。
    static let defaultAskVectorThreshold = 0.35
    static let defaultAskBM25Threshold = 0.8
    static let defaultSearchMinCosine = 0.25

    // Lenient: missing keys fall back to defaults instead of failing the decode.
    init() {}

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        vision = try c.decodeIfPresent(CapabilitySettings.self, forKey: .vision) ?? CapabilitySettings()
        transcribe = try c.decodeIfPresent(CapabilitySettings.self, forKey: .transcribe) ?? CapabilitySettings()
        // S4 A8: 已存 cloud 但没填地址 → 按 local 处理（与引擎 _mode 一致）；
        // 填了地址的不动。下次保存把归一化结果写回文件（自愈）。
        if transcribe.mode == "cloud" && transcribe.base_url.trimmingCharacters(in: .whitespaces).isEmpty {
            transcribe.mode = "local"
        }
        summary = try c.decodeIfPresent(CapabilitySettings.self, forKey: .summary) ?? CapabilitySettings()
        chat = try c.decodeIfPresent(CapabilitySettings.self, forKey: .chat) ?? CapabilitySettings()
        embedding = try c.decodeIfPresent(CapabilitySettings.self, forKey: .embedding) ?? CapabilitySettings()
        search = try c.decodeIfPresent(CapabilitySettings.self, forKey: .search) ?? CapabilitySettings()
        summarize = try c.decodeIfPresent(Bool.self, forKey: .summarize) ?? false
        output_dir = try c.decodeIfPresent(String.self, forKey: .output_dir) ?? ""
        library_dir = try c.decodeIfPresent(String.self, forKey: .library_dir) ?? ""
        output_mode = try c.decodeIfPresent(String.self, forKey: .output_mode) ?? "library"
        daily_call_limit = try c.decodeIfPresent(Int.self, forKey: .daily_call_limit) ?? 0
        daily_token_limit = try c.decodeIfPresent(Int.self, forKey: .daily_token_limit) ?? 0
        ask_vector_threshold = try c.decodeIfPresent(Double.self, forKey: .ask_vector_threshold)
        ask_bm25_threshold = try c.decodeIfPresent(Double.self, forKey: .ask_bm25_threshold)
        review_confidence_threshold = try c.decodeIfPresent(Double.self, forKey: .review_confidence_threshold) ?? 0.6
        trash_retention_days = try c.decodeIfPresent(Int.self, forKey: .trash_retention_days) ?? 30
        archive_cold_days = try c.decodeIfPresent(Int.self, forKey: .archive_cold_days) ?? 90
        duplicate_similarity_threshold = try c.decodeIfPresent(Double.self, forKey: .duplicate_similarity_threshold) ?? 0.95
        search_min_cosine = try c.decodeIfPresent(Double.self, forKey: .search_min_cosine)
        search_max_token_df = try c.decodeIfPresent(Double.self, forKey: .search_max_token_df) ?? 0.3
        search_fts_hit_budget = try c.decodeIfPresent(Double.self, forKey: .search_fts_hit_budget) ?? 0.1
    }
}

/// S3 review 第 1 轮 必改 1: the THREE outcomes of reading settings.json,
/// kept apart instead of folded into one silent default. `.corrupt` drives
/// the auto-clean guard (AppServices) and the UI notice — an undecodable
/// file must never masquerade as "the user chose the defaults".
enum SettingsLoadState {
    case absent
    case ok(AppSettings)
    case corrupt(String)
}

enum SettingsStore {
    /// S4 A1: the settings path must be injectable. Without injection the two
    /// sides resolve it differently — Swift follows CFFIXED_USER_HOME
    /// (homeDirectoryForCurrentUser), the Python engine follows HOME — so
    /// tests end up touching the user's real settings.
    ///
    /// `NOTCH_SETTINGS_PATH` is honored here AND in the engine
    /// (providers.settings_path; EngineClient's subprocess inherits our
    /// environment), so app and engine always read the same file.
    /// `injectedURL` covers in-process tests: the environment is a launch
    /// snapshot and cannot be changed after start.
    static var injectedURL: URL?

    static func resolveURL(environment: [String: String], injected: URL?) -> URL {
        if let injected { return injected }
        if let p = environment["NOTCH_SETTINGS_PATH"], !p.isEmpty {
            return URL(fileURLWithPath: p)
        }
        return FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/NotchDrop/settings.json")
    }

    static var url: URL {
        resolveURL(environment: ProcessInfo.processInfo.environment, injected: injectedURL)
    }

    static func loadState() -> SettingsLoadState {
        guard FileManager.default.fileExists(atPath: url.path) else { return .absent }
        let data: Data
        do { data = try Data(contentsOf: url) }
        catch { return .corrupt(error.localizedDescription) }
        do { return .ok(try JSONDecoder().decode(AppSettings.self, from: data)) }
        catch { return .corrupt(error.localizedDescription) }
    }

    static func load() -> AppSettings {
        switch loadState() {
        case .absent, .corrupt: return AppSettings()
        case .ok(let s): return s
        }
    }

    /// S4 A2: back up a CORRUPT settings file before anything notifies the
    /// user about it (损坏时先备份再提示). Idempotent per content: the
    /// notice path re-checks on every applySettings/trash pass, and piling
    /// up identical backups each time would litter the directory. Returns
    /// the backup URL (new, or an existing byte-identical one); nil when
    /// the file is not corrupt or the backup write failed — best-effort,
    /// the notice must still go out.
    static func backupCorruptIfNeeded() -> URL? {
        guard case .corrupt = loadState(), let data = try? Data(contentsOf: url) else { return nil }
        let fm = FileManager.default
        let dir = url.deletingLastPathComponent()
        let existing = (try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? []
        for f in existing where f.lastPathComponent.hasPrefix("settings.json.corrupt-") {
            if let d = try? Data(contentsOf: f), d == data { return f }
        }
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_POSIX")
        f.dateFormat = "yyyy-MM-dd-HHmmss"
        let backup = dir.appendingPathComponent("settings.json.corrupt-\(f.string(from: Date())).bak")
        do {
            try data.write(to: backup, options: .atomic)
            debugLog("SettingsStore: corrupt settings copied to \(backup.lastPathComponent)")
            return backup
        } catch {
            debugLog("SettingsStore: corrupt settings backup FAILED (\(error))")
            return nil
        }
    }

    static func save(_ s: AppSettings) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        // S3 review 第 2 轮 必改 3 / S4 A2: before overwriting a CORRUPT
        // file, keep a copy — now via backupCorruptIfNeeded(), so the
        // detection-time backup and this save-time backup dedup to one per
        // content. load() turns unreadable settings into the defaults, so a
        // bare save would silently replace the user's file with those
        // defaults; the corrupt copy must survive either way.
        _ = backupCorruptIfNeeded()
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        try enc.encode(s).write(to: url, options: .atomic)
    }
}

/// S4 A2: the testable core of the settings-window save button. The old
/// `try? SettingsStore.save(s)` swallowed the error, showed 已保存 anyway,
/// and applied the in-memory settings (defaults, when the file was corrupt)
/// to the running services — a failed save looked like success. `apply`
/// runs ONLY when the save hit the disk; the returned string is the label
/// the button shows.
enum SettingsSave {
    static func attempt(_ s: AppSettings, apply: (AppSettings) -> Void) -> String {
        do {
            try SettingsStore.save(s)
            apply(s)
            return "已保存(key 进钥匙串)"
        } catch {
            return "保存失败:\(error.localizedDescription)"
        }
    }
}