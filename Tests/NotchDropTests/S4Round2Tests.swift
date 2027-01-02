import XCTest
import AppKit
@testable import NotchDrop

/// S4-A 第 2 轮 review 的修复测试。按意见顺序，一项一组。
/// 全部走注入口与临时目录，不弹 NSAlert、不发网络请求、不碰真实库。
final class S4Round2Tests: XCTestCase {
    private var dir: URL!
    private var savedShared: AppServices?

    override func setUpWithError() throws {
        dir = URL(fileURLWithPath: "/tmp/notchdrop-s4r2-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        SettingsStore.injectedURL = dir.appendingPathComponent("settings.json")
        Keychain.injectedService = "io.lovsld.notchdrop.s4r2-\(UUID().uuidString)"
        savedShared = AppServices.shared
    }

    override func tearDownWithError() throws {
        AppServices.shared = savedShared
        for account in ["vision-key", "transcribe-key", "summary-key",
                        "chat-key", "embedding-key"] {
            Keychain.delete(account)
        }
        Keychain.injectedService = nil
        Keychain.injectedGetFailure = false
        SettingsStore.injectedURL = nil
        try? FileManager.default.removeItem(at: dir)
    }

    // MARK: harness

    private func count(_ db: DB, _ sql: String) -> Int {
        var n = 0
        _ = try? db.stmt(sql).each { n = $0.int(0) }
        return n
    }

    private func files(in url: URL) -> [URL] {
        (try? FileManager.default.contentsOfDirectory(at: url,
                                                      includingPropertiesForKeys: nil)) ?? []
    }

    /// 写一篇带 frontmatter 的 .md。NotchDrop 的文档都有 `id`；
    /// 用户自己的文件没有——这是清理守卫的判据。
    private func writeNote(_ url: URL, title: String, id: String? = nil,
                           body: String = "内容") throws {
        var fm = "---\ntitle: \(title)\n"
        if let id { fm += "id: \(id)\n" }
        fm += "---\n\n\(body)\n"
        try fm.write(to: url, atomically: true, encoding: .utf8)
    }

    /// 造一个活库并返回；调用方负责把变量置 nil 释放 IndexLock。
    private func makeLive(_ libRoot: URL, days: Int = 30) throws -> AppServices {
        var s = AppSettings()
        s.library_dir = libRoot.path
        s.trash_retention_days = days
        let services = try AppServices(settings: s)
        services.stopTrashAutoClean()
        return services
    }

    /// 确定性假嵌入（与 S4Round1Tests 同款）：文本哈希 → 固定 8 维向量。
    private final class FakeEmbed: ModelProvider {
        let capability = "embedding"
        var baseURL = "stub"
        var model = "m1"
        var isConfigured = true
        func chat(messages: [[String: Any]], maxTokens: Int,
                  completion: @escaping (Result<ChatReply, Error>) -> Void) {
            completion(.failure(GatewayError.notConfigured("chat")))
        }
        func embed(texts: [String], completion: @escaping (Result<[[Float]], Error>) -> Void) {
            completion(.success(texts.map { t in
                var h: UInt64 = 1469598103934665603
                for b in t.utf8 { h = (h ^ UInt64(b)) &* 1099511628211 }
                var v = [Float](repeating: 0, count: 8)
                for d in 0..<8 {
                    h = h &* 6364136223846793005 &+ 1442695040888963407
                    v[d] = 1.0 + Float(h & 7) * 0.001
                }
                return v
            }))
        }
        func testConnection(completion: @escaping (Result<String, Error>) -> Void) {
            completion(.success("stub"))
        }
    }

    private func makeServices(model: String) throws -> AppServices {
        var s = AppSettings()
        s.library_dir = dir.appendingPathComponent("lib").path
        s.embedding.model = model
        s.embedding.base_url = "http://stub/v1"
        try SettingsStore.save(s)
        let services = try AppServices(settings: s)
        services.stopTrashAutoClean()
        services.gateway.providerFactory = { cap, st in
            if cap == "embedding" { let p = FakeEmbed(); p.model = st.model; return p }
            return OpenAICompatibleProvider(capability: cap, settings: st)
        }
        services.gateway.updateSettings(s)
        return services
    }

    /// 等某个文档的 process 任务不再是 pending/running（没有任务也算 settled）。
    private func settle(_ services: AppServices, _ ids: [String]) {
        let deadline = Date().addingTimeInterval(20)
        var waiting = Set(ids)
        while !waiting.isEmpty && Date() < deadline {
            for id in waiting {
                if let st = services.index.jobState(docId: id, stage: "process"),
                   st != "running" && st != "pending" {
                    waiting.remove(id)
                } else if services.index.jobState(docId: id, stage: "process") == nil {
                    waiting.remove(id)
                }
            }
            Thread.sleep(forTimeInterval: 0.02)
        }
    }

    // MARK: 必改 1 —— 用户自己的文件不得被永久删除

    /// 「选择」只接受空目录或确实是知识库的目录：含用户自己文件的普通
    /// 文件夹（哪怕带 trash/ 子目录）必须被拒绝并说明，选择不上盘。
    func testSelectRejectsDirectoryWithUserFiles() throws {
        let base = dir.appendingPathComponent("userdata")
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: base.appendingPathComponent("trash"),
                                                withIntermediateDirectories: true)
        try writeNote(base.appendingPathComponent("user-note.md"), title: "我的笔记")
        try writeNote(base.appendingPathComponent("trash/old-note.md"), title: "旧笔记")
        let outcome = LibraryRecovery.pointLibrary(to: base)
        XCTAssertNil(outcome.services, "含自己文件的目录不是知识库，必须拒绝")
        XCTAssertNotNil(outcome.error)
        XCTAssertEqual(SettingsStore.load().library_dir, "", "被拒绝的选择不得落盘")
    }

