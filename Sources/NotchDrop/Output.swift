import Foundation

/// Writes converted text to the fixed output folder as <stem>.md,
/// numbering collisions; throws with a readable reason on write failure.
enum Output {
    static var folder: URL {
        if let env = ProcessInfo.processInfo.environment["NOTCH_OUTPUT_DIR"] {
            return URL(fileURLWithPath: env)
        }
        return FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("NotchDropOut")
    }

    static func write(baseName: String, text: String) throws -> URL {
        let dir = folder
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let stem = ((baseName as NSString).lastPathComponent as NSString).deletingPathExtension
        var url = dir.appendingPathComponent(stem + ".md")
        var i = 1
        while FileManager.default.fileExists(atPath: url.path) {
            url = dir.appendingPathComponent("\(stem) (\(i)).md")
            i += 1
        }
        do {
            try text.write(to: url, atomically: true, encoding: .utf8)
        } catch {
            throw NSError(domain: "NotchDrop", code: 2,
                          userInfo: [NSLocalizedDescriptionKey: "output write failed: \(error.localizedDescription)"])
        }
        return url
    }
}