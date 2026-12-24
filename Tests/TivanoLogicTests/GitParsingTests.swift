import Darwin
import Foundation
import Testing

@Suite("GitParsing")
struct GitParsingTests {
    private struct ExpectedLine: Sendable {
        let kind: DiffLine.Kind
        let text: String
        let oldNumber: Int?
        let newNumber: Int?
    }

    private static func assertNoCarriageReturnOrNewline(_ files: [DiffFile], label: String) {
        for file in files {
            #expect(!file.path.unicodeScalars.contains("\r"), "\(label): file.path contains CR")
            #expect(!file.path.unicodeScalars.contains("\n"), "\(label): file.path contains LF")
            if let oldPath = file.oldPath {
                #expect(!oldPath.unicodeScalars.contains("\r"), "\(label): file.oldPath contains CR")
                #expect(!oldPath.unicodeScalars.contains("\n"), "\(label): file.oldPath contains LF")
            }
            for hunk in file.hunks {
                #expect(!hunk.header.unicodeScalars.contains("\r"), "\(label): hunk.header contains CR")
                #expect(!hunk.header.unicodeScalars.contains("\n"), "\(label): hunk.header contains LF")
                for line in hunk.lines {
                    #expect(!line.text.unicodeScalars.contains("\r"), "\(label): line.text contains CR: \(line.text.debugDescription)")
                    #expect(!line.text.unicodeScalars.contains("\n"), "\(label): line.text contains LF: \(line.text.debugDescription)")
                }
            }
        }
    }

