import Foundation

/// Field-level validation for values the Indexer writes back from model
/// output (fix 2). Frontmatter.set already guarantees single-line, properly
/// quoted YAML; this enforces the per-field CONTENT rules so a bad model
/// reply degrades to "empty field" instead of poisoning the library.
enum FieldSanitizer {
    static func summary(_ s: String) -> String {
        truncate(Frontmatter.sanitize(s), 400)
    }

    /// At most two levels (`A` or `A/B`), each level 1..30 chars;
    /// anything else → "" (document shows in 待整理, phase 2).
    static func category(_ s: String) -> String {
        let c = Frontmatter.sanitize(s)
        guard !c.isEmpty else { return "" }
        let parts = c.split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count <= 2 else { return "" }
        guard parts.allSatisfy({ !$0.isEmpty && $0.count <= 30 }) else { return "" }
        return parts.joined(separator: "/")
    }

    /// ≤5 tags; each 1..30 chars after stripping `, [ ] " ' # :` and
    /// whitespace; deduplicated; invalid items dropped.
    static func tags(_ ts: [String]) -> [String] {
        var seen = Set<String>()
        var out: [String] = []
        for t in ts {
            var s = Frontmatter.sanitize(t)
            for ch in [",", "[", "]", "\"", "'", "#", ":"] { s = s.replacingOccurrences(of: ch, with: "") }
            s = s.trimmingCharacters(in: .whitespaces)
            guard s.count >= 1, s.count <= 30, !seen.contains(s) else { continue }
            seen.insert(s)
            out.append(s)
            if out.count == 5 { break }
        }
        return out
    }

    /// `zh` / `en` / `zh-Hans` / `ja-Latn` style; anything else → "".
    static func language(_ s: String) -> String {
        let c = Frontmatter.sanitize(s)
        guard !c.isEmpty else { return "" }
        let base = c.split(separator: "-", maxSplits: 1).map(String.init)
        guard base[0].count >= 2, base[0].count <= 3,
              base[0].allSatisfy({ $0.isASCII && $0.isLetter && $0.isLowercase }) else { return "" }
        if base.count == 2 {
            let region = base[1]
            guard (2...8).contains(region.count),
                  region.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber) }) else { return "" }
        }
        return c
    }

    static func title(_ s: String) -> String {
        truncate(Frontmatter.sanitize(s), 200)
    }

    static func source(_ s: String) -> String {
        Frontmatter.sanitize(s)
    }

    private static func truncate(_ s: String, _ max: Int) -> String {
        s.count <= max ? s : String(s.prefix(max))
    }
}