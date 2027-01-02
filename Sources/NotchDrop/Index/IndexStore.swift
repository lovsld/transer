import Foundation

/// SQLite index over the Library — a rebuildable cache (files are the source
/// of truth). Schema per DESIGN_RAG.md §3.2: documents / chunks / FTS5
/// (NLTokenizer-pretokenized) / vectors / tags / categories / links /
/// jobs / corrections / usage. Deleting the file and rebuilding from
/// library/+topics/ must reproduce the same documents and search results.
class IndexStore { // non-final: fix4test subclasses setChunks to inject failures
    let db: DB
    /// Library root the indexed paths are relative to (set by the boot/wiring
    /// code). Zone exclusions (trash/, archive/) are computed RELATIVE to
    /// this root — a library that itself lives under a directory named
    /// "archive" or "trash" must not have its documents excluded (step 2e
    /// fix 6: the old `LIKE '%/trash/%'` matched the root's own path).
    var libraryRoot: URL?
    /// Embedding model the vectors in THIS index belong to; vectors of
    /// different models never mix (rebuild on change).
    var embeddingModel: String {
        get {
            var v = ""
            _ = try? db.stmt("SELECT value FROM meta WHERE key='embedding_model'")
                .each { v = $0.string(0) ?? "" }
            return v
        }
        set {
            _ = try? db.stmt("INSERT OR REPLACE INTO meta(key,value) VALUES('embedding_model',?)")
                .bind(1, newValue).run()
        }
    }

    /// S3 review 第 1 轮 必改 2: generic meta read/write — the trash
    /// auto-clean activation stamp (TrashService.cleanActivatedKey) lives
    /// here, alongside embedding_model.
    ///
    /// S3 review 第 2 轮 必改 2: these THROW. Round 1 swallowed write
    /// errors with `try?`, so a failed stamp looked identical to "never
    /// stamped" — and the purge then treated the missing stamp as
    /// distantPast, deleting files whose window it could not verify.
    func metaValue(_ key: String) throws -> String? {
        var v: String?
        try db.stmt("SELECT value FROM meta WHERE key=?")
            .bind(1, key).each { v = $0.string(0) }
        return v
    }

    func setMeta(_ key: String, _ value: String) throws {
        _ = try db.stmt("INSERT OR REPLACE INTO meta(key,value) VALUES(?,?)")
            .bind(1, key).bind(2, value).run()
    }

    /// S3 review 第 2 轮 必改 2: delete a meta key — clearing the
    /// activation stamp when auto-clean is turned off (days back to 0), so
    /// a later re-enable starts a fresh window instead of resuming an old
    /// one.
    func clearMeta(_ key: String) throws {
        _ = try db.stmt("DELETE FROM meta WHERE key=?").bind(1, key).run()
    }

    init(path: String) throws {
        db = try DB(path: path)
        try Self.migrate(db)
    }

    static func migrate(_ db: DB) throws {
        try db.exec("""
        CREATE TABLE IF NOT EXISTS meta(key TEXT PRIMARY KEY, value TEXT);
        CREATE TABLE IF NOT EXISTS documents(
            id TEXT PRIMARY KEY, path TEXT, title TEXT, source_type TEXT, source TEXT,
            created INT, content_hash TEXT, language TEXT, category TEXT,
            status TEXT, generated INT, kind TEXT, enriched_by TEXT,
            embedding_model TEXT, indexed_at INT);
        CREATE TABLE IF NOT EXISTS chunks(
            id INTEGER PRIMARY KEY, doc_id TEXT, ordinal INT, text TEXT, dim INT);
        CREATE VIRTUAL TABLE IF NOT EXISTS chunks_fts USING fts5(
            tokens, doc_id UNINDEXED, chunk_id UNINDEXED);
        CREATE TABLE IF NOT EXISTS vectors(
            chunk_id INTEGER PRIMARY KEY, model TEXT, vec BLOB);
        CREATE TABLE IF NOT EXISTS tags(id INTEGER PRIMARY KEY, doc_id TEXT, tag TEXT);
        CREATE TABLE IF NOT EXISTS categories(id INTEGER PRIMARY KEY, doc_id TEXT, category TEXT);
        CREATE TABLE IF NOT EXISTS links(src TEXT, dst TEXT, kind TEXT);
        CREATE TABLE IF NOT EXISTS jobs(
            id INTEGER PRIMARY KEY, doc_id TEXT, stage TEXT, state TEXT,
            attempts INT, next_at INT, payload TEXT, last_error TEXT);
        CREATE TABLE IF NOT EXISTS corrections(
            id INTEGER PRIMARY KEY, doc_id TEXT, field TEXT, old TEXT, new TEXT, at INT);
        CREATE TABLE IF NOT EXISTS usage(
            day TEXT, capability TEXT, calls INT, tokens INT,
            PRIMARY KEY(day, capability));
        CREATE INDEX IF NOT EXISTS idx_chunks_doc ON chunks(doc_id);
        CREATE INDEX IF NOT EXISTS idx_tags_doc ON tags(doc_id);
        CREATE INDEX IF NOT EXISTS idx_jobs_state ON jobs(state, next_at);
        """)
        // Step 2c (spec §3.4): review metadata. Additive ALTER for indexes
        // created before this step — CREATE TABLE IF NOT EXISTS never touches
        // an existing table, so the columns are added explicitly.
        try addColumn(db, table: "documents", column: "confidence", decl: "REAL")
        try addColumn(db, table: "documents", column: "category_source", decl: "TEXT")
        try addColumn(db, table: "documents", column: "tags_source", decl: "TEXT")
        // Step 2d (spec §3.5): cold-document tracking for archive suggestions.
        try addColumn(db, table: "documents", column: "last_opened", decl: "INT")
        try addColumn(db, table: "documents", column: "hit_count", decl: "INT")
        // Step 2d (spec §3.5): "keep both" decisions on suspected duplicate
        // pairs — user intent, NOT derivable from files, so it survives
        // clearForRebuild (like meta/usage).
        try db.exec("""
        CREATE TABLE IF NOT EXISTS dismissed_pairs(a TEXT, b TEXT, PRIMARY KEY(a, b));
        """)
        // Step 2f fix §2: per-doc mean-vector cache. IndexerService maintains
        // one row per (doc, model) right after its vector-write section;
        // CleanupService loads the rows in batches and computes duplicate
        // similarities with blocked cblas_sgemm — instead of re-aggregating
        // every document (one DB round-trip each) plus a scalar O(n²)·dim
        // loop. updated_at drives incremental recomputation.
        try db.exec("""
        CREATE TABLE IF NOT EXISTS doc_mean_vectors(
            doc_id TEXT, model TEXT, dim INT, vec BLOB, updated_at INT,
            PRIMARY KEY(doc_id, model));
        CREATE INDEX IF NOT EXISTS idx_mean_model_updated ON doc_mean_vectors(model, updated_at);
        """)
    }

