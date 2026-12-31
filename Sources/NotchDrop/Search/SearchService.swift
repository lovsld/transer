import Foundation

/// Filters for one search (spec §3.1). `nil`/empty = unconstrained.
struct SearchFilters {
    var categoryPrefix: String? = nil
    var tagsAny: [String] = []
    var sourceTypes: [String] = []
    var kind: String? = nil              // "original" | "generated"
    var createdAfter: Date? = nil
    var createdBefore: Date? = nil
    var status: String? = nil
    /// Trash/archive documents are excluded unless explicitly asked for.
    var includeTrash = false
    var includeArchive = false
}

struct SearchHit {
    var docId: String
    var title: String
    var path: String
    var category: String?
    var tags: [String]
    var source: String
    var createdISO: String
    var kind: String
    var score: Double        // fused RRF score
    var snippet: String      // from the RAW chunk text (never FTS5 snippet())
    var matchedBy: String    // "fts" | "vector" | "both"
}

struct SearchResult {
    var hits: [SearchHit]
    var mode: String         // "hybrid" | "fts"
    /// True when embeddings were configured and attempted but the call
    /// failed (network / budget) — the UI shows a degraded hint. False when
    /// embeddings are simply not configured (full-text mode is intended).
    var degraded: Bool
    var total: Int           // fused matches before pagination
}

/// Hybrid retrieval (spec §3.1): pre-tokenized FTS5 candidates + resident-
/// matrix vector candidates, fused at DOCUMENT level with RRF (1/(60+rank)).
///
/// Filter-correctness choice (the spec asks for it in writing): the vector
/// side takes top-K (k = 50) chunk candidates and aggregates them to
/// documents; if fewer than the candidate cap survive the filter, it falls
/// back to a **masked scan** that scores exactly the chunks of allowed
/// documents (one pass over the resident matrix). The FTS side
/// **over-fetches** chunk hits (4× the cap) and filters before ranking, so
/// a strict filter can never be starved by "take top, then filter".
///
/// Snippets come from the raw `chunks.text` around the earliest query-token
/// occurrence (≤200 chars): the FTS table stores pre-tokenized (space-joined)
/// text, so FTS5 `snippet()` would chop CJK output into fragments.
final class SearchService {
    private let index: IndexStore
    private let vectors: ResidentVectorStore
    private let gateway: ModelGateway

    /// Spec §3.1 candidate caps.
    static let ftsCandidateCap = 50
    static let vectorCandidateCap = 50
    /// Chunk hits pulled from FTS before filtering (strict-filter safety).
    static let ftsOverfetch = 4

    /// Small LRU of query vectors keyed by (query, model) — spec §3.1.
    /// Step 2d.5 B: guarded by `vecCacheLock` — search and ask threads share
    /// one SearchService (AskService holds the same instance), so the LRU's
    /// read-touch-append is a read-modify-write that must be atomic. The
    /// embed call itself runs OUTSIDE the lock (it is a slow network round
    /// trip; holding the lock there would serialize every query).
    private var queryVecCache: [(key: String, vec: [Float])] = []
    private let vecCacheLock = NSLock()
    private let queryVecCacheLimit = 64

    /// Step 2d.6 C: per-embedding-model thresholds. The relevance floor is
    /// resolved AT QUERY TIME for the current embedding model (switching
    /// models switches thresholds automatically); uncalibrated models fall
    /// back to the conservative AppSettings defaults.
    private let calibrationStore: CalibrationStore
    /// Step 2d.6 B: broad-query planner settings — see Settings + ftsPlan.
    /// S1: user-settable (AppServices passes the saved settings; the
    /// settings page's applySettings updates them live). S1 review#4:
    /// locked — background searches read them while applySettings writes.
    private let settingsLock = NSLock()
    private var _maxTokenDF: Double
    private var _ftsHitBudget: Double
    var maxTokenDF: Double {
        get { settingsLock.lock(); defer { settingsLock.unlock() }; return _maxTokenDF }
        set { settingsLock.lock(); _maxTokenDF = newValue; settingsLock.unlock() }
    }
    var ftsHitBudget: Double {
        get { settingsLock.lock(); defer { settingsLock.unlock() }; return _ftsHitBudget }
        set { settingsLock.lock(); _ftsHitBudget = newValue; settingsLock.unlock() }
    }

