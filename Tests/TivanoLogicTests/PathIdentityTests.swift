import Foundation
import Testing

@Suite("PathIdentity")
struct PathIdentityTests {
    private struct Fixture {
        let privateRoot: String
        let tmpRoot: String
        let repoPrivate: String
        let repoTmp: String
        let repo2Private: String
        let repo2Tmp: String
        let outsidePrivate: String
        let outsideTmp: String
        let existingPrivate: String
        let existingTmp: String
        let deletedPrivate: String
        let deletedTmp: String
        let outsideSecretPrivate: String
        let outsideSecretTmp: String
        let escapeDirPrivate: String
        let escapeDirTmp: String
        let escapeFilePrivate: String
        let escapeFileTmp: String
        let missingNestedPrivate: String
        let missingNestedTmp: String

        init(tempDir: IsolatedTempDirectory) throws {
            let privateRoot = tempDir.url.path
            try #require(
                privateRoot.hasPrefix("/private/tmp/"),
                "Expected isolated fixture directory under /private/tmp/, got: \(privateRoot)"
            )
            let tmpRoot = "/tmp/" + String(privateRoot.dropFirst("/private/tmp/".count))

            let manager = FileManager.default
            let repoPrivate = privateRoot + "/repo"
            let repoTmp = tmpRoot + "/repo"
            let repo2Private = privateRoot + "/repo2"
            let repo2Tmp = tmpRoot + "/repo2"
            let outsidePrivate = privateRoot + "/outside"
            let outsideTmp = tmpRoot + "/outside"

            try manager.createDirectory(atPath: repoPrivate, withIntermediateDirectories: true)
            try manager.createDirectory(atPath: repo2Private, withIntermediateDirectories: true)
            try manager.createDirectory(atPath: outsidePrivate, withIntermediateDirectories: true)

            let existingPrivate = repoPrivate + "/existing.txt"
            let existingTmp = repoTmp + "/existing.txt"
            try Data("present\n".utf8).write(to: URL(fileURLWithPath: existingPrivate))

            let deletedPrivate = repoPrivate + "/deleted.txt"
            let deletedTmp = repoTmp + "/deleted.txt"
            try Data("gone soon\n".utf8).write(to: URL(fileURLWithPath: deletedPrivate))
            try manager.removeItem(atPath: deletedPrivate)

            let outsideSecretPrivate = outsidePrivate + "/secret.txt"
            let outsideSecretTmp = outsideTmp + "/secret.txt"
            try Data("outside\n".utf8).write(to: URL(fileURLWithPath: outsideSecretPrivate))

            let escapeDirPrivate = repoPrivate + "/escape"
            let escapeDirTmp = repoTmp + "/escape"
            try manager.createSymbolicLink(atPath: escapeDirPrivate, withDestinationPath: outsidePrivate)

            let escapeFilePrivate = repoPrivate + "/escape-file"
            let escapeFileTmp = repoTmp + "/escape-file"
            try manager.createSymbolicLink(atPath: escapeFilePrivate, withDestinationPath: outsideSecretPrivate)

