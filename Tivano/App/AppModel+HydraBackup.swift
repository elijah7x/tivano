import Foundation

extension AppModel {
    func hydraOwnedFiles(_ id: UUID) -> [String] {
        guard let head = thread(id), let jobID = head.hydra?.jobID,
              let leadID = head.parentThreadID else { return [] }
        return thread(leadID)?.hydraJobs.first { $0.id == jobID }?
            .heads.first { $0.headID == id }?.files ?? []
    }

    /// The folders Tivano keeps for itself: the running edition's library, all editions'
    /// data folders, and the CLI's own. A head never works in one of them, in anything
    /// inside one, or in a folder that contains one. The editions are listed apart from
    /// `StoragePaths.root` because a capture run points that elsewhere.
    nonisolated static func hydraProtectedRoots() -> [String] {
        let manager = FileManager.default
        var roots = [StoragePaths.root.path]
        if let support = manager.urls(for: .applicationSupportDirectory, in: .userDomainMask).first {
            roots.append(support.appendingPathComponent("Tivano", isDirectory: true).path)
            roots.append(support.appendingPathComponent("Tivano Dev", isDirectory: true).path)
            roots.append(support.appendingPathComponent("Tivano Preview", isDirectory: true).path)
        }
        let home = manager.homeDirectoryForCurrentUser
        roots.append(home.appendingPathComponent(".tivano").path)
        roots.append(home.appendingPathComponent(".tivano-dev").path)
        roots.append(home.appendingPathComponent(".tivano-preview").path)
        return roots.map { HydraPaths.canonical($0) }
    }

    /// The managed worktree roots across Tivano editions. Subdirectories inside one are
    /// chat or head Git worktrees and may be targeted by sub-agents, while each root itself
    /// stays protected.
    nonisolated static func hydraWorktreeRoots() -> [String] {
        let home = FileManager.default.homeDirectoryForCurrentUser
        let candidates = [
            Storage.worktreesDirectory.path,
            home.appendingPathComponent(".tivano/worktrees", isDirectory: true).path,
            home.appendingPathComponent(".tivano-dev/worktrees", isDirectory: true).path,
            home.appendingPathComponent(".tivano-preview/worktrees", isDirectory: true).path,
        ]
        var seen = Set<String>()
        var result: [String] = []
        for path in candidates {
            let canonical = HydraPaths.canonical(path)
            if !canonical.isEmpty, seen.insert(canonical).inserted {
                result.append(canonical)
            }
        }
        return result
    }

    /// Whether `path` is a protected folder, sits inside one, or contains one. Task
    /// workspaces and strict subdirectories of managed worktree roots are the exceptions:
    /// the app's own checkouts and chat worktrees live there.
    nonisolated static func hydraPathTouchesProtectedRoot(_ path: String, roots: [String], taskWorkspaces: String, worktreeRoots: [String] = AppModel.hydraWorktreeRoots()) -> Bool {
        let canonical = HydraPaths.canonical(path)
        let canonicalTaskWorkspaces = HydraPaths.canonical(taskWorkspaces)
        if !canonicalTaskWorkspaces.isEmpty, PathIdentity.isInside(canonical, canonicalTaskWorkspaces) { return false }
        for root in worktreeRoots where !root.isEmpty {
            let canonicalRoot = HydraPaths.canonical(root)
            if canonical != canonicalRoot, PathIdentity.isInside(canonical, canonicalRoot) { return false }
        }
        for root in roots where !root.isEmpty {
            let canonicalRoot = HydraPaths.canonical(root)
            if PathIdentity.isInside(canonical, canonicalRoot) || PathIdentity.isInside(canonicalRoot, canonical) { return true }
        }
        return false
    }

    /// Snapshot of Tivano's protected folders and home directory, built once per routing
    /// or continuation check so repeated path checks don't re-canonicalize the same roots.
    struct HydraProtectedPaths: Sendable {
        let home: String
        let taskWorkspaces: String
        let roots: [String]
        let worktreeRoots: [String] = AppModel.hydraWorktreeRoots()