    /// 只有一个同名子目录（空 trash/）不算知识库。
    func testSelectRejectsFolderWithOnlySameNamedSubdirectory() throws {
        let base = dir.appendingPathComponent("onlytrash")
        try FileManager.default.createDirectory(at: base.appendingPathComponent("trash"),
                                                withIntermediateDirectories: true)
        let outcome = LibraryRecovery.pointLibrary(to: base)
        XCTAssertNil(outcome.services, "只有一个同名子目录不算知识库")
        XCTAssertNotNil(outcome.error)
        XCTAssertEqual(SettingsStore.load().library_dir, "")
    }

    /// 确实是知识库（.index/index.sqlite 在）→「选择」接受。
    func testSelectAcceptsRealLibrary() throws {
        let libRoot = dir.appendingPathComponent("real")
        var live: AppServices? = try makeLive(libRoot)
        XCTAssertTrue(FileManager.default.fileExists(
            atPath: live!.lib.indexDir.appendingPathComponent("index.sqlite").path),
            "precondition: the index file exists")
        live = nil   // 释放 IndexLock
        let outcome = LibraryRecovery.pointLibrary(to: libRoot)
        XCTAssertNil(outcome.error)
        XCTAssertNotNil(outcome.services, "index.sqlite 在 → 是知识库，必须接受")
        outcome.services?.stopTrashAutoClean()
    }

    /// 索引没了但库里有带 NotchDrop `id` 的文档 → 仍认作知识库。
    func testSelectAcceptsLibraryByIdDocumentsWithoutIndex() throws {
        let libRoot = dir.appendingPathComponent("byid")
        var live: AppServices? = try makeLive(libRoot)
        try live!.lib.writeNew(id: "01R2DOC", title: "t", sourceType: "file",
                               source: "/s/1", body: Data("正文".utf8))
        _ = try live!.indexer!.sweepInbox()
        _ = live!.indexer!.run()
        live = nil
        try FileManager.default.removeItem(at:
            LibraryStore(root: libRoot).indexDir)   // .index 整个没了
        let outcome = LibraryRecovery.pointLibrary(to: libRoot)
        XCTAssertNil(outcome.error, "带 id 的文档在没有索引时也应被认作知识库")
        XCTAssertNotNil(outcome.services)
        outcome.services?.stopTrashAutoClean()
    }

    /// 「新建」只接受空目录或不存在的目录：非空目录拒绝——包括确实是
    /// 知识库的目录（「新建」不是「指向已有库」，那是「选择」的事）。
    func testNewRejectsNonEmptyDirectory() throws {
        let base = dir.appendingPathComponent("newpick")
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        try writeNote(base.appendingPathComponent("notes.md"), title: "我的")
        let outcome = LibraryRecovery.pointLibrary(to: base, explicitNew: true)
        XCTAssertNil(outcome.services, "「新建」只接受空目录或不存在的目录")
        XCTAssertNotNil(outcome.error)
        XCTAssertEqual(SettingsStore.load().library_dir, "")

        // 区分用例：活库（.index/index.sqlite 在）对「新建」同样拒绝——
        // 若「新建」的准入被去掉，它会经 looksLikeLibrary 被接受。
        let libRoot = dir.appendingPathComponent("realistlib")
        var live: AppServices? = try makeLive(libRoot)
        live = nil
        let outcome2 = LibraryRecovery.pointLibrary(to: libRoot, explicitNew: true)
        XCTAssertNil(outcome2.services, "「新建」面对已有知识库也拒绝（要用「选择」）")
        XCTAssertNotNil(outcome2.error)
    }

