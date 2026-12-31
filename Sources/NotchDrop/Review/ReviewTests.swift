import Foundation

/// reviewtest — spec §5.1 acceptance for ReviewService + the 2c Indexer
/// changes (step 2c):
/// 1. queue membership: empty category OR confidence < threshold (missing
///    confidence counts as 0) AND category_source != user
/// 2. confirm / batchConfirm pin the document out of the queue
/// 3. changeCategory: frontmatter + index + corrections row; invalid
///    categories refused; changeTags pins tags_source=user
/// 4. the NEXT enrich prompt carries the correction (few-shot hint)
/// 5. user-sourced fields survive forceReclassify re-enrich AND a full
///    rebuild from files (frontmatter is the source of truth)
/// 6. renameCategory: batch, atomic per file, interruptible via
///    shouldContinue, resumable (re-run finishes the remainder), consistent
/// 7. categoryTree counts; rebuild reproduces the same review state
private final class ReviewStubChat: ModelProvider {
    let capability = "chat"
    var chatCalls = 0
    var lastPrompt = ""
    var categories: [String: String] = [:]
    var confidences: [String: Double] = [:]
    var tagsByTitle: [String: [String]] = [:]
    var baseURL: String { "stub" }
    var model: String { "stub-chat" }
    var isConfigured: Bool { true }

    func chat(messages: [[String: Any]], maxTokens: Int,
              completion: @escaping (Result<ChatReply, Error>) -> Void) {
        chatCalls += 1
        lastPrompt = (messages.last?["content"] as? String) ?? ""
        if lastPrompt.contains("title=\"") {   // enrich call from the Indexer
            let title = lastPrompt.components(separatedBy: "title=\"").dropFirst().first?
                .components(separatedBy: "\"").first ?? "T"
            let cat = categories[title] ?? "misc"
            let tags = tagsByTitle[title] ?? []
            let tagJSON = tags.map { "\"\($0)\"" }.joined(separator: ",")
            var json = "{\"title\":\"\(title)\",\"summary\":\"s\",\"category\":\"\(cat)\","
            json += "\"tags\":[\(tagJSON)],\"language\":\"zh\""
            if let c = confidences[title] { json += ",\"confidence\":\(c)" }
            json += "}"
            completion(.success(ChatReply(content: json, calls: 1, tokens: 1)))
            return
        }
        completion(.failure(GatewayError.notConfigured("chat")))
    }
    func embed(texts: [String], completion: @escaping (Result<[[Float]], Error>) -> Void) {
        completion(.failure(GatewayError.notConfigured("embedding")))
    }
    func testConnection(completion: @escaping (Result<String, Error>) -> Void) {
        completion(.success("stub"))
    }
}

/// Embedding provider that reports "not configured": the review pipeline
/// needs no vectors, and this keeps the test off any real settings.json.
private final class ReviewUnconfiguredEmbed: ModelProvider {
    let capability = "embedding"
    var baseURL: String { "" }
    var model: String { "" }
    var isConfigured: Bool { false }
    func chat(messages: [[String: Any]], maxTokens: Int,
              completion: @escaping (Result<ChatReply, Error>) -> Void) {
        completion(.failure(GatewayError.notConfigured("chat")))
    }
    func embed(texts: [String], completion: @escaping (Result<[[Float]], Error>) -> Void) {
        completion(.failure(GatewayError.notConfigured("embedding")))
    }
    func testConnection(completion: @escaping (Result<String, Error>) -> Void) {
        completion(.failure(GatewayError.notConfigured("embedding")))
    }
}

