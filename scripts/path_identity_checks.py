#!/usr/bin/env python3
"""Offline checks for PathIdentity, TouchedPaths, and HydraFileClaims path equivalence.

Compiles Tivano/Core/Support/PathIdentity.swift, Tivano/Services/Git/TouchedPaths.swift,
and Tivano/Core/Models/HydraFileClaims.swift directly with `swiftc -O` inside a temporary
directory, and drives them against a fresh fixture tree created below `/private/tmp`.
Never touches real user data, repositories, Keychain, or the network.
"""
from __future__ import annotations

import os
from pathlib import Path
import platform
import subprocess
import sys
import tempfile

if sys.flags.optimize:
    raise SystemExit("run without -O or PYTHONOPTIMIZE; assertions must remain enabled")

ROOT = Path(__file__).resolve().parents[1]
PATH_IDENTITY_SOURCE = ROOT / "Tivano/Core/Support/PathIdentity.swift"
TOUCHED_PATHS_SOURCE = ROOT / "Tivano/Services/Git/TouchedPaths.swift"
HYDRA_FILE_CLAIMS_SOURCE = ROOT / "Tivano/Core/Models/HydraFileClaims.swift"
REQUIRED_FILES = (PATH_IDENTITY_SOURCE, TOUCHED_PATHS_SOURCE, HYDRA_FILE_CLAIMS_SOURCE)

SHIMS_SWIFT = r'''import Foundation

extension String {
    var trimmed: String { trimmingCharacters(in: .whitespacesAndNewlines) }
    var nilIfEmpty: String? { isEmpty ? nil : self }
}

struct DiffFile: Sendable {
    var path: String
    var oldPath: String?
}
'''

