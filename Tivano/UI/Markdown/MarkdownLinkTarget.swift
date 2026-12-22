import Foundation

/// Resolves a markdown link URL into an external URL, an existing local file URL, or a missing local path.
enum MarkdownLinkTarget: Equatable {
    case web(URL)
    case file(URL)
    case missing(String)

    /// Captures one inline-code file-existence verdict so caches can detect file creation,
    /// deletion, or override without re-parsing prose that has no code-path candidates.
    struct CodePathProbe: Equatable, Sendable {
        let candidate: URL
        let rawText: String
        let base: String?
        let contextDirectories: [String]
        let resolvedPath: String?

        func isStillValid() -> Bool {
            let current = MarkdownLinkTarget.resolveCodeSpanURL(
                candidate,
                rawText: rawText,
                base: base,
                contextDirectories: contextDirectories
            )?.path
            return current == resolvedPath
        }
    }

    static func areProbesValid(_ probes: [CodePathProbe]) -> Bool {
        probes.allSatisfy { $0.isStillValid() }
    }

    static let autolinkExtensions: Set<String> = [
        // Images
        "png", "jpg", "jpeg", "gif", "webp", "heic", "heif", "bmp", "tif", "tiff",
        "avif", "ico", "svg", "psd", "raw", "dng",
        // Video / audio
        "mp4", "mov", "m4v", "webm", "mkv", "avi", "gifv", "mp3", "m4a", "wav",
        "flac", "aac", "ogg", "opus",
        // Webpages
        "html", "htm", "xhtml", "mhtml", "webarchive",
        // Documents / data / design
        "pdf", "md", "markdown", "mdx", "txt", "rtf", "rtfd", "csv", "tsv",
        "doc", "docx", "xls", "xlsx", "ppt", "pptx", "pages", "numbers", "key",
        "epub", "sketch", "fig", "xd",
        // Code / config / archives
        "swift", "py", "js", "jsx", "ts", "tsx", "mjs", "cjs", "json", "jsonc",
        "jsonl", "yaml", "yml", "toml", "xml", "plist", "xcconfig", "xcstrings",
        "css", "scss", "less", "sql", "sh", "zsh", "bash", "rb", "go", "rs",
        "c", "h", "cc", "cpp", "hpp", "m", "mm", "java", "kt", "cs", "php",
        "lua", "r", "dart", "zig", "vue", "svelte", "astro", "proto", "graphql",
        "env", "ini", "conf", "log", "diff", "patch", "zip", "tar", "gz", "tgz",
        "dmg", "pkg",
    ]

    private static let rootedMacOSPrefixes = [
        "/Users/", "/Volumes/", "/Applications/", "/Library/",
        "/tmp/", "/private/", "/var/", "/opt/", "/System/",
    ]

    private static let codeSpanForbiddenCharacters: Set<Character> = Set("|;&><$=*?\n\r\t")
    private static let proseTrailingPunctuation: Set<Character> = Set(".,;:!?)]}>\"'，。；：！？】）》")

    /// Scans prose runs for `file:///...`, `~/...`, rooted macOS paths, relative multi-segment
    /// paths, and bare `http://localhost` / `http://127.0.0.1` URLs. Non-localhost `http(s)://`
    /// URLs are matched and skipped without linking so paths in their query/fragment stay untouched.
    private static let prosePathPattern = try? NSRegularExpression(
        pattern: #"(?<![A-Za-z0-9@._/:~-])(?:(?i:https?://)[^\s<>()"'，。；：！？】）》]+|(?i:file:///)[^\s<>()"'，。；：！？】）》]+|(?:~/|/(?:Users|Volumes|Applications|Library|tmp|private|var|opt|System)/)[^\s<>()"'，。；：！？】）》]+|(?:(?:\.\.?/)+|[A-Za-z0-9_\p{L}\p{N}\p{M}-]+/(?!(?:Users|Volumes|Applications|Library|tmp|private|var|opt|System)/))(?:[A-Za-z0-9_.\p{L}\p{N}\p{M}-]+/)*[A-Za-z0-9_.\p{L}\p{N}\p{M}-]+\.[A-Za-z0-9]{1,16}(?::\d+(?::\d+)?)?)"#,
        options: []
    )

