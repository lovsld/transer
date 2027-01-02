import Foundation

/// Centralized UI strings (DESIGN_RAG.md §12.8): zh first, en second; every
/// user-visible string goes through here — no scattered literals. New
/// languages are new tables; `Strings.lang` picks.
enum Strings {
    enum Lang { case zh, en }

    static var lang: Lang = {
        #if DEBUG
        let id = Locale.preferredLanguages.first ?? "zh"
        #else
        let id = Locale.preferredLanguages.first ?? "zh"
        #endif
        return id.hasPrefix("en") ? .en : .zh
    }()

    private static func pick(_ zh: String, _ en: String) -> String {
        lang == .en ? en : zh
    }

    // MARK: notch shell

    static var dropHint: String { pick("松手转文字", "Drop to convert") }
    static var done: String { pick("完成", "Done") }
    static func doneWithFailures(_ n: Int) -> String {
        lang == .en ? "Done, \(n) failed" : "完成,\(n) 失败"
    }
    static var clearFailures: String { pick("清除", "Clear") }
    static var notConfigured: String {
        pick("未配置 — 在设置里填 base_url 与 model", "Not configured — set base_url and model in Settings")
    }

    // MARK: ask (spec §3.2)

    static var askNoContext: String {
        pick("知识库里没有相关内容", "Nothing related in the library")
    }
    static var askRefusedNoCitations: String {
        pick("模型没有给出可核验的引用,已按拒答处理",
             "The model gave no verifiable citations — treated as a refusal")
    }
    static var askBudgetExceeded: String {
        pick("今日用量已达上限,提问已暂停", "Daily usage limit reached — asking paused")
    }
    static func askNetwork(_ reason: String) -> String {
        lang == .en ? "Network error: \(reason)" : "网络错误:\(reason)"
    }
    static func askBadReply(_ reason: String) -> String {
        lang == .en ? "The model returned something unusable: \(reason)"
                    : "模型返回了无法使用的内容:\(reason)"
    }

    // MARK: trash / cleanup (spec §3.5)

    /// First empty-trash prompt: states the count, asks for confirmation.
    static func trashConfirmEmpty(_ n: Int) -> String {
        lang == .en ? "Empty the trash? \(n) file(s) will be deleted permanently."
                    : "清空回收站?\(n) 个文件将被永久删除。"
    }
    /// Second empty-trash prompt (double confirmation, spec §3.5).
    static var trashConfirmEmptyAgain: String {
        pick("再次确认:此操作不可撤销", "Confirm again: this cannot be undone")
    }
    static func trashEmptied(_ n: Int) -> String {
        lang == .en ? "Trash emptied (\(n) deleted)" : "回收站已清空(删除 \(n) 项)"
    }
    /// Re-cost warning shown BEFORE cleaning the embedding cache: the chunks
    /// that would need (paid) re-embedding afterwards.
    static func cacheCleanWarning(_ chunks: Int) -> String {
        lang == .en ? "Cleaning the cache means \(chunks) chunk(s) must be re-embedded — this may cost money."
                    : "清理缓存后需重新嵌入 \(chunks) 个分块,可能产生费用。"
    }
    static func cacheCleaned(_ n: Int) -> String {
        lang == .en ? "Embedding cache cleaned (\(n) entries)" : "嵌入缓存已清理(\(n) 条)"
    }
    /// S4 A7: title + body shown BEFORE an embedding-model change is applied
    /// — the index gets rebuilt and roughly how many paid embedding calls
    /// remain after cache hits.
    static var reembedConfirmTitle: String {
        pick("更换嵌入模型？", "Switch embedding model?")
    }
    static func reembedWarning(_ chunks: Int, _ estCalls: Int) -> String {
        lang == .en
            ? "Switching the embedding model rebuilds the index: \(chunks) chunk(s) in total, about \(estCalls) paid embedding call(s) after cache hits."
            : "更换嵌入模型将重建索引：共 \(chunks) 个分块，缓存命中后约需 \(estCalls) 次嵌入调用。"
    }
    static func docTrashed(_ title: String) -> String {
        lang == .en ? "Moved to trash: \(title)" : "已移到回收站:\(title)"
    }
    static func docRestored(_ title: String) -> String {
        lang == .en ? "Restored: \(title)" : "已恢复:\(title)"
    }
    static func docArchived(_ title: String) -> String {
        lang == .en ? "Archived: \(title)" : "已归档:\(title)"
    }
    /// S1 review#3 应改 3: a restore whose jobs-table write failed — the
    /// document is back in the trash, so the user can retry from there.
    static func trashRestoreFailed(_ title: String) -> String {
        lang == .en
            ? "Could not restore \(title) — it stayed in the trash. Try again."
            : "恢复 \(title) 失败，文档仍在回收站，请重试。"
    }