    /// 清理和补时间戳只处理带 NotchDrop `id` 的文档：trash/ 里没有 id
    /// 的 .md 不补戳、31 天后仍在；带 id 无时间戳的照旧补戳、到期照删。
    func testIdlessTrashFileSurvivesCleanup31Days() throws {
        let libRoot = dir.appendingPathComponent("cleanlib")
        var live: AppServices? = try makeLive(libRoot)
        let svc = live!
        let mine = svc.lib.trash.appendingPathComponent("mine.md")
        let user = svc.lib.trash.appendingPathComponent("user.md")
        // 没有 id、但带着 trashed_at 的文件（旧版本补过戳的形状）——
        // purge 的 id 守卫只有对着它才可见：没有这道守卫，它 31 天后
        // 会被当作到期文档永久删除。
        let userStamped = svc.lib.trash.appendingPathComponent("user-stamped.md")
        var fm = "---\ntitle: 用户的（带戳）\n"
        let t = Date()
        fm += "id: \ntrashed_at: \(TrashService.iso.string(from: t))\n---\n\n用户文件\n"
        try fm.write(to: userStamped, atomically: true, encoding: .utf8)
        try writeNote(mine, title: "我的", id: "01R2MINE")
        try writeNote(user, title: "用户的")
        svc.trash.now = { t }
        XCTAssertTrue(svc.trash.setCleanActivated(t), "测试缝：钉住启用时刻")
        AppServices.shared = svc
        svc.startTrashAutoClean()

        // 第一轮（时钟 T）：带 id 的补戳；不带 id 的不碰。
        let deadline = Date().addingTimeInterval(15)
        while Date() < deadline {
            let text = (try? String(contentsOf: mine, encoding: .utf8)) ?? ""
            if text.contains("trashed_at:") { break }
            Thread.sleep(forTimeInterval: 0.05)
        }
        let mineText = (try? String(contentsOf: mine, encoding: .utf8)) ?? ""
        let userText0 = (try? String(contentsOf: user, encoding: .utf8)) ?? ""
        XCTAssertTrue(mineText.contains("trashed_at:"), "带 id 的文档照旧补时间戳")
        XCTAssertFalse(userText0.contains("trashed_at:"), "没有 id 的文件不得被补戳")

        // 时钟调到 31 天后再跑一轮。
        let t31 = t.addingTimeInterval(31 * 86400)
        svc.trash.now = { t31 }
        svc.startTrashAutoClean()

        // 确定性等待：带 id 的必须被删（证明第二轮真的跑了），
        // 然后断言没有 id 的还在。
        var mineGone = false
        let deadline2 = Date().addingTimeInterval(15)
        while Date() < deadline2 {
            if !FileManager.default.fileExists(atPath: mine.path) { mineGone = true; break }
            Thread.sleep(forTimeInterval: 0.05)
        }
        XCTAssertTrue(mineGone, "带 id 且到期的文档照旧被永久删除")
        XCTAssertTrue(FileManager.default.fileExists(atPath: user.path),
                      "没有 id 的用户文件 31 天后必须仍在")
        XCTAssertTrue(FileManager.default.fileExists(atPath: userStamped.path),
                      "没有 id、带着 trashed_at 的文件也不得被永久删除")
        svc.stopTrashAutoClean()
    }

    // MARK: 必改 2 —— 重建嵌入不得移动用户文档