    static func makeAutolinkURL(for rawCandidate: String) -> URL? {
        let candidate = rawCandidate.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !candidate.isEmpty, !candidate.contains("\n"), !candidate.contains("\r") else {
            return nil
        }
        if isLocalhostURL(candidate) {
            return URL(string: candidate)
                ?? candidate.addingPercentEncoding(withAllowedCharacters: .urlFragmentAllowed).flatMap(URL.init(string:))
        }
        let lowered = candidate.lowercased()
        if lowered.hasPrefix("file:///") {
            let rawPath = String(candidate.dropFirst("file://".count))
            let decoded = rawPath.removingPercentEncoding ?? rawPath
            guard decoded.hasPrefix("/"), hasAutolinkExtension(decoded) else { return nil }
            return URL(fileURLWithPath: decoded)
        }
        if lowered.hasPrefix("http://") || lowered.hasPrefix("https://")
            || lowered.hasPrefix("mailto:") || candidate.hasPrefix("//") {
            return nil
        }
        guard hasAutolinkExtension(candidate) else { return nil }
        if candidate.hasPrefix("~/") {
            let expanded = (candidate as NSString).expandingTildeInPath
            if expanded.hasPrefix("/") {
                return URL(fileURLWithPath: expanded)
            }
            var components = URLComponents()
            components.path = candidate
            return components.url
        }
        if candidate.hasPrefix("/") {
            return URL(fileURLWithPath: candidate)
        }
        // RFC 3986 forbids `:` in the first segment of a relative-path reference; prepend `./`
        // so `Foo.swift:12` or `欢迎.md:12` stays a relative path URL instead of a scheme.
        let firstSegment: Substring
        if let slash = candidate.firstIndex(of: "/") {
            firstSegment = candidate[..<slash]
        } else {
            firstSegment = candidate[...]
        }
        let relativePath = firstSegment.contains(":") ? "./" + candidate : candidate
        var components = URLComponents()
        components.path = relativePath
        return components.url
    }

    static func autolinkedLocalPaths(_ parsed: AttributedString) -> AttributedString {
        var ignored: [String] = []
        var ignoredProbes: [CodePathProbe] = []
        return autolinkedLocalPaths(
            parsed,
            base: nil,
            requireExistingCodeSpans: false,
            recordContext: false,
            contextDirectories: &ignored,
            probes: &ignoredProbes
        )
    }

    static func autolinkedLocalPaths(
        _ parsed: AttributedString,
        base: String?,
        requireExistingCodeSpans: Bool
    ) -> AttributedString {
        var contextDirectories: [String] = []
        var ignoredProbes: [CodePathProbe] = []
        return autolinkedLocalPaths(
            parsed,
            base: base,
            requireExistingCodeSpans: requireExistingCodeSpans,
            recordContext: requireExistingCodeSpans,
            contextDirectories: &contextDirectories,
            probes: &ignoredProbes
        )
    }

    static func autolinkedLocalPaths(
        _ parsed: AttributedString,
        base: String?,
        requireExistingCodeSpans: Bool,
        contextDirectories: inout [String]
    ) -> AttributedString {
        var ignoredProbes: [CodePathProbe] = []
        return autolinkedLocalPaths(
            parsed,
            base: base,
            requireExistingCodeSpans: requireExistingCodeSpans,
            recordContext: true,
            contextDirectories: &contextDirectories,
            probes: &ignoredProbes
        )
    }

    static func autolinkedLocalPaths(
        _ parsed: AttributedString,
        base: String?,
        requireExistingCodeSpans: Bool,
        contextDirectories: inout [String],
        probes: inout [CodePathProbe]
    ) -> AttributedString {
        autolinkedLocalPaths(
            parsed,
            base: base,
            requireExistingCodeSpans: requireExistingCodeSpans,
            recordContext: true,
            contextDirectories: &contextDirectories,
            probes: &probes
        )
    }

    /// Collects resolved parent directories from explicit links, prose paths, and inline-code
    /// paths in `source` so sibling segments (such as a list after a paragraph during streaming)
    /// share the same directory context for bare filenames.
    static func collectResolvedDirectories(
        in source: String,
        base: String?,
        into directories: inout [String]
    ) {
        guard source.contains("/") || source.contains("file://") || source.contains("](") else {
            return
        }
        let options = AttributedString.MarkdownParsingOptions(
            interpretedSyntax: .inlineOnlyPreservingWhitespace,
            failurePolicy: .returnPartiallyParsedIfPossible
        )
        let parsed = (try? AttributedString(markdown: source, options: options)) ?? AttributedString(source)
        var ignoredProbes: [CodePathProbe] = []
        _ = autolinkedLocalPaths(
            parsed,
            base: base,
            requireExistingCodeSpans: true,
            recordContext: true,
            contextDirectories: &directories,
            probes: &ignoredProbes
        )
    }

