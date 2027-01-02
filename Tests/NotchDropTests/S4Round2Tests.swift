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
}