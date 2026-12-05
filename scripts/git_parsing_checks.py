#!/usr/bin/env python3
"""Offline checks for Git diff CRLF/LF parsing and NUL-delimited ls-files listing.

Compiles Tivano/Services/Git/DiffParser.swift and Git.swift directly with `swiftc -O`
inside a temporary directory, the latter over minimal shims for what it needs outside its
dependency closure, and drives the real Git.listFiles() against a temporary repository made
with the user's Git configuration disabled. Never touches the user's repositories, network,
Keychain, or user data.
"""
from __future__ import annotations

import os
from pathlib import Path
import platform
import re
import shutil
import subprocess
import sys
import tempfile

if sys.flags.optimize:
    raise SystemExit("run without -O or PYTHONOPTIMIZE; assertions must remain enabled")

ROOT = Path(__file__).resolve().parents[1]
DIFF_PARSER_SOURCE = ROOT / "Tivano/Services/Git/DiffParser.swift"
GIT_SOURCE = ROOT / "Tivano/Services/Git/Git.swift"
REQUIRED_FILES = (DIFF_PARSER_SOURCE, GIT_SOURCE)

CHECKS_MAIN_SWIFT = r'''import Foundation
import Darwin

struct CheckFailure: Error, CustomStringConvertible {
    let description: String
    init(_ message: String) { description = message }
}

func require(_ condition: @autoclosure () -> Bool, _ message: @autoclosure () -> String) throws {
    if !condition() { throw CheckFailure(message()) }
}

struct ExpectedLine {
    let kind: DiffLine.Kind
    let text: String
    let oldNumber: Int?
    let newNumber: Int?
}

func assertNoCarriageReturnOrNewline(_ files: [DiffFile], label: String) throws {
    for file in files {
        try require(!file.path.unicodeScalars.contains("\r"), "\(label): file.path contains CR")
        try require(!file.path.unicodeScalars.contains("\n"), "\(label): file.path contains LF")
        if let oldPath = file.oldPath {
            try require(!oldPath.unicodeScalars.contains("\r"), "\(label): file.oldPath contains CR")
            try require(!oldPath.unicodeScalars.contains("\n"), "\(label): file.oldPath contains LF")
        }
        for hunk in file.hunks {
            try require(!hunk.header.unicodeScalars.contains("\r"), "\(label): hunk.header contains CR")
            try require(!hunk.header.unicodeScalars.contains("\n"), "\(label): hunk.header contains LF")
            for line in hunk.lines {
                try require(!line.text.unicodeScalars.contains("\r"), "\(label): line.text contains CR: \(line.text.debugDescription)")
                try require(!line.text.unicodeScalars.contains("\n"), "\(label): line.text contains LF: \(line.text.debugDescription)")
            }
        }
    }
}

func assertFileMatches(
    _ file: DiffFile,
    expectedPath: String,
    expectedChange: DiffFile.Change,
    expectedAdditions: Int,
    expectedDeletions: Int,
    expectedHunks: [(header: String, lines: [ExpectedLine])],
    label: String
) throws {
    try require(file.path == expectedPath, "\(label): expected path \(expectedPath), got \(file.path)")
    try require(file.change == expectedChange, "\(label): expected change \(expectedChange), got \(file.change)")
    try require(!file.isBinary, "\(label): expected non-binary file")
    try require(file.additions == expectedAdditions, "\(label): expected additions \(expectedAdditions), got \(file.additions)")
    try require(file.deletions == expectedDeletions, "\(label): expected deletions \(expectedDeletions), got \(file.deletions)")
    try require(file.reportedAdditions == expectedAdditions, "\(label): expected reportedAdditions \(expectedAdditions), got \(String(describing: file.reportedAdditions))")
    try require(file.reportedDeletions == expectedDeletions, "\(label): expected reportedDeletions \(expectedDeletions), got \(String(describing: file.reportedDeletions))")
    try require(file.hunks.count == expectedHunks.count, "\(label): expected \(expectedHunks.count) hunks, got \(file.hunks.count)")

    for (hunkIndex, expectedHunk) in expectedHunks.enumerated() {
        let actualHunk = file.hunks[hunkIndex]
        try require(actualHunk.header == expectedHunk.header, "\(label) hunk \(hunkIndex): expected header \(expectedHunk.header.debugDescription), got \(actualHunk.header.debugDescription)")
        try require(actualHunk.lines.count == expectedHunk.lines.count, "\(label) hunk \(hunkIndex): expected \(expectedHunk.lines.count) lines, got \(actualHunk.lines.count)")
        for (lineIndex, expectedLine) in expectedHunk.lines.enumerated() {
            let actualLine = actualHunk.lines[lineIndex]
            try require(actualLine.kind == expectedLine.kind, "\(label) hunk \(hunkIndex) line \(lineIndex): expected kind \(expectedLine.kind), got \(actualLine.kind)")
            try require(actualLine.text == expectedLine.text, "\(label) hunk \(hunkIndex) line \(lineIndex): expected text \(expectedLine.text.debugDescription), got \(actualLine.text.debugDescription)")
            try require(actualLine.oldNumber == expectedLine.oldNumber, "\(label) hunk \(hunkIndex) line \(lineIndex): expected oldNumber \(String(describing: expectedLine.oldNumber)), got \(String(describing: actualLine.oldNumber))")
            try require(actualLine.newNumber == expectedLine.newNumber, "\(label) hunk \(hunkIndex) line \(lineIndex): expected newNumber \(String(describing: expectedLine.newNumber)), got \(String(describing: actualLine.newNumber))")
        }
    }
}

func testLFAndCRLFPatchParsing() throws {
    let lines = [
        "diff --git a/Sources/Example.swift b/Sources/Example.swift",
        "index 1111111..2222222 100644",
        "--- a/Sources/Example.swift",
        "+++ b/Sources/Example.swift",
        "@@ -1,4 +1,5 @@",
        " import Foundation",
        "-let greeting = \"hello\"",
        "+let greeting = \"hello, world\"",
        "+let suffix = \"你好\"",
        " ",
        " func run() {",
        "@@ -20,3 +21,2 @@",
        "     let alpha = 1",
        "-    let obsolete = 2",
        "     return alpha",
        "\\ No newline at end of file",
        "",
    ]

    let expectedHunks: [(header: String, lines: [ExpectedLine])] = [
        (
            header: "@@ -1,4 +1,5 @@",
            lines: [
                ExpectedLine(kind: .context, text: "import Foundation", oldNumber: 1, newNumber: 1),
                ExpectedLine(kind: .deletion, text: "let greeting = \"hello\"", oldNumber: 2, newNumber: nil),
                ExpectedLine(kind: .addition, text: "let greeting = \"hello, world\"", oldNumber: nil, newNumber: 2),
                ExpectedLine(kind: .addition, text: "let suffix = \"你好\"", oldNumber: nil, newNumber: 3),
                ExpectedLine(kind: .context, text: "", oldNumber: 3, newNumber: 4),
                ExpectedLine(kind: .context, text: "func run() {", oldNumber: 4, newNumber: 5),
            ]
        ),
        (
            header: "@@ -20,3 +21,2 @@",
            lines: [
                ExpectedLine(kind: .context, text: "    let alpha = 1", oldNumber: 20, newNumber: 21),
                ExpectedLine(kind: .deletion, text: "    let obsolete = 2", oldNumber: 21, newNumber: nil),
                ExpectedLine(kind: .context, text: "    return alpha", oldNumber: 22, newNumber: 22),
                ExpectedLine(kind: .note, text: "No newline at end of file", oldNumber: nil, newNumber: nil),
            ]
        ),
    ]

    let lfPatch = lines.joined(separator: "\n")
    let lfFiles = DiffParser.parse(lfPatch)
    try require(lfFiles.count == 1, "LF patch: expected 1 file, got \(lfFiles.count)")
    try assertNoCarriageReturnOrNewline(lfFiles, label: "LF patch")
    try assertFileMatches(
        lfFiles[0],
        expectedPath: "Sources/Example.swift",
        expectedChange: .modified,
        expectedAdditions: 2,
        expectedDeletions: 2,
        expectedHunks: expectedHunks,
        label: "LF patch"
    )
    print("PASS DiffParser parses LF modified file with two hunks to expected counts and lines")

    let crlfPatch = lines.joined(separator: "\r\n")
    let crlfFiles = DiffParser.parse(crlfPatch)
    try require(crlfFiles.count == 1, "CRLF patch: expected 1 file, got \(crlfFiles.count)")
    try assertNoCarriageReturnOrNewline(crlfFiles, label: "CRLF patch")
    try assertFileMatches(
        crlfFiles[0],
        expectedPath: "Sources/Example.swift",
        expectedChange: .modified,
        expectedAdditions: 2,
        expectedDeletions: 2,
        expectedHunks: expectedHunks,
        label: "CRLF patch"
    )
    try require(crlfFiles == lfFiles, "CRLF patch did not produce identical DiffFile output to its LF twin")

    // Git diffs of CRLF files typically emit LF on diff headers and CRLF on file content lines.
    var mixedPatch = ""
    for line in lines.dropLast() {
        let isHeaderOrNote = line.hasPrefix("diff --git ")
            || line.hasPrefix("index ")
            || line.hasPrefix("--- ")
            || line.hasPrefix("+++ ")
            || line.hasPrefix("@@")
            || line.hasPrefix("\\")
        mixedPatch += line
        mixedPatch += isHeaderOrNote ? "\n" : "\r\n"
    }
    let mixedFiles = DiffParser.parse(mixedPatch)
    try require(mixedFiles.count == 1, "mixed-CRLF patch: expected 1 file, got \(mixedFiles.count)")
    try assertNoCarriageReturnOrNewline(mixedFiles, label: "mixed-CRLF patch")
    try require(mixedFiles == lfFiles, "mixed-CRLF patch did not produce identical DiffFile output to its LF twin")
    print("PASS DiffParser parses all-CRLF and mixed-CRLF twins identically without trailing CR")
}

func testCRLFEdgeCases() throws {
    let addedLines = [
        "diff --git a/added.txt b/added.txt",
        "new file mode 100644",
        "--- /dev/null",
        "+++ b/added.txt",
        "@@ -0,0 +1,2 @@",
        "+first",
        "+",
        "",
    ]
    let addedLF = DiffParser.parse(addedLines.joined(separator: "\n"))
    let addedCRLF = DiffParser.parse(addedLines.joined(separator: "\r\n"))
    try require(addedCRLF.count == 1 && addedCRLF == addedLF, "CRLF added file with /dev/null header and empty added line differed from LF twin")
    try require(addedCRLF[0].change == .added, "CRLF added file expected .added change, got \(addedCRLF[0].change)")
    try require(addedCRLF[0].additions == 2 && addedCRLF[0].deletions == 0, "CRLF added file counts mismatch")
    try assertNoCarriageReturnOrNewline(addedCRLF, label: "CRLF added file")

    let blankLines = [
        "diff --git a/blank.txt b/blank.txt",
        "--- a/blank.txt",
        "+++ b/blank.txt",
        "@@ -1,4 +1,3 @@",
        " top",
        "",
        "-",
        " bottom",
        "",
    ]
    let blankLF = DiffParser.parse(blankLines.joined(separator: "\n"))
    let blankCRLF = DiffParser.parse(blankLines.joined(separator: "\r\n"))
    try require(blankCRLF.count == 1 && blankCRLF == blankLF, "CRLF blank context / empty deletion differed from LF twin")
    try require(blankCRLF[0].hunks.count == 1 && blankCRLF[0].hunks[0].lines.count == 4, "CRLF blank context expected 4 lines")
    try assertNoCarriageReturnOrNewline(blankCRLF, label: "CRLF blank context")

    // Strip only one trailing CR per line.
    let doubleCRPatch = "diff --git a/cr.txt b/cr.txt\r\n--- a/cr.txt\r\n+++ b/cr.txt\r\n@@ -1,1 +1,1 @@\r\n-old\r\n+keep\r\r\n"
    let doubleCRFiles = DiffParser.parse(doubleCRPatch)
    try require(doubleCRFiles.count == 1 && doubleCRFiles[0].hunks.count == 1, "double-CR patch failed to parse")
    let addedLine = doubleCRFiles[0].hunks[0].lines.last
    try require(addedLine?.kind == .addition && addedLine?.text == "keep\r", "double-CR patch should strip exactly one trailing CR, got \(String(describing: addedLine?.text.debugDescription))")

    let bareLF = DiffParser.parseHunks("@@ -1,2 +1,2 @@\n-old\n+new\n", path: "bare.txt")
    let bareCRLF = DiffParser.parseHunks("@@ -1,2 +1,2 @@\r\n-old\r\n+new\r\n", path: "bare.txt")
    try require(bareCRLF == bareLF, "parseHunks CRLF output differed from LF twin")
    try assertNoCarriageReturnOrNewline([bareCRLF], label: "parseHunks CRLF")
    print("PASS DiffParser CRLF edge cases (empty lines, /dev/null headers, double CR, parseHunks)")
}

// MARK: - Git.listFiles()

func makeTemporaryDirectory(_ label: String) throws -> URL {
    let manager = FileManager.default
    let url = manager.temporaryDirectory
        .appendingPathComponent("tivano-list-files-\(label)-\(UUID().uuidString)", isDirectory: true)
    try manager.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

/// Runs git with none of the user's configuration: no global or system file, no prompt.
func runGit(_ arguments: [String], in directory: URL) async throws -> String {
    var environment = ProcessInfo.processInfo.environment
    environment["GIT_CONFIG_GLOBAL"] = "/dev/null"
    environment["GIT_CONFIG_NOSYSTEM"] = "1"
    environment["GIT_ATTR_NOSYSTEM"] = "1"
    environment["GIT_TERMINAL_PROMPT"] = "0"
    environment["GIT_OPTIONAL_LOCKS"] = "0"
    let result = try await Shell.run(LoginEnvironment.git, arguments, in: directory, environment: environment, timeout: 60)
    try require(result.status == 0, "git \(arguments.joined(separator: " ")) failed with status \(result.status): \(result.failureMessage)")
    return result.output
}

func describe(_ names: [String]) -> String {
    names.map { $0.debugDescription }.joined(separator: ", ")
}

/// The listing feeds the pathspecs a turn's work is captured with, so every name must come back
/// as it is on disk: without -z, git C-quotes a quote, a backslash or a newline into something
/// that names no file, and a newline splits one name in two.
func testListFilesListsEveryNameVerbatim() async throws {
    let repository = try makeTemporaryDirectory("repo")
    defer { try? FileManager.default.removeItem(at: repository) }
    let manager = FileManager.default
    let identity = [
        "-c", "user.name=Tivano Check", "-c", "user.email=tivano-check@example.invalid",
        "-c", "commit.gpgsign=false",
    ]
    _ = try await runGit(["-c", "init.defaultBranch=main", "init", "--quiet"], in: repository)
    func write(_ name: String, _ content: String) throws {
        let created = manager.createFile(atPath: repository.path + "/" + name, contents: Data(content.utf8))
        try require(created, "could not create fixture file \(name.debugDescription)")
    }
    try write("committed.txt", "committed\n")
    _ = try await runGit(["add", "committed.txt"], in: repository)
    _ = try await runGit(identity + ["commit", "--quiet", "-m", "fixture"], in: repository)
    try write(".gitignore", "ignored.txt\n")
    let untracked = [
        "plain.txt",
        "quote\"name.txt",
        "back\\slash.txt",
        "with space.txt",
        "caf\u{00E9}.txt",
        "中文.txt",
        "two\nlines.txt",
    ]
    for name in untracked { try write(name, "untracked\n") }
    try write("ignored.txt", "ignored\n")

    let listed = await Git(repository.path).listFiles()
    let expected = Set(untracked).union(["committed.txt", ".gitignore"])
    try require(!listed.isEmpty, "Git.listFiles() returned nothing for a repository with a committed file and \(untracked.count) untracked ones")
    let actual = Set(listed)
    let missing = expected.subtracting(actual).sorted()
    let unexpected = actual.subtracting(expected).sorted()
    try require(
        missing.isEmpty && unexpected.isEmpty,
        "Git.listFiles() must return every tracked and untracked name exactly as it is on disk, a quote, a "
            + "backslash, a space, non-ASCII and a newline verbatim, and leave out ignored files; missing: "
            + (missing.isEmpty ? "none" : describe(missing))
            + "; unexpected: " + (unexpected.isEmpty ? "none" : describe(unexpected))
    )
    try require(
        listed.count == expected.count,
        "Git.listFiles() must list each file once; got \(listed.count) names for \(expected.count) files"
    )
    print("PASS Git.listFiles() lists a quote, a backslash, a space, non-ASCII and a newline in names verbatim, and skips an ignored file")
}

/// A project opened through its `/private` path (anything under /tmp, say) gets back a file that
/// is gone from disk. Foundation drops a leading `/private` only from paths that exist, so a
/// containment check on standardized file URLs took the missing file for one outside the repository.
func testRestoreUnderPrivatePath() async throws {
    let manager = FileManager.default
    let repository = URL(fileURLWithPath: "/private/tmp", isDirectory: true)
        .appendingPathComponent("tivano-git-restore-\(UUID().uuidString)", isDirectory: true)
    try manager.createDirectory(at: repository, withIntermediateDirectories: true)
    defer { try? manager.removeItem(at: repository) }
    let identity = [
        "-c", "user.name=Tivano Check", "-c", "user.email=tivano-check@example.invalid",
        "-c", "commit.gpgsign=false",
    ]
    _ = try await runGit(["-c", "init.defaultBranch=main", "init", "--quiet"], in: repository)
    for name in ["kept.txt", "gone.txt"] {
        let created = manager.createFile(atPath: repository.path + "/" + name, contents: Data((name + "\n").utf8))
        try require(created, "could not create fixture file \(name)")
    }
    _ = try await runGit(["add", "kept.txt", "gone.txt"], in: repository)
    _ = try await runGit(identity + ["commit", "--quiet", "-m", "fixture"], in: repository)
    try manager.removeItem(atPath: repository.path + "/gone.txt")

    try await Git(repository.path).restore(["gone.txt"], from: "HEAD")
    let restored = manager.contents(atPath: repository.path + "/gone.txt").map { String(decoding: $0, as: UTF8.self) }
    try require(
        restored == "gone.txt\n",
        "Git.restore() must put back a file deleted from a repository opened as \(repository.path); got "
            + (restored.map { $0.debugDescription } ?? "no file")
    )
    print("PASS Git.restore() puts back a deleted file in a repository opened through /private")
}

@main
enum GitParsingChecks {
    static func main() async {
        do {
            try testLFAndCRLFPatchParsing()
            try testCRLFEdgeCases()
            try await testListFilesListsEveryNameVerbatim()
            try await testRestoreUnderPrivatePath()
            print("OK: git parsing checks passed")
        } catch {
            fputs("FAIL: \(error)\n", stderr)
            exit(1)
        }
    }
}
'''

