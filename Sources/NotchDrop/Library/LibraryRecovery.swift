import Foundation

/// S4 A9: the failure-page recovery — point the settings at a (new) library
/// location and retry the assembly IN PLACE. The app refuses to start against
/// a moved/missing library root (LibraryStore `.moved`), which used to leave
/// the user with a dead failure screen and no way forward but quitting.
enum LibraryRecovery {
    struct Outcome {
        var services: AppServices?
        var error: String?
    }

    /// 1. persist the user's choice first (a retry is idempotent and the
    ///    choice must survive a failed attempt); 2. retry the assembly.
    ///    On success `AppServices.shared` is swapped; on failure the reason
    ///    comes back readable and nothing is half-applied.
    ///    `assemble` is injectable so tests exercise the failure path
    ///    without a hostile filesystem.
    ///
    /// - Parameter explicitNew: S4 review 第 1 轮 必改 2 + 第 2 轮 必改 1 —
    ///   「新建知识库」only accepts an EMPTY or nonexistent directory (the
    ///   first round accepted anything; a folder holding the user's own
    ///   files became a library and auto-clean later deleted their files).
    ///   The SELECT flow accepts empty, nonexistent, or a directory that
    ///   IS a library (`looksLikeLibrary`).
    /// S4 缺口：「选择知识库位置」与设置页「知识库位置」字段共用的准入
    /// 检查——返回可读的拒绝理由，nil = 可以接受。两条入口走同一份代码，
    /// 不再各判各的：
    /// - 不存在的目录：接受（首用创建）。
    /// - 空目录（忽略 .DS_Store）：接受。
    /// - 位于当前或记录过的库根内部：拒绝（第 2 轮 应改 4）。
    /// - 非空且不是知识库：拒绝（第 2 轮 必改 1）。
    /// - `explicitNew`（「新建知识库」）：非空一律拒绝，不管是不是库。
    static func validateLibraryChoice(of dir: URL, explicitNew: Bool = false) -> String? {
        let target = dir.standardizedFileURL.path
        if let enclosing = enclosingLibrary(of: target) {
            return Strings.libraryInsideLibrary(target, enclosing)
        }
        let fm = FileManager.default
        var isDir: ObjCBool = false
        if fm.fileExists(atPath: dir.path, isDirectory: &isDir), isDir.boolValue {
            let entries = ((try? fm.contentsOfDirectory(atPath: dir.path)) ?? [])
                .filter { $0 != ".DS_Store" }
            if !entries.isEmpty {
                if explicitNew {
                    return Strings.libraryNewNeedsEmpty(dir.path)
                }
                if !looksLikeLibrary(dir) {
                    return Strings.libraryNotAKnowledgeBase(dir.path)
                }
            }
        }
        return nil
    }

    static func pointLibrary(to dir: URL,
                             explicitNew: Bool = false,
                             assemble: (AppSettings) throws -> AppServices = { try AppServices(settings: $0) }) -> Outcome {
        // 准入检查与设置页共用 validateLibraryChoice（第 2 轮 应改 4 /
        // 必改 1 的判定都在里面）。
        if let reason = validateLibraryChoice(of: dir, explicitNew: explicitNew) {
            return Outcome(services: nil, error: reason)
        }
        if explicitNew {
            // Create the structure NOW: a later assembly failure must leave
            // the complete (empty) library behind, and the choice stays valid.
            do { _ = try LibraryStore(root: dir).ensureDirs(forceCreate: true) }
            catch { return Outcome(services: nil, error: error.localizedDescription) }
        }
        var s = SettingsStore.load()
        s.library_dir = dir.standardizedFileURL.path
        do {
            try SettingsStore.save(s)
            let services = try assemble(s)
            AppServices.shared = services
            return Outcome(services: services, error: nil)
        } catch {
            return Outcome(services: nil, error: error.localizedDescription)
        }
    }