            self.privateRoot = privateRoot
            self.tmpRoot = tmpRoot
            self.repoPrivate = repoPrivate
            self.repoTmp = repoTmp
            self.repo2Private = repo2Private
            self.repo2Tmp = repo2Tmp
            self.outsidePrivate = outsidePrivate
            self.outsideTmp = outsideTmp
            self.existingPrivate = existingPrivate
            self.existingTmp = existingTmp
            self.deletedPrivate = deletedPrivate
            self.deletedTmp = deletedTmp
            self.outsideSecretPrivate = outsideSecretPrivate
            self.outsideSecretTmp = outsideSecretTmp
            self.escapeDirPrivate = escapeDirPrivate
            self.escapeDirTmp = escapeDirTmp
            self.escapeFilePrivate = escapeFilePrivate
            self.escapeFileTmp = escapeFileTmp
            self.missingNestedPrivate = repoPrivate + "/missing/sub/new.swift"
            self.missingNestedTmp = repoTmp + "/missing/sub/new.swift"
        }
    }

    private static func withFixture(_ body: (Fixture) throws -> Void) throws {
        let tempDir = try IsolatedTempDirectory(
            prefix: "tivano-path-identity",
            parent: URL(fileURLWithPath: "/private/tmp", isDirectory: true)
        )
        let fixture = try Fixture(tempDir: tempDir)
        try withExtendedLifetime(tempDir) {
            try body(fixture)
        }
    }

    // 1. PathIdentity.lexical: fold /private/{tmp,var,etc} whole components only.
    @Test("lexical folds /private/{tmp,var,etc} whole components only, cleans dot segments, handles root and tilde")
    func lexicalNormalization() {
        #expect(PathIdentity.lexical("/private/tmp") == "/tmp", "lexical /private/tmp")
        #expect(PathIdentity.lexical("/tmp") == "/tmp", "lexical /tmp")
        #expect(PathIdentity.lexical("/private/tmp/a/b") == "/tmp/a/b", "lexical /private/tmp/a/b")
        #expect(PathIdentity.lexical("/tmp/a/b") == "/tmp/a/b", "lexical /tmp/a/b")
        #expect(PathIdentity.lexical("/private/var") == "/var", "lexical /private/var")
        #expect(PathIdentity.lexical("/private/var/folders/ab/cd") == "/var/folders/ab/cd", "lexical /private/var child")
        #expect(PathIdentity.lexical("/private/etc") == "/etc", "lexical /private/etc")
        #expect(PathIdentity.lexical("/private/etc/hosts") == "/etc/hosts", "lexical /private/etc/hosts")
        #expect(PathIdentity.lexical("/private/tmpx") == "/private/tmpx", "lexical must not fold /private/tmpx")
        #expect(PathIdentity.lexical("/private/tmpx/file") == "/private/tmpx/file", "lexical must not fold /private/tmpx/file")
        #expect(PathIdentity.lexical("/private/varx/file") == "/private/varx/file", "lexical must not fold /private/varx/file")
        #expect(PathIdentity.lexical("/private/etcx/file") == "/private/etcx/file", "lexical must not fold /private/etcx/file")
        #expect(PathIdentity.lexical("/privatefoo") == "/privatefoo", "lexical must not fold /privatefoo")
        #expect(PathIdentity.lexical("/private") == "/private", "lexical must not fold /private")
        #expect(PathIdentity.lexical("/private/other/file") == "/private/other/file", "lexical must not fold /private/other")
        #expect(
            PathIdentity.lexical("/private/tmp/x/y/../z/./file.swift") == "/tmp/x/z/file.swift",
            "lexical dot-segment cleanup without disk access"
        )
        #expect(PathIdentity.lexical("/") == "/", "lexical root")
        let expectedHomeChild = PathIdentity.lexical(NSHomeDirectory() + "/sub/file.txt")
        #expect(PathIdentity.lexical("~/sub/file.txt") == expectedHomeChild, "lexical tilde expansion")
    }

    // 2. PathIdentity.isInside: component-wise containment and root "/".
    @Test("isInside checks component-wise containment and filesystem root")
    func isInsideContainment() {
        #expect(PathIdentity.isInside("/tmp/x/repo", "/tmp/x/repo"), "isInside equal")
        #expect(PathIdentity.isInside("/tmp/x/repo/a.swift", "/tmp/x/repo"), "isInside child")
        #expect(!PathIdentity.isInside("/tmp/x/repo2", "/tmp/x/repo"), "isInside rejects shared-prefix sibling")
        #expect(!PathIdentity.isInside("/tmp/x/repo2/a.swift", "/tmp/x/repo"), "isInside rejects child of shared-prefix sibling")
        #expect(PathIdentity.isInside("/", "/"), "isInside root contains root")
        #expect(PathIdentity.isInside("/tmp/x/repo", "/"), "isInside root contains absolute path")
        #expect(!PathIdentity.isInside("relative/path", "/"), "isInside root rejects relative path")
    }

    // 3. PathIdentity.resolved: existing, deleted, and missing nested paths via /tmp and /private/tmp.
    @Test("resolved canonicalizes existing, deleted, and missing nested paths via both /tmp and /private/tmp")
    func resolvedExistingDeletedAndMissingNested() throws {
        try Self.withFixture { fixture in
            let resolvedRepoFromTmp = PathIdentity.resolved(fixture.repoTmp)
            let resolvedRepoFromPrivate = PathIdentity.resolved(fixture.repoPrivate)
            #expect(resolvedRepoFromTmp == fixture.repoTmp, "resolved repo via /tmp")
            #expect(resolvedRepoFromPrivate == fixture.repoTmp, "resolved repo via /private/tmp")

            let resolvedExistingFromTmp = PathIdentity.resolved(fixture.existingTmp)
            let resolvedExistingFromPrivate = PathIdentity.resolved(fixture.existingPrivate)
            #expect(resolvedExistingFromTmp == fixture.existingTmp, "resolved existing via /tmp")
            #expect(resolvedExistingFromPrivate == fixture.existingTmp, "resolved existing via /private/tmp")

            let resolvedDeletedFromTmp = PathIdentity.resolved(fixture.deletedTmp)
            let resolvedDeletedFromPrivate = PathIdentity.resolved(fixture.deletedPrivate)
            #expect(resolvedDeletedFromTmp == fixture.deletedTmp, "resolved deleted via /tmp")
            #expect(resolvedDeletedFromPrivate == fixture.deletedTmp, "resolved deleted via /private/tmp")
            #expect(
                PathIdentity.isInside(resolvedDeletedFromPrivate, resolvedRepoFromTmp),
                "deleted file stays inside repo"
            )

            #expect(
                PathIdentity.resolved(fixture.missingNestedPrivate) == fixture.missingNestedTmp,
                "resolved nested missing via /private/tmp"
            )
            #expect(
                PathIdentity.resolved(fixture.missingNestedTmp) == fixture.missingNestedTmp,
                "resolved nested missing via /tmp"
            )
        }
    }

    // 4. Symlink escape inside a root pointing outside it is followed and refused by isInside.
    @Test("resolved follows escaping symlinks outside root and isInside refuses them")
    func symlinkEscapeRefusedByIsInside() throws {
        try Self.withFixture { fixture in
            let resolvedRepoFromTmp = PathIdentity.resolved(fixture.repoTmp)

            let resolvedEscapeDir = PathIdentity.resolved(fixture.escapeDirTmp)
            #expect(resolvedEscapeDir == fixture.outsideTmp, "resolved follows symlink directory outside root")
            #expect(
                !PathIdentity.isInside(resolvedEscapeDir, resolvedRepoFromTmp),
                "isInside refuses escaped symlink dir"
            )

            let resolvedEscapeMissingChild = PathIdentity.resolved(fixture.escapeDirPrivate + "/not-yet-created.txt")
            #expect(
                resolvedEscapeMissingChild == fixture.outsideTmp + "/not-yet-created.txt",
                "resolved follows symlink dir for missing child"
            )
            #expect(
                !PathIdentity.isInside(resolvedEscapeMissingChild, resolvedRepoFromTmp),
                "isInside refuses missing child under escaped symlink"
            )

            let resolvedEscapeFile = PathIdentity.resolved(fixture.escapeFileTmp)
            #expect(resolvedEscapeFile == fixture.outsideSecretTmp, "resolved follows symlink file outside root")
            #expect(
                !PathIdentity.isInside(resolvedEscapeFile, resolvedRepoFromTmp),
                "isInside refuses escaped symlink file"
            )
        }
    }

    // 5. TouchedPaths.relative and TouchedPaths.normalize across /private/tmp and /tmp.
    @Test("TouchedPaths.relative and TouchedPaths.normalize agree across /private/tmp and /tmp")
    func touchedPathsRelativeAndNormalize() throws {
        try Self.withFixture { fixture in
            #expect(
                TouchedPaths.relative(fixture.deletedPrivate, root: fixture.repoTmp) == "deleted.txt",
                "TouchedPaths.relative deleted /private/tmp against /tmp root"
            )
            #expect(
                TouchedPaths.relative(fixture.deletedTmp, root: fixture.repoPrivate) == "deleted.txt",
                "TouchedPaths.relative deleted /tmp against /private/tmp root"
            )
            #expect(
                TouchedPaths.relative(fixture.missingNestedPrivate, root: fixture.repoTmp) == "missing/sub/new.swift",
                "TouchedPaths.relative nested missing /private/tmp against /tmp root"
            )
            #expect(
                TouchedPaths.relative(fixture.repo2Tmp, root: fixture.repoTmp) == nil,
                "TouchedPaths.relative rejects shared-prefix sibling"
            )
            #expect(
                TouchedPaths.relative(fixture.repo2Tmp + "/file.swift", root: fixture.repoTmp) == nil,
                "TouchedPaths.relative rejects child of shared-prefix sibling"
            )
            #expect(
                TouchedPaths.relative(fixture.repo2Private + "/file.swift", root: fixture.repoTmp) == nil,
                "TouchedPaths.relative rejects /private child of shared-prefix sibling"
            )
            #expect(
                TouchedPaths.relative(fixture.repoPrivate, root: fixture.repoTmp) == nil,
                "TouchedPaths.relative returns nil for root itself"
            )
            #expect(
                TouchedPaths.relative("https://example.com/file.swift", root: fixture.repoTmp) == nil,
                "TouchedPaths.relative returns nil for URL"
            )
            #expect(
                TouchedPaths.normalize(fixture.deletedPrivate, root: fixture.repoTmp) == "deleted.txt",
                "TouchedPaths.normalize deleted /private/tmp against /tmp root"
            )
            #expect(
                TouchedPaths.normalize(fixture.deletedTmp, root: fixture.repoPrivate) == "deleted.txt",
                "TouchedPaths.normalize deleted /tmp against /private/tmp root"
            )
        }
    }

    // 6. PathIdentity.resolved agrees with HydraFileClaims.canonicalPath on every spelling.
    @Test("PathIdentity.resolved equals HydraFileClaims.canonicalPath across all 19 spellings")
    func resolvedMatchesHydraFileClaimsCanonicalPath() throws {
        try Self.withFixture { fixture in
            let equivalenceInputs = [
                fixture.repoTmp,
                fixture.repoPrivate,
                fixture.existingTmp,
                fixture.existingPrivate,
                fixture.deletedTmp,
                fixture.deletedPrivate,
                fixture.missingNestedTmp,
                fixture.missingNestedPrivate,
                fixture.escapeDirTmp,
                fixture.escapeDirPrivate + "/not-yet-created.txt",
                fixture.escapeFileTmp,
                "/tmp",
                "/private/tmp",
                "/etc",
                "/private/etc",
                "/private",
                "/",
                fixture.repoTmp + "/../repo/deleted.txt",
                fixture.repoPrivate + "/./existing.txt",
            ]
            #expect(equivalenceInputs.count == 19)
            for input in equivalenceInputs {
                #expect(
                    PathIdentity.resolved(input) == HydraFileClaims.canonicalPath(input),
                    "PathIdentity.resolved == HydraFileClaims.canonicalPath for \(input)"
                )
            }
        }
    }

    // 7. Dangling symlinks, symlink loops, unchanged existing-path resolution, and HydraFileClaims.resolvePath.
    @Test("dangling symlinks, symlink loops, live inside symlinks, and HydraFileClaims.resolvePath")
    func danglingSymlinksLoopsAndLiveLinks() throws {
        try Self.withFixture { fixture in
            let manager = FileManager.default
            let resolvedRepoFromTmp = PathIdentity.resolved(fixture.repoTmp)

            // (a) Dangling symlinks inside a root pointing outside resolve outside (isInside == false).
            let danglingOutsideRelPrivate = fixture.repoPrivate + "/dangling-outside-rel"
            let danglingOutsideRelTmp = fixture.repoTmp + "/dangling-outside-rel"
            try manager.createSymbolicLink(
                atPath: danglingOutsideRelPrivate,
                withDestinationPath: "../outside/missing-dir"
            )
            let resolvedDanglingOutsideRel = PathIdentity.resolved(danglingOutsideRelTmp)
            #expect(
                resolvedDanglingOutsideRel == fixture.outsideTmp + "/missing-dir",
                "dangling relative symlink outside root resolves outside"
            )
            #expect(
                !PathIdentity.isInside(resolvedDanglingOutsideRel, resolvedRepoFromTmp),
                "isInside refuses dangling relative symlink pointing outside root"
            )
            let resolvedDanglingOutsideRelChild = PathIdentity.resolved(danglingOutsideRelPrivate + "/sub/file.swift")
            #expect(
                resolvedDanglingOutsideRelChild == fixture.outsideTmp + "/missing-dir/sub/file.swift",
                "dangling relative symlink with trailing components resolves outside"
            )
            #expect(
                !PathIdentity.isInside(resolvedDanglingOutsideRelChild, resolvedRepoFromTmp),
                "isInside refuses trailing child under dangling outside symlink"
            )

            let danglingOutsideAbsPrivate = fixture.repoPrivate + "/dangling-outside-abs"
            let danglingOutsideAbsTmp = fixture.repoTmp + "/dangling-outside-abs"
            try manager.createSymbolicLink(
                atPath: danglingOutsideAbsPrivate,
                withDestinationPath: fixture.outsidePrivate + "/missing-abs.txt"
            )
            let resolvedDanglingOutsideAbs = PathIdentity.resolved(danglingOutsideAbsTmp)
            #expect(
                resolvedDanglingOutsideAbs == fixture.outsideTmp + "/missing-abs.txt",
                "dangling absolute symlink outside root resolves outside"
            )
            #expect(
                !PathIdentity.isInside(resolvedDanglingOutsideAbs, resolvedRepoFromTmp),
                "isInside refuses dangling absolute symlink pointing outside root"
            )

            // (b) Dangling symlink pointing to a missing path inside the root stays inside.
            let danglingInsidePrivate = fixture.repoPrivate + "/dangling-inside"
            let danglingInsideTmp = fixture.repoTmp + "/dangling-inside"
            try manager.createSymbolicLink(
                atPath: danglingInsidePrivate,
                withDestinationPath: "missing-sub/target.swift"
            )
            let resolvedDanglingInside = PathIdentity.resolved(danglingInsideTmp)
            #expect(
                resolvedDanglingInside == fixture.repoTmp + "/missing-sub/target.swift",
                "dangling symlink to missing path inside root resolves inside"
            )
            #expect(
                PathIdentity.resolved(danglingInsidePrivate) == fixture.repoTmp + "/missing-sub/target.swift",
                "dangling inside symlink via /private/tmp matches /tmp"
            )
            #expect(
                PathIdentity.isInside(resolvedDanglingInside, resolvedRepoFromTmp),
                "isInside keeps dangling symlink pointing inside root"
            )

            let danglingInsideDirPrivate = fixture.repoPrivate + "/dangling-inside-dir"
            let danglingInsideDirTmp = fixture.repoTmp + "/dangling-inside-dir"
            try manager.createSymbolicLink(
                atPath: danglingInsideDirPrivate,
                withDestinationPath: "missing-dir"
            )
            let resolvedDanglingInsideDirChild = PathIdentity.resolved(danglingInsideDirTmp + "/nested.swift")
            #expect(
                resolvedDanglingInsideDirChild == fixture.repoTmp + "/missing-dir/nested.swift",
                "dangling inside dir symlink keeps trailing child inside root"
            )
            #expect(
                PathIdentity.isInside(resolvedDanglingInsideDirChild, resolvedRepoFromTmp),
                "isInside keeps trailing child under dangling inside dir symlink"
            )

            // (c) A two-link symlink loop terminates and returns a path.
            let loopAPrivate = fixture.repoPrivate + "/loop-a"
            let loopATmp = fixture.repoTmp + "/loop-a"
            let loopBPrivate = fixture.repoPrivate + "/loop-b"
            try manager.createSymbolicLink(atPath: loopAPrivate, withDestinationPath: "loop-b")
            try manager.createSymbolicLink(atPath: loopBPrivate, withDestinationPath: "loop-a")
            let resolvedLoopA = PathIdentity.resolved(loopATmp)
            #expect(
                !resolvedLoopA.isEmpty && resolvedLoopA.hasPrefix("/"),
                "two-link symlink loop must terminate and return an absolute path"
            )
            #expect(
                resolvedLoopA == loopATmp,
                "two-link symlink loop falls back to lexical path after hop cap"
            )
            let resolvedLoopAChild = PathIdentity.resolved(loopATmp + "/child.swift")
            #expect(
                resolvedLoopAChild == loopATmp + "/child.swift",
                "two-link symlink loop with trailing child terminates and preserves child"
            )

            // (d) Existing files, folders, and live symlinks keep their exact results.
            let liveInsideLinkPrivate = fixture.repoPrivate + "/live-inside-link"
            let liveInsideLinkTmp = fixture.repoTmp + "/live-inside-link"
            try manager.createSymbolicLink(atPath: liveInsideLinkPrivate, withDestinationPath: "existing.txt")
            #expect(
                PathIdentity.resolved(liveInsideLinkTmp) == fixture.existingTmp,
                "existing live symlink inside root still resolves to target"
            )
            #expect(
                PathIdentity.resolved(fixture.existingTmp) == fixture.existingTmp,
                "existing file result unchanged after dangling-link handling"
            )
            #expect(
                PathIdentity.resolved(fixture.repoPrivate) == fixture.repoTmp,
                "existing directory result unchanged after dangling-link handling"
            )
            #expect(
                HydraFileClaims.canonicalPath(danglingOutsideRelTmp) == resolvedDanglingOutsideRel,
                "HydraFileClaims.canonicalPath matches PathIdentity.resolved for dangling outside symlink"
            )
            #expect(
                HydraFileClaims.resolvePath("dangling-outside-rel/sub/file.swift", checkout: fixture.repoTmp) == nil,
                "HydraFileClaims.resolvePath rejects dangling symlink escaping checkout"
            )
        }
    }
}