# What Git.swift needs from the rest of the app, as little as compiles: only the process
# transport and the environment are real, so listFiles() runs the same git it does in Tivano.
GIT_SHIMS_SWIFT = r'''import Foundation

enum AppText {
    static func localized(_ key: String) -> String { key }
}

extension String {
    var trimmed: String { trimmingCharacters(in: .whitespacesAndNewlines) }
    var nilIfEmpty: String? { isEmpty ? nil : self }
}

struct ShellResult: Sendable {
    var status: Int32
    var stdout: Data
    var stderr: Data
    var timedOut: Bool = false

    var succeeded: Bool { status == 0 }
    var output: String { String(decoding: stdout, as: UTF8.self) }
    var errorOutput: String { String(decoding: stderr, as: UTF8.self) }
    var trimmedOutput: String { output.trimmed }
    var failureMessage: String {
        let error = errorOutput.trimmed
        let message = error.isEmpty ? trimmedOutput : error
        return message.isEmpty ? "The command failed with exit code \(status)." : message
    }
}

struct ShellError: LocalizedError, Sendable {
    var message: String
    var errorDescription: String? { message }
    init(_ message: String) { self.message = message }
}

enum LoginEnvironment {
    /// The git this check runs, named by the script that compiled the binary.
    static var git: URL {
        if let path = ProcessInfo.processInfo.environment["TIVANO_CHECK_GIT"], !path.isEmpty {
            return URL(fileURLWithPath: path)
        }
        return URL(fileURLWithPath: "/usr/bin/git")
    }
    static var current: [String: String] { ProcessInfo.processInfo.environment }
    static func which(_ name: String, in environment: [String: String]? = nil) -> URL? { nil }
}

enum Shell {
    /// Runs the command to completion with its streams in temporary files, so no pipe can fill
    /// while nothing reads it, and reports what it wrote.
    static func run(
        _ executable: URL,
        _ arguments: [String],
        in directory: URL? = nil,
        environment: [String: String]? = nil,
        input: Data? = nil,
        timeout: TimeInterval = 120
    ) async throws -> ShellResult {
        let manager = FileManager.default
        let scratch = manager.temporaryDirectory
            .appendingPathComponent("tivano-git-check-" + UUID().uuidString, isDirectory: true)
        try manager.createDirectory(at: scratch, withIntermediateDirectories: true)
        defer { try? manager.removeItem(at: scratch) }
        let stdinURL = scratch.appendingPathComponent("stdin")
        let stdoutURL = scratch.appendingPathComponent("stdout")
        let stderrURL = scratch.appendingPathComponent("stderr")
        try (input ?? Data()).write(to: stdinURL)
        manager.createFile(atPath: stdoutURL.path, contents: nil)
        manager.createFile(atPath: stderrURL.path, contents: nil)
        let stdin = try FileHandle(forReadingFrom: stdinURL)
        let stdout = try FileHandle(forWritingTo: stdoutURL)
        let stderr = try FileHandle(forWritingTo: stderrURL)
        defer { try? stdin.close(); try? stdout.close(); try? stderr.close() }
        let process = Process()
        process.executableURL = executable
        process.arguments = arguments
        if let directory { process.currentDirectoryURL = directory }
        process.environment = environment ?? LoginEnvironment.current
        process.standardInput = stdin
        process.standardOutput = stdout
        process.standardError = stderr
        try process.run()
        process.waitUntilExit()
        return ShellResult(status: process.terminationStatus, stdout: try Data(contentsOf: stdoutURL), stderr: try Data(contentsOf: stderrURL))
    }

    static func run(
        tool name: String,
        _ arguments: [String],
        in directory: URL? = nil,
        environment: [String: String]? = nil,
        input: Data? = nil,
        timeout: TimeInterval = 120
    ) async throws -> ShellResult {
        guard let executable = LoginEnvironment.which(name) else {
            throw ShellError("\(name) was not found on your PATH.")
        }
        return try await run(executable, arguments, in: directory, environment: environment, input: input, timeout: timeout)
    }
}

struct SharedLibraryLease: Sendable {
    init(at url: URL, wait: Bool = false) throws {}
}

enum SharedResourceLock {
    static func url(resource: String) -> URL { URL(fileURLWithPath: resource) }
}

struct CursorOriginRemote: Equatable, Sendable {
    let owner: String
    let repo: String
    var fullName: String { "\(owner)/\(repo)" }
    var webURL: URL {
        URL(string: "https://cursor.com/codebase")!.appendingPathComponent(owner).appendingPathComponent(repo)
    }
    init?(remote: String) { nil }
}

struct MergeRequestLink: Equatable, Sendable {
    enum Forge: Equatable, Sendable { case gitlab, github, cursorOrigin, gitea }
    var url: URL
    var forge: Forge
    var number: Int
    var originRepository: String? { nil }
    init?(url: URL) { nil }
}

enum CodeHostID {
    static func remoteHost(from remote: String) -> String? { nil }
    static func resolveForge(remote: String, configuredHosts: [String: MergeRequestLink.Forge]) -> MergeRequestLink.Forge { .gitea }
}

enum CodeHostCLI {
    static func configuredHostsSnapshot() -> [String: MergeRequestLink.Forge] { [:] }
    static func resolveConfiguredHosts() async -> [String: MergeRequestLink.Forge] { [:] }
}

struct RevertPreview: Sendable {
    struct File: Identifiable, Sendable {
        let path: String
        let additions: Int
        let deletions: Int
        let isBinary: Bool
        var isKept = false
        var id: String { path }
    }
    var files: [File]
    init(files: [File]) { self.files = files }
    init(numstat text: String) throws { files = [] }
}

final class WorkingTreeWatch: Sendable {
    static func shared(for directory: String, gitDirectory: String) -> WorkingTreeWatch? { nil }
    func commit(of tree: String) -> String? { nil }
    func remember(commit: String, of tree: String) {}
    func currentTree(
        indexPath: String,
        capture: @escaping @Sendable (_ scratch: URL?, _ paths: [String]?) async throws -> String
    ) async throws -> String { try await capture(nil, nil) }
}
'''


