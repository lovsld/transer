import Foundation

/// S4 A9: the failure-page recovery — point the settings at a (new) library
/// location and retry the assembly IN PLACE. The app refuses to start against
/// a moved/missing library root (LibraryStore `.moved`), which used to leave
/// the user with a dead failure screen and no way forward but quitting.
enum LibraryRecovery {
    struct Outcome {
        var services: AppServices?
        var error: String?
    }

    /// 1. persist the user's choice first (a retry is idempotent and the
    ///    choice must survive a failed attempt); 2. retry the assembly.
    ///    On success `AppServices.shared` is swapped; on failure the reason
    ///    comes back readable and nothing is half-applied.
    ///    `assemble` is injectable so tests exercise the failure path
    ///    without a hostile filesystem.
    ///
    /// - Parameter explicitNew: S4 review 第 1 轮 必改 2 — the user pressed
    ///   「新建知识库」: the folder is created/finished as a library here,
    ///   whatever it holds. The SELECT flow (`explicitNew == false`) instead
    ///   refuses a folder that is neither empty nor a library, so pointing
    ///   the app at a random directory can't masquerade as a library.
    static func pointLibrary(to dir: URL,
                             explicitNew: Bool = false,
                             assemble: (AppSettings) throws -> AppServices = { try AppServices(settings: $0) }) -> Outcome {
        let fm = FileManager.default
        if explicitNew {
            // Create the structure NOW: a later assembly failure must leave
            // the complete (empty) library behind, and the choice stays valid.
            do { _ = try LibraryStore(root: dir).ensureDirs(forceCreate: true) }
            catch { return Outcome(services: nil, error: error.localizedDescription) }
        } else {
            var isDir: ObjCBool = false
            if fm.fileExists(atPath: dir.path, isDirectory: &isDir), isDir.boolValue {
                let entries = ((try? fm.contentsOfDirectory(atPath: dir.path)) ?? [])
                    .filter { $0 != ".DS_Store" }
                let hasStructure = LibraryStore(root: dir).structureDirs
                    .contains { fm.fileExists(atPath: $0.path) }
                if !entries.isEmpty && !hasStructure {
                    return Outcome(services: nil,
                                   error: Strings.libraryNotAKnowledgeBase(dir.path))
                }
            }
        }
        var s = SettingsStore.load()
        s.library_dir = dir.standardizedFileURL.path
        do {
            try SettingsStore.save(s)
            let services = try assemble(s)
            AppServices.shared = services
            return Outcome(services: services, error: nil)
        } catch {
            return Outcome(services: nil, error: error.localizedDescription)
        }
    }
}