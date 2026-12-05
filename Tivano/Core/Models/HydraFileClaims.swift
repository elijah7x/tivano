import Foundation

/// Pure file-ownership resolution and overlap checking for Hydra 2 delegation blocks.
/// Two claims collide when their canonical paths are equal or one is an ancestor of the
/// other by whole path components. Active (running or queued) heads of the same job hold
/// claims across batches; completed, failed and stopped heads release theirs.
enum HydraFileClaims {
    /// Lifecycle state of an existing head in the same job.
    enum HolderState: Equatable, Hashable, Sendable {
        case running
        case queued
        case completed
        case failed
        case stopped

        var holdsClaim: Bool {
            self == .running || self == .queued
        }
    }

    /// An existing head (spawned or queued) in the same job.
    struct ExistingClaim: Equatable, Hashable, Sendable {
        var headID: UUID?
        var name: String
        var checkout: String?
        var files: [String]
        var state: HolderState

        init(headID: UUID? = nil, name: String, checkout: String?, files: [String], state: HolderState) {
            self.headID = headID
            self.name = name
            self.checkout = checkout
            self.files = files
            self.state = state
        }
    }

    /// A candidate entry in the delegation block currently being validated.
    struct CandidateClaim: Equatable, Hashable, Sendable {
        var name: String
        var continueHeadID: UUID?
        var checkout: String?
        var files: [String]
        var filesGiven: Bool

        init(name: String, continueHeadID: UUID? = nil, checkout: String?, files: [String], filesGiven: Bool = true) {
            self.name = name
            self.continueHeadID = continueHeadID
            self.checkout = checkout
            self.files = files
            self.filesGiven = filesGiven
        }
    }

    /// One holder involved in a file-claim collision.
    struct Holder: Equatable, Hashable, Sendable {
        var name: String
        /// The canonical path this holder claimed (may be an ancestor of `Conflict.path`).
        var path: String
        /// Non-nil when this holder is an existing head from an earlier batch.
        var existingState: HolderState?

        var isAlreadyWorking: Bool {
            existingState?.holdsClaim == true
        }
    }

    /// One canonical path where two or more claims overlap.
    struct Conflict: Equatable, Hashable, Sendable {
        /// The narrower (or shared) canonical path where the claims collide.
        var path: String
        /// Holders colliding on `path`, with already-working/queued holders listed first.
        var holders: [Holder]

        var hasActiveExistingHolder: Bool {
            holders.contains(where: \.isAlreadyWorking)
        }
    }

    /// Outcome of evaluating a block's candidate claims against existing job claims.
    struct Evaluation: Equatable, Hashable, Sendable {
        /// Effective file list for each candidate (parallel to `candidates`). Continue
        /// entries with `filesGiven == false` inherit the continued head's current files.
        var resolvedFiles: [[String]]
        /// Candidate entries with empty, escaping or unresolvable paths.
        var invalidPaths: [String]
        /// Overlapping claims sorted by canonical collision path.
        var conflicts: [Conflict]
    }

    /// Strips trailing path separators except for the filesystem root `"/"`.
    static func normalizePath(_ path: String) -> String {
        var normalized = path
        while normalized.count > 1 && normalized.hasSuffix("/") {
            normalized.removeLast()
        }
        return normalized
    }

    /// Canonicalizes a filesystem path via ``PathIdentity/resolved(_:)``, resolving
    /// symlinks (including dangling links) along the longest existing ancestor so
    /// non-existent descendant files under symlinked roots (such as `/tmp` vs
    /// `/private/tmp`) resolve into the same canonical space.
    static func canonicalPath(_ raw: String) -> String {
        normalizePath(PathIdentity.resolved(raw))
    }

    /// Whether the volume holding `canonicalCheckoutRoot` treats filenames as case-sensitive.
    /// Returns `true` if the root cannot be inspected or the volume capability is unknown,
    /// preserving exact-case comparison.
    private static func isCaseSensitiveVolume(at canonicalCheckoutRoot: String) -> Bool {
        let url = URL(fileURLWithPath: canonicalCheckoutRoot, isDirectory: true)
        guard let values = try? url.resourceValues(forKeys: [.volumeSupportsCaseSensitiveNamesKey]),
              let caseSensitive = values.volumeSupportsCaseSensitiveNames else {
            return true
        }
        return caseSensitive
    }

    /// Whether `ancestor` equals `descendant` or contains it by whole path components.
    static func isSameOrAncestor(_ ancestor: String, of descendant: String) -> Bool {
        let a = normalizePath(ancestor)
        let d = normalizePath(descendant)
        guard !a.isEmpty, !d.isEmpty else { return false }
        if a == d { return true }
        if a == "/" { return d.hasPrefix("/") }
        return d.hasPrefix(a + "/")
    }