    /// ALTER TABLE … ADD COLUMN guarded by PRAGMA table_info (idempotent).
    static func addColumn(_ db: DB, table: String, column: String, decl: String) throws {
        var names: [String] = []
        try db.stmt("PRAGMA table_info(\(table))").each { names.append($0.string(1) ?? "") }
        guard !names.contains(column) else { return }
        try db.exec("ALTER TABLE \(table) ADD COLUMN \(column) \(decl)")
    }

    // MARK: documents

    struct DocRow {
        var id: String
        var path: String
        var title: String
        var sourceType: String
        var contentHash: String
        var status: String
        /// From frontmatter — the file is the source of truth (fix 3).
        var source: String = ""
        var createdISO: String = ""
    }

    /// ISO-8601 → epoch seconds (0 when unparseable).
    static func epoch(_ iso: String) -> Int {
        let f = ISO8601DateFormatter()
        return Int(f.date(from: iso)?.timeIntervalSince1970 ?? 0)
    }

    /// Step 2c: `confidence`/`categorySource`/`tagsSource` default so
    /// pre-2c call sites keep compiling; the Indexer always passes them
    /// explicitly (user-sourced fields are preserved by the CALLER —
    /// upsert overwrites whatever it is given, per spec §3.4).
    func upsertDocument(_ d: DocRow, category: String?, tags: [String],
                        language: String?, generated: Bool, kind: String,
                        confidence: Double? = nil,
                        categorySource: String = "ai", tagsSource: String = "ai") throws {
        try db.transaction { db in
            try db.stmt("""
            INSERT INTO documents(id,path,title,source_type,source,created,content_hash,
                language,category,status,generated,kind,enriched_by,embedding_model,indexed_at,
                confidence,category_source,tags_source)
            VALUES(?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?)
            ON CONFLICT(id) DO UPDATE SET path=excluded.path, title=excluded.title,
                source_type=excluded.source_type, source=excluded.source,
                content_hash=excluded.content_hash, language=excluded.language,
                category=excluded.category, status=excluded.status,
                generated=excluded.generated, kind=excluded.kind,
                enriched_by=excluded.enriched_by, embedding_model=excluded.embedding_model,
                indexed_at=excluded.indexed_at, confidence=excluded.confidence,
                category_source=excluded.category_source, tags_source=excluded.tags_source
            """)
            .bind(1, d.id).bind(2, d.path).bind(3, d.title).bind(4, d.sourceType)
            .bind(5, d.source).bind(6, Self.epoch(d.createdISO))
            .bind(7, d.contentHash).bind(8, language).bind(9, category)
            .bind(10, d.status).bind(11, generated ? 1 : 0).bind(12, kind)
            .bind(13, "").bind(14, embeddingModel).bind(15, Int(Date().timeIntervalSince1970))
            .bind(16, confidence).bind(17, categorySource).bind(18, tagsSource)
            .run()
            try db.stmt("DELETE FROM tags WHERE doc_id=?").bind(1, d.id).run()
            for t in tags {
                try db.stmt("INSERT INTO tags(doc_id,tag) VALUES(?,?)")
                    .bind(1, d.id).bind(2, t).run()
            }
        }
    }

