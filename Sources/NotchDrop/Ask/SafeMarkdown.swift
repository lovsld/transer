import Foundation

/// Safe Markdown renderer for library documents and ask answers
/// (spec §3.3 / DESIGN_RAG.md §6.9). NO WKWebView, ever: blocks are parsed
/// into plain data the UI renders with native Text/AttributedString only.
///
/// Hard rules, all enforced here (not in the UI):
/// - No remote resource is ever loaded. `![alt](http://…)` renders the alt
///   text; the href is DROPPED, not even kept for display. Raw HTML stays
///   literal text (`<img src=…>` is inert because nothing parses it).
/// - Links are classified by scheme: http/https require an explicit
///   confirmation showing the FULL url; mailto is safe to open; everything
///   else (file:, javascript:, data:, …) is rejected — the link is not
///   clickable at all.
/// - Deliberately NOT handled: autolinks (`<http://…>` stays text), bare
///   URLs (not clickable), `_`/`__` emphasis (would break snake_case code
///   identifiers). `**`/`*` bold-italic markers are stripped.
enum SafeMarkdown {
    enum LinkVerdict: Equatable {
        /// http/https: UI must confirm with the full URL before opening.
        case confirm(String)
        /// mailto: safe, UI opens directly.
        case mailto(String)
        /// Everything else: not clickable.
        case reject(String)
    }

    struct Link {
        var title: String
        var href: String        // kept for display in the confirmation
        var verdict: LinkVerdict
    }

    struct Block {
        enum Kind: Equatable {
            case heading(Int)
            case paragraph
            case code(language: String?)
            case quote
            case listItem(indent: Int)
            case rule
        }
        var kind: Kind
        /// Inline-processed text: markup stripped, image hrefs dropped.
        var text: String
        var links: [Link]
        /// Step 2f fix §3: source range in the parsed markdown — Character
        /// offsets, half-open [srcStart, srcEnd), covering the RAW lines
        /// this block came from (markup included). Citation scrolling maps
        /// a chunk's body range onto blocks by overlap instead of matching
        /// stripped text against a raw snippet, which failed on any
        /// Markdown markup (headings, bold, links, code fences).
        var srcStart: Int = 0
        var srcEnd: Int = 0
    }

    // MARK: link verdict

    /// Scheme whitelist with smuggling guards: whitespace/control characters
    /// inside the href are rejected outright (`java\tscript:alert(1)` style
    /// tricks must never reach URL(string:)).
    static func verdict(for rawHref: String) -> LinkVerdict {
        let href = rawHref.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !href.isEmpty else { return .reject(rawHref) }
        for ch in href where ch.isWhitespace || (ch.isASCII && ch < " ") || ch == "\u{7F}" {
            return .reject(rawHref)
        }
        guard let url = URL(string: href), let scheme = url.scheme?.lowercased() else {
            return .reject(rawHref)
        }
        switch scheme {
        case "http", "https": return .confirm(href)
        case "mailto": return .mailto(href)
        default: return .reject(rawHref)   // file, javascript, data, vbscript, …
        }
    }

    // MARK: block parsing

