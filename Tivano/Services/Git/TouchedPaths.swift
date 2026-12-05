import Foundation

/// Matches the files an agent reported editing against the files a diff contains.
enum TouchedPaths {
    /// The repository-relative form of a path an agent reported, whether absolute or relative.
    nonisolated static func normalize(_ path: String, root: String) -> String {
        guard !path.isEmpty else { return "" }
        let base = PathIdentity.lexical(root)
        let expanded = path.hasPrefix("~") ? (path as NSString).expandingTildeInPath : path
        let absolute = expanded.hasPrefix("/")
            ? expanded
            : URL(fileURLWithPath: expanded, relativeTo: URL(fileURLWithPath: base, isDirectory: true)).path
        var normalized = PathIdentity.lexical(absolute)
        guard !base.isEmpty else { return normalized }
        let prefix = base == "/" ? "/" : base + "/"
        if normalized.hasPrefix(prefix) { normalized = String(normalized.dropFirst(prefix.count)) }
        return normalized
    }

    /// The repository-relative form of a path an agent reported, or nil when the path is
    /// no part of the checkout: another folder on the machine, a climb out of the root, a
    /// URL. A file written outside the checkout is not the thread's work, and git refuses
    /// to stage it, which used to take the whole merge down with it.
    nonisolated static func relative(_ path: String, root: String) -> String? {
        var path = path.trimmed
        guard !path.isEmpty, !path.contains("://") else { return nil }
        if path.hasPrefix("~") { path = (path as NSString).expandingTildeInPath }
        let root = PathIdentity.lexical(root)
        guard !root.isEmpty else { return nil }
        let absolute = path.hasPrefix("/")
            ? path
            : URL(fileURLWithPath: path, relativeTo: URL(fileURLWithPath: root, isDirectory: true)).path
        let full = PathIdentity.lexical(absolute)
        guard full != root, PathIdentity.isInside(full, root) else { return nil }
        let prefix = root == "/" ? "/" : root + "/"
        return String(full.dropFirst(prefix.count)).nilIfEmpty
    }

    /// Whether a repository-relative path is build output or a tool cache that no one
    /// wants landed or merged, even where the project's .gitignore missed it: a head's
    /// build once left 2,700 compiler cache records under `Tivano.xcodeproj/-Xcc`
    /// in its copy, and every one rode along into the lead's checkout and the merge.
    /// Only names that are unmistakably caches count; a source folder called `build`
    /// or `dist` stays the project's business. `.commandcode` is the folder Command Code
    /// writes its taste file into, in every checkout it runs in: a head's tool state,
    /// not its work, and it rode along into two repositories' history before it was listed.
    nonisolated static func isBuildOutput(_ path: String) -> Bool {
        let components = path.split(separator: "/", omittingEmptySubsequences: true)
        return components.contains { component in
            let name = String(component)
            if name == ".DS_Store" || name.hasSuffix(".noindex") { return true }
            return buildOutputNames.contains(name)
        }
    }

    private static let buildOutputNames: Set<String> = [
        "-Xcc", "DerivedData", ".build", "node_modules", "__pycache__", ".pytest_cache", ".mypy_cache",
        ".ruff_cache", "xcuserdata", ".swiftpm", "ModuleCache", ".gradle", ".turbo", ".parcel-cache",
        ".commandcode",
    ]

    /// Whether a diff file is one of the touched paths, allowing for a path reported relative to a subfolder.
    nonisolated static func matches(_ file: DiffFile, touched: Set<String>) -> Bool {
        [file.path, file.oldPath].compactMap { $0 }.contains { path in
            touched.contains(path) || touched.contains { $0.hasSuffix("/" + path) || path.hasSuffix("/" + $0) }
        }
    }
}