func runReviewtest() throws -> Int32 {
    var fails = 0
    func check(_ name: String, _ cond: Bool) {
        print("\(cond ? "ok  " : "FAIL") \(name)")
        if !cond { fails += 1 }
    }

    // MARK: corpus through the real pipeline

    let root = URL(fileURLWithPath: "/tmp/notchdrop-reviewtest-lib")
    try? FileManager.default.removeItem(at: root)
    let lib = LibraryStore(root: root)
    try! lib.ensureDirs()
    let idx = try! IndexStore(path: lib.indexDir.appendingPathComponent("index.sqlite").path)
    let embCache = try! EmbeddingCache(path: lib.indexDir.appendingPathComponent("embcache.sqlite").path)

    let chat = ReviewStubChat()
    chat.categories = [
        "RevHigh": "学习/语法", "RevLow": "学习/语法",
        "RevEmpty": "",                    // model returns no category
        "RevNoConf": "学习/日语",
        "RevPrompt": "学习/其他",
        "RevR1": "旧分类", "RevR2": "旧分类", "RevR3": "旧分类",
    ]
    chat.confidences = ["RevHigh": 0.9, "RevLow": 0.4, "RevEmpty": 0.9,
                        "RevPrompt": 0.8]  // RevNoConf / RevR* : omitted → NULL
    chat.tagsByTitle = ["RevLow": ["语法"]]
    let gw = ModelGateway(usageStore: idx)
    gw.setProvider(chat); gw.setProvider(ReviewUnconfiguredEmbed())
    let vs = ResidentVectorStore(model: idx.embeddingModel, dim: 8)
    let indexer = IndexerService(store: lib, index: idx, cache: embCache, gateway: gw, vectors: vs)
    let review = ReviewService(store: lib, index: idx)

    var ids: [String: String] = [:]
    func addDoc(_ key: String, title: String, body: String) {
        let url = try! lib.writeNew(id: ULID.make(), title: title, sourceType: "file",
                                    source: "/src/\(key)", body: Data(body.utf8))
        ids[key] = url.deletingPathExtension().lastPathComponent
            .components(separatedBy: "-").first ?? "?"
    }
    addDoc("a", title: "RevHigh", body: "语法 学习 高级 笔记 重点")
    addDoc("b", title: "RevLow", body: "语法 学习 基础 笔记 练习")
    addDoc("c", title: "RevEmpty", body: "未分类 杂项 文档 内容")
    addDoc("d", title: "RevNoConf", body: "日语 五十音 学习 计划")

    try indexer.sweepInbox()
    let r0 = indexer.run(limit: 100)
    check("pipeline processed all", r0.processed == 4)

    // MARK: read helpers

    func dbPath(_ docId: String) -> String? {
        var path: String?
        _ = try? idx.db.stmt("SELECT path FROM documents WHERE id=?")
            .bind(1, docId).each { path = $0.string(0) }
        return path
    }
    func fmOf(_ docId: String) -> Frontmatter? {
        guard let path = dbPath(docId), let data = try? Data(contentsOf: URL(fileURLWithPath: path))
        else { return nil }
        return Frontmatter.parse(data)
    }
    func meta(_ docId: String) -> (category: String?, catSrc: String?, tagsSrc: String?, conf: Double?) {
        var out: (String?, String?, String?, Double?) = (nil, nil, nil, nil)
        _ = try? idx.db.stmt("""
        SELECT category, category_source, tags_source, confidence IS NULL, confidence
        FROM documents WHERE id=?
        """).bind(1, docId).each { r in
            out = (r.string(0), r.string(1), r.string(2), r.int(3) == 1 ? nil : r.double(4))
        }
        return out
    }
    func tagsOf(_ docId: String) -> [String] {
        var out: [String] = []
        _ = try? idx.db.stmt("SELECT tag FROM tags WHERE doc_id=? ORDER BY id")
            .bind(1, docId).each { out.append($0.string(0) ?? "") }
        return out
    }
    func queueIds() -> Set<String> { Set(review.reviewQueue().map(\.docId)) }

    // MARK: 1. queue membership

    check("1 threshold default 0.6", review.confidenceThreshold == 0.6)
    let q1 = queueIds()
    check("1 low-confidence queued", q1.contains(ids["b"]!))
    check("1 empty-category queued", q1.contains(ids["c"]!))
    check("1 missing-confidence queued", q1.contains(ids["d"]!))
    check("1 high-confidence not queued", !q1.contains(ids["a"]!))
    check("1 queue size", q1.count == 3)
    let reasons = Dictionary(uniqueKeysWithValues:
        review.reviewQueue().map { ($0.docId, $0.reason) })
    check("1 reason low_confidence", reasons[ids["b"]!] == "low_confidence")
    check("1 reason empty_category", reasons[ids["c"]!] == "empty_category")
    check("1 nil confidence surfaced",
          review.reviewQueue().first { $0.docId == ids["d"] }?.confidence == nil)

    // MARK: 2. confirm / batchConfirm

    check("2 confirm ok", review.confirm(docId: ids["b"]!))
    check("2 confirm leaves queue", !queueIds().contains(ids["b"]!))
    check("2 confirm pins sources in index",
          meta(ids["b"]!).catSrc == "user" && meta(ids["b"]!).tagsSrc == "user")
    check("2 confirm writes frontmatter",
          fmOf(ids["b"]!)?.string("category_source") == "user")
    check("2 confirm keeps confidence", meta(ids["b"]!).conf == 0.4)
    check("2 batchConfirm count", review.batchConfirm(docIds: [ids["c"]!, ids["d"]!]) == 2)
    check("2 queue empty after confirms", queueIds().isEmpty)

    // MARK: 3. changeCategory / changeTags

    check("3 changeCategory ok", review.changeCategory(docId: ids["a"]!, new: "学习/数学"))
    check("3 index category + user source",
          meta(ids["a"]!).category == "学习/数学" && meta(ids["a"]!).catSrc == "user")
    check("3 frontmatter category + source",
          fmOf(ids["a"]!)?.string("category") == "学习/数学"
            && fmOf(ids["a"]!)?.string("category_source") == "user")
    let corr3 = idx.recentCorrections(field: "category", limit: 10)
    check("3 corrections row appended",
          corr3.contains { $0.old == "学习/语法" && $0.new == "学习/数学" })
    check("3 invalid category refused",
          !review.changeCategory(docId: ids["a"]!, new: "一/二/三/四"))
    check("3 empty category refused", !review.changeCategory(docId: ids["a"]!, new: "  "))
    check("3 changeCategory on confirmed doc",
          review.changeCategory(docId: ids["c"]!, new: "学习/水果"))
    check("3 empty-old change records no correction",
          !idx.recentCorrections(field: "category", limit: 10).contains { $0.old == "" })
    check("3 changeTags ok", review.changeTags(docId: ids["b"]!, tags: ["人工标签", "复习"]))
    check("3 tags pinned in index",
          Set(tagsOf(ids["b"]!)) == Set(["人工标签", "复习"]) && meta(ids["b"]!).tagsSrc == "user")
    check("3 tags in frontmatter",
          Set(fmOf(ids["b"]!)?.list("tags") ?? []) == Set(["人工标签", "复习"]))

    // MARK: 4. next enrich prompt carries the correction

    addDoc("e", title: "RevPrompt", body: "提示 纠正 测试 文档 样本")
    try indexer.sweepInbox()
    let r4 = indexer.run(limit: 10)
    check("4 new doc processed", r4.processed == 1)
    check("4 prompt contains correction hint",
          chat.lastPrompt.contains("- \"学习/语法\" → \"学习/数学\""))
    check("4 high-conf new doc not queued", !queueIds().contains(ids["e"]!))

    // MARK: 5. user fields survive forceReclassify (and a cache-hit re-run)

    let calls5 = chat.chatCalls
    indexer.forceReclassify = true
    try idx.enqueueJob(docId: ids["b"]!, stage: "process", payload: dbPath(ids["b"]!))
    try idx.enqueueJob(docId: ids["c"]!, stage: "process", payload: dbPath(ids["c"]!))
    let r5 = indexer.run(limit: 10)
    check("5 both reprocessed", r5.processed == 2)
    // B bypassed the cache (forceReclassify) → live enrich; C hit the cache.
    // Either way the user-pinned values must survive.
    check("5 live enrich happened once", chat.chatCalls == calls5 + 1)
    check("5 B category kept", meta(ids["b"]!).category == "学习/语法")
    check("5 B tags kept", Set(tagsOf(ids["b"]!)) == Set(["人工标签", "复习"]))
    check("5 C user category kept over cache ''",
          meta(ids["c"]!).category == "学习/水果" && meta(ids["c"]!).catSrc == "user")
    check("5 frontmatter keeps user category",
          fmOf(ids["c"]!)?.string("category") == "学习/水果")
    check("5 confidence refreshed from enrich", meta(ids["c"]!).conf == 0.9)

    // MARK: 6. rename: interruptible, resumable, consistent

    addDoc("r1", title: "RevR1", body: "旧 分类 文档 一")
    addDoc("r2", title: "RevR2", body: "旧 分类 文档 二")
    addDoc("r3", title: "RevR3", body: "旧 分类 文档 三")
    try indexer.sweepInbox()
    let r6a = indexer.run(limit: 10)
    check("6 rename docs processed", r6a.processed == 3)
    check("6 rename docs queued (no confidence)",
          queueIds().isSuperset(of: [ids["r1"]!, ids["r2"]!, ids["r3"]!]))
    var interruptAfter = 0
    let partial = review.renameCategory(from: "旧分类", to: "新分类", shouldContinue: {
        interruptAfter += 1
        return interruptAfter <= 2
    })
    check("6 partial rename count", partial.renamed == 2)
    check("6 partial rename no failures", partial.failed.isEmpty)
    check("6 partial rename remaining", partial.remaining == 1)
    let doneIds = idx.recentCorrections(field: "category", limit: 20)
        .filter { $0.old == "旧分类" }.count
    check("6 corrections per renamed file", doneIds == 2)
    let renamed = review.renameCategory(from: "旧分类", to: "新分类")
    check("6 resume finishes remainder", renamed.renamed == 1 && renamed.remaining == 0)
    let allNew = ["r1", "r2", "r3"].allSatisfy { key in
        meta(ids[key]!).category == "新分类" && meta(ids[key]!).catSrc == "user"
            && fmOf(ids[key]!)?.string("category") == "新分类"
            && fmOf(ids[key]!)?.string("category_source") == "user"
    }
    check("6 all files consistent", allNew)
    check("6 three correction rows",
          idx.recentCorrections(field: "category", limit: 20)
              .filter { $0.old == "旧分类" && $0.new == "新分类" }.count == 3)
    check("6 renamed docs leave queue",
          queueIds().isDisjoint(with: [ids["r1"]!, ids["r2"]!, ids["r3"]!]))

    // MARK: 7. category tree

    let tree = Dictionary(uniqueKeysWithValues: review.categoryTree().map { ($0.category, $0.count) })
    check("7 tree counts rename", tree["新分类"] == 3)
    check("7 tree counts single", tree["学习/数学"] == 1 && tree["学习/水果"] == 1)
    check("7 tree excludes empties", tree[""] == nil)

    // MARK: 8. rebuild from files reproduces the review state

    // A fresh unrated AI doc: after the rebuild it must be the ONLY queue
    // member (everything else is user-pinned or confidently classified).
    chat.categories["RevNoConf2"] = "生活/杂项"
    addDoc("f", title: "RevNoConf2", body: "生活 缴费 记录 单据 汇总")
    try indexer.sweepInbox()
    check("8 fresh doc processed", indexer.run(limit: 10).processed == 1)
    check("8 fresh doc queued", queueIds() == [ids["f"]!])

    try! idx.clearForRebuild()
    check("8 index cleared", idx.documentCount() == 0)
    let calls8 = chat.chatCalls
    for dir in [lib.library, lib.inbox] {
        guard let e = FileManager.default.enumerator(at: dir, includingPropertiesForKeys: nil) else { continue }
        for case let f as URL in e where f.pathExtension == "md" {
            guard let data = try? Data(contentsOf: f), let fm = Frontmatter.parse(data),
                  let id = fm.string("id") else { continue }
            try idx.enqueueJob(docId: id, stage: "process", payload: f.path)
        }
    }
    let r8 = indexer.run(limit: 100)
    check("8 rebuilt all 9 docs", r8.processed == 9)
    check("8 rebuild reused enrich cache", chat.chatCalls == calls8)
    check("8 user category survives rebuild",
          meta(ids["c"]!).category == "学习/水果" && meta(ids["c"]!).catSrc == "user")
    check("8 user tags survive rebuild",
          Set(tagsOf(ids["b"]!)) == Set(["人工标签", "复习"]))
    check("8 confidence persisted in frontmatter", fmOf(ids["a"]!)?.string("confidence") == "0.9")
    check("8 queue after rebuild = unrated ai doc only", queueIds() == [ids["f"]!])

    return testSummary("REVIEWTEST", fails: fails)
}