    /// S4 review 第 2 轮 应改 4：`target` 严格位于当前或某个记录过的库根
    /// 内部时返回那个库根；等于库根不算「内部」。当前库根按生产的解析
    /// 规则（NOTCH_LIBRARY_DIR → 设置 → 默认），记录过的库根来自
    /// LibraryRegistry——卸载后残留的挂载点也算。
    static func enclosingLibrary(of target: String) -> String? {
        func standardized(_ p: String) -> String { (p as NSString).standardizingPath }
        let t = standardized(target)
        let targetURL = URL(fileURLWithPath: target).resolvingSymlinksInPath()
        func check(_ c: String) -> Bool {
            let cur = standardized(c)
            // 词法：严格位于库根内部（库根本身不算）。
            if t != cur && t.hasPrefix(cur + "/") { return true }
            // S4 合并前第 2 项：文件系统实际身份。词法比较被两条绕过
            // 打穿过（实测）：库外符号链接指向库内空目录——解析后其
            // 父目录就是库根；大小写不同的路径（macOS 默认不区分大
            // 小写，LiveLib 与 livelib 同一个目录）——hasPrefix 区分
            // 大小写。现在比较前解析符号链接，把目标逐级向上的父目录
            // 与库根按 (dev, inode) 比对；任何一级父目录身份等于库根
            // → 库内。不一律转小写：大小写敏感的文件系统（Linux）上
            // 不会把两个只差大小写的目录误判成同一个。
            guard let rootID = fileResourceID(URL(fileURLWithPath: c).resolvingSymlinksInPath()) else {
                return false
            }
            var ancestor = targetURL.deletingLastPathComponent()
            while true {
                if let aid = fileResourceID(ancestor), aid == rootID { return true }
                let parent = ancestor.deletingLastPathComponent()
                if parent.path == ancestor.path { break }   // 到了 "/"
                ancestor = parent
            }
            return false
        }
        if check(AppServices.resolveRoot(settings: SettingsStore.load()).path) {
            return AppServices.resolveRoot(settings: SettingsStore.load()).path
        }
        for p in LibraryRegistry.all() where check(p) { return p }
        return nil
    }

    /// 文件系统实际身份——同一个目录经符号链接、大小写不同的路径、
    /// "/tmp" 与 "/private/tmp" 访问都得到同一串字节（实测稳定）；
    /// 不存在或读不到返回 nil。fileResourceIdentifier 是运行时的
    /// __NSCFData，按 NSData 取字节串比较。
    private static func fileResourceID(_ url: URL) -> String? {
        guard let v = try? url.resourceValues(forKeys: [.fileResourceIdentifierKey]),
              let raw = v.fileResourceIdentifier else { return nil }
        if let nsdata = raw as? NSData {
            return nsdata.map { String(format: "%02x", $0) }.joined()
        }
        return String(describing: raw)
    }

    /// S4 review 第 2 轮 必改 1:「这个目录确实是知识库吗」——以
    /// `.index/index.sqlite` 的存在，或库内容目录里带 NotchDrop `id`
    /// frontmatter 的文档为准。只有一个同名子目录（trash/、inbox/…）
    /// 不算：那正是用户自己的普通文件夹的样子，接受它就等于让自动
    /// 清理去永久删除用户的文件（S3 的清理只认 NotchDrop 文档）。
    /// 扫描有上限：一个很大、又没有索引的文件夹是用户的，不是库。
    static func looksLikeLibrary(_ dir: URL) -> Bool {
        let fm = FileManager.default
        let store = LibraryStore(root: dir)
        if fm.fileExists(atPath: store.indexDir.appendingPathComponent("index.sqlite").path) {
            return true
        }
        var scanned = 0
        for root in [store.inbox, store.library, store.topics, store.archiveDir, store.trash] {
            guard let e = fm.enumerator(at: root, includingPropertiesForKeys: nil) else { continue }
            for case let u as URL in e {
                guard u.pathExtension == "md" else { continue }
                scanned += 1
                if scanned > 500 { return false }
                guard let data = try? Data(contentsOf: u),
                      let f = Frontmatter.parse(data),
                      let id = f.string("id"), !id.isEmpty else { continue }
                return true
            }
        }
        return false
    }
}