CHECKS_MAIN_SWIFT = r'''import Darwin
import Foundation

struct CheckFailure: Error, CustomStringConvertible {
    let description: String
    init(_ message: String) { description = message }
}

func check(_ condition: @autoclosure () -> Bool, _ message: @autoclosure () -> String, count: inout Int) throws {
    guard condition() else { throw CheckFailure(message()) }
    count += 1
}

func expectEqual<T: Equatable>(_ actual: T, _ expected: T, _ label: String, count: inout Int) throws {
    guard actual == expected else {
        throw CheckFailure("\(label): expected \(String(describing: expected)), got \(String(describing: actual))")
    }
    count += 1
}

@main
enum PathIdentityChecks {
    static func main() {
        do {
            var count = 0
            try runAll(count: &count)
            print("PASS: path identity checks (\(count) cases)")
        } catch {
            fputs("FAIL: \(error)\n", stderr)
            exit(1)
        }
    }

    static func runAll(count: inout Int) throws {
        guard let privateRoot = ProcessInfo.processInfo.environment["TIVANO_PATH_IDENTITY_FIXTURE"],
              privateRoot.hasPrefix("/private/tmp/") else {
            throw CheckFailure("missing or invalid TIVANO_PATH_IDENTITY_FIXTURE under /private/tmp/")
        }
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

        // 1. PathIdentity.lexical: fold /private/{tmp,var,etc} whole components only.
        try expectEqual(PathIdentity.lexical("/private/tmp"), "/tmp", "lexical /private/tmp", count: &count)
        try expectEqual(PathIdentity.lexical("/tmp"), "/tmp", "lexical /tmp", count: &count)
        try expectEqual(PathIdentity.lexical("/private/tmp/a/b"), "/tmp/a/b", "lexical /private/tmp/a/b", count: &count)
        try expectEqual(PathIdentity.lexical("/tmp/a/b"), "/tmp/a/b", "lexical /tmp/a/b", count: &count)
        try expectEqual(PathIdentity.lexical("/private/var"), "/var", "lexical /private/var", count: &count)
        try expectEqual(PathIdentity.lexical("/private/var/folders/ab/cd"), "/var/folders/ab/cd", "lexical /private/var child", count: &count)
        try expectEqual(PathIdentity.lexical("/private/etc"), "/etc", "lexical /private/etc", count: &count)
        try expectEqual(PathIdentity.lexical("/private/etc/hosts"), "/etc/hosts", "lexical /private/etc/hosts", count: &count)
        try expectEqual(PathIdentity.lexical("/private/tmpx"), "/private/tmpx", "lexical must not fold /private/tmpx", count: &count)
        try expectEqual(PathIdentity.lexical("/private/tmpx/file"), "/private/tmpx/file", "lexical must not fold /private/tmpx/file", count: &count)
        try expectEqual(PathIdentity.lexical("/private/varx/file"), "/private/varx/file", "lexical must not fold /private/varx/file", count: &count)
        try expectEqual(PathIdentity.lexical("/private/etcx/file"), "/private/etcx/file", "lexical must not fold /private/etcx/file", count: &count)
        try expectEqual(PathIdentity.lexical("/privatefoo"), "/privatefoo", "lexical must not fold /privatefoo", count: &count)
        try expectEqual(PathIdentity.lexical("/private"), "/private", "lexical must not fold /private", count: &count)
        try expectEqual(PathIdentity.lexical("/private/other/file"), "/private/other/file", "lexical must not fold /private/other", count: &count)
        try expectEqual(
            PathIdentity.lexical("/private/tmp/x/y/../z/./file.swift"),
            "/tmp/x/z/file.swift",
            "lexical dot-segment cleanup without disk access",
            count: &count
        )
        try expectEqual(PathIdentity.lexical("/"), "/", "lexical root", count: &count)
        let expectedHomeChild = PathIdentity.lexical(NSHomeDirectory() + "/sub/file.txt")
        try expectEqual(PathIdentity.lexical("~/sub/file.txt"), expectedHomeChild, "lexical tilde expansion", count: &count)

        // 2. PathIdentity.isInside: component-wise containment and root "/".
        try check(PathIdentity.isInside("/tmp/x/repo", "/tmp/x/repo"), "isInside equal", count: &count)
        try check(PathIdentity.isInside("/tmp/x/repo/a.swift", "/tmp/x/repo"), "isInside child", count: &count)
        try check(!PathIdentity.isInside("/tmp/x/repo2", "/tmp/x/repo"), "isInside rejects shared-prefix sibling", count: &count)
        try check(!PathIdentity.isInside("/tmp/x/repo2/a.swift", "/tmp/x/repo"), "isInside rejects child of shared-prefix sibling", count: &count)
        try check(PathIdentity.isInside("/", "/"), "isInside root contains root", count: &count)
        try check(PathIdentity.isInside("/tmp/x/repo", "/"), "isInside root contains absolute path", count: &count)
        try check(!PathIdentity.isInside("relative/path", "/"), "isInside root rejects relative path", count: &count)

        // 3. PathIdentity.resolved: existing and deleted files via /tmp and /private/tmp.
        let resolvedRepoFromTmp = PathIdentity.resolved(repoTmp)
        let resolvedRepoFromPrivate = PathIdentity.resolved(repoPrivate)
        try expectEqual(resolvedRepoFromTmp, repoTmp, "resolved repo via /tmp", count: &count)
        try expectEqual(resolvedRepoFromPrivate, repoTmp, "resolved repo via /private/tmp", count: &count)

        let resolvedExistingFromTmp = PathIdentity.resolved(existingTmp)
        let resolvedExistingFromPrivate = PathIdentity.resolved(existingPrivate)
        try expectEqual(resolvedExistingFromTmp, existingTmp, "resolved existing via /tmp", count: &count)
        try expectEqual(resolvedExistingFromPrivate, existingTmp, "resolved existing via /private/tmp", count: &count)

        let resolvedDeletedFromTmp = PathIdentity.resolved(deletedTmp)
        let resolvedDeletedFromPrivate = PathIdentity.resolved(deletedPrivate)
        try expectEqual(resolvedDeletedFromTmp, deletedTmp, "resolved deleted via /tmp", count: &count)
        try expectEqual(resolvedDeletedFromPrivate, deletedTmp, "resolved deleted via /private/tmp", count: &count)
        try check(PathIdentity.isInside(resolvedDeletedFromPrivate, resolvedRepoFromTmp), "deleted file stays inside repo", count: &count)

        let missingNestedPrivate = repoPrivate + "/missing/sub/new.swift"
        let missingNestedTmp = repoTmp + "/missing/sub/new.swift"
        try expectEqual(PathIdentity.resolved(missingNestedPrivate), missingNestedTmp, "resolved nested missing via /private/tmp", count: &count)
        try expectEqual(PathIdentity.resolved(missingNestedTmp), missingNestedTmp, "resolved nested missing via /tmp", count: &count)

        // 4. Symlink escape inside a root pointing outside it is followed and refused by isInside.
        let resolvedEscapeDir = PathIdentity.resolved(escapeDirTmp)
        try expectEqual(resolvedEscapeDir, outsideTmp, "resolved follows symlink directory outside root", count: &count)
        try check(!PathIdentity.isInside(resolvedEscapeDir, resolvedRepoFromTmp), "isInside refuses escaped symlink dir", count: &count)

        let resolvedEscapeMissingChild = PathIdentity.resolved(escapeDirPrivate + "/not-yet-created.txt")
        try expectEqual(resolvedEscapeMissingChild, outsideTmp + "/not-yet-created.txt", "resolved follows symlink dir for missing child", count: &count)
        try check(!PathIdentity.isInside(resolvedEscapeMissingChild, resolvedRepoFromTmp), "isInside refuses missing child under escaped symlink", count: &count)

        let resolvedEscapeFile = PathIdentity.resolved(escapeFileTmp)
        try expectEqual(resolvedEscapeFile, outsideSecretTmp, "resolved follows symlink file outside root", count: &count)
        try check(!PathIdentity.isInside(resolvedEscapeFile, resolvedRepoFromTmp), "isInside refuses escaped symlink file", count: &count)

        // 5. TouchedPaths.relative and TouchedPaths.normalize across /private/tmp and /tmp.
        try expectEqual(
            TouchedPaths.relative(deletedPrivate, root: repoTmp),
            "deleted.txt",
            "TouchedPaths.relative deleted /private/tmp against /tmp root",
            count: &count
        )
        try expectEqual(
            TouchedPaths.relative(deletedTmp, root: repoPrivate),
            "deleted.txt",
            "TouchedPaths.relative deleted /tmp against /private/tmp root",
            count: &count
        )
        try expectEqual(
            TouchedPaths.relative(missingNestedPrivate, root: repoTmp),
            "missing/sub/new.swift",
            "TouchedPaths.relative nested missing /private/tmp against /tmp root",
            count: &count
        )
        try expectEqual(
            TouchedPaths.relative(repo2Tmp, root: repoTmp),
            nil,
            "TouchedPaths.relative rejects shared-prefix sibling",
            count: &count
        )
        try expectEqual(
            TouchedPaths.relative(repo2Tmp + "/file.swift", root: repoTmp),
            nil,
            "TouchedPaths.relative rejects child of shared-prefix sibling",
            count: &count
        )
        try expectEqual(
            TouchedPaths.relative(repo2Private + "/file.swift", root: repoTmp),
            nil,
            "TouchedPaths.relative rejects /private child of shared-prefix sibling",
            count: &count
        )
        try expectEqual(
            TouchedPaths.relative(repoPrivate, root: repoTmp),
            nil,
            "TouchedPaths.relative returns nil for root itself",
            count: &count
        )
        try expectEqual(
            TouchedPaths.relative("https://example.com/file.swift", root: repoTmp),
            nil,
            "TouchedPaths.relative returns nil for URL",
            count: &count
        )
        try expectEqual(
            TouchedPaths.normalize(deletedPrivate, root: repoTmp),
            "deleted.txt",
            "TouchedPaths.normalize deleted /private/tmp against /tmp root",
            count: &count
        )
        try expectEqual(
            TouchedPaths.normalize(deletedTmp, root: repoPrivate),
            "deleted.txt",
            "TouchedPaths.normalize deleted /tmp against /private/tmp root",
            count: &count
        )

        // 6. PathIdentity.resolved agrees with HydraFileClaims.canonicalPath on every spelling.
        let equivalenceInputs = [
            repoTmp,
            repoPrivate,
            existingTmp,
            existingPrivate,
            deletedTmp,
            deletedPrivate,
            missingNestedTmp,
            missingNestedPrivate,
            escapeDirTmp,
            escapeDirPrivate + "/not-yet-created.txt",
            escapeFileTmp,
            "/tmp",
            "/private/tmp",
            "/etc",
            "/private/etc",
            "/private",
            "/",
            repoTmp + "/../repo/deleted.txt",
            repoPrivate + "/./existing.txt",
        ]
        for input in equivalenceInputs {
            try expectEqual(
                PathIdentity.resolved(input),
                HydraFileClaims.canonicalPath(input),
                "PathIdentity.resolved == HydraFileClaims.canonicalPath for \(input)",
                count: &count
            )
        }

        // 7. Dangling symlinks, symlink loops, and unchanged existing-path resolution.
        // (a) Dangling symlinks inside a root pointing outside resolve outside (isInside == false).
        let danglingOutsideRelPrivate = repoPrivate + "/dangling-outside-rel"
        let danglingOutsideRelTmp = repoTmp + "/dangling-outside-rel"
        try manager.createSymbolicLink(
            atPath: danglingOutsideRelPrivate,
            withDestinationPath: "../outside/missing-dir"
        )
        let resolvedDanglingOutsideRel = PathIdentity.resolved(danglingOutsideRelTmp)
        try expectEqual(
            resolvedDanglingOutsideRel,
            outsideTmp + "/missing-dir",
            "dangling relative symlink outside root resolves outside",
            count: &count
        )
        try check(
            !PathIdentity.isInside(resolvedDanglingOutsideRel, resolvedRepoFromTmp),
            "isInside refuses dangling relative symlink pointing outside root",
            count: &count
        )
        let resolvedDanglingOutsideRelChild = PathIdentity.resolved(danglingOutsideRelPrivate + "/sub/file.swift")
        try expectEqual(
            resolvedDanglingOutsideRelChild,
            outsideTmp + "/missing-dir/sub/file.swift",
            "dangling relative symlink with trailing components resolves outside",
            count: &count
        )
        try check(
            !PathIdentity.isInside(resolvedDanglingOutsideRelChild, resolvedRepoFromTmp),
            "isInside refuses trailing child under dangling outside symlink",
            count: &count
        )

        let danglingOutsideAbsPrivate = repoPrivate + "/dangling-outside-abs"
        let danglingOutsideAbsTmp = repoTmp + "/dangling-outside-abs"
        try manager.createSymbolicLink(
            atPath: danglingOutsideAbsPrivate,
            withDestinationPath: outsidePrivate + "/missing-abs.txt"
        )
        let resolvedDanglingOutsideAbs = PathIdentity.resolved(danglingOutsideAbsTmp)
        try expectEqual(
            resolvedDanglingOutsideAbs,
            outsideTmp + "/missing-abs.txt",
            "dangling absolute symlink outside root resolves outside",
            count: &count
        )
        try check(
            !PathIdentity.isInside(resolvedDanglingOutsideAbs, resolvedRepoFromTmp),
            "isInside refuses dangling absolute symlink pointing outside root",
            count: &count
        )

        // (b) Dangling symlink pointing to a missing path inside the root stays inside.
        let danglingInsidePrivate = repoPrivate + "/dangling-inside"
        let danglingInsideTmp = repoTmp + "/dangling-inside"
        try manager.createSymbolicLink(
            atPath: danglingInsidePrivate,
            withDestinationPath: "missing-sub/target.swift"
        )
        let resolvedDanglingInside = PathIdentity.resolved(danglingInsideTmp)
        try expectEqual(
            resolvedDanglingInside,
            repoTmp + "/missing-sub/target.swift",
            "dangling symlink to missing path inside root resolves inside",
            count: &count
        )
        try expectEqual(
            PathIdentity.resolved(danglingInsidePrivate),
            repoTmp + "/missing-sub/target.swift",
            "dangling inside symlink via /private/tmp matches /tmp",
            count: &count
        )
        try check(
            PathIdentity.isInside(resolvedDanglingInside, resolvedRepoFromTmp),
            "isInside keeps dangling symlink pointing inside root",
            count: &count
        )

        let danglingInsideDirPrivate = repoPrivate + "/dangling-inside-dir"
        let danglingInsideDirTmp = repoTmp + "/dangling-inside-dir"
        try manager.createSymbolicLink(
            atPath: danglingInsideDirPrivate,
            withDestinationPath: "missing-dir"
        )
        let resolvedDanglingInsideDirChild = PathIdentity.resolved(danglingInsideDirTmp + "/nested.swift")
        try expectEqual(
            resolvedDanglingInsideDirChild,
            repoTmp + "/missing-dir/nested.swift",
            "dangling inside dir symlink keeps trailing child inside root",
            count: &count
        )
        try check(
            PathIdentity.isInside(resolvedDanglingInsideDirChild, resolvedRepoFromTmp),
            "isInside keeps trailing child under dangling inside dir symlink",
            count: &count
        )

        // (c) A two-link symlink loop terminates and returns a path.
        let loopAPrivate = repoPrivate + "/loop-a"
        let loopATmp = repoTmp + "/loop-a"
        let loopBPrivate = repoPrivate + "/loop-b"
        try manager.createSymbolicLink(atPath: loopAPrivate, withDestinationPath: "loop-b")
        try manager.createSymbolicLink(atPath: loopBPrivate, withDestinationPath: "loop-a")
        let resolvedLoopA = PathIdentity.resolved(loopATmp)
        try check(
            !resolvedLoopA.isEmpty && resolvedLoopA.hasPrefix("/"),
            "two-link symlink loop must terminate and return an absolute path",
            count: &count
        )
        try expectEqual(
            resolvedLoopA,
            loopATmp,
            "two-link symlink loop falls back to lexical path after hop cap",
            count: &count
        )
        let resolvedLoopAChild = PathIdentity.resolved(loopATmp + "/child.swift")
        try expectEqual(
            resolvedLoopAChild,
            loopATmp + "/child.swift",
            "two-link symlink loop with trailing child terminates and preserves child",
            count: &count
        )

        // (d) Existing files, folders, and live symlinks keep their exact results.
        let liveInsideLinkPrivate = repoPrivate + "/live-inside-link"
        let liveInsideLinkTmp = repoTmp + "/live-inside-link"
        try manager.createSymbolicLink(atPath: liveInsideLinkPrivate, withDestinationPath: "existing.txt")
        try expectEqual(
            PathIdentity.resolved(liveInsideLinkTmp),
            existingTmp,
            "existing live symlink inside root still resolves to target",
            count: &count
        )
        try expectEqual(
            PathIdentity.resolved(existingTmp),
            existingTmp,
            "existing file result unchanged after dangling-link handling",
            count: &count
        )
        try expectEqual(
            PathIdentity.resolved(repoPrivate),
            repoTmp,
            "existing directory result unchanged after dangling-link handling",
            count: &count
        )
        try expectEqual(
            HydraFileClaims.canonicalPath(danglingOutsideRelTmp),
            resolvedDanglingOutsideRel,
            "HydraFileClaims.canonicalPath matches PathIdentity.resolved for dangling outside symlink",
            count: &count
        )
        try expectEqual(
            HydraFileClaims.resolvePath("dangling-outside-rel/sub/file.swift", checkout: repoTmp),
            nil,
            "HydraFileClaims.resolvePath rejects dangling symlink escaping checkout",
            count: &count
        )
    }
}
'''