    /// 两篇正文完全相同、都已入库、没记 dismissed 的文档，确认换模型
    /// 重建后：两篇都留在库里、都有新模型向量。旧写法：重建排的 process
    /// 任务带入库判重——后处理的一篇发现同 hash 的另一篇，把自己的文件
    /// 移进回收站（评审实测：一篇被删）。
    func testRebuildDoesNotDeduplicateIndexedDocuments() throws {
        let services = try makeServices(model: "m1")
        AppServices.shared = services
        let body = Data("完全相同的正文内容".utf8)

        // 第一篇走完整管道入库。
        try services.lib.writeNew(id: "d1", title: "苹果", sourceType: "file",
                                  source: "/src/d1", body: body)
        _ = try services.indexer!.sweepInbox()
        XCTAssertEqual(try services.indexer!.run().processed, 1)

        // 第二篇：正文完全相同，直接写库登记（绕过入库判重）——两篇都已入库。
        let d2URL = try services.lib.writeNew(id: "d2", title: "苹果 副本", sourceType: "file",
                                              source: "/src/d2", body: body)
        try services.index.upsertDocument(
            .init(id: "d2", path: d2URL.path, title: "苹果 副本", sourceType: "file",
                  contentHash: LibraryStore.contentHash(body), status: "indexed"),
            category: nil, tags: [], language: nil, generated: false, kind: "original")
        try services.index.setChunks(docId: "d2", texts: ["完全相同的正文内容"])
        XCTAssertEqual(count(services.index.db, "SELECT COUNT(*) FROM documents"), 2,
                       "前置：两篇都已入库")
        XCTAssertTrue(services.index.dismissedSet().isEmpty, "前置：没有 dismissed")

        // 换嵌入模型并确认重建（生产路径：applySettings 排任务 → 调度跑完）。
        var s2 = services.settings
        s2.embedding.model = "m2"
        try SettingsStore.save(s2)
        services.applySettings(s2)
        services.scheduler?.trigger()
        settle(services, ["d1", "d2"])

        XCTAssertEqual(count(services.index.db, "SELECT COUNT(*) FROM documents"), 2,
                       "重建判重不得把已入库的文档移走")
        XCTAssertEqual(files(in: services.lib.trash).count, 0,
                       "重建期间不得有任何文件进回收站：\(files(in: services.lib.trash).map { $0.lastPathComponent })")
        let chunks = count(services.index.db, "SELECT COUNT(*) FROM chunks")
        var m2 = 0
        _ = try? services.index.db.stmt("SELECT COUNT(*) FROM vectors WHERE model='m2'")
            .each { m2 = $0.int(0) }
        XCTAssertEqual(m2, chunks, "两篇都必须拿到新模型向量")
        for id in ["d1", "d2"] {
            var path: String?
            _ = try? services.index.db.stmt("SELECT path FROM documents WHERE id=?")
                .bind(1, id).each { path = $0.string(0) }
            XCTAssertTrue(path?.hasPrefix(services.lib.library.path) == true,
                          "文档 \(id) 必须仍在 library/ 下：\(path ?? "?")")
        }
        services.stopTrashAutoClean()
    }

    /// 新拖入的重复文件照旧判重进回收站——必改 2 只豁免「已入库文档的
    /// 重新处理」，不动拖入路径。
    func testFreshDropStillDeduplicates() throws {
        let services = try makeServices(model: "m1")
        AppServices.shared = services
        let body = Data("完全相同的正文内容".utf8)
        try services.lib.writeNew(id: "d1", title: "苹果", sourceType: "file",
                                  source: "/src/d1", body: body)
        _ = try services.indexer!.sweepInbox()
        XCTAssertEqual(try services.indexer!.run().processed, 1)

        // 同内容再拖入一次：新 id、没有索引行——照旧判重。
        try services.lib.writeNew(id: "d3", title: "苹果 副本", sourceType: "file",
                                  source: "/src/d3", body: body)
        _ = try services.indexer!.sweepInbox()
        _ = services.indexer!.run()
        settle(services, ["d3"])

        XCTAssertEqual(count(services.index.db, "SELECT COUNT(*) FROM documents"), 1,
                       "新拖入的重复文档不得入库")
        let trash = files(in: services.lib.trash)
        XCTAssertEqual(trash.count, 1, "重复文件必须进回收站")
        if let f = trash.first {
            let text = (try? String(contentsOf: f, encoding: .utf8)) ?? ""
            XCTAssertTrue(text.contains("trashed_at:"), "进回收站必须带 trashed_at")
        }
        services.stopTrashAutoClean()
    }

    // MARK: 应改 3 —— 排重建任务失败时必须有提示、可重试