    /// Line-based block parser. Unknown line shapes fall back to paragraph
    /// text; nothing here can trigger a load.
    ///
    /// Step 2f fix §3: every block records its SOURCE range (Character
    /// offsets into `markdown`, half-open) — the raw lines, markup included.
    static func blocks(_ markdown: String) -> [Block] {
        var out: [Block] = []
        var para: [String] = []
        var paraStart = 0, paraEnd = 0
        var code: [String]? = nil
        var codeLang: String? = nil
        var codeStart = 0
        var quote: [String] = []
        var quoteStart = 0, quoteEnd = 0

        func flushPara() {
            if !para.isEmpty {
                let (text, links) = inline(para.joined(separator: " "))
                out.append(Block(kind: .paragraph, text: text, links: links,
                                 srcStart: paraStart, srcEnd: paraEnd))
                para = []
            }
        }
        func flushQuote() {
            if !quote.isEmpty {
                let (text, links) = inline(quote.joined(separator: " "))
                out.append(Block(kind: .quote, text: text, links: links,
                                 srcStart: quoteStart, srcEnd: quoteEnd))
                quote = []
            }
        }

        // Raw lines with cumulative Character offsets (the "\n" counts 1).
        var lines: [(raw: String, start: Int, end: Int)] = []
        var off = 0
        for raw in markdown.split(separator: "\n", omittingEmptySubsequences: false) {
            let s = String(raw)
            lines.append((s, off, off + s.count))
            off += s.count + 1
        }

        for (ln, start, end) in lines {
            let line = ln.trimmingCharacters(in: .whitespaces)
            // Code fence: raw text, no inline processing inside.
            if line.hasPrefix("```") {
                if code == nil {
                    flushPara(); flushQuote()
                    codeLang = String(line.dropFirst(3)).trimmingCharacters(in: .whitespaces)
                    code = []
                    codeStart = start
                } else {
                    out.append(Block(kind: .code(language: codeLang),
                                     text: (code ?? []).joined(separator: "\n"), links: [],
                                     srcStart: codeStart, srcEnd: end))
                    code = nil; codeLang = nil
                }
                continue
            }
            if code != nil {
                code?.append(ln)
                continue
            }
            if line.isEmpty {
                flushPara(); flushQuote()
                continue
            }
            if line.hasPrefix("#") {
                let level = min(max(line.prefix { $0 == "#" }.count, 1), 6)
                let text = String(line.dropFirst(level)).trimmingCharacters(in: .whitespaces)
                if !text.isEmpty {
                    flushPara(); flushQuote()
                    let (t, links) = inline(text)
                    out.append(Block(kind: .heading(level), text: t, links: links,
                                     srcStart: start, srcEnd: end))
                }
                continue
            }
            if line == "---" || line == "***" || line == "___" {
                flushPara(); flushQuote()
                out.append(Block(kind: .rule, text: "", links: [],
                                 srcStart: start, srcEnd: end))
                continue
            }
            if line.hasPrefix(">") {
                flushPara()
                if quote.isEmpty { quoteStart = start }
                quote.append(String(line.dropFirst().trimmingCharacters(in: .whitespaces)))
                quoteEnd = end
                continue
            }
            flushQuote()
            if let (indent, itemText) = listItem(line) {
                flushPara()
                let (t, links) = inline(itemText)
                out.append(Block(kind: .listItem(indent: indent), text: t, links: links,
                                 srcStart: start, srcEnd: end))
                continue
            }
            if para.isEmpty { paraStart = start }
            para.append(line)
            paraEnd = end
        }
        flushPara()
        if let c = code {   // unterminated fence: still inert text
            out.append(Block(kind: .code(language: codeLang),
                             text: c.joined(separator: "\n"), links: [],
                             srcStart: codeStart, srcEnd: lines.last?.end ?? 0))
        }
        return out
    }

    /// Step 2f fix §3: the first block whose SOURCE range overlaps `range`
    /// (Character offsets into the same source string) — the citation
    /// scroll target. nil when no block covers the range.
    static func blockIndex(overlapping range: Range<Int>, in blocks: [Block]) -> Int? {
        blocks.firstIndex { $0.srcStart < range.upperBound && $0.srcEnd > range.lowerBound }
    }

    /// `- item` / `* item` / `+ item` / `1. item` / `1) item` → (indent, text).
    private static func listItem(_ line: String) -> (Int, String)? {
        let leading = line.prefix { $0 == " " || $0 == "\t" }.count
        guard leading <= 12 else { return nil }        // deeper = not a top-level item
        let rest = String(line.dropFirst(leading))
        for marker in ["- ", "* ", "+ "] where rest.hasPrefix(marker) {
            return (leading / 2, String(rest.dropFirst(2)))
        }
        var digits = rest.startIndex
        var n = 0
        while digits < rest.endIndex, rest[digits].isNumber, n < 9 {
            n += 1; digits = rest.index(after: digits)
        }
        if n > 0, digits < rest.endIndex, rest[digits] == "." || rest[digits] == ")" {
            let after = rest.index(after: digits)
            if after < rest.endIndex, rest[after] == " " {
                return (leading / 2, String(rest[after...]))
            }
        }
        return nil
    }