    private static func resolveCodeSpanURL(
        _ candidateURL: URL,
        rawText: String,
        base: String?,
        contextDirectories: [String]
    ) -> URL? {
        if case .file(let fileURL) = resolve(candidateURL, base: base) {
            return fileURL
        }
        if isBareCodeFilename(rawText) {
            for dir in contextDirectories.reversed() {
                if case .file(let fileURL) = resolve(candidateURL, base: dir) {
                    return fileURL
                }
            }
        }
        return nil
    }

    private static func autolinkedLocalPaths(
        _ parsed: AttributedString,
        base: String?,
        requireExistingCodeSpans: Bool,
        recordContext: Bool,
        contextDirectories: inout [String],
        probes: inout [CodePathProbe]
    ) -> AttributedString {
        var out: AttributedString?
        for run in parsed.runs {
            let slice = parsed[run.range]
            if let existingURL = run.link {
                if recordContext, case .file(let fileURL) = resolve(existingURL, base: base) {
                    recordContextDirectory(for: fileURL, into: &contextDirectories)
                }
                out?.append(AttributedString(slice))
                continue
            }
            let intent = run.inlinePresentationIntent ?? []
            if intent.contains(.code) {
                let text = String(slice.characters)
                if let candidateURL = autolinkCodeSpanURL(text) {
                    let resolvedURL: URL?
                    if requireExistingCodeSpans {
                        let contextSnapshot = isBareCodeFilename(text) ? contextDirectories : []
                        let matched = resolveCodeSpanURL(
                            candidateURL,
                            rawText: text,
                            base: base,
                            contextDirectories: contextSnapshot
                        )
                        probes.append(
                            CodePathProbe(
                                candidate: candidateURL,
                                rawText: text,
                                base: base,
                                contextDirectories: contextSnapshot,
                                resolvedPath: matched?.path
                            )
                        )
                        if let fileURL = matched, recordContext, !isBareCodeFilename(text) || resolve(candidateURL, base: base) == .file(fileURL) {
                            recordContextDirectory(for: fileURL, into: &contextDirectories)
                        }
                        resolvedURL = matched
                    } else {
                        resolvedURL = candidateURL
                        if recordContext, case .file(let fileURL) = resolve(candidateURL, base: base) {
                            recordContextDirectory(for: fileURL, into: &contextDirectories)
                        }
                    }
                    if let url = resolvedURL {
                        var built = beginAutolinkOutput(&out, parsed: parsed, upTo: run.range.lowerBound)
                        var linked = AttributedString(slice)
                        linked.link = url
                        built.append(linked)
                        out = built
                    } else {
                        out?.append(AttributedString(slice))
                    }
                } else {
                    out?.append(AttributedString(slice))
                }
                continue
            }
            guard let pattern = prosePathPattern, mayContainLocalPath(slice) else {
                out?.append(AttributedString(slice))
                continue
            }
            let text = String(slice.characters)
            let ns = text as NSString
            let matches = pattern.matches(in: text, options: [], range: NSRange(location: 0, length: ns.length))
            guard matches.contains(where: { proseCandidate($0, in: text)?.url != nil }) else {
                out?.append(AttributedString(slice))
                continue
            }
            var built = beginAutolinkOutput(&out, parsed: parsed, upTo: run.range.lowerBound)
            var cursor = 0
            var pieceIndex = slice.characters.startIndex
            var pieceOffset = 0
            var textIndex = text.startIndex
            var textOffset = 0
            func piece(_ span: Range<Int>) -> AttributedString {
                let lo = slice.characters.index(pieceIndex, offsetBy: span.lowerBound - pieceOffset)
                let hi = slice.characters.index(lo, offsetBy: span.count)
                pieceIndex = hi
                pieceOffset = span.upperBound
                return AttributedString(slice[lo..<hi])
            }
            for match in matches {
                guard let range = Range(match.range, in: text) else { continue }
                let distance = text.distance(from: textIndex, to: range.lowerBound)
                let start = textOffset + distance
                textIndex = text.index(textIndex, offsetBy: distance)
                textOffset = start
                guard start >= cursor else { continue }
                guard let candidate = proseCandidate(match, in: text) else { continue }
                let end = start + candidate.text.count
                if start > cursor { built.append(piece(cursor..<start)) }
                if let url = candidate.url {
                    var linkSlice = piece(start..<end)
                    linkSlice.link = url
                    built.append(linkSlice)
                    if recordContext, case .file(let fileURL) = resolve(url, base: base) {
                        recordContextDirectory(for: fileURL, into: &contextDirectories)
                    }
                } else if end > cursor {
                    built.append(piece(start..<end))
                }
                cursor = end
            }
            let count = textOffset + text.distance(from: textIndex, to: text.endIndex)
            if cursor < count { built.append(piece(cursor..<count)) }
            out = built
        }
        return out ?? parsed
    }