    /// 触发器让 jobs 插入失败 → applySettings 里的 enqueueReembedJobs 抛错：
    /// - AppServices.reembedNotice 留下用户可见的原因，onReembedNotice 被调；
    /// - 知识库窗口（wireIndexingToKB 之后）model.reembedNotice 收到同一原因；
    /// - 设置页打开（refreshFromDisk）时 testLabel 显示该原因；
    /// - 去掉触发器后再次 applySettings（再次保存）→ 任务排出、提示清除。
    /// 旧写法：失败只有 debugLog——矩阵已按新模型清空，文档从向量检索
    /// 里消失而无从得知原因，也没有重试入口。
    func testReembedEnqueueFailureIsSurfacedAndRetryable() throws {
        let services = try makeServices(model: "m1")
        AppServices.shared = services
        let body = Data("正文".utf8)
        try services.lib.writeNew(id: "d1", title: "苹果", sourceType: "file",
                                  source: "/src/d1", body: body)
        _ = try services.indexer!.sweepInbox()
        XCTAssertEqual(try services.indexer!.run().processed, 1)

        // 知识库窗口先接好线（生产接线），dispatchMain 同步化便于断言。
        let model = makeKnowledgeBaseModel(services: services)
        model.dispatchMain = { $0() }
        wireIndexingToKB(services: services, model: model)

        var notices: [String?] = []
        let previousNotice = services.onReembedNotice
        services.onReembedNotice = { msg in
            previousNotice?(msg)   // 保留 wireIndexingToKB 的接线
            notices.append(msg)
        }

        // 触发器：jobs 一插入就报错。
        try services.index.db.stmt("""
            CREATE TRIGGER r2_fail_jobs BEFORE INSERT ON jobs
            BEGIN SELECT RAISE(ABORT, 'r2-enqueue-fail'); END
            """).run()

        var s2 = services.settings
        s2.embedding.model = "m2"
        try SettingsStore.save(s2)
        services.applySettings(s2)   // enqueueReembedJobs 在这里抛错

        XCTAssertNotNil(services.reembedNotice, "排任务失败必须留下用户可见的原因")
        XCTAssertTrue(services.reembedNotice?.contains("r2-enqueue-fail") == true,
                      "原因必须含底层错误：\(services.reembedNotice ?? "")")
        XCTAssertEqual(notices.count, 1, "onReembedNotice 必须被调用")
        XCTAssertNotNil(model.reembedNotice, "知识库窗口必须显示同一原因")
        XCTAssertEqual(model.reembedNotice, services.reembedNotice)

        // 设置页：打开时（refreshFromDisk）显示失败原因。
        let c = SettingsWindowController()
        c.refreshFromDisk()
        XCTAssertTrue(c.testResultLabel().contains("r2-enqueue-fail"),
                      "设置页必须显示失败原因：\(c.testResultLabel())")

        // 重试：去掉触发器，再次保存（同一模型 + 有未清除的提示 → 重排）。
        try services.index.db.stmt("DROP TRIGGER r2_fail_jobs").run()
        services.applySettings(s2)
        XCTAssertNil(services.reembedNotice, "重排成功后提示必须清除")
        XCTAssertNil(model.reembedNotice, "知识库窗口的提示随之清除")
        // 重排的任务由 applySettings 末尾的 trigger 立刻开跑——等到 d1
        // 真的拿到新模型向量（jobs 表里还有首次索引的已完成任务，只数
        // 行数分不清，等终态才确定）。
        var m2 = 0
        let deadline = Date().addingTimeInterval(15)
        while Date() < deadline {
            m2 = count(services.index.db, "SELECT COUNT(*) FROM vectors WHERE model='m2'")
            if m2 > 0 { break }
            Thread.sleep(forTimeInterval: 0.05)
        }
        XCTAssertGreaterThan(m2, 0, "重试必须真的排出重建任务并跑完")
        services.stopTrashAutoClean()
    }

    // MARK: 应改 4 —— 不可以在知识库内部再建一个知识库