    // MARK: engine failure (step S2)

    static var engineFailedTitle: String {
        pick("转换引擎不可用", "Conversion engine unavailable")
    }
    static var engineRetry: String {
        pick("重试", "Retry")
    }

    // MARK: index open failure (S1)

    static var indexOpenFailedTitle: String {
        pick("知识库索引打不开", "Knowledge base index could not be opened")
    }
    static var indexerNoProgress: String {
        pick("入库没有进展（数据库写入失败？），30 秒后重试",
             "Indexing made no progress (database write failure?); retrying in 30s")
    }
    /// S1 review#3 小问题: the resident matrix could not be loaded from the
    /// index — vector search is off until the next model switch or restart.
    static func matrixReloadFailed(_ reason: String) -> String {
        lang == .en
            ? "Vector index reload failed: \(reason). Search still works on full text; restart to retry."
            : "向量矩阵重载失败：\(reason)。全文搜索仍可用，重启后重试。"
    }
    static func indexOpenFailed(_ reason: String) -> String {
        lang == .en
            ? "The index file could not be opened: \(reason). Your documents are still in the library folder — nothing was deleted."
            : "索引文件打不开:\(reason)。文档仍在库目录里,没有被删除。"
    }

    // MARK: library failure-page escape hatches (S4 A9)

    static var openSettings: String {
        pick("打开设置…", "Open Settings…")
    }
    static var chooseLibraryLocation: String {
        pick("选择知识库位置…", "Choose library location…")
    }
    static var newLibrary: String {
        pick("新建知识库…", "New library…")
    }
    /// S4 合并前第 3 项：设置页手填的知识库位置是相对路径时的提示——
    /// 相对路径按当前目录解释，重启后打不开库。
    static func libraryRelativePath(_ path: String) -> String {
        lang == .en
            ? "The library location must be an absolute path: \(path) is relative — it would be resolved against the working directory and break after a restart. Type an absolute path, or use 「Choose…」."
            : "知识库位置必须是绝对路径:\(path) 是相对路径——会按当前目录解释,重启后打不开库。请填写绝对路径,或用「选择…」。"
    }
    /// S4 review 第 2 轮 应改 4：目标位于当前或记录过的知识库内部时的
    /// 拒绝理由——点名所在的知识库，说明库内不能再建库。
    static func libraryInsideLibrary(_ target: String, _ root: String) -> String {
        lang == .en
            ? "That directory is inside a knowledge library: \(target) lies within \(root). A library cannot live inside another — choose a location outside the library."
            : "这个目录在知识库内部:\(target) 位于 \(root) 之内——知识库里面不能再建一个知识库。请选择知识库外面的位置。"
    }
    /// S4 review 第 2 轮 应改 3：确认换模型后排重建任务失败的用户可见
    /// 原因（知识库窗口横幅 + 设置页），并告诉用户重试方式。
    static func reembedEnqueueFailed(_ reason: String) -> String {
        lang == .en
            ? "Rebuild could not be queued: \(reason). The old model's vectors are still in the database — save again to retry."
            : "重建任务排队失败:\(reason)。旧模型的向量仍在数据库里——再次保存可重试。"
    }
    /// S4 review 第 2 轮 必改 1：「新建知识库」只接受空目录或不存在的
    /// 目录——非空目录里的东西会被建成库的子目录结构包围，用户会以为
    /// 那就是库，自动清理随后可能永久删除其中的文件。
    static func libraryNewNeedsEmpty(_ path: String) -> String {
        lang == .en
            ? "New library needs an empty folder: \(path) already holds files. Choose an empty folder, or use 「Choose library location」 to point at an existing library."
            : "「新建知识库」需要一个空文件夹:\(path) 里已有内容。请选一个空文件夹,或用「选择知识库位置」指向已有的知识库。"
    }
    /// S4 review 第 1 轮 必改 2：「选择知识库位置」选到非空且不是知识库的
    /// 目录时的拒绝理由。
    static func libraryNotAKnowledgeBase(_ path: String) -> String {
        lang == .en
            ? "Not a library directory: \(path). It is not empty and holds no library folders — choose an empty folder or an existing library, or use 「New library」."
            : "不是知识库目录:\(path)。它既不为空、里面也没有知识库目录——请选择空文件夹或已有的知识库,或改用「新建知识库」。"
    }
    /// The settings-page hint for the library-location field (S4 A9).
    static var libraryDirHint: String {
        pick("留空 = 默认 ~/NotchDropLibrary;修改后重启生效,库被移走时可在失败页直接改",
             "Empty = default ~/NotchDropLibrary. Takes effect on restart; if the library was moved, use the failure page to change it directly.")
    }