    func deleteDocument(id: String) throws {
        try db.transaction { db in
            // S1: vectors FIRST — the old order deleted chunks first, so the
            // vectors subquery (SELECT id FROM chunks WHERE doc_id=?) always
            // came up empty and left orphan rows behind. Chunk ids are
            // recycled by SQLite, so a residue could later attach to a
            // DIFFERENT document's chunk and pollute its vector search.
            try db.stmt("""
            DELETE FROM vectors WHERE chunk_id IN (SELECT id FROM chunks WHERE doc_id=?)
            """).bind(1, id).run()
            // §2: the mean row goes with the document's vectors.
            try db.stmt("DELETE FROM doc_mean_vectors WHERE doc_id=?").bind(1, id).run()
            try db.stmt("DELETE FROM documents WHERE id=?").bind(1, id).run()
            try db.stmt("DELETE FROM chunks WHERE doc_id=?").bind(1, id).run()
            try db.stmt("DELETE FROM chunks_fts WHERE doc_id=?").bind(1, id).run()
            try db.stmt("DELETE FROM tags WHERE doc_id=?").bind(1, id).run()
            try db.stmt("DELETE FROM links WHERE src=? OR dst=?").bind(1, id).bind(2, id).run()
        }
    }

    func documentCount() -> Int {
        var n = 0
        _ = try? db.stmt("SELECT COUNT(*) FROM documents").each { n = $0.int(0) }
        return n
    }

    func allDocumentIds() -> [String] {
        var out: [String] = []
        _ = try? db.stmt("SELECT id FROM documents ORDER BY id").each { out.append($0.string(0) ?? "") }
        return out
    }

    func documentPath(_ id: String) -> String? {
        var path: String?
        _ = try? db.stmt("SELECT path FROM documents WHERE id=?")
            .bind(1, id).each { path = $0.string(0) }
        return path
    }

    func documentTitle(_ id: String) -> String? {
        var title: String?
        _ = try? db.stmt("SELECT title FROM documents WHERE id=?")
            .bind(1, id).each { title = $0.string(0) }
        return title
    }

    // MARK: zone filtering (step 2e fix 6)

    /// Escapes a string for use inside a LIKE pattern (`%`, `_`, `\`).
    static func escapeLike(_ s: String) -> String {
        s.replacingOccurrences(of: "\\", with: "\\\\")
         .replacingOccurrences(of: "%", with: "\\%")
         .replacingOccurrences(of: "_", with: "\\_")
    }

    /// SQL condition + bound values that EXCLUDE documents whose path lies
    /// directly under `root/trash/` or `root/archive/` (relative to the
    /// library root — not a substring match anywhere in the path). `column`
    /// is the SQL expression for the path (e.g. "d.path" or "path").
    /// `root == nil` → no exclusion ("1=1"): the zone is unknown, so every
    /// document is visible rather than silently dropped.
    static func zoneExclusion(column: String, root: URL?) -> (sql: String, vals: [String]) {
        guard let root else { return ("1=1", []) }
        var conds: [String] = []
        var vals: [String] = []
        for base in rootBases(root) {
            conds.append("\(column) LIKE ? ESCAPE '\\'")
            vals.append(escapeLike(base) + "/trash/%")
            conds.append("\(column) LIKE ? ESCAPE '\\'")
            vals.append(escapeLike(base) + "/archive/%")
        }
        return ("NOT (\(conds.joined(separator: " OR ")))", vals)
    }

    /// The root's path as both written and symlink-resolved: /tmp is a
    /// symlink to /private/tmp on macOS and file moves land in the DB with
    /// the RESOLVED path, so zone prefixes must match either form.
    static func rootBases(_ root: URL) -> [String] {
        var bases = [root.path]
        // URL.resolvingSymlinksInPath does NOT resolve /tmp on this SDK —
        // realpath does, and file moves land in the DB with the resolved
        // path (/private/tmp/…).
        var buf = [Int8](repeating: 0, count: 4096)
        if realpath(root.path, &buf) != nil {
            let resolved = String(cString: buf)
            if !bases.contains(resolved) { bases.append(resolved) }
        }
        return bases.map { $0.hasSuffix("/") ? String($0.dropLast()) : $0 }
    }

    /// True when `path` lies directly under `root/<zone>/`.
    static func pathInZone(_ path: String, root: URL, zone: String) -> Bool {
        rootBases(root).contains { path.hasPrefix($0 + "/\(zone)/") }
    }

    /// Browse list for the empty-query document browser (step 2e fix 5: the
    /// raw SQL used to live in the view model). Trash/archive documents are
    /// excluded relative to `libraryRoot`. Ordered by indexed_at DESC — the
    /// same order across pages, so pagination appends without duplicates.
    func browseDocuments(offset: Int, limit: Int) -> [(id: String, title: String)] {
        let (zoneSQL, zoneVals) = Self.zoneExclusion(column: "d.path", root: libraryRoot)
        var out: [(String, String)] = []
        _ = try? db.stmt("""
        SELECT d.id, d.title FROM documents d WHERE \(zoneSQL)
        ORDER BY d.indexed_at DESC, d.id DESC LIMIT ? OFFSET ?
        """).bindAll(zoneVals)
            .bind(1 + zoneVals.count, limit).bind(2 + zoneVals.count, offset)
            .each { out.append(($0.string(0) ?? "", $0.string(1) ?? "")) }
        return out
    }

    /// Total browsable documents (zone-excluded like `browseDocuments`).
    func browseCount() -> Int {
        let (zoneSQL, zoneVals) = Self.zoneExclusion(column: "d.path", root: libraryRoot)
        var n = 0
        _ = try? db.stmt("SELECT COUNT(*) FROM documents d WHERE \(zoneSQL)")
            .bindAll(zoneVals).each { n = $0.int(0) }
        return n
    }

    // MARK: failed jobs (sidebar count + the 2f failure view)

