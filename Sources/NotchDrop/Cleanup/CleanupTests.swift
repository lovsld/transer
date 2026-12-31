import Foundation

/// cleanuptest — spec §5.1 acceptance for step 2d (TrashService,
/// CleanupService, StorageService, NoteService):
/// 1. trash: delete → unsearchable (index + vectors) → restore → searchable
/// 2. injected-clock retention (+29d keeps, +31d purges); empty-trash
///    double confirmation (needsConfirmation → emptied)
/// 3. archive: path synced, excluded by default, includeArchive opts in
/// 4. duplicates: mean-vector cosine pair suggested; keep-both stops it;
///    merge → trash + also_from + dismissed
/// 5. cold docs (last_opened/hit_count via SQL; recordOpen clears)
/// 6. manual note: inbox source_type manual → pipeline → searchable;
///    atomic body edit → incremental reprocess
/// 7. storage stats match disk (tolerance); cache clean lowers the count
///    and the re-cost warning quotes the right chunk number
/// 8. rebuild-index consistency after all ops (dismissed pairs survive)
private final class CleanupStubChat: ModelProvider {
    let capability = "chat"
    var chatCalls = 0
    var categories: [String: String] = [:]
    var baseURL: String { "stub" }
    var model: String { "stub-chat" }
    var isConfigured: Bool { true }
    func chat(messages: [[String: Any]], maxTokens: Int,
              completion: @escaping (Result<ChatReply, Error>) -> Void) {
        chatCalls += 1
        let content = (messages.last?["content"] as? String) ?? ""
        let title = content.components(separatedBy: "title=\"").dropFirst().first?
            .components(separatedBy: "\"").first ?? "T"
        let cat = categories[title] ?? "misc"
        let json = "{\"title\":\"\(title)\",\"summary\":\"s\",\"category\":\"\(cat)\","
            + "\"tags\":[],\"language\":\"zh\"}"
        completion(.success(ChatReply(content: json, calls: 1, tokens: 1)))
    }
    func embed(texts: [String], completion: @escaping (Result<[[Float]], Error>) -> Void) {
        completion(.failure(GatewayError.notConfigured("embedding")))
    }
    func testConnection(completion: @escaping (Result<String, Error>) -> Void) {
        completion(.success("stub"))
    }
}

/// Topic-basis embeddings (dim 8): 数学 → e1, 天文 → e3, 地理 → e4,
/// everything else a deterministic hash vector (never parallel to a basis
/// direction, so unrelated docs never form duplicate pairs).
private final class CleanupStubEmbed: ModelProvider {
    let capability = "embedding"
    var baseURL: String { "stub" }
    var model: String { "stub-embedding" }
    var isConfigured: Bool { true }
    func chat(messages: [[String: Any]], maxTokens: Int,
              completion: @escaping (Result<ChatReply, Error>) -> Void) {
        completion(.failure(GatewayError.notConfigured("chat")))
    }
    func embed(texts: [String], completion: @escaping (Result<[[Float]], Error>) -> Void) {
        completion(.success(texts.map { Self.vector(for: $0) }))
    }
    func testConnection(completion: @escaping (Result<String, Error>) -> Void) {
        completion(.success("stub"))
    }
    static func vector(for text: String) -> [Float] {
        if text.contains("数学") { return [1, 0, 0, 0, 0, 0, 0, 0] }
        if text.contains("天文") { return [0, 0, 1, 0, 0, 0, 0, 0] }
        if text.contains("地理") { return [0, 0, 0, 1, 0, 0, 0, 0] }
        var h: UInt64 = 1469598103934665603
        for b in text.utf8 { h = (h ^ UInt64(b)) &* 1099511628211 }
        var v = (0..<8).map { i in Float((h >> UInt64(i * 5)) & 15) - 7 }
        if v.allSatisfy({ $0 == 0 }) { v[1] = 1 }
        return v
    }
}

