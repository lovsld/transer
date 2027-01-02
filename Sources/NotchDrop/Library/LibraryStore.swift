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

    /// S3: the six directories are created ONLY on first use. After that a
    /// missing directory means something happened — the root was moved, a
    /// volume unmounted, the user deleted it — and recreating it silently
    /// hides the problem while the indexer reads an empty library over the
    /// top of the real one. The caller surfaces `.missing` instead.
    enum EnsureDirsResult {
        /// First use — the root did not exist, everything was created.
        case created
        /// Everything was already there.
        case alreadyThere
        /// The root exists but these directories are gone. NOT recreated.
        case missing([String])
        /// S3 review 第 1 轮 必改 4: the root is gone AND was recorded in
        /// the library registry — the whole library was moved or its volume
        /// unmounted. NOT recreated: an empty library at the old path would
        /// hide the real one. The caller surfaces `.moved`.
        case moved
    }

    /// The six top-level directories that make a root a library. ensureDirs
    /// and the S4 review 第 1 轮 必改 2 validation share this one list.
    var structureDirs: [URL] { [inbox, library, topics, archiveDir, trash, indexDir] }

    @discardableResult
    /// - Parameter forceCreate: S4 review 第 1 轮 必改 2 — the user explicitly
    ///   pressed 「新建知识库」: create the structure inside the chosen folder
    ///   even when it exists (and even when it holds other files).
    func ensureDirs(forceCreate: Bool = false) throws -> EnsureDirsResult {
        let fm = FileManager.default
        let dirs = structureDirs
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: root.path, isDirectory: &isDir), isDir.boolValue else {
            // 必改 4: a remembered root that is gone is a MOVE, not a first
            // use — refuse to create an empty library over the user's data.
            if LibraryRegistry.isRemembered(root.path) { return .moved }
            for d in dirs { try fm.createDirectory(at: d, withIntermediateDirectories: true) }
            return .created
        }
        if forceCreate {
            for d in dirs { try fm.createDirectory(at: d, withIntermediateDirectories: true) }
            return .created
        }
        let gone = dirs.filter { !fm.fileExists(atPath: $0.path) }.map(\.lastPathComponent)
        if gone.isEmpty { return .alreadyThere }
        // S4 review 第 1 轮 必改 2: an EMPTY (ignoring .DS_Store) folder that
        // was never recorded is a first use — the user picked or created an
        // empty directory (「选择知识库位置…」/「新建」面板，或设置页填了空
        // 文件夹后重启)。旧写法把它当 .missing：子目录一个不建，面板里新建
        // 的库残缺，界面还提示「可能卷宗已卸载」。记录过的空目录仍按缺失
        // 处理——那是卸载后挂载点的形状，在挂载点上建空库会盖住真库。
        let entries = ((try? fm.contentsOfDirectory(atPath: root.path)) ?? ["\0"])
            .filter { $0 != ".DS_Store" }
        if entries.isEmpty && !LibraryRegistry.isRemembered(root.path) {
            for d in dirs { try fm.createDirectory(at: d, withIntermediateDirectories: true) }
            return .created
        }
        return .missing(gone)
    }

    /// S3: create ONE directory that a specific operation needs, without
    /// going through ensureDirs' first-use rule. moveToTrash and writeNew
    /// each need exactly one of them and must not fail because a directory
    /// the user removed is not coming back on its own.
    func ensureOneDir(_ url: URL) throws {
        // S3 review 第 2 轮 必改 1: a recorded root that is gone is a MOVE —
        // no write may recreate it, single-directory or not. Otherwise one
        // dropped file rebuilds the old path, and the next launch reads an
        // empty library over the top of the real one. Callers fall back
        // (the offline result writer writes to the Output folder instead).
        var isDir: ObjCBool = false
        let fm = FileManager.default
        if (!fm.fileExists(atPath: root.path, isDirectory: &isDir) || !isDir.boolValue),
           LibraryRegistry.isRemembered(root.path) {
            throw WriteError.libraryMoved(root)
        }
        try fm.createDirectory(at: url, withIntermediateDirectories: true)
    }

    /// S3 review 第 2 轮 必改 1: the write refusals that carry a reason.
    enum WriteError: Error {
        /// The recorded library root is gone — recreating it (even just one
        /// subdirectory, which drags the root along) would hide the real one.
        case libraryMoved(URL)
    }

    // S4 A10: LocalizedError conformance lives at file scope below — a
    // nested type's extension is only valid there. Without it the enum
    // bridges to a bare NSError and every drop failure shows
    // "WriteError error 0" (Queue's finishWrite formats
    // `(failure as NSError).localizedDescription`).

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
        try ensureOneDir(inbox)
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

    /// S3 item 3: "the file is not there" and "the file is there but I cannot
    /// read it" are different facts and must not share a value. Before S3 both
    /// arrived as `nil` from a `try?`, so an iCloud placeholder, an unmounted
    /// volume and a chmod-000 directory all read as "deleted" — the indexer
    /// completed the job, dropped its failure history, and never indexed the
    /// document again.
    enum ReadError: Error {
        /// The path (or a live parent) has no such file.
        case notFound(URL)
        /// Permission denied, missing/unmounted directory, or an iCloud
        /// placeholder that did not download. Retry later; never treat as gone.
        case inaccessible(URL, String)
    }

    /// Read a document; realizes iCloud placeholders before reading.
    ///
    /// Throws `ReadError.notFound` / `.inaccessible` instead of returning nil:
    /// every caller used to wrap this in `try?`, which collapsed the two
    /// channels into one and lost the distinction entirely.
    func readDocument(at url: URL) throws(LibraryStore.ReadError) -> LibraryDocument {
        // NSURLUbiquitousItemIsDownloadedKey has no Swift overlay name in this
        // SDK; use the raw value. false = iCloud "optimize storage" placeholder.
        let dlKey = URLResourceKey(rawValue: "NSURLUbiquitousItemIsDownloadedKey")
        let resource: [URLResourceKey: Any]
        do {
            resource = try url.resourceValues(forKeys: [dlKey]).allValues
        } catch {
            throw classify(error, url: url)
        }
        if let downloaded = resource[dlKey] as? Bool, downloaded == false {
            // iCloud "optimize storage" placeholder: materialize it. The old
            // code threw the result away, so "not downloaded yet" and "download
            // failed" both fell through to the read below and read as nil.
            do { _ = try Data(contentsOf: url) }
            catch { throw classify(error, url: url) }
            let after = (try? url.resourceValues(forKeys: [dlKey]))?.allValues[dlKey] as? Bool
            if after == false {
                throw ReadError.inaccessible(url, "icloud not downloaded")
            }
        }
        let data: Data
        do { data = try Data(contentsOf: url) }
        catch { throw classify(error, url: url) }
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

    /// Map a Foundation read error onto the tri-state. A missing file whose
    /// parent directory exists is `notFound`. A missing PARENT needs the
    /// library's own state to judge (S3 review 第 2 轮 应改 4): when the
    /// root AND library/ are both present and readable, the missing parent
    /// is a subfolder the user deleted (e.g. the whole month folder in
    /// Finder) — the file is `notFound`, so a re-drop can clear the ghost
    /// row and index normally. When the root or library/ itself is missing
    /// or unreadable (volume unmounted, library moved, permissions), the
    /// error says nothing about the file — `inaccessible`, requeue, never
    /// treat as gone.
    func classify(_ error: Error, url: URL) -> ReadError {
        let ns = error as NSError
        if ns.domain == NSCocoaErrorDomain, ns.code == 260 {
            // NSFileReadNoSuchFileError: the file is gone.
            let parent = url.deletingLastPathComponent()
            var isDir: ObjCBool = false
            if FileManager.default.fileExists(atPath: parent.path, isDirectory: &isDir), isDir.boolValue {
                return .notFound(url)
            }
            if isUsableDir(root), isUsableDir(library) {
                return .notFound(url)
            }
            return .inaccessible(url, "directory missing: \(parent.path)")
        }
        return .inaccessible(url, "\(ns.domain) \(ns.code): \(ns.localizedDescription)")
    }

    /// 应改 4: exists, is a directory, and can be read. A missing or
    /// chmod-000 root/library makes every "parent missing" below it
    /// ambiguous — that is the unmounted-volume case, not a deletion.
    private func isUsableDir(_ url: URL) -> Bool {
        var isDir: ObjCBool = false
        let fm = FileManager.default
        guard fm.fileExists(atPath: url.path, isDirectory: &isDir), isDir.boolValue else { return false }
        return fm.isReadableFile(atPath: url.path)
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
    ///
    /// S3 item 1: EVERY path into trash/ goes through here, and this is the
    /// only place that writes `trashed_from`/`trashed_at`. Before S3 the
    /// indexer's dedup path called this without them, so a de-duplicated file
    /// carried no timestamp and `purgeExpired()` fell back to the file's
    /// modification time — a file last touched 60 days ago was permanently
    /// deleted seconds after entering the trash. The timestamp is a parameter,
    /// not `Date()`, so the caller's clock (TrashService.now, injectable in
    /// tests) decides what gets recorded.
    @discardableResult
    func moveToTrash(_ url: URL, from: String, trashedAt: Date,
                     expectedBodyHash: String? = nil) throws -> URL {
        try ensureOneDir(trash)
        // Write the provenance BEFORE the move: once the file is under trash/
        // the caller no longer has a path to write it through, and a file
        // without trashed_at is exactly the case item 6 has to back-stamp.
        // The body-hash guard is the one delete used to carry itself — a user
        // edit landing between the read and the write fails the move so the
        // caller retries instead of trashing a file that changed under it.
        if let data = try? Data(contentsOf: url),
           var fm = Frontmatter.parse(data) {
            if let expectedBodyHash, Self.contentHash(fm.body) != expectedBodyHash {
                throw NSError(domain: "LibraryStore", code: 3,
                              userInfo: [NSLocalizedDescriptionKey: "body changed on disk"])
            }
            fm.set("trashed_from", from)
            fm.set("trashed_at", TrashService.iso.string(from: trashedAt))
            try fm.serialize().write(to: url, options: [.atomic])
        }
        let stem = url.deletingPathExtension().lastPathComponent
        let ext = url.pathExtension
        let dest = trash.appendingPathComponent(
            "\(stem)-\(Int(trashedAt.timeIntervalSince1970)).\(ext)")
        try FileManager.default.moveItem(at: url, to: dest)
        return dest
    }

    /// S3 item 1: restore clears the two trash fields. A file that keeps
    /// `trashed_from`/`trashed_at` after coming back looks trashed to every
    /// reader — the next dedup pass would trash it again, and purgeExpired
    /// would count it against the retention window while it sits in library/.
    func clearTrashFields(at url: URL) throws {
        guard let data = try? Data(contentsOf: url),
              var fm = Frontmatter.parse(data) else { return }
        fm.remove("trashed_from")
        fm.remove("trashed_at")
        try fm.serialize().write(to: url, options: [.atomic])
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

/// S4 A10: the refusal must reach the user as readable text. Without this
/// conformance the enum bridges to a bare NSError and every drop failure
/// shows "WriteError error 0" (Queue's finishWrite formats
/// `(failure as NSError).localizedDescription`).
extension LibraryStore.WriteError: LocalizedError {
    var errorDescription: String? {
        switch self {
        case .libraryMoved(let root): return Strings.libraryMoved(root.path)
        }
    }
}
