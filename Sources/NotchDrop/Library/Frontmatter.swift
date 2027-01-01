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
    /// The file's line ending, recorded at parse time; serialize reuses it
    /// so a CRLF document never gets mixed endings (fix 2).
    var newline: String = "\n"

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
        fm.newline = nl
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
    /// Values are sanitized (control chars → spaces, whitespace collapsed)
    /// and quoted per YAML rules — a model reply can never inject a line
    /// break, a stray `---`, or a forged key here (fix 2).
    mutating func set(_ key: String, _ value: String) {
        let rendered = "\(key): " + Self.renderScalar(value)
        if let idx = entries.firstIndex(where: { $0.key == key }) {
            entries[idx] = Entry(key: key, raw: [rendered])
        } else {
            entries.append(Entry(key: key, raw: [rendered]))
        }
    }

    /// Boolean scalar — renders unquoted (`generated: false`).
    mutating func setBool(_ key: String, _ value: Bool) {
        Self.replace(&entries, key: key, line: "\(key): \(value)")
    }

    /// S3 item 1: drop an entry outright. Used when a file leaves the trash —
    /// `trashed_from`/`trashed_at` must not survive the move back, or the
    /// restored document still reads as trashed.
    mutating func remove(_ key: String) {
        entries.removeAll { $0.key == key }
    }

    /// Integer scalar — renders unquoted.
    mutating func setInt(_ key: String, _ value: Int) {
        Self.replace(&entries, key: key, line: "\(key): \(value)")
    }

    /// Replace (or append) a flow-list entry. Each item is sanitized and
    /// quoted per YAML rules.
    mutating func setList(_ key: String, _ values: [String]) {
        let inner = values.map(Self.renderScalar).joined(separator: ", ")
        Self.replace(&entries, key: key, line: "\(key): [\(inner)]")
    }

    private static func replace(_ entries: inout [Entry], key: String, line: String) {
        if let idx = entries.firstIndex(where: { $0.key == key }) {
            entries[idx] = Entry(key: key, raw: [line])
        } else {
            entries.append(Entry(key: key, raw: [line]))
        }
    }

    // MARK: scalar rendering (the single hygiene entry point)

    /// Control characters (Unicode Cc, incl. U+2028/U+2029) → spaces,
    /// consecutive whitespace collapsed, trimmed.
    static func sanitize(_ value: String) -> String {
        var out = ""
        out.reserveCapacity(value.count)
        var pendingSpace = false
        for scal in value.unicodeScalars {
            // Unicode Cc (control) plus the two line separators.
            let isControl = (scal.value >= 0x00 && scal.value <= 0x1F)
                || (scal.value >= 0x7F && scal.value <= 0x9F)
            if isControl || scal == "\u{2028}" || scal == "\u{2029}" || scal == " " || scal == "\t" {
                pendingSpace = true
            } else {
                if pendingSpace, !out.isEmpty { out.append(" ") }
                pendingSpace = false
                out.unicodeScalars.append(scal)
            }
        }
        return out
    }

    /// Sanitized scalar, double-quoted when YAML would otherwise reinterpret
    /// it: empty, YAML indicator start (`- ? : , [ ] { } # & * ! | > ' " % @`
    /// and backtick), contains ": " or " #", or looks like bool/null/number.
    static func renderScalar(_ value: String) -> String {
        let s = sanitize(value)
        guard !needsQuotes(s) else {
            let esc = s.replacingOccurrences(of: "\\", with: "\\\\")
                .replacingOccurrences(of: "\"", with: "\\\"")
            return "\"\(esc)\""
        }
        return s
    }

    static func needsQuotes(_ s: String) -> Bool {
        if s.isEmpty { return true }
        let indicators: Set<Character> = Set("-?:,[]{}#&*!|>'\"%@`")
        if indicators.contains(s.first!) { return true }
        if s.contains(": ") || s.contains(" #") { return true }
        if s.contains(",") || s.contains("[") || s.contains("]") { return true } // flow context
        let lowered = s.lowercased()
        if ["true", "false", "yes", "no", "null", "~"].contains(lowered) { return true }
        if Double(s) != nil { return true } // pure number / numeric lookalike
        return false
    }

    // MARK: serialize

    /// Uses the file's own line ending (CRLF stays CRLF — no mixed endings).
    func serialize() -> Data {
        let nl = newline
        var out = "---" + nl
        for e in entries { out += e.raw.joined(separator: nl) + nl }
        out += "---" + nl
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

/// Tiny helper so `sanitize` can build strings without String's growth quirks.
extension String {
    static func HeapString() -> String { "" }
}