    private static func recordContextDirectory(for fileURL: URL, into contextDirectories: inout [String]) {
        let dir = standardize(fileURL.deletingLastPathComponent().path)
        guard !dir.isEmpty, dir != "/" else { return }
        if contextDirectories.last == dir { return }
        if let existing = contextDirectories.firstIndex(of: dir) {
            contextDirectories.remove(at: existing)
        }
        contextDirectories.append(dir)
    }

    private static func isBareCodeFilename(_ raw: String) -> Bool {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let lowered = trimmed.lowercased()
        return !trimmed.isEmpty
            && !trimmed.contains("/")
            && !trimmed.hasPrefix("~")
            && !lowered.hasPrefix("file://")
    }

    private static func beginAutolinkOutput(
        _ out: inout AttributedString?,
        parsed: AttributedString,
        upTo lowerBound: AttributedString.Index
    ) -> AttributedString {
        if let existing = out {
            out = nil
            return existing
        }
        return lowerBound > parsed.startIndex
            ? AttributedString(parsed[parsed.startIndex..<lowerBound])
            : AttributedString()
    }

    private static func mayContainLocalPath(_ slice: AttributedSubstring) -> Bool {
        slice.unicodeScalars.contains { $0.value == 47 }
    }

    private static func autolinkCodeSpanURL(_ raw: String) -> URL? {
        let candidate = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !candidate.isEmpty,
              !candidate.hasPrefix("-"),
              !candidate.contains(where: { codeSpanForbiddenCharacters.contains($0) }) else {
            return nil
        }
        let lowered = candidate.lowercased()
        if lowered.hasPrefix("http://") || lowered.hasPrefix("https://")
            || lowered.hasPrefix("mailto:") || candidate.hasPrefix("//") {
            return nil
        }
        if lowered.hasPrefix("file:///") || candidate.hasPrefix("~/") {
            return makeAutolinkURL(for: candidate)
        }
        if candidate.hasPrefix("/") {
            guard rootedMacOSPrefixes.contains(where: { candidate.hasPrefix($0) }) else {
                return nil
            }
            return makeAutolinkURL(for: candidate)
        }
        guard !candidate.contains(where: \.isWhitespace), !candidate.contains("://") else {
            return nil
        }
        let stripped = stripSyntacticLineColumnSuffix(from: candidate)
        guard !stripped.contains(":") else {
            return nil
        }
        return makeAutolinkURL(for: candidate)
    }

    private static func proseCandidate(_ match: NSTextCheckingResult, in text: String) -> (text: String, url: URL?)? {
        guard let range = Range(match.range, in: text) else { return nil }
        var matchText = String(text[range])
        while let last = matchText.last, proseTrailingPunctuation.contains(last) {
            matchText.removeLast()
        }
        guard !matchText.isEmpty else { return nil }
        let lowered = matchText.lowercased()
        if lowered.hasPrefix("http://") || lowered.hasPrefix("https://") {
            guard isLocalhostURL(matchText) else { return (matchText, nil) }
            return (matchText, makeAutolinkURL(for: matchText))
        }
        return (matchText, makeAutolinkURL(for: matchText))
    }