    /// 目标在当前知识库内部（trash/、inbox/、更深的 library/2027/01）时，
    /// 「选择」与「新建」都拒绝并说明原因；库根本身不算「内部」——
    /// 重新选择当前库照常接受。旧写法：库内空子目录走首用/forceCreate
    /// 分支就地建出嵌套库（评审实测 trash/、inbox/、topics/ 都能建）。
    func testPointInsideCurrentLibraryRejected() throws {
        let libRoot = dir.appendingPathComponent("live")
        var live: AppServices? = try makeLive(libRoot)
        live = nil
        for sub in ["trash", "inbox"] {
            let outcome = LibraryRecovery.pointLibrary(
                to: libRoot.appendingPathComponent(sub))
            XCTAssertNil(outcome.services, "库内 \(sub)/ 的「选择」必须被拒绝")
            XCTAssertTrue(outcome.error?.contains(libRoot.path) == true,
                          "拒绝理由必须点名所在的知识库：\(outcome.error ?? "")")
        }
        let outcome2 = LibraryRecovery.pointLibrary(
            to: libRoot.appendingPathComponent("topics"), explicitNew: true)
        XCTAssertNil(outcome2.services, "库内 topics/ 的「新建」必须被拒绝")
        XCTAssertTrue(outcome2.error?.contains(libRoot.path) == true,
                      "拒绝理由必须点名所在的知识库：\(outcome2.error ?? "")")

        // 更深一层（library/2027/01，已存在）同样拒绝。
        let deep = libRoot.appendingPathComponent("library/2027/01")
        try FileManager.default.createDirectory(at: deep, withIntermediateDirectories: true)
        let outcome3 = LibraryRecovery.pointLibrary(to: deep)
        XCTAssertNil(outcome3.services, "库内更深的目录也必须被拒绝")

        // 库根本身：不是「内部」，重新选择当前库照常接受。
        let outcome4 = LibraryRecovery.pointLibrary(to: libRoot)
        XCTAssertNil(outcome4.error, "重新选择当前库本身必须接受")
        outcome4.services?.stopTrashAutoClean()

        // 纯「当前」情形：设置指向一个从没组装过（因此没被记录）的库根，
        // 它的子目录只有「当前库」判定能拦住。
        let libRoot2 = dir.appendingPathComponent("current-only")
        try FileManager.default.createDirectory(
            at: libRoot2.appendingPathComponent("trash"), withIntermediateDirectories: true)
        var s2 = AppSettings()
        s2.library_dir = libRoot2.path
        try SettingsStore.save(s2)
        let outcome5 = LibraryRecovery.pointLibrary(to: libRoot2.appendingPathComponent("trash"))
        XCTAssertNil(outcome5.services, "当前库（未记录过）的子目录也必须被拒绝")
        XCTAssertTrue(outcome5.error?.contains(libRoot2.path) == true,
                      "拒绝理由必须点名当前库：\(outcome5.error ?? "")")
    }

    /// 目标在「记录过的库」内部（当前设置指向别处）同样拒绝。
    func testPointInsideRecordedLibraryRejected() throws {
        let recorded = dir.appendingPathComponent("recorded")
        var live: AppServices? = try makeLive(recorded)   // recorded 成为当前库并被记录
        live = nil
        // 当前设置改指第三个目录——recorded 只剩「记录过」的身份。
        var s3 = AppSettings()
        s3.library_dir = dir.appendingPathComponent("third").path
        try SettingsStore.save(s3)
        let outcome = LibraryRecovery.pointLibrary(
            to: recorded.appendingPathComponent("trash"))
        XCTAssertNil(outcome.services, "记录过的库的子目录必须被拒绝")
        XCTAssertTrue(outcome.error?.contains(recorded.path) == true,
                      "拒绝理由必须点名记录过的库：\(outcome.error ?? "")")
    }

    // MARK: 缺口 —— 设置页手填位置必须走与「选择知识库位置」同一套检查

    /// 设置页直接填一个普通文件夹（含自己的 trash/，不是知识库）再保存：
    /// 旧写法绕过 pointLibrary 的准入检查，照样落盘、重启后生效。现在
    /// 经 saveAll 保存被拒绝：页面显示原因，设置与钥匙串都不写。
    func testSaveAllRejectsPlainFolderAsLibraryLocation() throws {
        try SettingsStore.save(AppSettings())
        try Keychain.set("old-key", account: "chat-key")
        let plain = dir.appendingPathComponent("plain-folder")
        try FileManager.default.createDirectory(at: plain.appendingPathComponent("trash"),
                                                withIntermediateDirectories: true)
        try writeNote(plain.appendingPathComponent("user-note.md"), title: "我的笔记")
        let c = SettingsWindowController()
        XCTAssertEqual(c.field(named: "library-dir")?.stringValue, "")
        c.field(named: "library-dir")?.stringValue = plain.path
        c.field(named: "chat-key")?.stringValue = "new-key"   // 被拒绝时不得写入
        c.saveAll()
        let label = c.testResultLabel()
        XCTAssertTrue(label.contains("知识库") || label.lowercased().contains("librar"),
                      "页面必须显示拒绝原因：\(label)")
        XCTAssertEqual(SettingsStore.load().library_dir, "", "被拒绝时设置不得写入")
        XCTAssertEqual(Keychain.get("chat-key"), "old-key", "被拒绝时钥匙串不得写入")
    }

