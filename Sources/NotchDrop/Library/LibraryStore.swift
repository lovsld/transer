import CryptoKit
import Foundation

/// The Library on disk: directories, document files with lossless
/// frontmatter, hashing, moves, trash. Files are the source of truth; the
/// SQLite index is a rebuildable cache (IndexStore).
///
/// Layout (root configurable, default ~/NotchDropLibrary):
///   inbox/  library/YYYY/MM/<id>-<slug>.md  topics/  archive/  trash/  .index/
///
/// iCloud "optimize storage" may hand back placeholders — every read goes
/// through `readDocument`, which realizes the resource when needed.
struct LibraryDocument {
    var id: String
    var title: String
    var body: Data
    var url: URL
    /// Frontmatter provenance — the index's source/source_type/created
    /// columns must be rebuildable from the file alone (fix 3).
    var sourceType: String = "file"
    var source: String = ""
    var created: String = "" // ISO-8601 as stored in frontmatter
}

final class LibraryStore {
    let root: URL

    init(root: URL? = nil) {
        if let root {
            self.root = root
        } else if let env = ProcessInfo.processInfo.environment["NOTCH_LIBRARY_DIR"] {
            self.root = URL(fileURLWithPath: env)
        } else {
            self.root = FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent("NotchDropLibrary")
        }
    }

    var inbox: URL { root.appendingPathComponent("inbox") }
    var library: URL { root.appendingPathComponent("library") }
    var topics: URL { root.appendingPathComponent("topics") }
    var archiveDir: URL { root.appendingPathComponent("archive") }
    var trash: URL { root.appendingPathComponent("trash") }
    var indexDir: URL { root.appendingPathComponent(".index") }

    func ensureDirs() throws {
        let fm = FileManager.default
        for d in [inbox, library, topics, archiveDir, trash, indexDir] {
            try fm.createDirectory(at: d, withIntermediateDirectories: true)
        }
    }

    // MARK: hashing

    /// content_hash covers the **body only** — AI frontmatter updates
    /// (summary/tags/category) must not retrigger re-embedding.
    static func contentHash(_ body: Data) -> String {
        "sha256:" + SHA256.hash(data: body).map { String(format: "%02x", $0) }.joined()
    }

    // MARK: documents

    /// Write a new document into inbox/ with full frontmatter.
    @discardableResult
    func writeNew(id: String, title: String, sourceType: String, source: String,
                  body: Data, extra: [(String, String)] = []) throws -> URL {
        try ensureDirs()
        var fm = Frontmatter()
        fm.set("id", id)
        fm.set("title", FieldSanitizer.title(title))
        fm.set("source_type", sourceType)
        fm.set("source", FieldSanitizer.source(source))
        fm.set("created", ISO8601DateFormatter().string(from: Date()))
        fm.set("content_hash", Self.contentHash(body))
        fm.set("status", "inbox")
        fm.setBool("generated", false)
        fm.set("kind", "original")
        for (k, v) in extra { fm.set(k, v) }
        fm.body = body
        let url = inbox.appendingPathComponent("\(id)-\(Self.slug(title)).md")
        try fm.serialize().write(to: url, options: [.atomic])
        return url
    }

    /// Read a document; realizes iCloud placeholders before reading.
    func readDocument(at url: URL) throws -> LibraryDocument? {
        // NSURLUbiquitousItemIsDownloadedKey has no Swift overlay name in this
        // SDK; use the raw value. false = iCloud "optimize storage" placeholder.
        let dlKey = URLResourceKey(rawValue: "NSURLUbiquitousItemIsDownloadedKey")
        let resource = try url.resourceValues(forKeys: [dlKey])
        if let downloaded = resource.allValues[dlKey] as? Bool, downloaded == false {
            // iCloud "optimize storage" placeholder: materialize best effort
            // (plain Data read triggers the download; local-only files ignore it).
            _ = try? Data(contentsOf: url)
        }
        guard let data = try? Data(contentsOf: url) else { return nil }
        guard let fm = Frontmatter.parse(data) else {
            return LibraryDocument(id: url.deletingPathExtension().lastPathComponent,
                                   title: url.lastPathComponent, body: data, url: url)
        }
        return LibraryDocument(id: fm.string("id") ?? "unknown",
                               title: fm.string("title") ?? url.lastPathComponent,
                               body: fm.body, url: url,
                               sourceType: fm.string("source_type") ?? "file",
                               source: fm.string("source") ?? "",
                               created: fm.string("created") ?? "")
    }

    /// Update frontmatter fields of an existing file, preserving everything
    /// else verbatim (unknown fields, ordering, body bytes). Stale-write
    /// guard (fix 4): compares the CURRENT body's hash — not the recorded
    /// one — against `expectedBodyHash`; a user edit during processing
    /// fails the write so the task retries on the new content.
    func updateFrontmatter(at url: URL, fields: [(String, String)],
                           listFields: [(String, [String])] = [],
                           expectedBodyHash: String? = nil) throws {
        let data = try Data(contentsOf: url)
        guard var fm = Frontmatter.parse(data) else { return }
        if let expectedBodyHash, Self.contentHash(fm.body) != expectedBodyHash {
            throw NSError(domain: "LibraryStore", code: 3,
                          userInfo: [NSLocalizedDescriptionKey: "body changed on disk"])
        }
        for (k, v) in fields { fm.set(k, v) }
        for (k, v) in listFields { fm.setList(k, v) }
        try fm.serialize().write(to: url, options: [.atomic])
    }

    /// Move an indexed document inbox → library/YYYY/MM/, same file name.
    @discardableResult
    func moveToLibrary(_ url: URL, date: Date = Date()) throws -> URL {
        var comps = DateComponents()
        comps.year = Calendar.current.component(.year, from: date)
        comps.month = Calendar.current.component(.month, from: date)
        let y = String(format: "%04d", comps.year!)
        let m = String(format: "%02d", comps.month!)
        let dir = library.appendingPathComponent(y).appendingPathComponent(m)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let dest = dir.appendingPathComponent(url.lastPathComponent)
        try FileManager.default.moveItem(at: url, to: dest)
        return dest
    }

    /// Move to trash/ with a timestamp suffix (never delete outright).
    @discardableResult
    func moveToTrash(_ url: URL) throws -> URL {
        try ensureDirs()
        let stem = url.deletingPathExtension().lastPathComponent
        let ext = url.pathExtension
        let dest = trash.appendingPathComponent(
            "\(stem)-\(Int(Date().timeIntervalSince1970)).\(ext)")
        try FileManager.default.moveItem(at: url, to: dest)
        return dest
    }

    static func slug(_ title: String) -> String {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_"))
        var s = String(title.utf8).lowercased()
            .components(separatedBy: allowed.inverted).joined(separator: "-")
        while s.hasPrefix("-") { s.removeFirst() }
        while s.hasSuffix("-") { s.removeLast() }
        if s.isEmpty { s = "doc" }
        return String(s.prefix(60))
    }
}