    private static func isLocalhostURL(_ candidate: String) -> Bool {
        let lowered = candidate.lowercased()
        let prefixLength: Int
        if lowered.hasPrefix("http://localhost") {
            prefixLength = "http://localhost".count
        } else if lowered.hasPrefix("http://127.0.0.1") {
            prefixLength = "http://127.0.0.1".count
        } else {
            return false
        }
        var index = candidate.index(candidate.startIndex, offsetBy: prefixLength)
        if index == candidate.endIndex { return true }
        if candidate[index] == ":" {
            index = candidate.index(after: index)
            let portStart = index
            while index < candidate.endIndex, candidate[index] >= "0", candidate[index] <= "9" {
                index = candidate.index(after: index)
            }
            guard index > portStart else { return false }
            if index == candidate.endIndex { return true }
        }
        return candidate[index] == "/"
    }

    private static func hasAutolinkExtension(_ rawPath: String) -> Bool {
        let stripped = stripSyntacticLineColumnSuffix(from: rawPath)
        guard !stripped.isEmpty, !stripped.hasSuffix("/") else { return false }
        let fileName: Substring
        if let slash = stripped.lastIndex(of: "/") {
            fileName = stripped[stripped.index(after: slash)...]
        } else {
            fileName = stripped[...]
        }
        guard let dot = fileName.lastIndex(of: ".") else { return false }
        let stem = fileName[..<dot]
        let ext = fileName[fileName.index(after: dot)...]
        guard !stem.isEmpty, !stem.allSatisfy({ $0 == "." }), !ext.isEmpty else {
            return false
        }
        return autolinkExtensions.contains(ext.lowercased())
    }

    private static func stripSyntacticLineColumnSuffix(from path: String) -> String {
        guard let first = stripPositiveTrailingNumber(from: path) else { return path }
        if let second = stripPositiveTrailingNumber(from: first) {
            return second
        }
        return first
    }

    static func resolve(_ url: URL, base: String?) -> MarkdownLinkTarget {
        let path: String
        if let scheme = url.scheme {
            guard scheme.caseInsensitiveCompare("file") == .orderedSame else {
                // `Foo.swift:12` parses with scheme `Foo.swift`; an existing local file wins.
                if url.host == nil, let raw = url.absoluteString.removingPercentEncoding,
                   case .file(let local) = resolve(raw, base: base) {
                    return .file(local)
                }
                return .web(url)
            }
            path = url.path
        } else {
            guard url.host == nil else {
                return .web(url)
            }
            path = url.path
        }
        return resolve(path, base: base)
    }

    private static func resolve(_ rawPath: String, base: String?) -> MarkdownLinkTarget {
        var path = rawPath
        guard !path.isEmpty else {
            return .missing("")
        }
        if path.hasPrefix("~") {
            path = (path as NSString).expandingTildeInPath
        }
        if path.hasPrefix("/") {
            if let existing = existingFileURL(for: path) {
                return .file(existing)
            }
            return .missing(path)
        }
        guard let base, !base.isEmpty else {
            return .missing(path)
        }
        let expandedBase = base.hasPrefix("~") ? (base as NSString).expandingTildeInPath : base
        let primary = joined(expandedBase, path)
        if let existing = existingFileURL(for: primary) {
            return .file(existing)
        }
        // Bare filenames never walk up to parent directories.
        guard path.contains("/") else {
            return .missing(primary)
        }
        let isDotPrefixed = path.hasPrefix("./") || path.hasPrefix("../")
        if !isDotPrefixed, let fallback = resolveParentFallbacks(rawPath: path, from: expandedBase) {
            return .file(fallback)
        }
        if let mainCheckout = worktreeMainCheckout(for: expandedBase) {
            if let existing = existingFileURL(for: joined(mainCheckout, path)) {
                return .file(existing)
            }
            if !isDotPrefixed, let fallback = resolveParentFallbacks(rawPath: path, from: mainCheckout) {
                return .file(fallback)
            }
        }
        return .missing(primary)
    }

    private static func existingFileURL(for candidate: String) -> URL? {
        if FileManager.default.fileExists(atPath: candidate) {
            return URL(fileURLWithPath: candidate)
        }
        if let stripped = stripLineColumnSuffix(from: candidate) {
            return URL(fileURLWithPath: stripped)
        }
        return nil
    }

    private static func joined(_ base: String, _ relative: String) -> String {
        standardize(base.hasSuffix("/") ? base + relative : base + "/" + relative)
    }

    private static func parentDirectory(of path: String) -> String? {
        let standardized = standardize(path)
        guard !standardized.isEmpty, standardized != "/", standardized != "." else { return nil }
        let parent = standardize((standardized as NSString).deletingLastPathComponent)
        guard !parent.isEmpty, parent != standardized, parent != "/" else { return nil }
        return parent
    }