    /// Whether two canonical paths overlap (equal, or one is an ancestor of the other by
    /// whole path components).
    static func pathsOverlap(_ lhs: String, _ rhs: String) -> Bool {
        isSameOrAncestor(lhs, of: rhs) || isSameOrAncestor(rhs, of: lhs)
    }

    /// Resolves `file` relative to `checkout` into canonical path space, returning `nil`
    /// if `file` or `checkout` is empty or the resolved path lies outside `checkout`.
    static func resolvePath(_ file: String, checkout: String) -> String? {
        let trimmedFile = file.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedFile.isEmpty else { return nil }
        let trimmedCheckout = checkout.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedCheckout.isEmpty else { return nil }
        let root = canonicalPath(trimmedCheckout)
        let expandedFile = (trimmedFile as NSString).expandingTildeInPath
        let combined = URL(fileURLWithPath: expandedFile, relativeTo: URL(fileURLWithPath: root, isDirectory: true))
            .standardizedFileURL.path
        let path = canonicalPath(combined)
        guard isSameOrAncestor(root, of: path) else { return nil }
        return path
    }

    /// Validates `candidates` against each other and against active `existing` claims of
    /// the same job. Continue entries with `filesGiven == false` inherit their continued
    /// head's current files and checkout, and never conflict with the head they continue.
    static func evaluate(candidates: [CandidateClaim], existing: [ExistingClaim] = []) -> Evaluation {
        struct ClaimPath {
            let display: String
            let key: String
            let childPrefix: String

            init(display: String, caseSensitive: Bool) {
                self.display = display
                let key = caseSensitive ? display : display.folding(options: .caseInsensitive, locale: nil)
                self.key = key
                self.childPrefix = key == "/" ? "/" : key + "/"
            }

            func isSameOrAncestor(of other: ClaimPath) -> Bool {
                guard !key.isEmpty, !other.key.isEmpty else { return false }
                if key == other.key { return true }
                return other.key.hasPrefix(childPrefix)
            }
        }

        struct ResolvedCheckout {
            let root: ClaimPath
            let rootURL: URL
            let caseSensitive: Bool
        }

        struct ResolvedEntry {
            enum Origin: Hashable {
                case existing(Int)
                case candidate(Int)
            }

            var origin: Origin
            var name: String
            var headID: UUID?
            var existingState: HolderState?
            var paths: [ClaimPath]
        }

        struct HolderAccumulator {
            var displayPath: String
            var order: [ResolvedEntry.Origin] = []
            var byOrigin: [ResolvedEntry.Origin: Holder] = [:]

            mutating func add(origin: ResolvedEntry.Origin, name: String, path: String, existingState: HolderState?) {
                if let prior = byOrigin[origin] {
                    if path.count > prior.path.count {
                        byOrigin[origin] = Holder(name: name, path: path, existingState: existingState)
                    }
                } else {
                    order.append(origin)
                    byOrigin[origin] = Holder(name: name, path: path, existingState: existingState)
                }
            }

            mutating func addPair(_ lhs: ResolvedEntry, _ lhsPath: String, _ rhs: ResolvedEntry, _ rhsPath: String) {
                add(origin: lhs.origin, name: lhs.name, path: lhsPath, existingState: lhs.existingState)
                add(origin: rhs.origin, name: rhs.name, path: rhsPath, existingState: rhs.existingState)
            }

            var holders: [Holder] {
                let existingHolders = order.compactMap { origin -> Holder? in
                    guard case .existing = origin else { return nil }
                    return byOrigin[origin]
                }
                let candidateHolders = order.compactMap { origin -> Holder? in
                    guard case .candidate = origin else { return nil }
                    return byOrigin[origin]
                }
                return existingHolders + candidateHolders
            }
        }

        var canonicalCache: [String: String] = [:]
        func cachedCanonicalPath(_ raw: String) -> String {
            if let cached = canonicalCache[raw] {
                return cached
            }
            let resolved = canonicalPath(raw)
            canonicalCache[raw] = resolved
            return resolved
        }

        var caseSensitiveByRoot: [String: Bool] = [:]
        func isCaseSensitiveCheckout(_ canonicalRoot: String) -> Bool {
            if let cached = caseSensitiveByRoot[canonicalRoot] {
                return cached
            }
            let caseSensitive = isCaseSensitiveVolume(at: canonicalRoot)
            caseSensitiveByRoot[canonicalRoot] = caseSensitive
            return caseSensitive
        }

        var checkoutCache: [String: ResolvedCheckout] = [:]
        func resolveCheckout(_ trimmedCheckout: String) -> ResolvedCheckout {
            if let cached = checkoutCache[trimmedCheckout] {
                return cached
            }
            let rootPath = cachedCanonicalPath(trimmedCheckout)
            let caseSensitive = isCaseSensitiveCheckout(rootPath)
            let resolved = ResolvedCheckout(
                root: ClaimPath(display: rootPath, caseSensitive: caseSensitive),
                rootURL: URL(fileURLWithPath: rootPath, isDirectory: true),
                caseSensitive: caseSensitive
            )
            checkoutCache[trimmedCheckout] = resolved
            return resolved
        }

        func resolveClaimPath(_ file: String, checkout: String) -> ClaimPath? {
            let trimmedFile = file.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmedFile.isEmpty else { return nil }
            let trimmedCheckout = checkout.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmedCheckout.isEmpty else { return nil }
            let resolvedCheckout = resolveCheckout(trimmedCheckout)
            let expandedFile = (trimmedFile as NSString).expandingTildeInPath
            let combined = URL(fileURLWithPath: expandedFile, relativeTo: resolvedCheckout.rootURL)
                .standardizedFileURL.path
            let path = cachedCanonicalPath(combined)
            let claim = ClaimPath(display: path, caseSensitive: resolvedCheckout.caseSensitive)
            guard resolvedCheckout.root.isSameOrAncestor(of: claim) else { return nil }
            return claim
        }

        var activeExisting: [ResolvedEntry] = []
        for (index, item) in existing.enumerated() where item.state.holdsClaim {
            guard let checkout = item.checkout else { continue }
            var seen = Set<String>()
            var resolved: [ClaimPath] = []
            for file in item.files {
                if let path = resolveClaimPath(file, checkout: checkout), seen.insert(path.key).inserted {
                    resolved.append(path)
                }
            }
            guard !resolved.isEmpty else { continue }
            activeExisting.append(ResolvedEntry(
                origin: .existing(index),
                name: item.name,
                headID: item.headID,
                existingState: item.state,
                paths: resolved
            ))
        }

        var resolvedFiles: [[String]] = []
        resolvedFiles.reserveCapacity(candidates.count)
        var invalidPaths: [String] = []
        var resolvedCandidates: [ResolvedEntry] = []

        for (index, candidate) in candidates.enumerated() {
            let continuedHead: ExistingClaim? = candidate.continueHeadID.flatMap { id in
                existing.last { $0.headID == id }
            }
            let effectiveFiles: [String]
            if candidate.continueHeadID != nil, !candidate.filesGiven {
                effectiveFiles = continuedHead?.files ?? candidate.files
            } else {
                effectiveFiles = candidate.files
            }
            resolvedFiles.append(effectiveFiles)

            let checkout = candidate.checkout ?? continuedHead?.checkout
            var seen = Set<String>()
            var resolved: [ClaimPath] = []
            for file in effectiveFiles {
                let trimmed = file.trimmingCharacters(in: .whitespacesAndNewlines)
                guard let checkout, let path = resolveClaimPath(file, checkout: checkout) else {
                    invalidPaths.append("\(candidate.name): \(trimmed.isEmpty ? "<empty path>" : file)")
                    continue
                }
                if seen.insert(path.key).inserted {
                    resolved.append(path)
                }
            }
            resolvedCandidates.append(ResolvedEntry(
                origin: .candidate(index),
                name: candidate.name,
                headID: candidate.continueHeadID,
                existingState: nil,
                paths: resolved
            ))
        }

        var conflictsByKey: [String: HolderAccumulator] = [:]

        func recordIfOverlapping(_ lhs: ResolvedEntry, _ rhs: ResolvedEntry) {
            for pathA in lhs.paths {
                guard !pathA.key.isEmpty else { continue }
                for pathB in rhs.paths {
                    guard !pathB.key.isEmpty else { continue }
                    let collision: ClaimPath
                    if pathA.key == pathB.key {
                        collision = pathA
                    } else if pathB.key.hasPrefix(pathA.childPrefix) {
                        collision = pathB
                    } else if pathA.key.hasPrefix(pathB.childPrefix) {
                        collision = pathA
                    } else {
                        continue
                    }
                    conflictsByKey[collision.key, default: HolderAccumulator(displayPath: collision.display)]
                        .addPair(lhs, pathA.display, rhs, pathB.display)
                }
            }
        }

        for i in resolvedCandidates.indices {
            let candidate = resolvedCandidates[i]
            for active in activeExisting {
                if let continueID = candidate.headID, active.headID == continueID {
                    continue
                }
                recordIfOverlapping(active, candidate)
            }
            for j in (i + 1)..<resolvedCandidates.count {
                recordIfOverlapping(candidate, resolvedCandidates[j])
            }
        }

        let conflicts = conflictsByKey.keys.sorted().compactMap { key -> Conflict? in
            guard let accumulator = conflictsByKey[key] else { return nil }
            return Conflict(path: accumulator.displayPath, holders: accumulator.holders)
        }
        return Evaluation(resolvedFiles: resolvedFiles, invalidPaths: invalidPaths, conflicts: conflicts)
    }
}
