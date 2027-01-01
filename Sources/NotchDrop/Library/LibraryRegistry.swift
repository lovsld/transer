import Foundation

/// S3 review 第 1 轮 必改 4: the library paths ever used, recorded OUTSIDE
/// the library (app support directory). Before this, a missing root was
/// always "first use" and a fresh empty library appeared at the old path —
/// a whole knowledge base that had been moved (or an unmounted volume) was
/// silently replaced. ensureDirs now consults the registry: a remembered
/// path that is gone means `.moved` — never recreate.
///
/// Best-effort by design: a read/write failure degrades to "first use"
/// instead of blocking startup; the next successful start re-remembers.
enum LibraryRegistry {
    static var url: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/NotchDrop/known-libraries.json")
    }

    static func all() -> [String] {
        guard let data = try? Data(contentsOf: url),
              let paths = try? JSONDecoder().decode([String].self, from: data) else { return [] }
        return paths
    }

    static func isRemembered(_ path: String) -> Bool {
        all().contains(path)
    }

    /// Idempotent — a repeated path never grows the file.
    static func remember(_ path: String) {
        var paths = all()
        guard !paths.contains(path) else { return }
        paths.append(path)
        guard let data = try? JSONEncoder().encode(paths) else { return }
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(),
                                                 withIntermediateDirectories: true)
        try? data.write(to: url, options: [.atomic])
    }
}