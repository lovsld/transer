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
    private var queryVecCache: [(key: String, vec: [Float])] = []
    private let queryVecCacheLimit = 64

    init(index: IndexStore, vectors: ResidentVectorStore, gateway: ModelGateway) {
        self.index = index
        self.vectors = vectors
        self.gateway = gateway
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
        let ftsQ = Tokenizer.ftsQuery(trimmed)
        if !ftsQ.isEmpty {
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
        let embModel = gateway.provider("embedding").model
        if gateway.isConfigured("embedding"), index.hasVectors(model: embModel) {
            switch queryVector(trimmed, model: embModel) {
            case .success(let qv):
                mode = "hybrid"
                var docBest: [String: (score: Float, chunk: Int)] = [:]
                for (cid, score) in vectors.topK(query: qv, k: Self.vectorCandidateCap)
                where chunkToDoc[cid] != nil {
                    let docId = chunkToDoc[cid]!
                    if docBest[docId] == nil || score > docBest[docId]!.score {
                        docBest[docId] = (score, cid)
                    }
                }
                // Strict-filter safety net: masked scan over allowed chunks.
                if docBest.count < Self.vectorCandidateCap, !chunkToDoc.isEmpty {
                    for (cid, score) in vectors.scores(chunkIds: Array(chunkToDoc.keys),
                                                       query: qv, k: Self.vectorCandidateCap * 4)
                    where chunkToDoc[cid] != nil {
                        let docId = chunkToDoc[cid]!
                        if docBest[docId] == nil || score > docBest[docId]!.score {
                            docBest[docId] = (score, cid)
                        }
                    }
                }
                for (docId, v) in docBest.sorted(by: { $0.value.score > $1.value.score })
                    where vecRank.count < Self.vectorCandidateCap {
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

    private func queryVector(_ query: String, model: String) -> Result<[Float], VecError> {
        let key = query + "\u{0}" + model
        if let i = queryVecCache.firstIndex(where: { $0.key == key }) {
            let v = queryVecCache[i].vec
            queryVecCache.remove(at: i)          // LRU touch
            queryVecCache.append((key, v))
            return .success(v)
        }
        if gateway.budgetExceeded() { return .failure(.budget) }
        var out: Result<[Float], VecError>?
        let sem = DispatchSemaphore(value: 0)
        gateway.provider("embedding").embed(texts: [query]) { r in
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
            if queryVecCache.count >= queryVecCacheLimit { queryVecCache.removeFirst() }
            queryVecCache.append((key, v))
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
        if !f.includeTrash { cond.append("d.path NOT LIKE '%/trash/%'") }
        if !f.includeArchive { cond.append("d.path NOT LIKE '%/archive/%'") }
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