func runCleanuptest() throws -> Int32 {
    var fails = 0
    func check(_ name: String, _ cond: Bool) {
        print("\(cond ? "ok  " : "FAIL") \(name)")
        if !cond { fails += 1 }
    }

    // MARK: corpus through the real pipeline

    let root = URL(fileURLWithPath: "/tmp/notchdrop-cleancleanup-lib")
    try? FileManager.default.removeItem(at: root)
    let lib = LibraryStore(root: root)
    try! lib.ensureDirs()
    let idx = try! IndexStore(path: lib.indexDir.appendingPathComponent("index.sqlite").path)
    let embCache = try! EmbeddingCache(path: lib.indexDir.appendingPathComponent("embcache.sqlite").path)

    let chat = CleanupStubChat()
    chat.categories = ["TrashADoc": "生活/杂项", "TrashBDoc": "生活/杂项",
                       "EmptyDoc": "生活/杂项", "ArchiveDoc": "生活/杂项",
                       "DupADoc": "学习/数学", "DupBDoc": "学习/数学",
                       "DupCDoc": "科学/天文", "DupDDoc": "科学/天文",
                       "ColdDoc": "生活/杂项"]
    let emb = CleanupStubEmbed()
    let gw = ModelGateway(usageStore: idx)
    gw.setProvider(chat); gw.setProvider(emb)
    let vs = ResidentVectorStore(model: idx.embeddingModel, dim: 8)
    let indexer = IndexerService(store: lib, index: idx, cache: embCache, gateway: gw, vectors: vs)

    var ids: [String: String] = [:]
    func addDoc(_ key: String, title: String, body: String) {
        let url = try! lib.writeNew(id: ULID.make(), title: title, sourceType: "file",
                                    source: "/src/\(key)", body: Data(body.utf8))
        ids[key] = url.deletingPathExtension().lastPathComponent
            .components(separatedBy: "-").first ?? "?"
    }
    addDoc("ta", title: "TrashADoc", body: "回收 文档 测试 甲")
    addDoc("tb", title: "TrashBDoc", body: "回收 文档 测试 乙")
    addDoc("ee", title: "EmptyDoc", body: "清空 测试 文档 己")
    addDoc("arch", title: "ArchiveDoc", body: "归档 文档 测试 丙")
    addDoc("da", title: "DupADoc", body: "数学 微积分 笔记 版本 甲")
    addDoc("db", title: "DupBDoc", body: "数学 线性代数 笔记 版本 乙")
    addDoc("dc", title: "DupCDoc", body: "天文 星系 观测 记录 丙")
    addDoc("dd", title: "DupDDoc", body: "天文 行星 轨道 计算 丁")
    addDoc("cold", title: "ColdDoc", body: "冷门 文档 测试 戊")

    try indexer.sweepInbox()
    let r0 = indexer.run(limit: 100)
    check("0 pipeline processed all 9", r0.processed == 9)

    // MARK: services under test

    var clock = Date()
    let trash = TrashService(store: lib, index: idx, vectors: vs, retentionDays: 30)
    trash.now = { clock }
    let cleanup = CleanupService(store: lib, index: idx, trash: trash)
    let storage = StorageService(store: lib, index: idx, embCache: embCache)
    let notes = NoteService(store: lib, index: idx)
    let search = SearchService(index: idx, vectors: vs, gateway: gw)

    func hits(_ q: String, _ f: SearchFilters = SearchFilters()) -> Set<String> {
        Set(search.search(query: q, filters: f).hits.map(\.docId))
    }
    func dbPath(_ docId: String) -> String? {
        var path: String?
        _ = try? idx.db.stmt("SELECT path FROM documents WHERE id=?")
            .bind(1, docId).each { path = $0.string(0) }
        return path
    }
    func vectorRows(_ docId: String) -> Int {
        var n = -1
        _ = try? idx.db.stmt("""
        SELECT COUNT(*) FROM vectors v JOIN chunks c ON c.id = v.chunk_id WHERE c.doc_id=?
        """).bind(1, docId).each { n = $0.int(0) }
        return n
    }
    func pairSet(_ pairs: [CleanupService.DuplicatePair]) -> Set<String> {
        Set(pairs.map { p in [p.docIdA, p.docIdB].sorted().joined(separator: "|") })
    }

    // MARK: 1. trash delete → unsearchable → restore → searchable

    check("1 searchable before delete", hits("回收").contains(ids["ta"]!))
    let taPath = dbPath(ids["ta"]!)
    check("1 delete ok", trash.delete(docId: ids["ta"]!))
    let trashedTa = trash.trashList().first { $0.docId == ids["ta"] }
    check("1 trash listing has the item", trashedTa != nil)
    check("1 trash file moved", trashedTa != nil
          && FileManager.default.fileExists(atPath: trashedTa!.trashPath)
          && trashedTa!.trashPath.contains("/trash/"))
    check("1 trashed_from recorded", trashedTa?.trashedFrom == taPath)
    check("1 trashed_at recorded", trashedTa?.trashedAt != nil)
    check("1 fm trashed_from/trashed_at on disk", {
        guard let p = trashedTa?.trashPath, let data = try? Data(contentsOf: URL(fileURLWithPath: p)),
              let fm = Frontmatter.parse(data) else { return false }
        return !(fm.string("trashed_from") ?? "").isEmpty && !(fm.string("trashed_at") ?? "").isEmpty
    }())
    check("1 unsearchable after delete", !hits("回收").contains(ids["ta"]!))
    check("1 index row gone", dbPath(ids["ta"]!) == nil)
    check("1 vectors gone", vectorRows(ids["ta"]!) == 0)
    check("1 restore ok", trash.restore(docId: ids["ta"]!))
    check("1 restore re-enqueued", idx.jobState(docId: ids["ta"]!, stage: "process") != nil)
    let r1 = indexer.run(limit: 10)
    check("1 restore reprocessed", r1.processed == 1)
    check("1 restored file at original path",
          dbPath(ids["ta"]!)?.hasSuffix("-trashadoc.md") == true
          && FileManager.default.fileExists(atPath: dbPath(ids["ta"]!) ?? "/nope"))
    check("1 searchable after restore", hits("回收").contains(ids["ta"]!))

    // MARK: 2. retention (injected clock) + empty-trash double confirm

    check("2 delete tb ok", trash.delete(docId: ids["tb"]!))
    clock = clock.addingTimeInterval(29 * 86400)
    check("2 +29d keeps (retention 30d)", trash.purgeExpired() == 0)
    clock = clock.addingTimeInterval(2 * 86400)   // +31d total
    check("2 +31d purges", trash.purgeExpired() == 1)
    check("2 purged file gone", !trash.trashList().contains { $0.docId == ids["tb"] })
    check("2 delete ee ok", trash.delete(docId: ids["ee"]!))
    if case .needsConfirmation(let n) = trash.emptyTrash(confirmed: false) {
        check("2 empty needs confirmation", n == 1)
    } else {
        check("2 empty needs confirmation", false)
    }
    check("2 trash intact after unconfirmed empty", trash.trashList().count == 1)
    if case .emptied(let n) = trash.emptyTrash(confirmed: true) {
        check("2 emptied count", n == 1)
    } else {
        check("2 emptied count", false)
    }
    check("2 trash empty after confirm", trash.trashList().isEmpty)

    // MARK: 3. archive path sync + search exclusion

    check("3 archive ok", cleanup.archive(docId: ids["arch"]!))
    check("3 file in archive/", dbPath(ids["arch"]!)?.contains("/archive/") == true)
    check("3 search excludes archive by default", !hits("归档").contains(ids["arch"]!))
    var fArch = SearchFilters(); fArch.includeArchive = true
    check("3 includeArchive opts in", hits("归档", fArch).contains(ids["arch"]!))

    // MARK: 4. duplicates: suggest → keep-both → merge

    let dupPairs1 = cleanup.suggestDuplicates()
    check("4 duplicate pairs suggested",
          pairSet(dupPairs1) == ["\(ids["da"]!)|\(ids["db"]!)", "\(ids["dc"]!)|\(ids["dd"]!)"])
    check("4 similarity above threshold",
          dupPairs1.allSatisfy { $0.similarity >= cleanup.duplicateThreshold })
    cleanup.keepBoth(ids["da"]!, ids["db"]!)
    let dupPairs2 = cleanup.suggestDuplicates()
    check("4 keep-both stops the pair",
          pairSet(dupPairs2) == ["\(ids["dc"]!)|\(ids["dd"]!)"])
    check("4 merge ok", cleanup.merge(keepId: ids["dc"]!, trashId: ids["dd"]!))
    check("4 merged doc in trash", trash.trashList().contains { $0.docId == ids["dd"] })
    check("4 merged doc unsearchable", !hits("天文").contains(ids["dd"]!))
    check("4 keeper still searchable", hits("天文").contains(ids["dc"]!))
    check("4 also_from records the merged source", {
        guard let p = dbPath(ids["dc"]!), let data = try? Data(contentsOf: URL(fileURLWithPath: p)),
              let fm = Frontmatter.parse(data) else { return false }
        return fm.list("also_from") == ["/src/dd"]
    }())
    check("4 pair dismissed", idx.isDismissed(ids["dc"]!, ids["dd"]!))
    check("4 no suggestions left", cleanup.suggestDuplicates().isEmpty)
    check("4 merge correction recorded",
          idx.recentCorrections(field: "merge", limit: 10).contains { $0.old == ids["dd"] })

    // MARK: 5. cold documents

    let oldEpoch = Int(Date().addingTimeInterval(-100 * 86400).timeIntervalSince1970)
    _ = try? idx.db.stmt("UPDATE documents SET last_opened=?, hit_count=0 WHERE id=?")
        .bind(1, oldEpoch).bind(2, ids["cold"]!).run()
    let cold1 = cleanup.suggestColdDocs()
    check("5 cold doc suggested", cold1.contains { $0.docId == ids["cold"] })
    check("5 recently indexed doc not cold", !cold1.contains { $0.docId == ids["arch"] })
    idx.recordOpen(docId: ids["cold"]!)
    let cold2 = cleanup.suggestColdDocs()
    check("5 recordOpen clears cold", !cold2.contains { $0.docId == ids["cold"] })
    var hits1 = 0
    _ = try? idx.db.stmt("SELECT hit_count, last_opened FROM documents WHERE id=?")
        .bind(1, ids["cold"]!).each { hits1 = $0.int(0); _ = $0.int(1) }
    check("5 hit_count bumped", hits1 == 1)

    // MARK: 6. manual notes (spec §3.6)

    let noteURL = notes.createNote(title: "ManualNote", markdown: "手工 笔记 内容 己")
    check("6 note written to inbox", noteURL != nil && noteURL?.deletingLastPathComponent().lastPathComponent == "inbox")
    check("6 note source_type manual", {
        guard let u = noteURL, let data = try? Data(contentsOf: u),
              let fm = Frontmatter.parse(data) else { return false }
        return fm.string("source_type") == "manual"
    }())
    let noteId = noteURL?.deletingPathExtension().lastPathComponent
        .components(separatedBy: "-").first ?? "?"
    try indexer.sweepInbox()
    check("6 note processed", indexer.run(limit: 10).processed == 1)
    check("6 note searchable", hits("手工").contains(noteId))
    let editedBody = "手工 笔记 修订 地理"
    check("6 editBody ok", notes.editBody(docId: noteId, newBody: editedBody))
    check("6 content_hash updated", {
        guard let p = dbPath(noteId), let data = try? Data(contentsOf: URL(fileURLWithPath: p)),
              let fm = Frontmatter.parse(data) else { return false }
        return fm.string("content_hash") == LibraryStore.contentHash(Data(editedBody.utf8))
    }())
    check("6 incremental reprocess", indexer.run(limit: 10).processed == 1)
    check("6 edited body searchable", hits("修订").contains(noteId))
    // Lexical-level check: hybrid search keeps every allowed doc as a vector
    // candidate (step 2a design — ranking, not candidate exclusion, decides
    // relevance), so "old body gone" is asserted on the FTS index itself.
    check("6 old body gone from FTS",
          !((try? idx.search("内容")) ?? []).contains { $0.docId == noteId })
    check("6 new body in FTS",
          ((try? idx.search("修订")) ?? []).contains { $0.docId == noteId })

    // MARK: 7. storage stats + cache clean

    let s = storage.stats()
    check("7 doc count", s.docCount == 7)
    check("7 zone counts sum", s.byZone.values.reduce(0, +) == s.docCount)
    check("7 zone split", s.byZone["library"] == 6 && s.byZone["archive"] == 1)
    check("7 by source", s.bySource["manual"] == 1 && (s.bySource["file"] ?? 0) == 6)
    check("7 monthly growth sums", s.monthlyGrowth.values.reduce(0, +) == s.docCount)
    // Independent disk walk of library/ + topics/ (the service sums the same
    // zones; tolerance covers a concurrent write, none expected here).
    var diskBytes = 0
    for dir in [lib.library, lib.topics] {
        if let en = FileManager.default.enumerator(at: dir, includingPropertiesForKeys: [.fileSizeKey, .isRegularFileKey]) {
            for case let u as URL in en {
                let v = try? u.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey])
                if v?.isRegularFile == true { diskBytes += v?.fileSize ?? 0 }
            }
        }
    }
    check("7 libraryBytes match disk (±1KB)", abs(s.libraryBytes - diskBytes) <= 1024)
    check("7 index bytes counted", s.indexBytes > 0)
    check("7 cache bytes counted", s.cacheBytes > 0)
    check("7 emb cache populated", s.embCacheEntries > 0)
    check("7 chunks to reembed > 0", s.chunksToReembed > 0)
    let warn = Strings.cacheCleanWarning(s.chunksToReembed)
    check("7 re-cost warning quotes chunk count", warn.contains("\(s.chunksToReembed)") && !warn.isEmpty)
    let (cleared, reembed) = storage.cleanEmbeddingCache(model: idx.embeddingModel)
    check("7 cache cleared", cleared == s.embCacheEntries && cleared > 0)
    check("7 reembed count matches warning", reembed == s.chunksToReembed)
    check("7 stats show empty cache", storage.stats().embCacheEntries == 0)

    // MARK: 8. rebuild consistency after all ops

    try! idx.clearForRebuild()
    check("8 index cleared", idx.documentCount() == 0)
    for dir in [lib.library, lib.inbox, lib.archiveDir] {
        guard let en = FileManager.default.enumerator(at: dir, includingPropertiesForKeys: nil) else { continue }
        for case let f as URL in en where f.pathExtension == "md" {
            guard let data = try? Data(contentsOf: f), let fm = Frontmatter.parse(data),
                  let id = fm.string("id") else { continue }
            try idx.enqueueJob(docId: id, stage: "process", payload: f.path)
        }
    }
    let r8 = indexer.run(limit: 100)
    check("8 rebuilt 7 docs", r8.processed == 7)
    check("8 doc count consistent", idx.documentCount() == 7)
    check("8 dismissed pairs survive rebuild",
          idx.isDismissed(ids["da"]!, ids["db"]!) && idx.isDismissed(ids["dc"]!, ids["dd"]!))
    // Same caveat as §6: exact doc-set assertions go through the FTS index;
    // the hybrid service is checked for recall + mode.
    check("8 search works after rebuild",
          Set(((try? idx.search("数学")) ?? []).map(\.docId)) == Set([ids["da"]!, ids["db"]!]))
    let rHyb = search.search(query: "数学")
    check("8 hybrid recall after rebuild",
          rHyb.mode == "hybrid" && hits("数学").isSuperset(of: [ids["da"]!, ids["db"]!]))
    check("8 archive still excluded after rebuild", !hits("归档").contains(ids["arch"]!))
    var fArch2 = SearchFilters(); fArch2.includeArchive = true
    check("8 archive opt-in after rebuild", hits("归档", fArch2).contains(ids["arch"]!))

    return testSummary("CLEANUPTEST", fails: fails)
}