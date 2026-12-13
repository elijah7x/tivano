import Darwin
import Foundation

/// Raises process resource limits that macOS LaunchServices caps below Hydra's scale needs.
enum ProcessLimits {
    private nonisolated static let lock = NSLock()

    /// Raises `RLIMIT_NOFILE`'s soft limit up to `min(hard, OPEN_MAX, kern.maxfilesperproc)`.
    /// Never lowers an existing soft limit, and is safe to call repeatedly from any thread.
    @discardableResult
    nonisolated static func raiseOpenFileLimit() -> (before: rlim_t, after: rlim_t) {
        lock.lock()
        defer { lock.unlock() }

        var limit = rlimit()
        guard getrlimit(RLIMIT_NOFILE, &limit) == 0 else {
            return (before: 0, after: 0)
        }
        let before = limit.rlim_cur
        var target = min(limit.rlim_max, rlim_t(Darwin.OPEN_MAX))
        var maxFilesPerProc: CInt = 0
        var size = MemoryLayout<CInt>.size
        if sysctlbyname("kern.maxfilesperproc", &maxFilesPerProc, &size, nil, 0) == 0,
           maxFilesPerProc > 0 {
            target = min(target, rlim_t(maxFilesPerProc))
        }
        guard before < target else {
            return (before: before, after: before)
        }
        var updated = rlimit(rlim_cur: target, rlim_max: limit.rlim_max)
        guard setrlimit(RLIMIT_NOFILE, &updated) == 0 else {
            return (before: before, after: before)
        }
        var verified = rlimit()
        if getrlimit(RLIMIT_NOFILE, &verified) == 0 {
            return (before: before, after: verified.rlim_cur)
        }
        return (before: before, after: target)
    }
}