    /// 设置页填到知识库内部的目录（当前库的 trash/）：同样经 saveAll 拒绝，
    /// 理由点名所在库，设置不写。
    func testSaveAllRejectsDirectoryInsideLibrary() throws {
        let libRoot = dir.appendingPathComponent("live")
        var live: AppServices? = try makeLive(libRoot)   // 组装过 → 被记录
        live = nil
        var s = AppSettings()
        s.library_dir = libRoot.path
        try SettingsStore.save(s)
        let c = SettingsWindowController()
        XCTAssertEqual(c.field(named: "library-dir")?.stringValue, libRoot.path)
        c.field(named: "library-dir")?.stringValue = libRoot.appendingPathComponent("trash").path
        c.saveAll()
        let label = c.testResultLabel()
        XCTAssertTrue(label.contains(libRoot.path), "拒绝理由必须点名所在库：\(label)")
        XCTAssertEqual(SettingsStore.load().library_dir, libRoot.path, "被拒绝时设置不得写入")
    }

    /// 照常保存的四种情形：位置未改动（哪怕现有库缺子目录、哪怕盘上是个
    /// 会被检查拒绝的普通文件夹）、留空（默认）、空目录、不存在的路径。
    /// 「未改动不检查」是对过度收紧的钉子：改动才走检查。
    func testSaveAllAcceptsUnchangedEmptyAndMissingLocations() throws {
        // 1) 现有库缺子目录（trash/ 被删）——位置未改动，不得因此拒绝。
        let libRoot = dir.appendingPathComponent("gapped")
        var live: AppServices? = try makeLive(libRoot)
        live = nil
        try FileManager.default.removeItem(at: LibraryStore(root: libRoot).trash)
        var s = AppSettings()
        s.library_dir = libRoot.path
        s.daily_call_limit = 5
        try SettingsStore.save(s)
        let c = SettingsWindowController()
        XCTAssertEqual(c.field(named: "library-dir")?.stringValue, libRoot.path)
        c.saveAll()
        XCTAssertTrue(c.testResultLabel().contains("已保存"),
                      "位置未改动不得因缺子目录被拒绝：\(c.testResultLabel())")
        XCTAssertEqual(SettingsStore.load().library_dir, libRoot.path)
        XCTAssertEqual(SettingsStore.load().daily_call_limit, 5)

        // 2) 盘上是个会被检查拒绝的普通文件夹——位置未改动，照样保存成功。
        let plain = dir.appendingPathComponent("plain-unchanged")
        try FileManager.default.createDirectory(at: plain.appendingPathComponent("trash"),
                                                withIntermediateDirectories: true)
        try writeNote(plain.appendingPathComponent("note.md"), title: "我的")
        var s2 = AppSettings()
        s2.library_dir = plain.path
        try SettingsStore.save(s2)
        let c2 = SettingsWindowController()
        c2.saveAll()
        XCTAssertTrue(c2.testResultLabel().contains("已保存"),
                      "位置未改动就不做准入检查：\(c2.testResultLabel())")
        XCTAssertEqual(SettingsStore.load().library_dir, plain.path)

        // 3) 留空（默认）→ 照常保存。
        c2.field(named: "library-dir")?.stringValue = ""
        c2.saveAll()
        XCTAssertEqual(SettingsStore.load().library_dir, "")

        // 4) 空目录（存在但空）→ 照常保存（首用创建）。
        let empty = dir.appendingPathComponent("emptydir")
        try FileManager.default.createDirectory(at: empty, withIntermediateDirectories: true)
        c2.field(named: "library-dir")?.stringValue = empty.path
        c2.saveAll()
        XCTAssertEqual(SettingsStore.load().library_dir, empty.path)

        // 5) 不存在的路径 → 照常保存。
        let missing = dir.appendingPathComponent("not-yet")
        c2.field(named: "library-dir")?.stringValue = missing.path
        c2.saveAll()
        XCTAssertEqual(SettingsStore.load().library_dir, missing.path)
    }

    // MARK: 合并前第 2 项 —— 符号链接与大小写差异的绕过

    /// enclosingLibrary 旧写法只做词法前缀比较，两条绕过实测成立
    /// （/tmp/s4qa/S4Round2BypassTests.swift）：
    /// 1) 库外符号链接指向库内空目录（trash/）——词法不在内部 → 放行，
    ///    嵌套库建在真库 trash/ 里；
    /// 2) 大小写不同的路径（macOS 默认不区分大小写，LiveLib 与 livelib
    ///    是同一个目录）——hasPrefix 区分大小写 → 放行。
    /// 现在：比较前解析符号链接，并按文件系统实际身份（dev:inode）判断
    /// ——不一律转小写（大小写敏感的文件系统上不会误判）。
    func testEnclosingLibraryCatchesSymlinkAndCaseBypasses() throws {
        let libRoot = dir.appendingPathComponent("LiveLib")
        var live: AppServices? = try makeLive(libRoot)   // 组装过 → 被记录

        // 1) 库外符号链接 → 库内空 trash/：必须判为库内并拒绝。
        let link = dir.appendingPathComponent("ext-trash")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: live!.lib.trash)
        live = nil
        let o1 = LibraryRecovery.pointLibrary(to: link)
        XCTAssertNil(o1.services, "指向库内空目录的符号链接也必须判为库内")
        XCTAssertTrue(o1.error?.contains(libRoot.path) == true,
                      "拒绝理由必须点名所在库：\(o1.error ?? "")")