    /// Distinct documents whose newest process job ended 'failed'.
    func failedJobCount() -> Int {
        var n = 0
        _ = try? db.stmt("SELECT COUNT(DISTINCT doc_id) FROM jobs WHERE state='failed'")
            .each { n = $0.int(0) }
        return n
    }

    struct FailedJob {
        var id: Int
        var docId: String
        var stage: String
        var lastError: String
    }

    func failedJobs(limit: Int = 100) -> [FailedJob] {
        var out: [FailedJob] = []
        _ = try? db.stmt("""
        SELECT id, doc_id, stage, COALESCE(last_error, '') FROM jobs
        WHERE state='failed' ORDER BY id DESC LIMIT ?
        """).bind(1, limit).each { row in
            out.append(FailedJob(id: row.int(0), docId: row.string(1) ?? "",
                                 stage: row.string(2) ?? "", lastError: row.string(3) ?? ""))
        }
        return out
    }

    /// Retry a failed job: back to pending with a fresh attempt budget.
    /// next_at follows the injectable clock (review: it used Date() while
    /// the scheduler ran on a fake clock — the job never came due).
    ///
    /// S1 review#2 应改 6: a doc that already has an unfinished (pending /
    /// running) job is NOT resurrected here either — retrying one of its two
    /// stale failed rows would otherwise process the same doc twice.
    @discardableResult
    func retryFailedJob(_ id: Int) -> Bool {
        // S1 review#3 小问题: the busy-check and the UPDATE are ONE critical
        // section. As two separate statements another thread could insert a
        // pending/running job for the same document in between, and the
        // retry would then process that document twice.
        var ok = false
        db.critical {
            var busy = false
            _ = try? db.stmt("""
                SELECT EXISTS(SELECT 1 FROM jobs
                              WHERE doc_id=(SELECT doc_id FROM jobs WHERE id=?)
                                AND state IN ('pending','running') AND id<>?)
                """).bind(1, id).bind(2, id).each { busy = $0.int(0) != 0 }
            guard !busy else { return }
            let n = (try? db.stmt("""
            UPDATE jobs SET state='pending', attempts=0, next_at=?, last_error=''
            WHERE id=? AND state='failed'
            """).bind(1, nowEpoch()).bind(2, id).run()) ?? 0
            ok = n > 0
        }
        return ok
    }

    // MARK: chunks + FTS

    /// Replace a document's chunks; `texts` become FTS rows (pretokenized).
    func setChunks(docId: String, texts: [String], vectors: [Data] = []) throws {
        try db.transaction { db in
            let old = try db.stmt("SELECT id FROM chunks WHERE doc_id=?").bind(1, docId)
            var oldIds: [Int] = []
            try old.each { oldIds.append($0.int(0)) }
            try db.stmt("DELETE FROM chunks WHERE doc_id=?").bind(1, docId).run()
            try db.stmt("DELETE FROM chunks_fts WHERE doc_id=?").bind(1, docId).run()
            for cid in oldIds {
                try db.stmt("DELETE FROM vectors WHERE chunk_id=?").bind(1, cid).run()
            }
            // §2: a re-index wipes the vectors — the mean row is stale until
            // IndexerService refreshes it after the embed section.
            try db.stmt("DELETE FROM doc_mean_vectors WHERE doc_id=?").bind(1, docId).run()
            for (i, text) in texts.enumerated() {
                try db.stmt("INSERT INTO chunks(doc_id,ordinal,text,dim) VALUES(?,?,?,?)")
                    .bind(1, docId).bind(2, i).bind(3, text).bind(4, 0).run()
                let chunkId = db.lastInsertRowId
                try db.stmt("INSERT INTO chunks_fts(tokens,doc_id,chunk_id) VALUES(?,?,?)")
                    .bind(1, Tokenizer.ftsValue(text)).bind(2, docId).bind(3, chunkId).run()
            }
            for (i, vec) in vectors.enumerated() where i < texts.count {
                let cid = try db.stmt("SELECT id FROM chunks WHERE doc_id=? AND ordinal=?")
                    .bind(1, docId).bind(2, i)
                var id = 0
                try cid.each { id = $0.int(0) }
                try db.stmt("INSERT OR REPLACE INTO vectors(chunk_id,model,vec) VALUES(?,?,?)")
                    .bind(1, id).bind(2, embeddingModel).bind(3, vec).run()
            }
        }
    }

    /// Do vectors for `model` exist in this index? SearchService only goes
    /// hybrid when they do (spec §3.1: "embeddings configured AND the index
    /// has vectors for the current model").
    func hasVectors(model: String) -> Bool {
        var n = false
        _ = try? db.stmt("SELECT EXISTS(SELECT 1 FROM vectors WHERE model=?)")
            .bind(1, model).each { n = $0.int(0) != 0 }
        return n
    }

    struct SearchHit { var docId: String; var chunkId: Int; var score: Double }

    /// FTS5 search; the query is NLTokenizer-pretokenized and OR-ed, ranked
    /// by bm25. Empty query → empty result.
    func search(_ query: String, limit: Int = 20) throws -> [SearchHit] {
        let q = Tokenizer.ftsQuery(query)
        guard !q.isEmpty else { return [] }
        var out: [SearchHit] = []
        try db.stmt("""
        SELECT doc_id, chunk_id, bm25(chunks_fts) AS score FROM chunks_fts
        WHERE chunks_fts MATCH ? ORDER BY score LIMIT ?
        """).bind(1, q).bind(2, limit).each { row in
            out.append(SearchHit(docId: row.string(0) ?? "", chunkId: row.int(1),
                                 score: row.double(2)))
        }
        return out
    }