    // MARK: corrupt settings (S3 review 第 1 轮 必改 1)

    /// Shown when settings.json exists but cannot be decoded: the app is
    /// running on defaults it never asked for, and destructive automation
    /// (trash auto-clean) is paused until the file is readable again.
    /// `backupName` (S4 A2): the corrupt file was backed up before the
    /// notice — point at it so the user can restore.
    static func settingsCorrupt(_ reason: String, backupName: String? = nil) -> String {
        let backup = backupName.map { "原文件已备份为 \($0),可从备份恢复。" } ?? ""
        let backupEn = backupName.map { "The original was backed up to \($0) — you can restore from it. " } ?? ""
        return lang == .en
            ? "Settings file could not be read: \(reason). \(backupEn)Defaults are in use and trash auto-clean is paused — nothing will be deleted until the file is fixed."
            : "设置文件读不出来:\(reason)。\(backup)当前使用默认值,回收站自动清理已暂停——修好文件前不会删除任何东西。"
    }

    // MARK: moved / missing library (S3 review 第 1 轮 必改 4)

    /// Shown when the recorded library root is gone — the whole library was
    /// moved or its volume unmounted. The app refuses to create an empty
    /// library at the old path.
    static func libraryMoved(_ path: String) -> String {
        lang == .en
            ? "The knowledge base at \(path) is no longer where it was — it may have been moved, or its volume unmounted. NotchDrop will not create an empty library at the old path; point the settings at the library's new location."
            : "位于 \(path) 的知识库已不在原位——可能被整体移走,或所在卷宗已卸载。NotchDrop 不会在原路径新建空库;请在设置里把知识库指向新位置。"
    }

    /// Shown in the KB window when the root is there but subdirectories are
    /// gone — they are NOT recreated (an empty directory would hide what
    /// happened), the user sees which ones are missing.
    static func libraryDirsMissing(_ dirs: [String]) -> String {
        let list = dirs.joined(separator: "、")
        return lang == .en
            ? "Library subdirectories are missing and were not recreated: \(list). The library may be on an unmounted volume — nothing was deleted."
            : "知识库子目录缺失,未自动重建:\(list)。知识库可能在已卸载的卷宗上——没有删除任何东西。"
    }
}