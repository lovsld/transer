import Foundation

/// Writes converted text to the output folder as <stem>.md,
/// numbering collisions; throws with a readable reason on write failure.
enum Output {
    /// S4 A8: 输出目录优先级 环境变量 > 设置 output_dir > 默认 ~/NotchDropOut。
    /// 空环境变量视为未设置。纯函数，便于测试（folder 的 settings 分支在
    /// 测试环境里被 NOTCH_OUTPUT_DIR 盖住，端到端走不到）。
    static func resolveFolder(env: String?, settingsDir: String) -> URL {
        if let env, !env.isEmpty { return URL(fileURLWithPath: env) }
        if !settingsDir.isEmpty { return URL(fileURLWithPath: settingsDir) }
        return FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("NotchDropOut")
    }

    static var folder: URL {
        resolveFolder(env: ProcessInfo.processInfo.environment["NOTCH_OUTPUT_DIR"],
                      settingsDir: SettingsStore.load().output_dir)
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