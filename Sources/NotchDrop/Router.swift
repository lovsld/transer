import Foundation

/// Maps a dropped path/URL to a converter kind. Adding a format = add a case
/// here + a converter in the engine registry; nothing else changes.
enum Router {
    static func kind(for target: String) -> String {
        if target.hasPrefix("http://") || target.hasPrefix("https://") {
            let lower = target.lowercased()
            if lower.contains("youtube.com") || lower.contains("youtu.be") || lower.contains("bilibili.com") || lower.contains("b23.tv") {
                return "online"
            }
            return "url"
        }
        let ext = (target as NSString).pathExtension.lowercased()
        switch ext {
        case "txt", "md", "markdown", "csv", "tsv", "json", "log",
             "py", "js", "ts", "swift", "sh", "rb", "go", "rs", "java",
             "c", "cpp", "h", "yaml", "yml", "toml", "xml", "ini", "sql":
            return "text"
        case "docx", "xlsx", "pptx", "html", "htm", "doc", "xls", "ppt":
            return "office"
        case "pdf": return "pdf"
        case "png", "jpg", "jpeg", "gif", "webp", "heic", "bmp", "tiff": return "image"
        case "mp3", "wav", "m4a", "aac", "flac", "ogg": return "audio"
        case "mp4", "mov", "mkv", "avi": return "video"
        case "epub": return "epub"
        case "eml", "msg": return "mail"
        case "zip", "tar", "gz", "tgz", "bz2", "xz", "rar", "7z": return "archive"
        default: return "unknown"
        }
    }
}