    /// True when the filter carries no selection predicate (zone defaults
    /// included). The masked-scan safety net only matters for strict
    /// filters — with no filter, top-K over the full matrix IS the global
    /// ranking, and the relevance floor cuts everything the scan would add
    /// beyond the top ranks. Skipping it keeps plain queries off the
    /// O(corpus) scan path (step 2d.5 C bench).
    static func isDefaultFilters(_ f: SearchFilters) -> Bool {
        f.categoryPrefix == nil && f.tagsAny.isEmpty && f.sourceTypes.isEmpty
            && f.kind == nil && f.createdAfter == nil && f.createdBefore == nil
            && f.status == nil && !f.includeTrash && !f.includeArchive
    }

    // MARK: broad-query planner (step 2d.6 B)

    enum FtsPlanMode { case or, and, none }

    /// Hard cap on query tokens (spec §2d.6-B).
    static let maxQueryTokens = 8

    /// FTS query plan for one text:
    /// 1. content words only (2d.5 A), capped at `maxQueryTokens`;
    /// 2. dynamic df drop — with ≥2 tokens left, drop tokens matching more
    ///    than `maxTokenDF` (default 30%) of chunks; the last token always
    ///    survives;
    /// 3. hit-budget probe — a cheap LIMIT scan (NO bm25 scoring): if the OR
    ///    would match more than `ftsHitBudget` (default 10%) of chunks, do
    ///    NOT score all hits. Embeddings configured → mode `.none` (the
    ///    vector side carries the query); otherwise narrow to AND; if the
    ///    AND matches nothing, keep the OR (correctness over speed in the
    ///    rare all-broad case), and if even the AND is over budget, score
    ///    the OR anyway (FTS-only mode must still return results).
    func ftsPlan(_ text: String) -> (q: String, mode: FtsPlanMode) {
        var tokens = Array(Tokenizer.contentTokens(text).prefix(Self.maxQueryTokens))
        guard !tokens.isEmpty else { return ("", .none) }
        let total = chunkCount()
        if tokens.count >= 2, total > 0 {
            let kept = tokens.filter { !tokenExceedsDF($0, totalChunks: total) }
            if !kept.isEmpty { tokens = kept }
        }
        let budget = max(200, Int(Double(total) * ftsHitBudget))
        let orQ = Tokenizer.orQuery(tokens)
        guard ftsHitCount(orQ, cap: budget + 1) > budget else { return (orQ, .or) }
        if gateway.isConfigured("embedding"),
           index.hasVectors(model: gateway.provider("embedding").model) {
            return (orQ, .none)     // vector side carries; skip FTS scoring
        }
        let andQ = tokens.map { "\"\($0.replacingOccurrences(of: "\"", with: "\"\""))\"" }
            .joined(separator: " AND ")
        let andHits = ftsHitCount(andQ, cap: budget + 1)
        if andHits == 0 { return (orQ, .or) }        // empty AND is worse than OR
        if andHits <= budget { return (andQ, .and) } // narrowed — score it
        return (orQ, .or)                            // even AND too broad — score it
    }

    private func chunkCount() -> Int {
        var n = 0
        _ = try? index.db.stmt("SELECT COUNT(*) FROM chunks").each { n = $0.int(0) }
        return n
    }

    /// True when the token matches more than `maxTokenDF` of chunks. The
    /// LIMIT/OFFSET scan stops at the first row past the threshold — cost is
    /// bounded by the threshold scan, not by the full posting list.
    private func tokenExceedsDF(_ token: String, totalChunks: Int) -> Bool {
        let offset = Int(Double(totalChunks) * maxTokenDF)
        var found = false
        _ = try? index.db.stmt("SELECT 1 FROM chunks_fts WHERE chunks_fts MATCH ? LIMIT 1 OFFSET ?")
            .bind(1, "\"\(token.replacingOccurrences(of: "\"", with: "\"\""))\"")
            .bind(2, offset).each { _ in found = true }
        return found
    }

    /// Capped match count — never touches more than `cap` rows, never scores.
    private func ftsHitCount(_ query: String, cap: Int) -> Int {
        var n = 0
        _ = try? index.db.stmt("SELECT 1 FROM chunks_fts WHERE chunks_fts MATCH ? LIMIT ?")
            .bind(1, query).bind(2, cap).each { _ in n += 1 }
        return n
    }

    /// Library root for zone exclusion (trash/, archive/ — step 2e fix 6:
    /// relative to the root, not a substring match). nil → no exclusion.
    private let libraryRoot: URL?

    init(index: IndexStore, vectors: ResidentVectorStore, gateway: ModelGateway,
         calibrationStore: CalibrationStore = .shared,
         libraryRoot: URL? = nil,
         maxTokenDF: Double = AppSettings().search_max_token_df,
         ftsHitBudget: Double = AppSettings().search_fts_hit_budget) {
        self.index = index
        self.vectors = vectors
        self.gateway = gateway
        self.calibrationStore = calibrationStore
        self.libraryRoot = libraryRoot
        self._maxTokenDF = maxTokenDF
        self._ftsHitBudget = ftsHitBudget
    }

    // MARK: public

    func search(query: String, filters: SearchFilters = SearchFilters(),
                limit: Int = 20, offset: Int = 0) -> SearchResult {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return SearchResult(hits: [], mode: "fts", degraded: false, total: 0)
        }

        // 1. Allowed chunk set (filter + zone exclusion pushed into SQL).
        let (whereSQL, vals) = docFilter(filters)
        var chunkToDoc: [Int: String] = [:]
        if let stmt = try? index.db.stmt("""
            SELECT c.id, c.doc_id FROM chunks c JOIN documents d ON d.id = c.doc_id
            WHERE \(whereSQL)
            """) {
            _ = try? bindAll(stmt, vals).each { row in
                chunkToDoc[row.int(0)] = row.string(1) ?? ""
            }
        }

        // 2. FTS candidates: over-fetch, keep allowed docs, rank by best hit.
        var ftsRank: [String: Int] = [:]
        var ftsBestChunk: [String: Int] = [:]
        let tokens = Tokenizer.tokens(trimmed)
        // Step 2d.6 B: the FTS query planner (content words + dynamic df
        // drop + hit-budget probe). mode .none = over-broad OR with the
        // vector side carrying the query — no FTS scoring at all.
        let plan = ftsPlan(trimmed)
        let ftsQ = plan.q
        if plan.mode != .none, !ftsQ.isEmpty {
            var seen: [String: Bool] = [:]
            _ = try? index.db.stmt("""
                SELECT f.doc_id, f.chunk_id, bm25(chunks_fts) AS s FROM chunks_fts f
                WHERE chunks_fts MATCH ? ORDER BY s LIMIT ?
                """).bind(1, ftsQ).bind(2, Self.ftsCandidateCap * Self.ftsOverfetch)
                .each { row in
                    guard ftsRank.count < Self.ftsCandidateCap else { return }
                    let cid = row.int(1)
                    let docId = chunkToDoc[cid]
                    guard let docId, seen[docId] == nil else { return }
                    seen[docId] = true
                    ftsRank[docId] = ftsRank.count
                    ftsBestChunk[docId] = cid
                }
        }

        // 3. Vector candidates (or degraded full-text fallback).
        var vecRank: [String: Int] = [:]
        var vecBestChunk: [String: Int] = [:]
        var mode = "fts"
        var degraded = false
        let embedProvider = gateway.provider("embedding")
        let embModel = embedProvider.model
        if gateway.isConfigured("embedding"), index.hasVectors(model: embModel) {
            switch queryVector(trimmed, model: embModel, provider: embedProvider) {
            case .success(let qv):
                mode = "hybrid"
                // Step 2d.6 C: floor for the CURRENT model's calibration.
                let minCosine = calibrationStore.thresholds(for: embModel).searchMinCosine
                var docBest: [String: (score: Float, chunk: Int)] = [:]
                // S1 review#3-3d: the query vector was embedded with embModel;
                // topK/scores are model-guarded so a mid-search matrix switch
                // can't compare it against the new model's rows.
                for (cid, score) in vectors.topK(query: qv, k: Self.vectorCandidateCap,
                                                 expectedModel: embModel)
                where chunkToDoc[cid] != nil {
                    let docId = chunkToDoc[cid]!
                    if docBest[docId] == nil || score > docBest[docId]!.score {
                        docBest[docId] = (score, cid)
                    }
                }
                // Strict-filter safety net: masked scan over allowed chunks.
                // Skipped for unfiltered queries (step 2d.5 C — top-K is
                // already the global ranking there; see isDefaultFilters).
                if !Self.isDefaultFilters(filters),
                   docBest.count < Self.vectorCandidateCap, !chunkToDoc.isEmpty {
                    for (cid, score) in vectors.scores(chunkIds: Array(chunkToDoc.keys),
                                                       query: qv, k: Self.vectorCandidateCap * 4,
                                                       expectedModel: embModel)
                    where chunkToDoc[cid] != nil {
                        let docId = chunkToDoc[cid]!
                        if docBest[docId] == nil || score > docBest[docId]!.score {
                            docBest[docId] = (score, cid)
                        }
                    }
                }
                for (docId, v) in docBest.sorted(by: { $0.value.score > $1.value.score })
                    where vecRank.count < Self.vectorCandidateCap {
                    // Step 2d.5 C: truncate relevance — a doc with NO
                    // content-word FTS hit whose best vector score is below
                    // the floor is noise (the masked scan serves strict
                    // filters, not "return everything"). FTS-hit docs stay.
                    if ftsRank[docId] == nil, Double(v.score) < minCosine { continue }
                    vecRank[docId] = vecRank.count
                    vecBestChunk[docId] = v.chunk
                }
            case .failure:
                degraded = true   // embeddings configured but the call failed
            }
        }

        // 4. RRF fusion at document level.
        let k = 60.0
        var fused: [(docId: String, score: Double, by: String)] = []
        for docId in Set(ftsRank.keys).union(vecRank.keys) {
            var s = 0.0
            var by = ""
            if let r = ftsRank[docId] { s += 1 / (k + Double(r)); by = "fts" }
            if let r = vecRank[docId] { s += 1 / (k + Double(r)); by = by == "fts" ? "both" : "vector" }
            fused.append((docId, s, by))
        }
        fused.sort { a, b in
            if a.score != b.score { return a.score > b.score }
            let ra = ftsRank[a.docId] ?? 999, rb = ftsRank[b.docId] ?? 999
            if ra != rb { return ra < rb }
            return a.docId < b.docId
        }
        let total = fused.count
        let page = fused.dropFirst(max(0, offset)).prefix(max(0, limit))

        // 5. Hit payloads: metadata + raw-text snippet.
        var hits: [SearchHit] = []
        for f in page {
            guard let meta = docMeta(f.docId) else { continue }
            let chunkId = ftsBestChunk[f.docId] ?? vecBestChunk[f.docId]
            let text = chunkId.flatMap { cid in
                var t: String?
                _ = try? index.db.stmt("SELECT text FROM chunks WHERE id=?").bind(1, cid)
                    .each { t = $0.string(0) }
                return t
            } ?? ""
            hits.append(SearchHit(docId: f.docId, title: meta.title, path: meta.path,
                                  category: meta.category, tags: meta.tags,
                                  source: meta.source, createdISO: meta.createdISO,
                                  kind: meta.kind, score: f.score,
                                  snippet: Self.snippet(text, tokens: tokens),
                                  matchedBy: f.by))
        }
        return SearchResult(hits: hits, mode: mode, degraded: degraded, total: total)
    }

    // MARK: chunk-level retrieval (AskService, spec §3.2)

    struct ChunkRetrieval {
        /// Fused chunk candidates, best first (RRF over chunk ranks).
        var chunks: [(chunkId: Int, docId: String, text: String,
                      score: Double, matchedBy: String)]
        /// Chunk hits the lexical side produced BEFORE fusion (the refusal
        /// gate distinguishes "no lexical evidence at all" from vector-only).
        var ftsHitCount: Int
        /// Best (most negative — SQLite bm25 polarity) content-word BM25 over
        /// ALL matched chunks, before per-doc caps. nil = no content-word FTS
        /// hit at all. The ask gate passes a query when this beats the
        /// `ask_bm25_threshold` setting (score ≤ −threshold) OR the vector
        /// cosine clears `ask_vector_threshold`.
        var bestFTSBM25: Double?
        /// Best cosine over allowed chunks on the vector side; nil when the
        /// vector side did not run (embeddings unconfigured or failed).
        var bestVectorScore: Float?
        var mode: String         // "hybrid" | "fts"
        var degraded: Bool       // embed configured but the call failed
    }

    /// Chunk-level hybrid retrieval for asking: same candidate logic as
    /// `search` but chunks stay chunks (≤`perDocCap` per document, ≤
    /// `totalCap` overall), and the refusal gate needs the best raw vector
    /// score, which doc-level RRF fusion throws away.
    func retrieveChunks(query: String, filters: SearchFilters = SearchFilters(),
                        totalCap: Int = 8, perDocCap: Int = 3) -> ChunkRetrieval {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return ChunkRetrieval(chunks: [], ftsHitCount: 0, bestFTSBM25: nil,
                                  bestVectorScore: nil, mode: "fts", degraded: false)
        }
        // Allowed chunk set (same filter + zone logic as search).
        let (whereSQL, vals) = docFilter(filters)
        var chunkToDoc: [Int: String] = [:]
        var chunkText: [Int: String] = [:]
        if let stmt = try? index.db.stmt("""
            SELECT c.id, c.doc_id, c.text FROM chunks c JOIN documents d ON d.id = c.doc_id
            WHERE \(whereSQL)
            """) {
            _ = try? bindAll(stmt, vals).each { row in
                let cid = row.int(0)
                chunkToDoc[cid] = row.string(1) ?? ""
                chunkText[cid] = row.string(2) ?? ""
            }
        }

        // FTS side: chunk-ranked, over-fetched, ≤perDocCap per doc. Planner
        // from step 2d.6 B (content words + df drop + hit budget; .none =
        // vector side carries). bestFTSBM25 tracks the strongest match over
        // ALL scanned rows (before the per-doc cap) for the ask gate.
        var ftsRank: [Int: Int] = [:]       // chunkId → rank
        var ftsPerDoc: [String: Int] = [:]
        var bestFTSBM25: Double?
        let plan = ftsPlan(trimmed)
        let ftsQ = plan.q
        if plan.mode != .none, !ftsQ.isEmpty {
            _ = try? index.db.stmt("""
                SELECT f.chunk_id, bm25(chunks_fts) AS s FROM chunks_fts f
                WHERE chunks_fts MATCH ? ORDER BY s LIMIT ?
                """).bind(1, ftsQ).bind(2, totalCap * 8)
                .each { row in
                    let s = row.double(1)
                    if bestFTSBM25 == nil || s < bestFTSBM25! { bestFTSBM25 = s }
                    guard ftsRank.count < totalCap else { return }
                    let cid = row.int(0)
                    guard let docId = chunkToDoc[cid], (ftsPerDoc[docId] ?? 0) < perDocCap
                    else { return }
                    ftsPerDoc[docId, default: 0] += 1
                    ftsRank[cid] = ftsRank.count
                }
        }

        // Vector side: same gate as search (configured AND current-model
        // vectors), chunk-level, masked-scan safety net for strict filters.
        var vecRank: [Int: Int] = [:]
        var bestVecScore: Float?
        var mode = "fts"
        var degraded = false
        let embedProvider = gateway.provider("embedding")
        let embModel = embedProvider.model
        if gateway.isConfigured("embedding"), index.hasVectors(model: embModel) {
            switch queryVector(trimmed, model: embModel, provider: embedProvider) {
            case .success(let qv):
                mode = "hybrid"
                // Step 2d.6 C: floor for the CURRENT model's calibration.
                let minCosine = calibrationStore.thresholds(for: embModel).searchMinCosine
                var perDoc: [String: Int] = [:]
                var pool: [(chunkId: Int, score: Float)] = vectors
                    .topK(query: qv, k: Self.vectorCandidateCap * 2, expectedModel: embModel)
                    .filter { chunkToDoc[$0.chunkId] != nil }
                // Masked-scan safety net — strict filters only (step 2d.5 C,
                // same rationale as search()).
                if !Self.isDefaultFilters(filters),
                   pool.count < Self.vectorCandidateCap, !chunkToDoc.isEmpty {
                    pool += vectors.scores(chunkIds: Array(chunkToDoc.keys), query: qv,
                                           k: Self.vectorCandidateCap * 4, expectedModel: embModel)
                        .filter { chunkToDoc[$0.chunkId] != nil }
                }
                // Per-doc best from the pool — drives the step 2d.5 C floor
                // below. bestVecScore stays the RAW pool max (the ask refusal
                // gate needs the true best cosine, floor or no floor).
                var poolDocBest: [String: Float] = [:]
                for item in pool {
                    let d = chunkToDoc[item.chunkId] ?? ""
                    poolDocBest[d] = max(poolDocBest[d] ?? -.infinity, item.score)
                }
                for item in pool.sorted(by: { $0.score > $1.score }) {
                    bestVecScore = max(bestVecScore ?? item.score, item.score)
                    guard vecRank.count < totalCap else { continue }
                    let docId = chunkToDoc[item.chunkId]!
                    // Step 2d.5 C: vector-only chunks of a doc with no FTS
                    // evidence and a below-floor doc best are cut from the
                    // prompt pool (same rule as search()).
                    if ftsPerDoc[docId] == nil,
                       (poolDocBest[docId] ?? -.infinity) < Float(minCosine) { continue }
                    guard (perDoc[docId] ?? 0) < perDocCap else { continue }
                    perDoc[docId, default: 0] += 1
                    vecRank[item.chunkId] = vecRank.count
                }
            case .failure:
                degraded = true
            }
        }

        // RRF fusion at chunk level (same k as the doc-level fusion).
        let k = 60.0
        var fused: [(cid: Int, score: Double, by: String)] = []
        for cid in Set(ftsRank.keys).union(vecRank.keys) {
            var s = 0.0
            var by = ""
            if let r = ftsRank[cid] { s += 1 / (k + Double(r)); by = "fts" }
            if let r = vecRank[cid] { s += 1 / (k + Double(r)); by = by == "fts" ? "both" : "vector" }
            fused.append((cid, s, by))
        }
        fused.sort { a, b in
            if a.score != b.score { return a.score > b.score }
            let ra = ftsRank[a.cid] ?? 999, rb = ftsRank[b.cid] ?? 999
            if ra != rb { return ra < rb }
            return a.cid < b.cid
        }
        let chunks = fused.prefix(totalCap).map {
            (chunkId: $0.cid, docId: chunkToDoc[$0.cid] ?? "",
             text: chunkText[$0.cid] ?? "", score: $0.score, matchedBy: $0.by)
        }
        return ChunkRetrieval(chunks: Array(chunks), ftsHitCount: ftsRank.count,
                              bestFTSBM25: bestFTSBM25,
                              bestVectorScore: bestVecScore, mode: mode, degraded: degraded)
    }

    // MARK: snippets

    /// ≤200 chars of RAW chunk text centered on the earliest query-token hit
    /// (spec §3.1: 定位匹配的词附近 ≤200 字符). No match (vector-only
    /// document) → the text's first 200 chars.
    static func snippet(_ text: String, tokens: [String], window: Int = 200) -> String {
        guard !text.isEmpty else { return "" }
        let lower = text.lowercased()
        var start: String.Index?
        for t in tokens where !t.isEmpty {
            if let r = lower.range(of: t) {
                if start == nil || r.lowerBound < start! { start = r.lowerBound }
            }
        }
        guard let s = start else { return String(text.prefix(window)) }
        // Window of at most `window` chars with the match centered in it.
        let lo = text.index(s, offsetBy: -(window / 2), limitedBy: text.startIndex)
            ?? text.startIndex
        var hi = lo
        var taken = 0
        while hi != text.endIndex, taken < window {
            hi = text.index(after: hi)
            taken += 1
        }
        return String(text[lo..<hi])
    }

    // MARK: query vector (LRU + usage + budget)

    enum VecError: Error { case budget, failed(String) }

    /// Query vector with LRU + budget + usage accounting. Internal (not
    /// private) so AskService shares the exact same cache/ledger — one
    /// query string is embedded once per model across search AND ask.
    func queryVector(_ query: String, model: String,
                     provider: ModelProvider? = nil) -> Result<[Float], VecError> {
        let key = query + "\u{0}" + model
        vecCacheLock.lock()
        if let i = queryVecCache.firstIndex(where: { $0.key == key }) {
            let v = queryVecCache[i].vec
            queryVecCache.remove(at: i)          // LRU touch
            queryVecCache.append((key, v))
            vecCacheLock.unlock()
            return .success(v)
        }
        vecCacheLock.unlock()
        if gateway.budgetExceeded() { return .failure(.budget) }
        var out: Result<[Float], VecError>?
        let sem = DispatchSemaphore(value: 0)
        (provider ?? gateway.provider("embedding")).embed(texts: [query]) { r in
            defer { sem.signal() }
            switch r {
            case .success(let vs):
                if let v = vs.first { out = .success(v) } else { out = .failure(.failed("empty reply")) }
            case .failure(let e):
                out = .failure(.failed(e.localizedDescription))
            }
        }
        if sem.wait(timeout: .now() + 30) == .timedOut { return .failure(.failed("timeout")) }
        guard let out else { return .failure(.failed("no reply")) }
        if case .success(let v) = out {
            gateway.recordUsage(capability: "embedding", calls: 1, tokens: query.count)
            vecCacheLock.lock()
            // Another thread may have inserted the same key while this one
            // was embedding — keep the first, don't duplicate the entry.
            if !queryVecCache.contains(where: { $0.key == key }) {
                if queryVecCache.count >= queryVecCacheLimit { queryVecCache.removeFirst() }
                queryVecCache.append((key, v))
            }
            vecCacheLock.unlock()
        }
        return out
    }

    // MARK: SQL helpers

    struct DocMeta {
        var title: String; var path: String; var category: String?
        var tags: [String]; var source: String; var createdISO: String; var kind: String
    }

    private func docMeta(_ docId: String) -> DocMeta? {
        var m: DocMeta?
        _ = try? index.db.stmt("""
            SELECT title, path, category, source, created, kind FROM documents WHERE id=?
            """).bind(1, docId).each { row in
                let epoch = row.int(4)
                m = DocMeta(title: row.string(0) ?? "", path: row.string(1) ?? "",
                            category: row.string(2), tags: [],
                            source: row.string(3) ?? "",
                            createdISO: Date(timeIntervalSince1970: Double(epoch))
                                .formatted(date: .abbreviated, time: .shortened),
                            kind: row.string(5) ?? "")
            }
            guard var meta = m else { return nil }
        var tags: [String] = []
        _ = try? index.db.stmt("SELECT tag FROM tags WHERE doc_id=?").bind(1, docId)
            .each { tags.append($0.string(0) ?? "") }
        meta.tags = tags
        return meta
    }

    private func docFilter(_ f: SearchFilters) -> (String, [Any]) {
        var cond: [String] = []
        var vals: [Any] = []
        // Zone exclusion relative to the library root (step 2e fix 6; both
        // the written and symlink-resolved root forms — /tmp is a symlink).
        for zone in ["trash", "archive"] {
            let included = zone == "trash" ? f.includeTrash : f.includeArchive
            guard !included else { continue }
            for p in zonePatterns(zone) {
                cond.append("d.path NOT LIKE ? ESCAPE '\\'")
                vals.append(p)
            }
        }
        if let p = f.categoryPrefix, !p.isEmpty {
            cond.append("d.category LIKE ?"); vals.append(p + "%")
        }
        if !f.tagsAny.isEmpty {
            cond.append("d.id IN (SELECT doc_id FROM tags WHERE tag IN (\(inList(f.tagsAny.count))))")
            vals.append(contentsOf: f.tagsAny)
        }
        if !f.sourceTypes.isEmpty {
            cond.append("d.source_type IN (\(inList(f.sourceTypes.count)))")
            vals.append(contentsOf: f.sourceTypes)
        }
        if let k = f.kind { cond.append("d.kind = ?"); vals.append(k) }
        if let a = f.createdAfter { cond.append("d.created >= ?"); vals.append(Int(a.timeIntervalSince1970)) }
        if let b = f.createdBefore { cond.append("d.created <= ?"); vals.append(Int(b.timeIntervalSince1970)) }
        if let s = f.status { cond.append("d.status = ?"); vals.append(s) }
        return (cond.isEmpty ? "1=1" : cond.joined(separator: " AND "), vals)
    }

    private func inList(_ n: Int) -> String {
        Array(repeating: "?", count: max(n, 1)).joined(separator: ",")
    }

    /// LIKE patterns excluding `root/<zone>/` (escaped, both root forms).
    /// Without a known root the legacy substring pattern is kept — worse
    /// than relative, but only for call sites that do not wire the root.
    private func zonePatterns(_ zone: String) -> [String] {
        guard let root = libraryRoot else { return ["%/\(zone)/%"] }
        return IndexStore.rootBases(root).map {
            IndexStore.escapeLike($0) + "/\(zone)/%"
        }
    }

    private func bindAll(_ stmt: DB.Stmt, _ values: [Any]) -> DB.Stmt {
        var s = stmt
        for (i, v) in values.enumerated() {
            switch v {
            case let v as String: s = s.bind(i + 1, v)
            case let v as Int: s = s.bind(i + 1, v)
            case let v as Double: s = s.bind(i + 1, v)
            default: s = s.bind(i + 1, "\(v)")
            }
        }
        return s
    }
}