    private static func assertFileMatches(
        _ file: DiffFile,
        expectedPath: String,
        expectedChange: DiffFile.Change,
        expectedAdditions: Int,
        expectedDeletions: Int,
        expectedHunks: [(header: String, lines: [ExpectedLine])],
        label: String
    ) throws {
        #expect(file.path == expectedPath, "\(label): expected path \(expectedPath), got \(file.path)")
        #expect(file.change == expectedChange, "\(label): expected change \(expectedChange), got \(file.change)")
        #expect(!file.isBinary, "\(label): expected non-binary file")
        #expect(file.additions == expectedAdditions, "\(label): expected additions \(expectedAdditions), got \(file.additions)")
        #expect(file.deletions == expectedDeletions, "\(label): expected deletions \(expectedDeletions), got \(file.deletions)")
        #expect(
            file.reportedAdditions == expectedAdditions,
            "\(label): expected reportedAdditions \(expectedAdditions), got \(String(describing: file.reportedAdditions))"
        )
        #expect(
            file.reportedDeletions == expectedDeletions,
            "\(label): expected reportedDeletions \(expectedDeletions), got \(String(describing: file.reportedDeletions))"
        )
        try #require(file.hunks.count == expectedHunks.count, "\(label): expected \(expectedHunks.count) hunks, got \(file.hunks.count)")

        for (hunkIndex, expectedHunk) in expectedHunks.enumerated() {
            let actualHunk = file.hunks[hunkIndex]
            #expect(
                actualHunk.header == expectedHunk.header,
                "\(label) hunk \(hunkIndex): expected header \(expectedHunk.header.debugDescription), got \(actualHunk.header.debugDescription)"
            )
            try #require(
                actualHunk.lines.count == expectedHunk.lines.count,
                "\(label) hunk \(hunkIndex): expected \(expectedHunk.lines.count) lines, got \(actualHunk.lines.count)"
            )
            for (lineIndex, expectedLine) in expectedHunk.lines.enumerated() {
                let actualLine = actualHunk.lines[lineIndex]
                #expect(
                    actualLine.kind == expectedLine.kind,
                    "\(label) hunk \(hunkIndex) line \(lineIndex): expected kind \(expectedLine.kind), got \(actualLine.kind)"
                )
                #expect(
                    actualLine.text == expectedLine.text,
                    "\(label) hunk \(hunkIndex) line \(lineIndex): expected text \(expectedLine.text.debugDescription), got \(actualLine.text.debugDescription)"
                )
                #expect(
                    actualLine.oldNumber == expectedLine.oldNumber,
                    "\(label) hunk \(hunkIndex) line \(lineIndex): expected oldNumber \(String(describing: expectedLine.oldNumber)), got \(String(describing: actualLine.oldNumber))"
                )
                #expect(
                    actualLine.newNumber == expectedLine.newNumber,
                    "\(label) hunk \(hunkIndex) line \(lineIndex): expected newNumber \(String(describing: expectedLine.newNumber)), got \(String(describing: actualLine.newNumber))"
                )
            }
        }
    }

    private static let gitRepoRoutingKeys = [
        "GIT_DIR",
        "GIT_WORK_TREE",
        "GIT_COMMON_DIR",
        "GIT_INDEX_FILE",
        "GIT_OBJECT_DIRECTORY",
        "GIT_ALTERNATE_OBJECT_DIRECTORIES",
        "GIT_PREFIX",
    ]

    /// Clears repository-routing variables from the test process once before `LoginEnvironment`
    /// captures `ProcessInfo.processInfo.environment`, so both fixture commands and `Git(...)`
    /// target only the temporary fixture repository even if invoked from a Git hook or rebase.
    private static let sanitizedProcessGitEnvironment: Void = {
        for key in gitRepoRoutingKeys {
            unsetenv(key)
        }
    }()

    /// Runs git with none of the user's configuration: no global or system file, no prompt,
    /// and no inherited repository-routing environment variables.
    private static func runGit(_ arguments: [String], in directory: URL) async throws -> String {
        _ = Self.sanitizedProcessGitEnvironment
        var environment = ProcessInfo.processInfo.environment
        for key in gitRepoRoutingKeys {
            environment.removeValue(forKey: key)
        }
        environment["GIT_CONFIG_GLOBAL"] = "/dev/null"
        environment["GIT_CONFIG_NOSYSTEM"] = "1"
        environment["GIT_ATTR_NOSYSTEM"] = "1"
        environment["GIT_TERMINAL_PROMPT"] = "0"
        environment["GIT_OPTIONAL_LOCKS"] = "0"
        let result = try await Shell.run(
            LoginEnvironment.git,
            arguments,
            in: directory,
            environment: environment,
            timeout: 60
        )
        try #require(
            result.status == 0,
            "git \(arguments.joined(separator: " ")) failed with status \(result.status): \(result.failureMessage)"
        )
        return result.output
    }

    private static func describe(_ names: [String]) -> String {
        names.map(\.debugDescription).joined(separator: ", ")
    }

    @Test("DiffParser parses LF, CRLF, and mixed-CRLF two-hunk patches identically without trailing CR")
    func lfAndCRLFPatchParsing() throws {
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
        try #require(lfFiles.count == 1, "LF patch: expected 1 file, got \(lfFiles.count)")
        Self.assertNoCarriageReturnOrNewline(lfFiles, label: "LF patch")
        try Self.assertFileMatches(
            lfFiles[0],
            expectedPath: "Sources/Example.swift",
            expectedChange: .modified,
            expectedAdditions: 2,
            expectedDeletions: 2,
            expectedHunks: expectedHunks,
            label: "LF patch"
        )

        let crlfPatch = lines.joined(separator: "\r\n")
        let crlfFiles = DiffParser.parse(crlfPatch)
        try #require(crlfFiles.count == 1, "CRLF patch: expected 1 file, got \(crlfFiles.count)")
        Self.assertNoCarriageReturnOrNewline(crlfFiles, label: "CRLF patch")
        try Self.assertFileMatches(
            crlfFiles[0],
            expectedPath: "Sources/Example.swift",
            expectedChange: .modified,
            expectedAdditions: 2,
            expectedDeletions: 2,
            expectedHunks: expectedHunks,
            label: "CRLF patch"
        )
        #expect(crlfFiles == lfFiles, "CRLF patch did not produce identical DiffFile output to its LF twin")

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
        try #require(mixedFiles.count == 1, "mixed-CRLF patch: expected 1 file, got \(mixedFiles.count)")
        Self.assertNoCarriageReturnOrNewline(mixedFiles, label: "mixed-CRLF patch")
        #expect(mixedFiles == lfFiles, "mixed-CRLF patch did not produce identical DiffFile output to its LF twin")
    }

    @Test("DiffParser handles CRLF edge cases (added /dev/null file, blank context, double CR, parseHunks)")
    func crlfEdgeCases() throws {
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
        try #require(addedCRLF.count == 1, "CRLF added file expected 1 file, got \(addedCRLF.count)")
        #expect(addedCRLF == addedLF, "CRLF added file with /dev/null header and empty added line differed from LF twin")
        #expect(addedCRLF[0].change == .added, "CRLF added file expected .added change, got \(addedCRLF[0].change)")
        #expect(addedCRLF[0].additions == 2 && addedCRLF[0].deletions == 0, "CRLF added file counts mismatch")
        Self.assertNoCarriageReturnOrNewline(addedCRLF, label: "CRLF added file")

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
        try #require(blankCRLF.count == 1, "CRLF blank context expected 1 file, got \(blankCRLF.count)")
        #expect(blankCRLF == blankLF, "CRLF blank context / empty deletion differed from LF twin")
        try #require(blankCRLF[0].hunks.count == 1, "CRLF blank context expected 1 hunk, got \(blankCRLF[0].hunks.count)")
        #expect(blankCRLF[0].hunks[0].lines.count == 4, "CRLF blank context expected 4 lines")
        Self.assertNoCarriageReturnOrNewline(blankCRLF, label: "CRLF blank context")

        // Strip only one trailing CR per line.
        let doubleCRPatch = "diff --git a/cr.txt b/cr.txt\r\n--- a/cr.txt\r\n+++ b/cr.txt\r\n@@ -1,1 +1,1 @@\r\n-old\r\n+keep\r\r\n"
        let doubleCRFiles = DiffParser.parse(doubleCRPatch)
        try #require(doubleCRFiles.count == 1 && doubleCRFiles[0].hunks.count == 1, "double-CR patch failed to parse")
        let addedLine = try #require(doubleCRFiles[0].hunks[0].lines.last, "double-CR patch missing added line")
        #expect(addedLine.kind == .addition, "double-CR patch expected .addition, got \(addedLine.kind)")
        #expect(
            addedLine.text == "keep\r",
            "double-CR patch should strip exactly one trailing CR, got \(addedLine.text.debugDescription)"
        )

        let bareLF = DiffParser.parseHunks("@@ -1,2 +1,2 @@\n-old\n+new\n", path: "bare.txt")
        let bareCRLF = DiffParser.parseHunks("@@ -1,2 +1,2 @@\r\n-old\r\n+new\r\n", path: "bare.txt")
        #expect(bareCRLF == bareLF, "parseHunks CRLF output differed from LF twin")
        Self.assertNoCarriageReturnOrNewline([bareCRLF], label: "parseHunks CRLF")
    }

    /// The listing feeds the pathspecs a turn's work is captured with, so every name must come back
    /// as it is on disk: without -z, git C-quotes a quote, a backslash or a newline into something
    /// that names no file, and a newline splits one name in two.
    @Test("Git.listFiles() lists special, Unicode, and newline filenames verbatim and excludes ignored files")
    func listFilesListsEveryNameVerbatim() async throws {
        _ = Self.sanitizedProcessGitEnvironment
        for key in Self.gitRepoRoutingKeys {
            #expect(LoginEnvironment.current[key] == nil, "LoginEnvironment must not carry \(key) in GitParsingTests")
        }
        let temp = try IsolatedTempDirectory(prefix: "tivano-list-files-repo")
        defer { withExtendedLifetime(temp) {} }
        let repository = temp.url
        let manager = FileManager.default
        let identity = [
            "-c", "user.name=Tivano Check", "-c", "user.email=tivano-check@example.invalid",
            "-c", "commit.gpgsign=false",
        ]
        _ = try await Self.runGit(["-c", "init.defaultBranch=main", "init", "--quiet"], in: repository)
        // Git.listFiles() runs under LoginEnvironment, so override excludesFile locally to isolate
        // from any user global gitignore, and enable quotepath locally to prove -z stays verbatim.
        _ = try await Self.runGit(["config", "--local", "core.excludesFile", "/dev/null"], in: repository)
        _ = try await Self.runGit(["config", "--local", "core.attributesFile", "/dev/null"], in: repository)
        _ = try await Self.runGit(["config", "--local", "core.autocrlf", "false"], in: repository)
        _ = try await Self.runGit(["config", "--local", "core.quotepath", "true"], in: repository)

        func write(_ name: String, _ content: String) throws {
            let created = manager.createFile(
                atPath: repository.path + "/" + name,
                contents: Data(content.utf8)
            )
            try #require(created, "could not create fixture file \(name.debugDescription)")
        }

        try write("committed.txt", "committed\n")
        _ = try await Self.runGit(["add", "committed.txt"], in: repository)
        _ = try await Self.runGit(identity + ["commit", "--quiet", "-m", "fixture"], in: repository)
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
        for name in untracked {
            try write(name, "untracked\n")
        }
        try write("ignored.txt", "ignored\n")

        let listed = await Git(repository.path).listFiles()
        let expected = Set(untracked).union(["committed.txt", ".gitignore"])
        #expect(
            !listed.isEmpty,
            "Git.listFiles() returned nothing for a repository with a committed file and \(untracked.count) untracked ones"
        )
        let actual = Set(listed)
        let missing = expected.subtracting(actual).sorted()
        let unexpected = actual.subtracting(expected).sorted()
        #expect(
            missing.isEmpty && unexpected.isEmpty,
            "Git.listFiles() must return every tracked and untracked name exactly as it is on disk, a quote, a backslash, a space, non-ASCII and a newline verbatim, and leave out ignored files; missing: \(missing.isEmpty ? "none" : Self.describe(missing)); unexpected: \(unexpected.isEmpty ? "none" : Self.describe(unexpected))"
        )
        #expect(
            listed.count == expected.count,
            "Git.listFiles() must list each file once; got \(listed.count) names for \(expected.count) files"
        )
    }

    /// A project opened through its `/private` path (anything under /tmp, say) gets back a file that
    /// is gone from disk. Foundation drops a leading `/private` only from paths that exist, so a
    /// containment check on standardized file URLs took the missing file for one outside the repository.
    @Test("Git.restore() restores a deleted file in a repository opened through /private/tmp")
    func restoreUnderPrivatePath() async throws {
        _ = Self.sanitizedProcessGitEnvironment
        for key in Self.gitRepoRoutingKeys {
            #expect(LoginEnvironment.current[key] == nil, "LoginEnvironment must not carry \(key) in GitParsingTests")
        }
        let temp = try IsolatedTempDirectory(
            prefix: "tivano-git-restore",
            parent: URL(fileURLWithPath: "/private/tmp", isDirectory: true)
        )
        defer { withExtendedLifetime(temp) {} }
        let repository = temp.url
        try #require(repository.path.hasPrefix("/private/tmp/"), "Expected /private/tmp path, got \(repository.path)")
        let manager = FileManager.default
        let identity = [
            "-c", "user.name=Tivano Check", "-c", "user.email=tivano-check@example.invalid",
            "-c", "commit.gpgsign=false",
        ]
        _ = try await Self.runGit(["-c", "init.defaultBranch=main", "init", "--quiet"], in: repository)
        _ = try await Self.runGit(["config", "--local", "core.excludesFile", "/dev/null"], in: repository)
        _ = try await Self.runGit(["config", "--local", "core.attributesFile", "/dev/null"], in: repository)
        _ = try await Self.runGit(["config", "--local", "core.autocrlf", "false"], in: repository)
        for name in ["kept.txt", "gone.txt"] {
            let created = manager.createFile(
                atPath: repository.path + "/" + name,
                contents: Data((name + "\n").utf8)
            )
            try #require(created, "could not create fixture file \(name)")
        }
        _ = try await Self.runGit(["add", "kept.txt", "gone.txt"], in: repository)
        _ = try await Self.runGit(identity + ["commit", "--quiet", "-m", "fixture"], in: repository)
        try manager.removeItem(atPath: repository.path + "/gone.txt")
        #expect(!manager.fileExists(atPath: repository.path + "/gone.txt"))

        try await Git(repository.path).restore(["gone.txt"], from: "HEAD")
        let restored = manager.contents(atPath: repository.path + "/gone.txt").map { String(decoding: $0, as: UTF8.self) }
        #expect(
            restored == "gone.txt\n",
            "Git.restore() must put back a file deleted from a repository opened as \(repository.path); got \(restored.map(\.debugDescription) ?? "no file")"
        )
    }
}
