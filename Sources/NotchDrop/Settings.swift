import Foundation

/// Non-secret settings on disk (no keys here); keys live in the keychain.
struct CapabilitySettings: Codable {
    var mode: String = "cloud"      // local | cloud
    var base_url: String = ""
    var model: String = ""

    init() {}

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        mode = try c.decodeIfPresent(String.self, forKey: .mode) ?? "cloud"
        base_url = try c.decodeIfPresent(String.self, forKey: .base_url) ?? ""
        model = try c.decodeIfPresent(String.self, forKey: .model) ?? ""
    }
}

struct AppSettings: Codable {
    var vision = CapabilitySettings()
    var transcribe = CapabilitySettings()
    var summary = CapabilitySettings()
    var summarize = false
    var output_dir = ""

    // Lenient: missing keys fall back to defaults instead of failing the decode.
    init() {}

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        vision = try c.decodeIfPresent(CapabilitySettings.self, forKey: .vision) ?? CapabilitySettings()
        transcribe = try c.decodeIfPresent(CapabilitySettings.self, forKey: .transcribe) ?? CapabilitySettings()
        summary = try c.decodeIfPresent(CapabilitySettings.self, forKey: .summary) ?? CapabilitySettings()
        summarize = try c.decodeIfPresent(Bool.self, forKey: .summarize) ?? false
        output_dir = try c.decodeIfPresent(String.self, forKey: .output_dir) ?? ""
    }
}

enum SettingsStore {
    static var url: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/NotchDrop/settings.json")
    }

    static func load() -> AppSettings {
        guard let data = try? Data(contentsOf: url),
              let s = try? JSONDecoder().decode(AppSettings.self, from: data) else {
            return AppSettings()
        }
        return s
    }

    static func save(_ s: AppSettings) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(),
                                                withIntermediateDirectories: true)
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        try enc.encode(s).write(to: url, options: .atomic)
    }
}