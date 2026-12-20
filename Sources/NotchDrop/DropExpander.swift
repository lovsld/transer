import Foundation

/// Expands dropped directories into their files (recursive, depth-capped)
/// so the queue gets one task per file.
enum DropExpander {
    static func expand(_ paths: [String], depth: Int = 0, maxDepth: Int = 2) -> [String] {
        var out: [String] = []
        for p in paths {
            var isDir: ObjCBool = false
            guard FileManager.default.fileExists(atPath: p, isDirectory: &isDir) else {
                out.append(p)
                continue
            }
            if isDir.boolValue {
                if depth >= maxDepth { continue }
                let items = (try? FileManager.default.contentsOfDirectory(atPath: p)) ?? []
                for it in items.sorted() {
                    out.append(contentsOf: expand([(p as NSString).appendingPathComponent(it)],
                                                  depth: depth + 1, maxDepth: maxDepth))
                }
            } else {
                out.append(p)
            }
        }
        return out
    }
}