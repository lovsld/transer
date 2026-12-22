import Foundation

/// YAML-frontmatter subset with **lossless round-trip**: every entry keeps
/// its raw source text (including block scalars and unknown keys added by
/// Obsidian or the user); updates replace only the touched entry. The body
/// is kept byte-for-byte and never parsed.
///
/// Supported syntax (the subset Obsidian/markdown tools emit):
///   key: value            (plain, single/double quoted)
///   key: [a, b]           (flow list of scalars)
///   key:                  (block: nested `  - item` list, or `|`/`>` scalar)
///   # comment             (opaque line, preserved in place)
struct Frontmatter {
    /// One entry: a key's raw source lines (first line + continuation lines
    /// for block values), or an opaque line (comment) with key nil.
    struct Entry {
        var key: String?
        var raw: [String] // source lines, indentation included
    }

    var entries: [Entry] = []
    /// Body INCLUDING the leading newline after the closing `---`.
    var body: Data = Data()

    private static let encoder: JSONEncoder = {
        let e = JSONEncoder()
        e.outputFormatting = [.sortedKeys]
        return e
    }()

    // MARK: parse

    /// Returns nil when the file has no frontmatter (body-only documents).
    static func parse(_ data: Data) -> Frontmatter? {
        guard let text = String(data: data, encoding: .utf8) else { return nil }
        let nl: String
        if text.hasPrefix("---\n") { nl = "\n" }
        else if text.hasPrefix("---\r\n") { nl = "\r\n" }
        else { return nil }
        var lines = Array(text.components(separatedBy: nl))
        lines.removeFirst() // opening ---
        guard let closeIdx = lines.firstIndex(where: { $0 == "---" || $0 == "---\r" }) else {
            return nil
        }
        var fm = Frontmatter()
        var i = 0
        while i < closeIdx {
            let line = lines[i]
            if line.isEmpty || line.trimmingCharacters(in: .whitespaces).hasPrefix("#") {
                fm.entries.append(Entry(key: nil, raw: [line]))
                i += 1
                continue
            }
            guard let colon = line.firstIndex(of: ":") else {
                fm.entries.append(Entry(key: nil, raw: [line]))
                i += 1
                continue
            }
            let key = String(line[line.startIndex..<colon]).trimmingCharacters(in: .whitespaces)
            let rest = String(line[line.index(after: colon)...])
                .trimmingCharacters(in: .whitespaces)
            var raw = [line]
            i += 1
            if rest.isEmpty || rest == "|" || rest == ">" || rest == "|-" || rest == ">-" {
                // block value or block list: consume indented continuation lines
                while i < closeIdx {
                    let next = lines[i]
                    if next.hasPrefix("  ") || next.hasPrefix("\t") {
                        raw.append(next)
                        i += 1
                    } else { break }
                }
            }
            fm.entries.append(Entry(key: key, raw: raw))
        }
        // body = everything after the closing delimiter line, byte-exact.
        // Offset from the ORIGINAL text: opening delimiter + each consumed
        // line plus its newline.
        var bodyStart = (text.hasPrefix("---\r\n") ? 5 : 4)
        for k in 0...closeIdx { bodyStart += lines[k].utf8.count + nl.utf8.count }
        fm.body = Data(text.utf8).suffix(from: min(bodyStart, text.utf8.count))
        return fm
    }

    // MARK: access

    func string(_ key: String) -> String? {
        guard let e = entries.first(where: { $0.key == key }) else { return nil }
        return Self.unquote(e.raw[0].split(separator: ":", maxSplits: 1)
            .dropFirst().joined(separator: ":").trimmingCharacters(in: .whitespaces))
    }

    func list(_ key: String) -> [String]? {
        guard let e = entries.first(where: { $0.key == key }) else { return nil }
        let first = e.raw[0]
        if let open = first.firstIndex(of: "["), let close = first.lastIndex(of: "]") {
            let inner = String(first[first.index(after: open)..<close])
            // split on commas OUTSIDE quotes
            var parts: [String] = []
            var current = ""
            var quoted: Character? = nil
            for ch in inner {
                if let q = quoted {
                    current.append(ch)
                    if ch == q { quoted = nil }
                } else if ch == "\"" || ch == "'" {
                    quoted = ch
                    current.append(ch)
                } else if ch == "," {
                    parts.append(current)
                    current = ""
                } else {
                    current.append(ch)
                }
            }
            parts.append(current)
            return parts.map {
                Self.unquote($0.trimmingCharacters(in: .whitespaces))
            }.filter { !$0.isEmpty }
        }
        // block list
        return e.raw.dropFirst().compactMap { line in
            let t = line.trimmingCharacters(in: .whitespaces)
            guard t.hasPrefix("- ") else { return nil }
            return Self.unquote(String(t.dropFirst(2)).trimmingCharacters(in: .whitespaces))
        }
    }

    // MARK: update

    /// Replace (or append) a scalar entry. Preserves position on update.
    mutating func set(_ key: String, _ value: String) {
        let quoted = value.contains(":") || value.contains("#") || value.hasPrefix(" ")
            || value.isEmpty
        let rendered = "\(key): " + (quoted ? "\"\(value.replacingOccurrences(of: "\"", with: "\\\""))\"" : value)
        if let idx = entries.firstIndex(where: { $0.key == key }) {
            entries[idx] = Entry(key: key, raw: [rendered])
        } else {
            entries.append(Entry(key: key, raw: [rendered]))
        }
    }

    /// Replace (or append) a flow-list entry.
    mutating func setList(_ key: String, _ values: [String]) {
        let inner = values.map { v -> String in
            v.contains(",") || v.contains("[") || v.contains("]")
                ? "\"\(v)\"" : v
        }.joined(separator: ", ")
        let rendered = "\(key): [\(inner)]"
        if let idx = entries.firstIndex(where: { $0.key == key }) {
            entries[idx] = Entry(key: key, raw: [rendered])
        } else {
            entries.append(Entry(key: key, raw: [rendered]))
        }
    }

    // MARK: serialize

    func serialize() -> Data {
        var out = "---\n"
        for e in entries { out += e.raw.joined(separator: "\n") + "\n" }
        out += "---\n"
        var data = Data(out.utf8)
        data.append(body)
        return data
    }

    private static func unquote(_ s: String) -> String {
        var t = s
        if t.count >= 2, let f = t.first, f == "\"" || f == "'" {
            if t.last == f { t.removeFirst(); t.removeLast() }
        }
        return t
    }
}