    // MARK: jobs (persistent queue — crash-safe across convert/enrich/embed)

    /// S1: injectable epoch clock for job scheduling — the scheduler's
    /// fake-clock tests advance this instead of wall time.
    var nowEpoch: () -> Int = { Int(Date().timeIntervalSince1970) }

    struct Job { var id: Int; var docId: String; var stage: String; var payload: String? }

    /// S1 review#2 小问题: throws instead of swallowing — when the disk is
    /// full the new file must surface the failure (and get a delayed retry),
    /// not vanish silently.
    func enqueueJob(docId: String, stage: String, payload: String? = nil) throws {
        try db.stmt("INSERT INTO jobs(doc_id,stage,state,attempts,next_at,payload) VALUES(?,?,?,0,?,?)")
            .bind(1, docId).bind(2, stage).bind(3, "pending")
            .bind(4, nowEpoch()).bind(5, payload).run()
    }

    /// S4 review 第 1 轮 必改 1：确认更换嵌入模型后，必须真的重建。
    /// process 阶段的任务只为「刚拖入 / 刚扫描到」的文档排——已入库的文档
    /// 没有任务，换模型后不会重新嵌入，旧文档从向量检索里消失。这里给每个
    /// 缺目标模型向量的已入库文档排一个 process 任务（payload nil：process
    /// 走已记录路径读文件）。任务进的是同一张持久 jobs 表：重启不丢、受每日
    /// 预算限制（调度器到预算即暂停）、失败照常重试。已有目标模型向量的文档
    /// 和已有 pending/running 任务的文档跳过，重复调用不会堆重复任务。
    @discardableResult
    func enqueueReembedJobs(forModel model: String) throws -> Int {
        guard !model.isEmpty else { return 0 }
        var ids: [String] = []
        try db.stmt("""
        SELECT DISTINCT c.doc_id FROM chunks c
        WHERE NOT EXISTS (
            SELECT 1 FROM chunks c2 JOIN vectors v ON v.chunk_id = c2.id
            WHERE c2.doc_id = c.doc_id AND v.model = ?)
          AND c.doc_id NOT IN (
            SELECT doc_id FROM jobs
            WHERE stage = 'process' AND state IN ('pending', 'running'))
        """).bind(1, model).each { ids.append($0.string(0) ?? "") }
        try db.transaction { db in
            let payload: String? = nil
            for id in ids {
                try db.stmt("INSERT INTO jobs(doc_id,stage,state,attempts,next_at,payload) VALUES(?,?,?,0,?,?)")
                    .bind(1, id).bind(2, "process").bind(3, "pending")
                    .bind(4, nowEpoch()).bind(5, payload).run()
            }
        }
        return ids.count
    }

    /// S1 review#3: throws instead of swallowing — a failed transaction
    /// returns NO jobs (the old `try?` handed back the SELECT-phase rows
    /// even when the claim UPDATE rolled back, so the same job ran again
    /// with next_at untouched: an unpaced spin).
    func claimJobs(stage: String, limit: Int) throws -> [Job] {
        var out: [Job] = []
        let now = nowEpoch()
        try db.transaction { db in
            try db.stmt("""
            SELECT id,doc_id,stage,payload FROM jobs
            WHERE stage=? AND state IN ('pending','running') AND next_at<=?
            ORDER BY id LIMIT ?
            """).bind(1, stage).bind(2, now).bind(3, limit).each { row in
                out.append(Job(id: row.int(0), docId: row.string(1) ?? "",
                               stage: row.string(2) ?? "", payload: row.string(3)))
            }
            for j in out {
                try db.stmt("UPDATE jobs SET state='running', attempts=attempts+1 WHERE id=?")
                    .bind(1, j.id).run()
            }
        }
        return out
    }

    func completeJob(_ id: Int) throws {
        try db.transaction { db in
            try db.stmt("UPDATE jobs SET state='done' WHERE id=?").bind(1, id).run()
            // Review #2: a successful run clears the doc's older failed
            // records — they must not linger in the failure list.
            try db.stmt("""
                DELETE FROM jobs WHERE state='failed' AND doc_id=
                    (SELECT doc_id FROM jobs WHERE id=?)
                """).bind(1, id).run()
        }
    }

    /// Review #2: the settings-change event resurrects failed jobs ONCE
    /// (the user's per-job retry stays retryFailedJob). Returns the count.
    ///
    /// S1 review#2 应改 6: the old version resurrected EVERY failed row, so a
    /// doc left two stale failed rows by an older build was processed twice.
    /// Now at most one row per doc (the newest failure, MAX(id)), and only
    /// when the doc has no unfinished (pending/running) job already.
    @discardableResult
    func resurrectFailedJobs() -> Int {
        (try? db.stmt("""
            UPDATE jobs SET state='pending', attempts=0, next_at=?, last_error=''
            WHERE id IN (
                SELECT MAX(id) FROM jobs
                WHERE state='failed'
                  AND doc_id NOT IN (
                      SELECT doc_id FROM jobs WHERE state IN ('pending','running'))
                GROUP BY doc_id
            )
            """).bind(1, nowEpoch()).run()) ?? 0
    }