def run_swift_checks(failures: list[str]) -> None:
    try:
        swiftc = subprocess.check_output(["xcrun", "--find", "swiftc"], text=True, timeout=30).strip()
        sdk = subprocess.check_output(["xcrun", "--sdk", "macosx", "--show-sdk-path"], text=True, timeout=30).strip()
    except (OSError, subprocess.SubprocessError) as error:
        failures.append(f"could not locate swiftc / macOS SDK via xcrun: {error}")
        return

    arch = platform.machine().strip()
    with tempfile.TemporaryDirectory(prefix="tivano-path-identity-checks-") as temp, \
         tempfile.TemporaryDirectory(dir="/private/tmp", prefix="tivano-path-identity-fixture-") as fixture:
        if not fixture.startswith("/private/tmp/"):
            failures.append(f"expected fixture temp directory under /private/tmp/, got: {fixture}")
            return

        directory = Path(temp)
        home_dir = directory / "home"
        tmp_dir = directory / "tmp"
        home_dir.mkdir(mode=0o700)
        tmp_dir.mkdir(mode=0o700)

        shims_path = directory / "Shims.swift"
        main_path = directory / "ChecksMain.swift"
        binary = directory / "path-identity-checks"
        module_cache = directory / "ModuleCache"

        shims_path.write_text(SHIMS_SWIFT, encoding="utf-8")
        main_path.write_text(CHECKS_MAIN_SWIFT, encoding="utf-8")

        compile_cmd = [
            swiftc,
            "-O",
            "-parse-as-library",
            "-swift-version", "6",
            "-sdk", sdk,
            "-target", f"{arch}-apple-macosx15.0",
            "-module-cache-path", str(module_cache),
            "-j", "4",
            str(PATH_IDENTITY_SOURCE),
            str(TOUCHED_PATHS_SOURCE),
            str(HYDRA_FILE_CLAIMS_SOURCE),
            str(shims_path),
            str(main_path),
            "-o", str(binary),
        ]
        try:
            compiled = subprocess.run(
                compile_cmd,
                cwd=ROOT,
                capture_output=True,
                text=True,
                timeout=150,
            )
        except (OSError, subprocess.TimeoutExpired) as exc:
            failures.append(f"failed to invoke swiftc: {exc}")
            return
        if compiled.returncode != 0:
            detail = (compiled.stderr or compiled.stdout).strip()
            failures.append(f"swiftc failed (exit {compiled.returncode}):\n{detail}")
            return

        env = os.environ.copy()
        env["HOME"] = str(home_dir)
        env["TMPDIR"] = str(tmp_dir)
        env["TIVANO_PATH_IDENTITY_FIXTURE"] = fixture

        try:
            run = subprocess.run(
                [str(binary)],
                cwd=directory,
                env=env,
                capture_output=True,
                text=True,
                timeout=60,
            )
        except (OSError, subprocess.TimeoutExpired) as exc:
            failures.append(f"failed to execute compiled path-identity-checks: {exc}")
            return
        if run.stdout:
            print(run.stdout, end="")
        if run.stderr:
            print(run.stderr, end="", file=sys.stderr)
        if run.returncode != 0:
            failures.append(f"compiled path-identity-checks exited with status {run.returncode}")


def main() -> int:
    failures: list[str] = []
    missing = [path for path in REQUIRED_FILES if not path.is_file()]
    if missing:
        for path in missing:
            print(f"FAIL: missing required source file: {path.relative_to(ROOT)}", file=sys.stderr)
        return 1

    run_swift_checks(failures)

    if failures:
        for failure in failures:
            print(f"FAIL: {failure}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
