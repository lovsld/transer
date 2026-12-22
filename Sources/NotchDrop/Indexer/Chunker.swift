import Foundation

/// Markdown-aware chunking: split on headings first, then hard-wrap long
/// sections with a small overlap (sizes configurable, DESIGN_RAG.md §7.4).
enum Chunker {
    static let defaultMaxChars = 1200
    static let defaultOverlap = 120

    static func chunk(_ text: String, maxChars: Int = defaultMaxChars,
                      overlap: Int = defaultOverlap) -> [String] {
        let lines = text.components(separatedBy: "\n")
        // 1. split into sections at ATX headings
        var sections: [(heading: String, body: [String])] = []
        var current: [String] = []
        for line in lines {
            if line.hasPrefix("#"), !current.isEmpty {
                sections.append(("", current))
                current = [line]
            } else {
                current.append(line)
            }
        }
        if !current.isEmpty { sections.append(("", current)) }

        // 2. hard-wrap each section with overlap
        var out: [String] = []
        for (_, body) in sections {
            let s = body.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
            if s.isEmpty { continue }
            if s.count <= maxChars { out.append(s); continue }
            var start = 0
            let chars = Array(s)
            while start < chars.count {
                let end = min(start + maxChars, chars.count)
                out.append(String(chars[start..<end]))
                if end == chars.count { break }
                start = max(0, end - overlap)
            }
        }
        return out
    }
}