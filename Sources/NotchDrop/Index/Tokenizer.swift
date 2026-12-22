import Foundation
import NaturalLanguage

/// CJK-aware tokenizer for the FTS5 index (DESIGN_RAG.md §5.3): FTS5's
/// default unicode61 treats a run of Han/Kana as ONE token, so substring
/// queries miss. We pre-tokenize with NLTokenizer (language-aware for
/// zh/ja) on BOTH the write and query sides and store space-joined tokens.
/// Trigram stays a bench baseline only (misses two-char Chinese words).
enum Tokenizer {
    static func tokens(_ text: String) -> [String] {
        let t = NLTokenizer(unit: .word)
        t.string = text
        var out: [String] = []
        t.enumerateTokens(in: text.startIndex..<text.endIndex) { range, _ in
            let tok = String(text[range]).lowercased()
            if !tok.allSatisfy({ $0 == " " || $0 == "\n" || $0 == "\t" }) { out.append(tok) }
            return true
        }
        return out
    }

    /// Space-joined tokens for storage/query in FTS5.
    static func ftsValue(_ text: String) -> String { tokens(text).joined(separator: " ") }

    /// Query expression: tokens OR-ed for recall, ranked by bm25. (Phase 2
    /// refines to mixed AND/OR with category filters.)
    static func ftsQuery(_ text: String) -> String {
        let ts = tokens(text)
        guard !ts.isEmpty else { return "" }
        return ts.map { "\"\($0.replacingOccurrences(of: "\"", with: "\"\""))\"" }
            .joined(separator: " OR ")
    }
}