        nonisolated private static let canonicalSystemRoots: [String] = [
            "/System", "/Library", "/usr", "/bin", "/sbin", "/private/etc", "/Applications",
        ].map { HydraPaths.canonical($0) }

        nonisolated init() {
            home = HydraPaths.canonical(FileManager.default.homeDirectoryForCurrentUser.path)
            taskWorkspaces = HydraPaths.canonical(StoragePaths.taskWorkspacesRoot.path)
            roots = AppModel.hydraProtectedRoots()
        }

        /// Whether `path` falls into a refused folder. Pass `allowingHome: true` when
        /// checking a checkout folder (home holds every protected folder and is judged one
        /// owned file at a time), and `allowingHome: false` when checking an owned path.
        nonisolated func isProtected(_ path: String, allowingHome: Bool, includeSystemRoots: Bool = false) -> Bool {
            let canonical = HydraPaths.canonical(path)
            if includeSystemRoots {
                if canonical == "/" || Self.canonicalSystemRoots.contains(where: {
                    PathIdentity.isInside(canonical, $0)
                }) {
                    return true
                }
            }
            if canonical == home { return !allowingHome }
            return AppModel.hydraPathTouchesProtectedRoot(canonical, roots: roots, taskWorkspaces: taskWorkspaces, worktreeRoots: worktreeRoots)
        }
    }

    /// The first 50 paths of a report list, plus how many were left out.
    nonisolated static func hydraFileListing(_ files: [String], limit: Int = 50) -> String {
        var text = files.prefix(limit).joined(separator: ", ")
        let rest = files.count - min(files.count, limit)
        if rest > 0 { text += "\n" + String(format: Chrome.localized("and %lld more"), Int64(rest)) }
        return text
    }

    nonisolated static func hydraOwnedPathIsSafe(_ path: String, base: String) -> Bool {
        guard !(path as NSString).isAbsolutePath else { return false }
        let relative = (path as NSString).standardizingPath
        guard relative != "..", !relative.hasPrefix("../") else { return false }
        let root = PathIdentity.resolved(base)
        guard !root.isEmpty else { return false }
        let resolved = PathIdentity.resolved(URL(fileURLWithPath: root).appendingPathComponent(path).path)
        return PathIdentity.isInside(resolved, root)
    }

    nonisolated static func hydraOwnedDirectory(_ files: [String], base: String) -> String? {
        let manager = FileManager.default
        let resolvedBase = PathIdentity.resolved(base)
        guard !resolvedBase.isEmpty else { return nil }
        var common: String?
        for file in files {
            let candidate = PathIdentity.resolved(URL(fileURLWithPath: resolvedBase).appendingPathComponent(file).path)
            var directory = URL(fileURLWithPath: candidate)
            var isDirectory: ObjCBool = false
            while !manager.fileExists(atPath: directory.path, isDirectory: &isDirectory) || !isDirectory.boolValue {
                let parent = directory.deletingLastPathComponent()
                guard parent.path != directory.path else { break }
                directory = parent
            }
            let resolvedDirectory = PathIdentity.resolved(directory.path)
            if var current = common {
                while !PathIdentity.isInside(resolvedDirectory, current) {
                    let parent = URL(fileURLWithPath: current).deletingLastPathComponent().path
                    guard parent != current else { break }
                    current = parent
                }
                common = current
            } else {
                common = resolvedDirectory
            }
        }
        return common
    }

    func prepareHydraBackup(_ id: UUID, checkout: String) async {
        guard let info = thread(id)?.hydra else { return }
        let files = hydraOwnedFiles(id)
        guard !files.isEmpty else { return }
        let base = info.filesBase ?? checkout
        // A continuation lists new files: they are copied into the backup already taken,
        // so the report can diff them like the files the head was sent out with.
        let isContinuation = info.backupPath != nil
        let owned = Set((info.backupOwnedPaths ?? []).map { ($0 as NSString).standardizingPath })
        let folder = info.backupPath.map { URL(fileURLWithPath: $0) }
            ?? StoragePaths.hydraBackupsRoot.appendingPathComponent(id.uuidString)
        let added = isContinuation ? files.filter { !owned.contains(($0 as NSString).standardizingPath) } : files
        guard !added.isEmpty else { return }
        let result = await Self.copyHydraOwnedFiles(added, base: base, folder: folder)
        guard thread(id) != nil else {
            if !isContinuation { await Task.detached { try? FileManager.default.removeItem(at: folder) }.value }
            return
        }
        updateHydraHead(id) {
            $0.backupPath = folder.path
            $0.backupOwnedPaths = ($0.backupOwnedPaths ?? []) + added
            $0.backedUpFiles = ($0.backedUpFiles ?? []) + result.copied
            $0.newFiles = ($0.newFiles ?? []) + result.new
            $0.notBackedUpFiles = ($0.notBackedUpFiles ?? []) + result.skipped
        }
    }