    private static func resolveParentFallbacks(rawPath: String, from base: String) -> URL? {
        guard let parentBase = parentDirectory(of: base) else { return nil }
        if let existing = existingFileURL(for: joined(parentBase, rawPath)) {
            return existing
        }
        let parentName = URL(fileURLWithPath: parentBase).lastPathComponent
        if !parentName.isEmpty, parentName != "/", rawPath.hasPrefix(parentName + "/"),
           let grandparent = parentDirectory(of: parentBase),
           let existing = existingFileURL(for: joined(grandparent, rawPath)) {
            return existing
        }
        return nil
    }

    private final class MainCheckoutCache: @unchecked Sendable {
        static let shared = MainCheckoutCache()
        private static let limit = 64

        private let lock = NSLock()
        private var entries: [String: String?] = [:]
        private var order: [String] = []

        func value(for base: String, compute: () -> String?) -> String? {
            lock.lock()
            if let hit = entries[base] {
                lock.unlock()
                return hit
            }
            lock.unlock()

            let resolved = compute()

            lock.lock()
            if entries[base] == nil {
                if order.count >= Self.limit {
                    let evicted = order.removeFirst()
                    entries.removeValue(forKey: evicted)
                }
                order.append(base)
            }
            entries[base] = resolved
            lock.unlock()
            return resolved
        }
    }

    private static func worktreeMainCheckout(for base: String) -> String? {
        let standardizedBase = standardize(base)
        guard !standardizedBase.isEmpty, standardizedBase != "/" else { return nil }
        return MainCheckoutCache.shared.value(for: standardizedBase) {
            resolveWorktreeMainCheckout(for: standardizedBase)
        }
    }

    private static func resolveWorktreeMainCheckout(for standardizedBase: String) -> String? {
        let dotGitPath = joined(standardizedBase, ".git")
        guard let dotGitText = readSmallRegularFile(atPath: dotGitPath) else { return nil }
        var rawGitDir: String?
        for line in dotGitText.split(whereSeparator: \.isNewline) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("gitdir:") {
                let value = String(trimmed.dropFirst("gitdir:".count)).trimmingCharacters(in: .whitespaces)
                if !value.isEmpty {
                    rawGitDir = value
                    break
                }
            }
        }
        guard let rawGitDir else { return nil }
        let gitDir = rawGitDir.hasPrefix("/") ? standardize(rawGitDir) : joined(standardizedBase, rawGitDir)

        let commonGitDir: String
        let commonDirFile = joined(gitDir, "commondir")
        if let commonText = readSmallRegularFile(atPath: commonDirFile),
           let firstLine = commonText.split(whereSeparator: \.isNewline)
               .map({ $0.trimmingCharacters(in: .whitespaces) })
               .first(where: { !$0.isEmpty }) {
            commonGitDir = firstLine.hasPrefix("/") ? standardize(firstLine) : joined(gitDir, firstLine)
        } else {
            let fallbackCommon = joined(gitDir, "../..")
            let gitDirParentName = URL(fileURLWithPath: gitDir).deletingLastPathComponent().lastPathComponent
            let commonName = URL(fileURLWithPath: fallbackCommon).lastPathComponent
            guard gitDirParentName == "worktrees" || commonName == ".git" else { return nil }
            commonGitDir = fallbackCommon
        }

