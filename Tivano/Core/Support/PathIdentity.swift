import Darwin
import Foundation

/// Normalizes macOS filesystem paths into one canonical spelling so comparisons agree
/// whether a path exists on disk or not.
///
/// On macOS, `/tmp`, `/var`, and `/etc` are symlinks into `/private`. Foundation's
/// `URL.standardizedFileURL`, `URL.resolvingSymlinksInPath`, and `NSString.standardizingPath`
/// strip a leading `/private` only when the shortened path exists on disk. As a result, a
/// deleted or not-yet-created file under a checkout in `/tmp` or `/var` keeps `/private/...`
/// while its existing root loses `/private`, breaking prefix and equality checks.
///
/// Use ``lexical(_:)`` when matching reported paths (diffs, touched paths, file events,
/// duplicate project checks) where no disk access or symlink resolution is wanted.
/// Use ``resolved(_:)`` wherever symlinks must be followed (protected-folder checks,
/// ownership containment, worktree deletion guards, workspace overlap).
/// Pass already-normalized paths to ``isInside(_:_:)`` for component-wise containment.
enum PathIdentity {
    private nonisolated static let maxSymlinkHops = 32

    private nonisolated static let privatePrefixes: [(from: String, to: String)] = [
        ("/private/tmp", "/tmp"),
        ("/private/var", "/var"),
        ("/private/etc", "/etc"),
    ]

    /// Expands a leading tilde, removes lexical `.` and `..` segments without touching disk,
    /// and folds whole leading `/private/tmp`, `/private/var`, and `/private/etc` components
    /// to `/tmp`, `/var`, and `/etc`.
    nonisolated static func lexical(_ path: String) -> String {
        guard !path.isEmpty else { return "" }
        let expanded = path.hasPrefix("~") ? (path as NSString).expandingTildeInPath : path
        let standardized = URL(fileURLWithPath: expanded).standardized.path
        return foldPrivatePrefix(standardized)
    }

    /// Expands a leading tilde, standardizes lexically, resolves the nearest existing
    /// ancestor with `Darwin.realpath` (following dangling symlinks up to 32 hops, and
    /// falling back to the lexical path if `realpath` fails), re-appends any missing
    /// trailing components lexically, and folds whole leading `/private/tmp`,
    /// `/private/var`, and `/private/etc` components.
    ///
    /// Matches `URL.resolvingSymlinksInPath().standardizedFileURL.path` for existing paths
    /// while producing the same `/private`-folded form for deleted or not-yet-created paths.
    nonisolated static func resolved(_ path: String) -> String {
        guard !path.isEmpty else { return "" }
        let expanded = path.hasPrefix("~") ? (path as NSString).expandingTildeInPath : path
        let lexicalURL = URL(fileURLWithPath: expanded).standardized
        let manager = FileManager.default
        var current = lexicalURL
        var trailing: [String] = []
        var symlinkHops = 0
        while current.path != "/", !manager.fileExists(atPath: current.path) {
            if symlinkHops < maxSymlinkHops,
               isSymbolicLink(atPath: current.path),
               let destination = try? manager.destinationOfSymbolicLink(atPath: current.path),
               !destination.isEmpty {
                let parentPath = current.deletingLastPathComponent().path
                let baseParentPath = realpathString(parentPath) ?? parentPath
                var target = destination.hasPrefix("/")
                    ? URL(fileURLWithPath: destination)
                    : URL(fileURLWithPath: destination, relativeTo: URL(fileURLWithPath: baseParentPath, isDirectory: true))
                for component in trailing.reversed() {
                    target.appendPathComponent(component)
                }
                current = target.standardized
                trailing.removeAll(keepingCapacity: true)
                symlinkHops += 1
                continue
            }
            let name = current.lastPathComponent
            let parent = current.deletingLastPathComponent()
            guard parent.path != current.path else { break }
            trailing.append(name)
            current = parent
        }
        let basePath = realpathString(current.path) ?? current.path
        var result = URL(fileURLWithPath: basePath)
        for component in trailing.reversed() {
            result.appendPathComponent(component)
        }
        return foldPrivatePrefix(result.standardized.path)
    }

    /// Whether `path` equals `root` or lies inside it by whole path components.
    /// The filesystem root `"/"` contains every absolute path.
    /// Both arguments should already be normalized by the caller.
    nonisolated static func isInside(_ path: String, _ root: String) -> Bool {
        guard !path.isEmpty, !root.isEmpty else { return false }
        let normalizedPath = path.count > 1 && path.hasSuffix("/") ? String(path.dropLast()) : path
        let normalizedRoot = root.count > 1 && root.hasSuffix("/") ? String(root.dropLast()) : root
        if normalizedRoot == "/" { return normalizedPath.hasPrefix("/") }
        return normalizedPath == normalizedRoot || normalizedPath.hasPrefix(normalizedRoot + "/")
    }

    private nonisolated static func isSymbolicLink(atPath path: String) -> Bool {
        var info: Darwin.stat = .init()
        guard Darwin.lstat(path, &info) == 0 else { return false }
        return (UInt32(info.st_mode) & UInt32(Darwin.S_IFMT)) == UInt32(Darwin.S_IFLNK)
    }

    private nonisolated static func realpathString(_ path: String) -> String? {
        guard let real = Darwin.realpath(path, nil) else { return nil }
        defer { Darwin.free(real) }
        return String(cString: real)
    }

    private nonisolated static func foldPrivatePrefix(_ path: String) -> String {
        for (from, to) in privatePrefixes {
            if path == from { return to }
            if path.hasPrefix(from + "/") {
                return to + String(path.dropFirst(from.count))
            }
        }
        return path
    }
}