def check_git_list_files_marker(failures: list[str]) -> None:
    """The compiled test drives the real listFiles(), so the function has to be there to compile."""
    git_text = GIT_SOURCE.read_text(encoding="utf-8")
    count = len(re.findall(r"\bfunc\s+listFiles\s*\(\s*\)", git_text))
    if count != 1:
        failures.append(
            "Tivano/Services/Git/Git.swift: expected exactly one 'func listFiles()' to run the listing test "
            f"against, found {count}"
        )


def run_swift_checks(failures: list[str]) -> None:
    try:
        swiftc = subprocess.check_output(["xcrun", "--find", "swiftc"], text=True, timeout=30).strip()
        sdk = subprocess.check_output(["xcrun", "--sdk", "macosx", "--show-sdk-path"], text=True, timeout=30).strip()
    except (OSError, subprocess.SubprocessError) as error:
        failures.append(f"could not locate swiftc / macOS SDK via xcrun: {error}")
        return

    arch = platform.machine().strip()
    with tempfile.TemporaryDirectory(prefix="tivano-git-parsing-checks-") as temp:
        directory = Path(temp)
        home_dir = directory / "home"
        tmp_dir = directory / "tmp"
        home_dir.mkdir(mode=0o700)
        tmp_dir.mkdir(mode=0o700)

        main_path = directory / "ChecksMain.swift"
        shims_path = directory / "GitShims.swift"
        binary = directory / "git-parsing-checks"
        module_cache = directory / "ModuleCache"

        main_path.write_text(CHECKS_MAIN_SWIFT, encoding="utf-8")
        shims_path.write_text(GIT_SHIMS_SWIFT, encoding="utf-8")

        compile_cmd = [
            swiftc,
            "-O",
            "-parse-as-library",
            "-swift-version", "6",
            "-sdk", sdk,
            "-target", f"{arch}-apple-macosx15.0",
            "-module-cache-path", str(module_cache),
            "-j", "4",
            str(DIFF_PARSER_SOURCE),
            str(GIT_SOURCE),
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

        # The fixture repository is made and listed with no global or system Git configuration,
        # so nothing in the user's setup (an excludes file, a signing key) shapes the answer.
        git = shutil.which("git") or "/usr/bin/git"
        env = os.environ.copy()
        env["HOME"] = str(home_dir)
        env["TMPDIR"] = str(tmp_dir)
        env["GIT_CONFIG_GLOBAL"] = "/dev/null"
        env["GIT_CONFIG_NOSYSTEM"] = "1"
        env["GIT_ATTR_NOSYSTEM"] = "1"
        env["GIT_TERMINAL_PROMPT"] = "0"
        env["TIVANO_CHECK_GIT"] = git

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
            failures.append(f"failed to execute compiled git-parsing-checks: {exc}")
            return
        if run.stdout:
            print(run.stdout, end="")
        if run.stderr:
            print(run.stderr, end="", file=sys.stderr)
        if run.returncode != 0:
            failures.append(f"compiled git-parsing-checks exited with status {run.returncode}")


def main() -> int:
    failures: list[str] = []
    missing = [path for path in REQUIRED_FILES if not path.is_file()]
    if missing:
        for path in missing:
            print(f"FAIL: missing required source file: {path.relative_to(ROOT)}", file=sys.stderr)
        return 1

    check_git_list_files_marker(failures)
    run_swift_checks(failures)

    if failures:
        for failure in failures:
            print(f"FAIL: {failure}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
