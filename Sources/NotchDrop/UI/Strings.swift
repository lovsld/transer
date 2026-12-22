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
}