    // MARK: inline processing

    /// Inline pass producing (stripped text, links):
    /// `![alt](href)` → alt text only (href dropped); `[t](href)` → title +
    /// classified link; `` `code` `` → inner text; `**`/`*` markers stripped.
    /// Everything else (including raw HTML) stays literal.
    static func inline(_ text: String) -> (text: String, links: [Link]) {
        var out = ""
        var links: [Link] = []
        let chars = Array(text)
        var i = 0
        while i < chars.count {
            let ch = chars[i]
            if ch == "`", let end = nextBacktick(from: i + 1, in: chars) {
                out.append(contentsOf: chars[(i + 1)..<end])   // code: keep inner text
                i = end
            } else if ch == "!", i + 1 < chars.count, chars[i + 1] == "[",
                      let r = readBracketed(from: i + 2, in: chars),
                      r.end < chars.count, chars[r.end] == "(",
                      let p = readParens(from: r.end + 1, in: chars) {
                out.append(contentsOf: r.text)                 // image: alt only
                i = p.end
            } else if ch == "[",
                      let r = readBracketed(from: i + 1, in: chars),
                      r.end < chars.count, chars[r.end] == "(",
                      let p = readParens(from: r.end + 1, in: chars) {
                out.append(contentsOf: r.text.isEmpty ? p.href : r.text)
                links.append(Link(title: r.text.isEmpty ? p.href : r.text, href: p.href,
                                  verdict: verdict(for: p.href)))
                i = p.end
            } else if ch == "*", i + 1 < chars.count, chars[i + 1] == "*" {
                i += 2                                          // `**` stripped
            } else if ch == "*" {
                i += 1                                          // `*` stripped
            } else {
                out.append(ch)
                i += 1
            }
        }
        return (out, links)
    }

    /// Plain-text rendering for tests/clipboard: block texts already carry
    /// the stripping rules; this just joins them.
    static func plainText(_ markdown: String) -> String {
        blocks(markdown).map(\.text).joined(separator: "\n")
    }

    // MARK: pure bracket readers

    /// Index just past the backtick closing an inline-code span.
    private static func nextBacktick(from start: Int, in chars: [Character]) -> Int? {
        var i = start
        while i < chars.count {
            if chars[i] == "`" { return i }
            i += 1
        }
        return nil
    }

    /// Reads `[...]` content starting AT the char after `[`. Returns the
    /// inner text and the index just past `]` (the `(` that must follow).
    private static func readBracketed(from start: Int, in chars: [Character])
        -> (text: String, end: Int)? {
        var depth = 0
        var i = start
        var out: [Character] = []
        while i < chars.count {
            let ch = chars[i]
            if ch == "\\", i + 1 < chars.count { out.append(chars[i + 1]); i += 2; continue }
            if ch == "[" { depth += 1 }
            if ch == "]" {
                if depth == 0 { return (String(out), i + 1) }
                depth -= 1
            }
            out.append(ch)
            i += 1
        }
        return nil
    }

    /// Reads `(...)` content starting AT the char after `(`.
    private static func readParens(from start: Int, in chars: [Character])
        -> (href: String, end: Int)? {
        var depth = 0
        var i = start
        var out: [Character] = []
        while i < chars.count {
            let ch = chars[i]
            if ch == "(" { depth += 1 }
            if ch == ")" {
                if depth == 0 {
                    return (String(out).trimmingCharacters(in: .whitespacesAndNewlines), i + 1)
                }
                depth -= 1
            }
            out.append(ch)
            i += 1
        }
        return nil
    }
}