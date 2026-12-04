import Foundation

/// Whether a shell command may run without asking where a mode lets read-only commands
/// through on its own (Command Code's Auto). `ShellCommandKind.mayWriteFiles` only decides
/// whether the working tree is worth a snapshot, so it counts `git branch -D` or
/// `git config --global` as readers; an approval must also refuse whatever changes state
/// elsewhere or starts another program. Only commands known to read pass; the rest ask.
enum ShellReadOnlyApproval {
    static func allows(_ text: String) -> Bool {
        let command = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !command.isEmpty else { return false }
        // Redirection writes; command and process substitution run what this cannot see.
        for marker in [">", "<(", "$(", "`"] where command.contains(marker) { return false }
        var separated = command
        for separator in ["&&", "||", ";", "|", "\n", "&"] {
            separated = separated.replacingOccurrences(of: separator, with: "\u{1}")
        }
        let parts = separated.split(separator: "\u{1}")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        return !parts.isEmpty && parts.allSatisfy(onlyReads)
    }

    /// Tools that only read, whatever their arguments.
    private static let readers: Set<String> = [
        "ls", "cat", "head", "tail", "wc", "grep", "egrep", "fgrep", "pwd", "echo", "printf",
        "which", "type", "stat", "du", "df", "ps", "printenv", "whoami", "uname", "basename",
        "dirname", "realpath", "readlink", "column", "cut", "tr", "nl", "diff", "cmp", "jq",
        "od", "md5", "shasum", "cksum", "true", "false", "sleep", "cd", "pushd", "popd",
    ]

    /// Git subcommands that only report, given none of `gitWritingOptions`.
    private static let gitReaders: Set<String> = [
        "log", "status", "diff", "show", "rev-parse", "rev-list", "ls-files", "ls-tree", "blame",
        "describe", "shortlog", "cat-file", "grep", "whatchanged", "for-each-ref", "count-objects",
        "version",
    ]

    /// Options that make a reporting Git subcommand write a file or start another program.
    private static let gitWritingOptions = ["--output", "--ext-diff", "-O", "--open-files-in-pager"]

    /// `find` primaries that delete, run something, or write their own output file.
    private static let findActions: Set<String> = [
        "-delete", "-exec", "-execdir", "-ok", "-okdir", "-fprint", "-fprint0", "-fprintf", "-fls",
    ]

    private static func onlyReads(_ part: String) -> Bool {
        let tokens = part.split(whereSeparator: \.isWhitespace).map(String.init)
        // A path (`./ls`) is whatever that file is, not the tool it is named after; an
        // assignment in front (`PAGER=… git log`) changes what the tool runs.
        guard let tool = tokens.first, !tool.contains("/"), !tool.contains("=") else { return false }
        let arguments = Array(tokens.dropFirst())
        let flags = arguments.filter { $0.hasPrefix("-") }
        let positionals = arguments.filter { !$0.hasPrefix("-") }
        func shortFlag(_ letter: Character) -> Bool {
            flags.contains { !$0.hasPrefix("--") && $0.dropFirst().contains(letter) }
        }
        func longFlag(_ prefix: String) -> Bool {
            flags.contains { $0.hasPrefix(prefix) }
        }
        switch tool {
        case "git":
            return gitOnlyReads(arguments)
        case "sed":
            return sedOnlyPrints(arguments)
        case "find":
            return !arguments.contains { findActions.contains($0) }
        case "fd":
            return !shortFlag("x") && !shortFlag("X") && !longFlag("--exec")
        case "rg":
            return !longFlag("--pre")
        case "sort":
            return !shortFlag("o") && !longFlag("--output") && !longFlag("--compress-program")
        case "tree":
            return !shortFlag("o")
        case "uniq":
            // A second file name is where uniq writes.
            return positionals.count <= 1
        case "file":
            return !shortFlag("C") && !longFlag("--compile")
        case "date":
            // Anything but a `+format` sets the clock.
            return positionals.allSatisfy { $0.hasPrefix("+") }
        case "hostname":
            return positionals.isEmpty
        default:
            return readers.contains(tool)
        }
    }

    private static func gitOnlyReads(_ arguments: [String]) -> Bool {
        // Options ahead of the subcommand (`-C`, `-c`, `--git-dir`, `-p`) point Git elsewhere
        // or set what it runs; only `--no-pager` passes.
        var rest = arguments[...]
        while rest.first == "--no-pager" { rest = rest.dropFirst() }
        guard let subcommand = rest.first, !subcommand.hasPrefix("-") else { return false }
        let options = rest.dropFirst()
        switch subcommand {
        case "branch":
            // Listing only: a name creates a branch, and -d, -D, -m or -c change them.
            let listing: Set<String> = ["--show-current", "-a", "--all", "-r", "--remotes", "-v", "-vv", "--verbose", "-l", "--list"]
            return options.allSatisfy { listing.contains($0) }
        case "remote":
            return options.allSatisfy { $0 == "-v" || $0 == "--verbose" }
        default:
            guard gitReaders.contains(subcommand) else { return false }
            return !options.contains { option in gitWritingOptions.contains { option.hasPrefix($0) } }
        }
    }

    /// `sed -n` with a single line-range print (`sed -n '10,40p' file`). Any other script can
    /// write (`w`), run (`e`) or edit in place.
    private static func sedOnlyPrints(_ arguments: [String]) -> Bool {
        guard arguments.filter({ $0.hasPrefix("-") }) == ["-n"],
              let script = arguments.first(where: { !$0.hasPrefix("-") })
        else { return false }
        // `$` is the last line only inside single quotes; elsewhere the shell expands it.
        let patterns = [#"^'(\d+|\$)(,(\d+|\$))?p'$"#, #"^"?\d+(,\d+)?p"?$"#]
        return patterns.contains { script.range(of: $0, options: .regularExpression) != nil }
    }
}