        guard isExistingDirectory(commonGitDir),
              let mainCheckout = parentDirectory(of: commonGitDir),
              mainCheckout != standardizedBase,
              isExistingDirectory(mainCheckout) else {
            return nil
        }
        return mainCheckout
    }

    private static func readSmallRegularFile(atPath path: String) -> String? {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: path),
              (attrs[.type] as? FileAttributeType) == .typeRegular,
              let size = (attrs[.size] as? NSNumber)?.intValue,
              size > 0, size <= 4096,
              let data = try? Data(contentsOf: URL(fileURLWithPath: path)) else {
            return nil
        }
        return String(data: data, encoding: .utf8)
    }

    private static func isExistingDirectory(_ path: String) -> Bool {
        var isDirectory: ObjCBool = false
        return FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory) && isDirectory.boolValue
    }

    private static func standardize(_ path: String) -> String {
        let absolute = path.hasPrefix("/")
        var parts: [Substring] = []
        for part in path.split(separator: "/", omittingEmptySubsequences: true) {
            if part == "." { continue }
            if part == ".." {
                if let last = parts.last, last != ".." {
                    parts.removeLast()
                } else if !absolute {
                    parts.append(part)
                }
            } else {
                parts.append(part)
            }
        }
        let joined = parts.joined(separator: "/")
        return absolute ? "/" + joined : (joined.isEmpty ? "." : joined)
    }

    private static func stripLineColumnSuffix(from path: String) -> String? {
        guard let first = stripPositiveTrailingNumber(from: path) else { return nil }
        if isExistingNonDirectory(first) {
            return first
        }
        if let second = stripPositiveTrailingNumber(from: first), isExistingNonDirectory(second) {
            return second
        }
        return nil
    }

    private static func stripPositiveTrailingNumber(from path: String) -> String? {
        guard let colon = path.lastIndex(of: ":") else { return nil }
        let digits = path[path.index(after: colon)...]
        guard !digits.isEmpty, digits.allSatisfy({ $0 >= "0" && $0 <= "9" }),
              let value = Int(digits), value > 0 else {
            return nil
        }
        let stripped = String(path[..<colon])
        guard !stripped.isEmpty, !stripped.hasSuffix("/") else { return nil }
        return stripped
    }

    private static func isExistingNonDirectory(_ path: String) -> Bool {
        var isDirectory: ObjCBool = false
        return FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory) && !isDirectory.boolValue
    }
}

// MARK: - Bare web links in CJK prose

extension MarkdownLinkTarget {
    /// Full-width punctuation that ends a typed URL. Chinese and Japanese put no space after
    /// one, so Foundation's autolinker runs on and takes the rest of the sentence into the link.
    private static let urlEndingPunctuation: Set<Character> = Set("，。；：！？、（）【】《》〈〉「」『』〔〕“”‘’…")

    /// Ends each bare web link at the first full-width punctuation mark and gives the words
    /// after it back to the prose. Further full URLs in those words become links of their own.
    /// Links the author wrote out in `source`, `[label](address)` or `<address>`, stay as
    /// they are, even when the label is the address. The text itself never changes.
    static func endingBareLinksAtPunctuation(_ parsed: AttributedString, source: String) -> AttributedString {
        guard parsed.runs.contains(where: { bareLinkNeedsSplit(parsed, run: $0, source: source) }) else { return parsed }
        var out = AttributedString()
        for run in parsed.runs {
            let slice = parsed[run.range]
            guard bareLinkNeedsSplit(parsed, run: run, source: source) else {
                out.append(AttributedString(slice))
                continue
            }
            let characters = slice.characters
            var cursor = characters.startIndex
            while cursor < characters.endIndex {
                let rest = characters[cursor...]
                let isPunctuation = urlEndingPunctuation.contains(rest[cursor])
                let end = rest.firstIndex { urlEndingPunctuation.contains($0) != isPunctuation } ?? characters.endIndex
                var piece = AttributedString(slice[cursor..<end])
                piece.link = isPunctuation ? nil : bareWebURL(String(characters[cursor..<end]))
                out.append(piece)
                cursor = end
            }
        }
        return out
    }

    /// Whether a bare link's text can be swapped for a short title. Raw non-ASCII text may be
    /// a sentence typed straight after the address, which a title would hide.
    static func canShortenBareLink(_ display: String) -> Bool {
        display.utf8.allSatisfy { $0 < 128 }
    }

    private static func bareLinkNeedsSplit(_ parsed: AttributedString, run: AttributedString.Runs.Run, source: String) -> Bool {
        guard let link = run.link, !(run.inlinePresentationIntent ?? []).contains(.code) else { return false }
        let characters = parsed[run.range].characters
        guard characters.contains(where: { urlEndingPunctuation.contains($0) }) else { return false }
        let text = String(characters)
        guard bareWebURL(text) == link else { return false }
        return !source.contains("[" + text + "](") && !source.contains("<" + text + ">")
    }

    private static func bareWebURL(_ text: String) -> URL? {
        let lowered = text.lowercased()
        let address: String
        if lowered.hasPrefix("http://") || lowered.hasPrefix("https://") {
            address = text
        } else if lowered.hasPrefix("www.") {
            address = "http://" + text
        } else {
            return nil
        }
        guard let url = URL(string: address), url.host?.isEmpty == false else { return nil }
        return url
    }
}
