import Foundation

/// S3 item 5: an advisory process lock around `.index/`.
///
/// The running app and a `rebuild-index` command open the same
/// `index.sqlite`. SQLite's `busy_timeout` (DB.swift) serialises individual
/// statements, but a rebuild's clear-then-repopulate is many statements, so a
/// rebuild interleaved with a live app leaves the app reading a half-built
/// index — and the app keeps writing `recordOpen`/`addUsage`/jobs into the
/// middle of it. Both sides take this lock; the CLI side refuses to run and
/// says so rather than waiting.
///
/// `flock` is per-inode and released by the kernel when the process dies, so
/// a crashed rebuild does not wedge the directory the way a stale pidfile
/// would.
final class IndexLock {
    private var fd: Int32 = -1
    let path: String

    init(dir: URL) {
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        path = dir.appendingPathComponent("index.lock").path
    }

    /// Returns false when another process already holds it. Never blocks.
    @discardableResult
    func acquire() -> Bool {
        fd = open(path, O_RDWR | O_CREAT, 0o644)
        guard fd >= 0 else { return false }
        if flock(fd, LOCK_EX | LOCK_NB) == 0 { return true }
        close(fd)
        fd = -1
        return false
    }

    func release() {
        guard fd >= 0 else { return }
        flock(fd, LOCK_UN)
        close(fd)
        fd = -1
    }

    deinit { release() }
}