        // 2) 大小写不同的路径：同一个目录，必须判为库内并拒绝。
        let caseDiff = libRoot.path.replacingOccurrences(of: "LiveLib", with: "livelib") + "/trash"
        let o2 = LibraryRecovery.pointLibrary(to: URL(fileURLWithPath: caseDiff))
        XCTAssertNil(o2.services, "大小写不同的路径在 macOS 上是同一个目录")
        XCTAssertTrue(o2.error?.contains(libRoot.path) == true,
                      "拒绝理由必须点名所在库：\(o2.error ?? "")")

        // 3) 库根本身（符号链接或大小写差异指到根）→ 不算「内部」，照常。
        var s = AppSettings()
        s.library_dir = libRoot.path
        try SettingsStore.save(s)
        let rootLink = dir.appendingPathComponent("live-link")
        try FileManager.default.createSymbolicLink(at: rootLink, withDestinationURL: libRoot)
        var o3 = LibraryRecovery.pointLibrary(to: rootLink)
        XCTAssertNil(o3.error, "符号链接指到库根本身必须接受")
        XCTAssertNotNil(o3.services)
        o3.services?.stopTrashAutoClean()
        // pointLibrary 成功时会把组装放进 AppServices.shared——锁跟着它。
        // 清掉 shared 和 outcome 里的引用，o4 才能再次组装同一个库根
        // （生产里恢复发生在失败态、没有活组装，测试员同款伪影）。
        o3.services = nil
        AppServices.shared = nil
        let caseRoot = libRoot.path.replacingOccurrences(of: "LiveLib", with: "livelib")
        var o4 = LibraryRecovery.pointLibrary(to: URL(fileURLWithPath: caseRoot))
        XCTAssertNil(o4.error, "大小写差异指到库根本身必须接受")
        XCTAssertNotNil(o4.services)
        o4.services?.stopTrashAutoClean()
    }

    // MARK: 合并前第 3 项 —— ~ 展开与相对路径拒绝

    /// 设置页手填 "~/xxx" 旧写法按字面落盘：重启后 URL(fileURLWithPath:)
    /// 把它当相对路径 → 打不开库。相对路径按当前目录解释，重启后同样
    /// 不可靠。现在：~ 保存时展开为主目录；相对路径拒绝并提示；
    /// 落盘绝对路径。
    func testSaveAllExpandsTildeAndRejectsRelativePath() throws {
        try SettingsStore.save(AppSettings())
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let c = SettingsWindowController()
        // "~/xxx" → 保存时展开为绝对路径（目录不存在也行——首用创建）。
        c.field(named: "library-dir")?.stringValue = "~/notchdrop-s4-tilde"
        c.saveAll()
        XCTAssertTrue(c.testResultLabel().contains("已保存"),
                      "可展开的 ~ 路径必须正常保存：\(c.testResultLabel())")
        XCTAssertEqual(SettingsStore.load().library_dir, home + "/notchdrop-s4-tilde",
                       "~ 必须在保存时展开为主目录")
        // 相对路径 → 拒绝并提示点名，不落盘。
        c.field(named: "library-dir")?.stringValue = "relative/lib"
        c.saveAll()
        XCTAssertTrue(c.testResultLabel().contains("relative/lib"),
                      "提示必须点名相对路径：\(c.testResultLabel())")
        XCTAssertEqual(SettingsStore.load().library_dir, home + "/notchdrop-s4-tilde",
                       "被拒绝的相对路径不得落盘")
        // 单独的 "~" → 展开为主目录本身；主目录非空且不是库 → 按准入拒绝
        // （与「选择」同一套检查），但落盘比较用的是展开后的路径。
        c.field(named: "library-dir")?.stringValue = "~"
        c.saveAll()
        XCTAssertTrue(c.testResultLabel().contains("知识库")
                      || c.testResultLabel().lowercased().contains("librar"),
                      "单独的 ~ 展开后按准入检查给出可读理由：\(c.testResultLabel())")
        XCTAssertEqual(SettingsStore.load().library_dir, home + "/notchdrop-s4-tilde",
                       "被拒绝时不得落盘")
    }
}