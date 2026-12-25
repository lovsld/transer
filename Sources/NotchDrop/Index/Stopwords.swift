import Foundation

/// Stopword lists for the content-word gate (step 2d.5 A). Purpose: a query
/// made only of function words ("今天的天气是什么" → 今天/天气 survive, but
/// 的/是/什么 do not) must not produce FTS "evidence" — otherwise the ask
/// refusal gate ("no FTS hit AND weak vector → refuse without a chat call")
/// almost never fires, because 的/是/the/is match nearly every document.
///
/// Design rules for this list (acceptance: asktest §0):
/// - Function words, question words, copulas, pronouns ONLY. Never remove a
///   meaningful two-char content word: 语法, 文档, 内容, 天气, 水果, 清单,
///   学习, 笔记 must all survive.
/// - Exact-match on the lowercased token (the tokenizer lowercases); no
///   stemming, no substring matching — a stopword is the whole token.
/// - Conservative by construction: when in doubt, keep the word. A kept
///   stopword only weakens the gate slightly; a wrongly-removed content word
///   silently kills recall.
enum Stopwords {
    /// Chinese function words + question words.
    static let zh: Set<String> = [
        "的", "地", "得", "了", "是", "在", "有", "和", "就", "都",
        "而", "及", "与", "或", "等", "中", "为", "以", "于", "上",
        "下", "也", "很", "到", "说", "要", "去", "会", "着", "没",
        "没有", "不", "把", "被", "给", "让", "向", "从", "当", "才",
        "已", "又", "再", "还", "只", "更", "最", "太",
        "你", "我", "他", "她", "它", "我们", "你们", "他们", "它们",
        "这", "那", "这个", "那个", "这里", "那里", "这样", "那样",
        "这么", "那么", "之", "其", "此", "该", "各", "每", "个", "些",
        "什么", "怎么", "怎样", "咋", "多少", "几", "哪", "哪个",
        "哪里", "哪些", "何时", "如何",
        "吗", "呢", "啊", "吧", "嘛", "哦", "哟",
    ]

    /// Japanese particles / copulas / question words.
    static let ja: Set<String> = [
        "の", "は", "に", "を", "で", "と", "も", "か", "な", "へ",
        "です", "ます", "だ", "である", "ある", "いる",
        "これ", "それ", "これら", "それら", "ここ", "そこ",
        "何", "なに", "どう", "どこ", "いつ", "誰", "どれ",
        "から", "まで", "より", "だけ", "ほど",
    ]

    /// English function words + question words.
    static let en: Set<String> = [
        "the", "a", "an", "and", "or", "but", "if", "then", "than",
        "that", "this", "these", "those", "of", "to", "in", "on", "at",
        "for", "with", "from", "by", "as", "about", "into", "over",
        "after", "before", "is", "are", "was", "were", "am", "be",
        "been", "being", "do", "does", "did", "have", "has", "had",
        "will", "would", "can", "could", "shall", "should", "may",
        "might", "must", "not", "no", "so", "too", "very", "just",
        "i", "you", "he", "she", "it", "we", "they", "them", "his",
        "her", "my", "your", "our", "its", "me", "him", "us",
        "what", "when", "where", "which", "who", "whom", "whose",
        "why", "how", "there", "here", "up", "down", "out", "off",
    ]

    /// Union, built once.
    static let all: Set<String> = {
        var s = zh
        s.formUnion(ja)
        s.formUnion(en)
        return s
    }()

    static func isStopword(_ token: String) -> Bool {
        all.contains(token.lowercased())
    }

    /// Pure punctuation/symbol/whitespace tokens carry no search meaning.
    /// (NLTokenizer rarely emits these, but mixed-script text can.)
    static func isPunctuation(_ token: String) -> Bool {
        guard !token.isEmpty else { return true }
        for ch in token where ch.isLetter || ch.isNumber { return false }
        return true
    }

    /// A token counts as content iff it is neither a stopword nor punctuation.
    static func isContent(_ token: String) -> Bool {
        !isStopword(token) && !isPunctuation(token)
    }
}