    /// S1: the earliest next_at among queued jobs for the stage — the
    /// scheduler's wake time. nil when nothing is queued.
    func earliestNextAt(stage: String) -> Int? {
        var v: Int?
        _ = try? db.stmt("""
            SELECT MIN(next_at) FROM jobs WHERE stage=? AND state IN ('pending','running')
            """).bind(1, stage).each { row in
            v = row.optional(0) { _ in row.int(0) }
        }
        return v
    }

    /// S3 item 5: how many jobs are still queued for the stage. `run(limit:)`
    /// stops at the limit and leaves the rest pending, so a caller that must
    /// drain the queue needs this to know when it is done.
    func pendingCount(stage: String) -> Int {
        var n = 0
        _ = try? db.stmt("SELECT COUNT(*) FROM jobs WHERE stage=? AND state IN ('pending','running')")
            .bind(1, stage).each { n = $0.int(0) }
        return n
    }

    /// Single source of truth for the job attempt budget (fix 4 / step 0):
    /// IndexerService degrades on the same count retryOrFail fails on.
    static let defaultMaxAttempts = 5

    /// Failure with exponential backoff; after `maxAttempts` → 'failed'
    /// (user decides; never an infinite retry loop). The reason lands in
    /// jobs.last_error for the failure UI (fix 4).
    func retryOrFail(_ id: Int, reason: String = "",
                     maxAttempts: Int = IndexStore.defaultMaxAttempts) throws {
        var attempts = 0
        try db.stmt("SELECT attempts FROM jobs WHERE id=?").bind(1, id).each { attempts = $0.int(0) }
        if attempts >= maxAttempts {
            try db.stmt("UPDATE jobs SET state='failed', last_error=? WHERE id=?")
                .bind(1, reason).bind(2, id).run()
        } else {
            let delay = min(3600, 30 * (1 << min(attempts, 6)))
            try db.stmt("UPDATE jobs SET state='pending', next_at=?, last_error=? WHERE id=?")
                .bind(1, nowEpoch() + delay).bind(2, reason).bind(3, id).run()
        }
    }

    /// S3 item 3: requeue a job whose file could not be read RIGHT NOW —
    /// permission denied, missing/unmounted directory, iCloud placeholder.
    ///
    /// Not `retryOrFail`: that spends one of the five attempts and caps the
    /// backoff at 3600 s, so an unmounted volume burns the whole budget in
    /// about an hour and then parks the job in 'failed' until the user clicks
    /// retry. This gives the attempt back (`claimJobs` incremented it before
    /// `process` ran) and waits a day, so a file that comes back is indexed
    /// and a file that does not is retried daily instead of forever.
    func requeueJob(_ id: Int, reason: String = "", delay: Int = 86400) throws {
        try db.stmt("UPDATE jobs SET state='pending', attempts=MAX(attempts-1,0), "
            + "next_at=?, last_error=? WHERE id=?")
            .bind(1, nowEpoch() + delay).bind(2, reason).bind(3, id).run()
    }

    /// Final failure WITHOUT backoff: the work is already finished in its
    /// degraded form (step 0) and the job stays 'failed' with the reason so
    /// the failure UI shows it and a later sweepInbox can re-enqueue it.
    func markFailed(_ id: Int, reason: String = "") throws {
        try db.stmt("UPDATE jobs SET state='failed', last_error=? WHERE id=?")
            .bind(1, reason).bind(2, id).run()
    }

    func lastError(_ id: Int) -> String? {
        var s: String?
        _ = try? db.stmt("SELECT last_error FROM jobs WHERE id=?").bind(1, id).each { s = $0.string(0) }
        return s
    }

    func jobState(docId: String, stage: String) -> String? {
        var s: String?
        _ = try? db.stmt("SELECT state FROM jobs WHERE doc_id=? AND stage=? ORDER BY id DESC LIMIT 1")
            .bind(1, docId).bind(2, stage).each { s = $0.string(0) }
        return s
    }

    /// Step 2d.6 A: cancel a document's pending/running process jobs — the
    /// user deleted the file. Canceled jobs are never claimed again
    /// (claimJobs only takes pending/running) and IndexerService.process
    /// aborts cleanly when it finds ITS job canceled. Returns how many were
    /// canceled.
    @discardableResult
    func cancelJobs(docId: String, stage: String) -> Int {
        (try? db.stmt("""
        UPDATE jobs SET state='canceled'
        WHERE doc_id=? AND stage=? AND state IN ('pending','running')
        """).bind(1, docId).bind(2, stage).run()) ?? 0
    }

    /// State of one specific job by id (process aborts on 'canceled';
    /// nil = no such job).
    func jobStateById(_ id: Int) -> String? {
        var s: String?
        _ = try? db.stmt("SELECT state FROM jobs WHERE id=?").bind(1, id).each { s = $0.string(0) }
        return s
    }

    // MARK: cold-document tracking (step 2d, spec §3.5)

    /// A document was opened/read: bump hit_count, stamp last_opened. The
    /// cleanup suggestions use these to tell cold docs from live ones.
    func recordOpen(docId: String) {
        _ = try? db.stmt("""
        UPDATE documents SET hit_count=COALESCE(hit_count,0)+1, last_opened=? WHERE id=?
        """).bind(1, Int(Date().timeIntervalSince1970)).bind(2, docId).run()
    }

