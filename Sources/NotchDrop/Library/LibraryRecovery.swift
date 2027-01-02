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
    static func pointLibrary(to dir: URL,
                             assemble: (AppSettings) throws -> AppServices = { try AppServices(settings: $0) }) -> Outcome {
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