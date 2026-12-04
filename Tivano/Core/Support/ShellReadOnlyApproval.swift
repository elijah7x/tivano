import Foundation

/// Whether a shell command may run without asking where a mode lets read-only commands
/// through on its own (Command Code's Auto). `ShellCommandKind.mayWriteFiles` only decides
/// whether the working tree is worth a snapshot, so it counts `git branch -D` or
/// `git config --global` as readers; an approval must also refuse whatever changes state
/// elsewhere or starts another program. Only commands known to read pass; the rest ask.
enum ShellReadOnlyApproval {
    static func allows(_ text: String) -> Bool {
        let command = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !command.isEmpty, let commands = simpleCommands(command), !commands.isEmpty else { return false }
        return commands.allSatisfy(onlyReads)
    }

    /// A word as the program receives it, once the shell has removed quotes and backslashes.
    private struct Word {
        var text = ""
        /// An unquoted glob or brace character: the shell may put file names in its place,
        /// and a file can be named like a flag.
        var expands = false
    }

    /// The simple commands in `text`, split at unquoted `;`, `&`, `|` and newlines, each read
    /// into words the way the shell reads them: `find . '-delete'` deletes, so the check has
    /// to see `-delete`. Nil for whatever this cannot know the outcome of: an unterminated
    /// quote, a control character, an expansion (`$` or a backtick outside single quotes),
    /// a redirection, or an unquoted parenthesis (a subshell, process substitution, or a zsh
    /// glob qualifier that runs code).
    private static func simpleCommands(_ text: String) -> [[Word]]? {
        // A NUL cuts the string the shell receives short; no other control character
        // belongs in a typed command.
        guard !text.unicodeScalars.contains(where: { ($0.value < 0x20 && $0 != "\t" && $0 != "\n") || $0.value == 0x7F })
        else { return nil }
        let scalars = Array(text.unicodeScalars)
        var commands: [[Word]] = []
        var words: [Word] = []
        var word: Word?
        func append(_ scalar: Unicode.Scalar) {
            if word == nil { word = Word() }
            word?.text.unicodeScalars.append(scalar)
        }
        func endWord() {
            if let word { words.append(word) }
            word = nil
        }
        func endCommand() {
            endWord()
            if !words.isEmpty { commands.append(words) }
            words = []
        }
        var index = 0
        while index < scalars.count {
            let scalar = scalars[index]
            index += 1
            switch scalar {
            case "'":
                guard let close = scalars[index...].firstIndex(of: "'") else { return nil }
                if word == nil { word = Word() }
                for quoted in scalars[index..<close] { append(quoted) }
                index = close + 1
            case "\"":
                if word == nil { word = Word() }
                var closed = false
                while index < scalars.count {
                    let quoted = scalars[index]
                    index += 1
                    if quoted == "\"" {
                        closed = true
                        break
                    }
                    if quoted == "$" || quoted == "`" { return nil }
                    // Inside double quotes a backslash escapes only these; elsewhere it stays.
                    if quoted == "\\", index < scalars.count, "$`\"\\\n".unicodeScalars.contains(scalars[index]) {
                        if scalars[index] != "\n" { append(scalars[index]) }
                        index += 1
                    } else {
                        append(quoted)
                    }
                }
                guard closed else { return nil }
            case "\\":
                guard index < scalars.count else { return nil }
                // A backslash before a newline joins the lines; before anything else it quotes it.
                if scalars[index] != "\n" { append(scalars[index]) }
                index += 1
            case "$", "`", "<", ">", "(", ")":
                return nil
            case ";", "&", "|", "\n":
                endCommand()
            case " ", "\t":
                endWord()
            default:
                append(scalar)
                if "*?[]{}".unicodeScalars.contains(scalar) { word?.expands = true }
            }
        }
        endCommand()
        return commands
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

    private static func onlyReads(_ words: [Word]) -> Bool {
        // A path (`./ls`) is whatever that file is, not the tool it is named after; an
        // assignment in front (`PAGER=… git log`) changes what the tool runs.
        guard let first = words.first, !first.expands, !first.text.contains("/"), !first.text.contains("=")
        else { return false }
        let tool = first.text
        if readers.contains(tool) { return true }
        // The tools below read only given the right arguments, so each argument has to be
        // the text the tool receives: a glob can expand into a file named like a flag.
        guard !words.contains(where: \.expands) else { return false }
        let arguments = words.dropFirst().map(\.text)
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
            return false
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
        // A `$` here (the last line) came from single quotes: the reader refuses it anywhere else.
        return script.range(of: #"^(\d+|\$)(,(\d+|\$))?p$"#, options: .regularExpression) != nil
    }
}