    // MARK: dismissed duplicate pairs (step 2d, spec §3.5)

    /// "Keep both" — the pair never shows up in duplicate suggestions again.
    /// Order-insensitive: stored with a < b.
    func dismissPair(_ a: String, _ b: String) {
        let (x, y) = a < b ? (a, b) : (b, a)
        _ = try? db.stmt("INSERT OR IGNORE INTO dismissed_pairs(a,b) VALUES(?,?)")
            .bind(1, x).bind(2, y).run()
    }

    func isDismissed(_ a: String, _ b: String) -> Bool {
        let (x, y) = a < b ? (a, b) : (b, a)
        var n = false
        _ = try? db.stmt("SELECT EXISTS(SELECT 1 FROM dismissed_pairs WHERE a=? AND b=?)")
            .bind(1, x).bind(2, y).each { n = $0.int(0) != 0 }
        return n
    }

    // MARK: corrections / usage

    func recordCorrection(docId: String, field: String, old: String, new: String) {
        _ = try? db.stmt("INSERT INTO corrections(doc_id,field,old,new,at) VALUES(?,?,?,?,?)")
            .bind(1, docId).bind(2, field).bind(3, old).bind(4, new)
            .bind(5, Int(Date().timeIntervalSince1970)).run()
    }

    /// Corrections drive the enrichment prompt: recent (field, old→new)
    /// pairs become few-shot examples so classification learns the user.
    func recentCorrections(field: String, limit: Int = 5) -> [(old: String, new: String)] {
        var out: [(String, String)] = []
        _ = try? db.stmt("SELECT old,new FROM corrections WHERE field=? ORDER BY id DESC LIMIT ?")
            .bind(1, field).bind(2, limit).each { out.append(($0.string(0) ?? "", $0.string(1) ?? "")) }
        return out
    }

    func addUsage(capability: String, calls: Int, tokens: Int) {
        let day = Self.dayString()
        _ = try? db.stmt("""
        INSERT INTO usage(day,capability,calls,tokens) VALUES(?,?,?,?)
        ON CONFLICT(day,capability) DO UPDATE SET calls=calls+excluded.calls,
            tokens=tokens+excluded.tokens
        """).bind(1, day).bind(2, capability).bind(3, calls).bind(4, tokens).run()
    }

    func usageToday(capability: String) -> (calls: Int, tokens: Int) {
        var c = (0, 0)
        _ = try? db.stmt("SELECT calls,tokens FROM usage WHERE day=? AND capability=?")
            .bind(1, Self.dayString()).bind(2, capability).each { c = ($0.int(0), $0.int(1)) }
        return c
    }

    static func dayString(_ date: Date = Date()) -> String {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd"
        return f.string(from: date)
    }

    /// Drop everything except meta — the "rebuild from files" entry point.
    ///
    /// S3 item 5: `corrections` is NO LONGER cleared here. It holds the user's
    /// edits to AI-generated fields, which are never written back to the .md
    /// file, so a rebuild used to destroy them and nothing could put them
    /// back. `dismissed_pairs`, `usage` and `meta` already survived;
    /// `doc_mean_vectors` is a cache the indexer recomputes, so it stays
    /// cleared.
    func clearForRebuild() throws {
        try db.transaction { db in
            for t in ["documents", "chunks", "chunks_fts", "vectors", "tags",
                      "categories", "links", "doc_mean_vectors"] {
                try db.exec("DELETE FROM \(t)")
            }
        }
    }

    /// S3 item 5: the per-document state that lives ONLY in the index and is
    /// therefore destroyed by `DELETE FROM documents`. Snapshot before the
    /// clear, restore after the rebuild's upserts.
    struct RebuildKeep {
        var counters: [(id: String, lastOpened: Int?, hitCount: Int?)] = []
    }

    func snapshotForRebuild() throws -> RebuildKeep {
        var keep = RebuildKeep()
        try db.stmt("SELECT id, last_opened, hit_count FROM documents")
            .each { keep.counters.append(($0.string(0) ?? "", $0.intOrNull(1), $0.intOrNull(2))) }
        return keep
    }

    /// Put the snapshot back AFTER the rebuild's upserts have created the
    /// rows. COALESCE keeps a value the rebuild itself wrote if the document
    /// was re-indexed with a newer one; a document the rebuild never saw keeps
    /// its history for the next time it does.
    func restoreAfterRebuild(_ keep: RebuildKeep) throws {
        try db.transaction { db in
            for k in keep.counters {
                try db.stmt("UPDATE documents SET last_opened=COALESCE(?, last_opened), "
                    + "hit_count=COALESCE(?, hit_count) WHERE id=?")
                    .bind(1, k.lastOpened).bind(2, k.hitCount).bind(3, k.id).run()
            }
        }
    }

    // MARK: document mean-vector cache (step 2f fix §2)

    /// S1: remove vector rows whose chunk no longer exists (residue the old
    /// deleteDocument order left behind, plus never-referenced rows). Run at
    /// startup BEFORE the resident matrix loads, so the matrix never sees
    /// them. Returns the number removed.
    func cleanupOrphanVectors() throws -> Int {
        var removed = 0
        try db.transaction { db in
            removed = try db.stmt("""
                DELETE FROM vectors WHERE chunk_id NOT IN (SELECT id FROM chunks)
                """).run()
        }
        return removed
    }