    @concurrent
    private static func copyHydraOwnedFiles(_ files: [String], base: String, folder: URL) async -> (copied: [String], new: [String], skipped: [String]) {
        let manager = FileManager.default
        var copied: [String] = []
        var new: [String] = []
        var skipped: [String] = []
        var visited = Set<String>()
        var total = 0
        func copy(_ path: String) {
            let relative = (path as NSString).standardizingPath
            guard visited.insert(relative).inserted else { return }
            guard hydraOwnedPathIsSafe(relative, base: base) else { skipped.append(relative); return }
            let source = URL(fileURLWithPath: base).appendingPathComponent(relative)
            // Never copy the backup storage into itself.
            let sourcePath = PathIdentity.resolved(source.path)
            let storage = PathIdentity.resolved(folder.deletingLastPathComponent().path)
            guard !PathIdentity.isInside(sourcePath, storage), !PathIdentity.isInside(storage, sourcePath) else {
                skipped.append(relative)
                return
            }
            let destination = folder.appendingPathComponent(relative)
            do {
                let values = try source.resourceValues(forKeys: [.isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
                // Never follow links while recursively capturing an owned directory.
                guard values.isSymbolicLink != true else { skipped.append(relative); return }
                if values.isDirectory == true {
                    try manager.createDirectory(at: destination, withIntermediateDirectories: true)
                    for child in try manager.contentsOfDirectory(atPath: source.path).sorted() {
                        copy((relative as NSString).appendingPathComponent(child))
                    }
                } else if values.isRegularFile == true {
                    let size = values.fileSize ?? 0
                    guard size <= 10 * 1024 * 1024, total + size <= 50 * 1024 * 1024 else {
                        skipped.append(relative)
                        return
                    }
                    try manager.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
                    try manager.copyItem(at: source, to: destination)
                    total += size
                    copied.append(relative)
                } else {
                    skipped.append(relative)
                }
            } catch {
                if !manager.fileExists(atPath: source.path) { new.append(relative) }
                else { skipped.append(relative) }
            }
        }
        try? manager.createDirectory(at: folder, withIntermediateDirectories: true)
        for file in files { copy(file) }
        return (copied, new, skipped)
    }

    @concurrent
    static func hydraBackupOutcome(_ info: HydraHeadInfo) async -> (report: String?, changedFiles: Bool) {
        guard let backup = info.backupPath, let checkout = info.targetCheckout else { return (nil, false) }
        let base = info.filesBase ?? checkout
        let manager = FileManager.default
        var parts: [String] = []
        var added = 0
        var removed = 0
        var hasFileDiff = false
        var truncated = false
        var length = 0
        func append(_ text: String) {
            guard !text.isEmpty else { return }
            let available = max(0, 20_000 - length)
            if text.count > available { truncated = true }
            let piece = String(text.prefix(available))
            if !piece.isEmpty { parts.append(piece); length += piece.count }
        }
        let backed = info.backedUpFiles ?? []
        let skipped = info.notBackedUpFiles ?? []
        var current = Set<String>()
        let storage = PathIdentity.resolved(URL(fileURLWithPath: backup).deletingLastPathComponent().path)
        func collect(_ raw: String) {
            let path = (raw as NSString).standardizingPath
            let resolved = PathIdentity.resolved(URL(fileURLWithPath: base).appendingPathComponent(path).path)
            guard !PathIdentity.isInside(resolved, storage), !PathIdentity.isInside(storage, resolved) else { return }
            guard hydraOwnedPathIsSafe(path, base: base),
                  !skipped.contains(where: { PathIdentity.isInside(path, $0) }) else { return }
            let url = URL(fileURLWithPath: base).appendingPathComponent(path)
            guard let values = try? url.resourceValues(forKeys: [.isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey]),
                  values.isSymbolicLink != true else { return }
            if values.isDirectory == true {
                for child in (try? manager.contentsOfDirectory(atPath: url.path)) ?? [] {
                    collect((path as NSString).appendingPathComponent(child))
                }
            } else if values.isRegularFile == true {
                current.insert((path as NSString).standardizingPath)
            }
        }
        for root in info.backupOwnedPaths ?? info.newFiles ?? [] { collect(root) }
        let paths = Set(backed).union(current).sorted()
        for path in paths {
            guard hydraOwnedPathIsSafe(path, base: base) else {
                append(String(format: Chrome.localized("Cannot diff %@: it now resolves outside %@."), path, base))
                continue
            }
            let before = URL(fileURLWithPath: backup).appendingPathComponent(path).path
            let after = URL(fileURLWithPath: base).appendingPathComponent(path).path
            let existed = backed.contains(path)
            let exists = manager.fileExists(atPath: after)
            if !existed && !exists { continue }
            if existed && !exists { removed += 1 }
            if !existed && exists { added += 1 }
            do {
                let result = try await Shell.run(URL(fileURLWithPath: "/usr/bin/diff"),
                                                ["-ruN", existed ? before : "/dev/null", exists ? after : "/dev/null"],
                                                outputLimit: 80_000)
                if result.status > 1 || result.timedOut {
                    append(String(format: Chrome.localized("Could not diff %@: %@"), path, result.failureMessage))
                } else {
                    if result.status == 1 || !result.output.isEmpty { hasFileDiff = true }
                    append(result.output)
                    if result.stdout.count >= 80_000 { truncated = true }
                }
            } catch {
                append(String(format: Chrome.localized("Could not diff %@: %@"), path, error.localizedDescription))
            }
        }
        if truncated { parts.append(Chrome.localized("[Diff truncated at 20,000 characters.]")) }
        if parts.isEmpty { parts.append(Chrome.localized("No changes to the backed-up or newly listed files.")) }
        // Outside the diff budget, so a long diff never hides what has no backup.
        if !skipped.isEmpty {
            parts.append(String(format: Chrome.localized("Not backed up (size, unsupported path or copy failure): %@"),
                                hydraFileListing(skipped)))
        }
        parts.append(String(format: Chrome.localized("Added: %lld; removed: %lld."), Int64(added), Int64(removed)))
        parts.append(String(format: Chrome.localized("%@ worked in place in %@. The diff of its listed files against the copies taken before it started is above; the originals are at %@. Restore any file from there if the change is wrong."),
                            info.persona.name, checkout, backup))
        return (parts.joined(separator: "\n\n"), added > 0 || removed > 0 || hasFileDiff)
    }

    @concurrent
    static func hydraOwnedFilesDigest(files: [String], base: String) async -> [String: Data] {
        let manager = FileManager.default
        var snapshot: [String: Data] = [:]
        func walk(_ raw: String) {
            let relative = (raw as NSString).standardizingPath
            guard hydraOwnedPathIsSafe(relative, base: base), snapshot[relative] == nil else { return }
            let url = URL(fileURLWithPath: base).appendingPathComponent(relative)
            guard let values = try? url.resourceValues(forKeys: [.isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]),
                  values.isSymbolicLink != true else { return }
            if values.isDirectory == true {
                for child in (try? manager.contentsOfDirectory(atPath: url.path))?.sorted() ?? [] {
                    walk((relative as NSString).appendingPathComponent(child))
                }
            } else if values.isRegularFile == true, (values.fileSize ?? 0) <= 10 * 1024 * 1024,
                      let data = try? Data(contentsOf: url) {
                snapshot[relative] = data
            }
        }
        for file in files { walk(file) }
        return snapshot
    }
}