    /// Aggregate a document's chunk vectors for `model` into one mean row
    /// (upsert), or drop the row when the document has no vectors. One short
    /// critical section per document — IndexerService calls this right after
    /// its vector-write section; the legacy backfill calls it per missing doc.
    func refreshMeanVector(docId: String, model: String) throws {
        try db.critical {
            var sums: [Float]?
            var n = 0
            try db.stmt("""
                SELECT v.vec FROM vectors v JOIN chunks c ON c.id = v.chunk_id
                WHERE c.doc_id=? AND v.model=?
                """).bind(1, docId).bind(2, model).each { row in
                    guard let blob = row.data(0) else { return }
                    let vec = EmbeddingCache.decode(blob, dim: blob.count / 4)
                    if sums == nil { sums = [Float](repeating: 0, count: vec.count) }
                    for (i, x) in vec.enumerated() where i < sums!.count { sums![i] += x }
                    n += 1
                }
            guard let s = sums, n > 0 else {
                try db.stmt("DELETE FROM doc_mean_vectors WHERE doc_id=? AND model=?")
                    .bind(1, docId).bind(2, model).run()
                return
            }
            let mean = s.map { $0 / Float(n) }
            try db.stmt("""
                INSERT OR REPLACE INTO doc_mean_vectors(doc_id,model,dim,vec,updated_at)
                VALUES(?,?,?,?,?)
                """).bind(1, docId).bind(2, model).bind(3, mean.count)
                .bind(4, EmbeddingCache.encode(mean))
                .bind(5, Int(Date().timeIntervalSince1970)).run()
        }
    }

    /// Mean rows for `model`, paginated by doc_id — batched short critical
    /// sections, so a 10k-row load never holds the DB lock for seconds.
    func meanRowsPage(model: String, afterId: String, limit: Int)
        -> [(docId: String, vec: Data, updatedAt: Int)] {
        var out: [(docId: String, vec: Data, updatedAt: Int)] = []
        _ = try? db.stmt("""
            SELECT doc_id, vec, updated_at FROM doc_mean_vectors
            WHERE model=? AND doc_id > ? ORDER BY doc_id LIMIT ?
            """).bind(1, model).bind(2, afterId).bind(3, limit).each { row in
                guard let blob = row.data(1) else { return }
                out.append((row.string(0) ?? "", blob, row.int(2)))
            }
        return out
    }

    /// doc_ids whose mean row for `model` changed since `since` (updated_at
    /// watermark) — the incremental duplicate rebuild input.
    func changedMeanRowIds(model: String, since: Int) -> [String] {
        var out: [String] = []
        _ = try? db.stmt("""
            SELECT doc_id FROM doc_mean_vectors
            WHERE model=? AND updated_at > ? ORDER BY doc_id
            """).bind(1, model).bind(2, since).each { out.append($0.string(0) ?? "") }
        return out
    }

    /// Highest updated_at across the model's mean rows — the cheap staleness
    /// probe behind the sidebar duplicates count.
    func meanWatermark(model: String) -> Int {
        var w = 0
        _ = try? db.stmt("SELECT COALESCE(MAX(updated_at),0) FROM doc_mean_vectors WHERE model=?")
            .bind(1, model).each { w = $0.int(0) }
        return w
    }

    /// Active documents that HAVE a mean row for `model` (zone-excluded like
    /// CleanupService.activeDocs). Paired with meanWatermark as the second
    /// staleness probe: archive / trash / merge / restore change this count
    /// without necessarily bumping any updated_at.
    func activeMeanRowCount(model: String, root: URL?) -> Int {
        let (zoneSQL, zoneVals) = IndexStore.zoneExclusion(column: "path", root: root)
        var n = 0
        _ = try? db.stmt("""
            SELECT COUNT(*) FROM documents d
            JOIN doc_mean_vectors m ON m.doc_id = d.id AND m.model = ?
            WHERE d.status='indexed' AND \(zoneSQL)
            """).bind(1, model).bindAll(zoneVals, from: 2).each { n = $0.int(0) }
        return n
    }

    /// Documents that have vectors for `model` but no mean row — the legacy
    /// backfill list (libraries indexed before §2).
    func meanRowsMissingFor(model: String) -> [String] {
        var out: [String] = []
        _ = try? db.stmt("""
            SELECT DISTINCT c.doc_id FROM chunks c JOIN vectors v ON v.chunk_id = c.id
            WHERE v.model=? AND c.doc_id NOT IN
                (SELECT doc_id FROM doc_mean_vectors WHERE model=?)
            """).bind(1, model).bind(2, model).each { out.append($0.string(0) ?? "") }
        return out
    }

    /// Dismissed pairs as normalized "a\0b" keys (dismissPair stores the
    /// (min,max) order) — the batch filter for suggestDuplicates output.
    func dismissedSet() -> Set<String> {
        var out = Set<String>()
        _ = try? db.stmt("SELECT a, b FROM dismissed_pairs").each { row in
            guard let a = row.string(0), let b = row.string(1) else { return }
            out.insert(a < b ? a + "\u{0}" + b : b + "\u{0}" + a)
        }
        return out
    }
}