#!/usr/bin/env python3
"""Offline check for MarkdownLinkTarget local and web link resolution."""
import json
import os
from pathlib import Path
import re
import subprocess
import sys
import tempfile
from urllib.parse import quote

sys.dont_write_bytecode = True

ROOT = Path(__file__).resolve().parents[1]
TARGET = ROOT / 'Tivano/UI/Markdown/MarkdownLinkTarget.swift'
LINK_PARAGRAPH = ROOT / 'Tivano/UI/Markdown/LinkParagraphView.swift'
PROSE_RUN = ROOT / 'Tivano/UI/Markdown/ProseRunView.swift'
LINK_POPOVER = ROOT / 'Tivano/UI/Markdown/LinkPopover.swift'
MARKDOWN_VIEW = ROOT / 'Tivano/UI/Markdown/MarkdownView.swift'

SWIFT_MAIN = r'''import Foundation

private struct CheckInput: Decodable {
    let resolveCases: [LinkCase]
    let autolinkCases: [AutolinkCase]
    let worktreeResolveCases: [LinkCase]
    let existenceCases: [ExistenceCase]
    let contextCases: [ContextCase]
    let bareLinkSources: [String]
}

private struct LinkCase: Decodable {
    let url: String
    let base: String?
}

private struct AutolinkCase: Decodable {
    let source: String
    let parseMarkdown: Bool
    let base: String?
}

private struct ExistenceCase: Decodable {
    let source: String
    let base: String?
}

private struct ContextCase: Decodable {
    let paragraphs: [String]
    let base: String?
}

private struct ResolvedRow: Encodable {
    let kind: String
    let value: String
}

private struct AutolinkRunRow: Encodable {
    let text: String
    let isCode: Bool
    let kind: String
    let value: String
}

private struct CheckOutput: Encodable {
    let resolve: [ResolvedRow]
    let autolink: [[AutolinkRunRow]]
    let worktreeResolve: [ResolvedRow]
    let existence: [[AutolinkRunRow]]
    let context: [[[AutolinkRunRow]]]
    let bareLinks: [[BareLinkRow]]
}

private struct BareLinkRow: Encodable {
    let text: String
    let url: String
    let shortened: Bool
}

private extension String {
    var trimmed: String { trimmingCharacters(in: .whitespacesAndNewlines) }
}

private enum RichLinkProduction {
    __IS_BARE_DISPLAY__
}

private func makeURL(_ raw: String) -> URL {
    if let url = URL(string: raw) { return url }
    if !raw.contains("/"), let url = URL(string: "./" + raw) { return url }
    fputs("FAIL: cannot construct URL from \(raw)\n", stderr)
    exit(1)
}

private func requireEquatable<T: Equatable>(_ value: T) -> T { value }

private func resolveRow(_ resolved: MarkdownLinkTarget, label: String) -> ResolvedRow {
    switch resolved {
    case .web(let webURL):
        return ResolvedRow(kind: "web", value: webURL.absoluteString)
    case .file(let fileURL):
        if !fileURL.isFileURL {
            fputs("FAIL: expected file URL for \(label), got \(fileURL)\n", stderr)
            exit(1)
        }
        return ResolvedRow(kind: "file", value: fileURL.path)
    case .missing(let path):
        return ResolvedRow(kind: "missing", value: path)
    }
}

private func parseInlineMarkdown(_ source: String) -> AttributedString {
    let options = AttributedString.MarkdownParsingOptions(
        interpretedSyntax: .inlineOnlyPreservingWhitespace,
        failurePolicy: .returnPartiallyParsedIfPossible
    )
    return (try? AttributedString(markdown: source, options: options))
        ?? AttributedString(source)
}

private func collectAutolinkRows(_ linked: AttributedString, base: String?, label: String) -> [AutolinkRunRow] {
    var runs: [AutolinkRunRow] = []
    for run in linked.runs {
        guard let url = run.link else { continue }
        let text = String(linked[run.range].characters)
        let isCode = (run.inlinePresentationIntent ?? []).contains(.code)
        let resolved = MarkdownLinkTarget.resolve(url, base: base)
        let row = resolveRow(resolved, label: "\(label) -> \(text)")
        runs.append(AutolinkRunRow(text: text, isCode: isCode, kind: row.kind, value: row.value))
    }
    return runs
}

@main
struct Checks {
    @MainActor
    static func main() throws {
        guard CommandLine.arguments.count == 2 else {
            fputs("FAIL: expected cases JSON path argument\n", stderr)
            exit(1)
        }
        let data = try Data(contentsOf: URL(fileURLWithPath: CommandLine.arguments[1]))
        let input = try JSONDecoder().decode(CheckInput.self, from: data)

        var resolveRows: [ResolvedRow] = []
        for item in input.resolveCases {
            let url = makeURL(item.url)
            let resolved = requireEquatable(MarkdownLinkTarget.resolve(url, base: item.base))
            precondition(resolved == MarkdownLinkTarget.resolve(url, base: item.base))
            resolveRows.append(resolveRow(resolved, label: item.url))
        }

        var worktreeResolveRows: [ResolvedRow] = []
        for item in input.worktreeResolveCases {
            let url = makeURL(item.url)
            let resolved = MarkdownLinkTarget.resolve(url, base: item.base)
            worktreeResolveRows.append(resolveRow(resolved, label: item.url))
        }

        let markdownOptions = AttributedString.MarkdownParsingOptions(
            interpretedSyntax: .inlineOnlyPreservingWhitespace,
            failurePolicy: .returnPartiallyParsedIfPossible
        )
        var autolinkRows: [[AutolinkRunRow]] = []
        for item in input.autolinkCases {
            let parsed: AttributedString
            if item.parseMarkdown {
                parsed = (try? AttributedString(markdown: item.source, options: markdownOptions))
                    ?? AttributedString(item.source)
            } else {
                parsed = AttributedString(item.source)
            }
            let linked = MarkdownLinkTarget.autolinkedLocalPaths(
                parsed,
                base: item.base,
                requireExistingCodeSpans: false
            )
            if String(linked.characters) != String(parsed.characters) {
                fputs("FAIL: autolinkedLocalPaths mutated text for \(item.source)\n", stderr)
                exit(1)
            }
            var runs: [AutolinkRunRow] = []
            for run in linked.runs {
                guard let url = run.link else { continue }
                let text = String(linked[run.range].characters)
                let isCode = (run.inlinePresentationIntent ?? []).contains(.code)
                let resolved = MarkdownLinkTarget.resolve(url, base: item.base)
                let row = resolveRow(resolved, label: "\(item.source) -> \(text)")
                runs.append(AutolinkRunRow(text: text, isCode: isCode, kind: row.kind, value: row.value))
            }
            autolinkRows.append(runs)
        }

        var existenceRows: [[AutolinkRunRow]] = []
        for item in input.existenceCases {
            let parsed = parseInlineMarkdown(item.source)
            let linked = MarkdownLinkTarget.autolinkedLocalPaths(
                parsed,
                base: item.base,
                requireExistingCodeSpans: true
            )
            if String(linked.characters) != String(parsed.characters) {
                fputs("FAIL: existence autolinkedLocalPaths mutated text for \(item.source)\n", stderr)
                exit(1)
            }
            existenceRows.append(collectAutolinkRows(linked, base: item.base, label: item.source))
        }

        var contextRows: [[[AutolinkRunRow]]] = []
        for item in input.contextCases {
            var contextDirectories: [String] = []
            var paragraphs: [[AutolinkRunRow]] = []
            for source in item.paragraphs {
                let parsed = parseInlineMarkdown(source)
                let linked = MarkdownLinkTarget.autolinkedLocalPaths(
                    parsed,
                    base: item.base,
                    requireExistingCodeSpans: true,
                    contextDirectories: &contextDirectories
                )
                if String(linked.characters) != String(parsed.characters) {
                    fputs("FAIL: context autolinkedLocalPaths mutated text for \(source)\n", stderr)
                    exit(1)
                }
                paragraphs.append(collectAutolinkRows(linked, base: item.base, label: source))
            }
            contextRows.append(paragraphs)
        }

        // Finding 1: CodePathProbe detects both file creation and deletion after initial render.
        let probeBase = FileManager.default.temporaryDirectory
            .appendingPathComponent("tivano-probe-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: probeBase, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: probeBase) }
        let dynamicFile = probeBase.appendingPathComponent("generated.html")
        let probeMarkdown = parseInlineMarkdown("Preview: `generated.html`")
        var missingCtx: [String] = []
        var missingProbes: [MarkdownLinkTarget.CodePathProbe] = []
        let beforeCreate = MarkdownLinkTarget.autolinkedLocalPaths(
            probeMarkdown,
            base: probeBase.path,
            requireExistingCodeSpans: true,
            contextDirectories: &missingCtx,
            probes: &missingProbes
        )
        if beforeCreate.runs.contains(where: { $0.link != nil }) {
            fputs("FAIL: nonexistent generated.html must not be linked before creation\n", stderr)
            exit(1)
        }
        if missingProbes.isEmpty || !MarkdownLinkTarget.areProbesValid(missingProbes) {
            fputs("FAIL: missing probe should be valid before file creation\n", stderr)
            exit(1)
        }
        try Data("<html></html>".utf8).write(to: dynamicFile)
        if MarkdownLinkTarget.areProbesValid(missingProbes) {
            fputs("FAIL: missing probe must invalidate once generated.html is created\n", stderr)
            exit(1)
        }
        var createdCtx: [String] = []
        var createdProbes: [MarkdownLinkTarget.CodePathProbe] = []
        let afterCreate = MarkdownLinkTarget.autolinkedLocalPaths(
            probeMarkdown,
            base: probeBase.path,
            requireExistingCodeSpans: true,
            contextDirectories: &createdCtx,
            probes: &createdProbes
        )
        if !afterCreate.runs.contains(where: { $0.link != nil }) {
            fputs("FAIL: generated.html must link once created\n", stderr)
            exit(1)
        }
        if createdProbes.isEmpty || !MarkdownLinkTarget.areProbesValid(createdProbes) {
            fputs("FAIL: existing probe should be valid while generated.html exists\n", stderr)
            exit(1)
        }
        try FileManager.default.removeItem(at: dynamicFile)
        if MarkdownLinkTarget.areProbesValid(createdProbes) {
            fputs("FAIL: existing probe must invalidate once generated.html is deleted\n", stderr)
            exit(1)
        }

        // Finding 2: collectResolvedDirectories propagates directory context from paragraph to sibling list block.
        let siblingGallery = probeBase.appendingPathComponent("gallery")
        try FileManager.default.createDirectory(at: siblingGallery, withIntermediateDirectories: true)
        let siblingIndex = siblingGallery.appendingPathComponent("index.html")
        let siblingReview = siblingGallery.appendingPathComponent("review-round2.html")
        try Data("<html>index</html>".utf8).write(to: siblingIndex)
        try Data("<html>review</html>".utf8).write(to: siblingReview)
        var streamedDirs: [String] = []
        MarkdownLinkTarget.collectResolvedDirectories(
            in: "入口是 `gallery/index.html`。",
            base: probeBase.path,
            into: &streamedDirs
        )
        var listProbes: [MarkdownLinkTarget.CodePathProbe] = []
        let listItem = MarkdownLinkTarget.autolinkedLocalPaths(
            parseInlineMarkdown("单张对比见 `review-round2.html`"),
            base: probeBase.path,
            requireExistingCodeSpans: true,
            contextDirectories: &streamedDirs,
            probes: &listProbes
        )
        let listLinks = listItem.runs.compactMap(\.link)
        if listLinks.count != 1 || listLinks[0].standardizedFileURL.resolvingSymlinksInPath().path != siblingReview.standardizedFileURL.resolvingSymlinksInPath().path {
            fputs("FAIL: collectResolvedDirectories did not link bare filename in separate list block: \(listLinks)\n", stderr)
            exit(1)
        }

        var bareLinkRows: [[BareLinkRow]] = []
        for source in input.bareLinkSources {
            let parsed = parseInlineMarkdown(source)
            let linked = MarkdownLinkTarget.endingBareLinksAtPunctuation(parsed, source: source)
            if String(linked.characters) != String(parsed.characters) {
                fputs("FAIL: endingBareLinksAtPunctuation mutated text for \(source)\n", stderr)
                exit(1)
            }
            bareLinkRows.append(linked.runs.compactMap { run in
                guard let url = run.link else { return nil }
                let text = String(linked[run.range].characters)
                return BareLinkRow(text: text, url: url.absoluteString,
                                   shortened: RichLinkProduction.isBareDisplay(text, url: url))
            })
        }

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let encoded = try encoder.encode(CheckOutput(
            resolve: resolveRows,
            autolink: autolinkRows,
            worktreeResolve: worktreeResolveRows,
            existence: existenceRows,
            context: contextRows,
            bareLinks: bareLinkRows
        ))
        print(String(decoding: encoded, as: UTF8.self))
    }
}
'''


def fail(message: str) -> None:
    print(f'FAIL: {message}', file=sys.stderr)
    raise SystemExit(1)


def canonical_path(path: str) -> str:
    return os.path.realpath(path) if os.path.isabs(path) else path


def has_dot_segments(path: str) -> bool:
    parts = path.split('/')
    return '.' in parts or '..' in parts


def read_source(path: Path) -> str:
    if not path.is_file():
        fail(f'missing source file: {path.relative_to(ROOT)}')
    return path.read_text(encoding='utf-8')


def strip_swift_comments(source: str) -> str:
    out = list(source)
    i = 0
    length = len(source)
    stack: list[tuple[str, int]] = []

    def blank(start: int, end: int) -> None:
        for position in range(start, end):
            if out[position] != '\n':
                out[position] = ' '

    while i < length:
        ch = source[i]
        nxt = source[i + 1] if i + 1 < length else ''
        top = stack[-1][0] if stack else 'code'
        if top in ('code', 'interp'):
            if ch == '/' and nxt == '/':
                start = i
                i += 2
                while i < length and source[i] != '\n':
                    i += 1
                blank(start, i)
                continue
            if ch == '/' and nxt == '*':
                start = i
                depth = 1
                i += 2
                while i < length and depth > 0:
                    if source.startswith('/*', i):
                        depth += 1
                        i += 2
                    elif source.startswith('*/', i):
                        depth -= 1
                        i += 2
                    else:
                        i += 1
                blank(start, i)
                continue
            if ch == '#':
                hashes = 0
                while i + hashes < length and source[i + hashes] == '#':
                    hashes += 1
                if source.startswith('"""', i + hashes):
                    stack.append(('multiline', hashes))
                    i += hashes + 3
                    continue
                if i + hashes < length and source[i + hashes] == '"':
                    stack.append(('string', hashes))
                    i += hashes + 1
                    continue
            if source.startswith('"""', i):
                stack.append(('multiline', 0))
                i += 3
                continue
            if ch == '"':
                stack.append(('string', 0))
                i += 1
                continue
            if top == 'interp':
                if ch == '(':
                    stack[-1] = ('interp', stack[-1][1] + 1)
                elif ch == ')':
                    if stack[-1][1] == 0:
                        stack.pop()
                    else:
                        stack[-1] = ('interp', stack[-1][1] - 1)
            i += 1
            continue
        hashes = stack[-1][1]
        escape = '\\' + '#' * hashes
        if source.startswith(escape + '(', i):
            stack.append(('interp', 0))
            i += len(escape) + 1
            continue
        if source.startswith(escape, i):
            i += len(escape) + 1
            continue
        closing = ('"""' if top == 'multiline' else '"') + '#' * hashes
        if source.startswith(closing, i):
            stack.pop()
            i += len(closing)
            continue
        i += 1
    return ''.join(out)


def swift_block(masked: str, open_index: int, label: str) -> str:
    if open_index < 0 or open_index >= len(masked) or masked[open_index] != '{':
        fail(f'{label}: expected opening brace')
    depth = 0
    for index in range(open_index, len(masked)):
        if masked[index] == '{':
            depth += 1
        elif masked[index] == '}':
            depth -= 1
            if depth == 0:
                return masked[open_index:index + 1]
    fail(f'{label}: unbalanced braces')


def swift_parenthesized(masked: str, open_index: int, label: str) -> str:
    if open_index < 0 or open_index >= len(masked) or masked[open_index] != '(':
        fail(f'{label}: expected opening parenthesis')
    depth = 0
    for index in range(open_index, len(masked)):
        if masked[index] == '(':
            depth += 1
        elif masked[index] == ')':
            depth -= 1
            if depth == 0:
                return masked[open_index + 1:index]
    fail(f'{label}: unbalanced parentheses')


def clicked_on_link_bodies(source: str, label: str) -> list[str]:
    pattern = r'\bfunc\s+textView\s*\([^)]*clickedOnLink[^)]*\)\s*->\s*Bool\s*\{'
    matches = list(re.finditer(pattern, source))
    if not matches:
        fail(f'{label}: missing clickedOnLink delegate')
    return [swift_block(source, match.end() - 1, f'{label} clickedOnLink') for match in matches]


def production_is_bare_display() -> str:
    source = read_source(MARKDOWN_VIEW)
    masked = strip_swift_comments(source)
    matches = list(re.finditer(r'\bstatic\s+func\s+isBareDisplay\s*\([^)]*\)\s*->\s*Bool\s*\{', masked))
    if len(matches) != 1:
        fail(f'MarkdownView.swift: expected one isBareDisplay, found {len(matches)}')
    # The body holds a brace inside a string, so it ends at the member's own closing indent.
    end = masked.find('\n    }\n', matches[0].end())
    if end < 0:
        fail('MarkdownView.swift: isBareDisplay has no closing brace')
    return masked[matches[0].start():end] + '\n    }'


def check_source_guards() -> None:
    link_paragraph = strip_swift_comments(read_source(LINK_PARAGRAPH))
    prose_run = strip_swift_comments(read_source(PROSE_RUN))
    link_popover = strip_swift_comments(read_source(LINK_POPOVER))
    markdown_view = strip_swift_comments(read_source(MARKDOWN_VIEW))

    if not re.search(
            r'autolinkedLocalPaths\(\s*MarkdownLinkTarget\.endingBareLinksAtPunctuation\(parsed,\s*source:\s*source\)', markdown_view):
        fail('MarkdownView.swift baseAttributed must end bare links at full-width punctuation')

    if not re.search(r'\bLinkPopover\.shared\.showMissing\s*\(', link_paragraph):
        fail('LinkParagraphView.swift must call LinkPopover.shared.showMissing')
    if not any('anchorView' in body and 'anchorRect' in body
               for body in clicked_on_link_bodies(link_paragraph, 'LinkParagraphView.swift')):
        fail('LinkParagraphView.swift clickedOnLink must pass anchorView and anchorRect')

    prepare_calls = list(re.finditer(r'\bProseRunRepresentable\.prepare\s*\(', prose_run))
    if not prepare_calls:
        fail('ProseRunView.swift: missing ProseRunRepresentable.prepare call')
    if not any(re.search(r'\blinkBase\s*:', swift_parenthesized(
            prose_run, match.end() - 1, 'ProseRunView ProseRunRepresentable.prepare'))
            for match in prepare_calls):
        fail('ProseRunView.swift must pass linkBase into ProseRunRepresentable.prepare')
    prepare_signature = re.search(r'\bfunc\s+prepare\s*\(', prose_run)
    if prepare_signature is None or not re.search(
            r'\blinkBase\s*:', swift_parenthesized(
                prose_run, prepare_signature.end() - 1, 'ProseRunRepresentable.prepare signature')):
        fail('ProseRunView.swift ProseRunRepresentable.prepare must accept linkBase')
    if not any('anchorView' in body and 'anchorRect' in body
               for body in clicked_on_link_bodies(prose_run, 'ProseRunView.swift')):
        fail('ProseRunView.swift clickedOnLink must pass anchorView and anchorRect')

    if not re.search(r'\bfunc\s+showMissing\s*\(', link_popover):
        fail('LinkPopover.swift must implement showMissing')
    if not re.search(r'\bcase\s+\.missing\b', link_popover):
        fail('LinkPopover.swift must handle .missing')
    for title in ('File not found', 'Copy Path', 'Open Parent Folder'):
        if f'"{title}"' not in link_popover:
            fail(f'LinkPopover.swift missing {title!r}')
    if re.search(r'\blayoutSubtreeIfNeeded\b', link_popover):
        fail('LinkPopover.swift must not call layoutSubtreeIfNeeded')

    pretty_signature = re.search(r'\bfunc\s+prettyAttributed\s*\(', markdown_view)
    if pretty_signature is None or not re.search(
            r'\blinkBase\s*:', swift_parenthesized(
                markdown_view, pretty_signature.end() - 1, 'RichLink.prettyAttributed signature')):
        fail('MarkdownView.swift RichLink.prettyAttributed must accept linkBase')
    pretty_calls = list(re.finditer(r'\bRichLink\.prettyAttributed\s*\(', markdown_view))
    if not any(re.search(r'\blinkBase\s*:', swift_parenthesized(
            markdown_view, match.end() - 1, 'RichLink.prettyAttributed call'))
            for match in pretty_calls):
        fail('MarkdownView.swift must plumb linkBase into RichLink.prettyAttributed')

    # Finding 1: cache probe validation across MarkdownView, LinkParagraphView, and ProseRunView.
    for label, src in (
        ('MarkdownView.swift', markdown_view),
        ('LinkParagraphView.swift', link_paragraph),
        ('ProseRunView.swift', prose_run),
    ):
        if not re.search(r'\bMarkdownLinkTarget\.areProbesValid\s*\(', src):
            fail(f'{label} must validate CodePathProbe entries on cached link lookups')

    # Finding 2: streaming segments propagate contextDirectories into StreamingProseRunView and MarkdownBlockView.
    if not re.search(r'\bstreamingSegmentContextDirectories\s*\(', markdown_view):
        fail('MarkdownView.swift must compute streamingSegmentContextDirectories across streaming segments')
    if not re.search(r'\bStreamingProseRunView\s*\([^)]*contextDirectories\s*:', markdown_view, re.S):
        fail('MarkdownView.swift must pass contextDirectories to StreamingProseRunView')
    if not re.search(r'\bMarkdownBlockView\s*\([^)]*contextDirectories\s*:', markdown_view, re.S):
        fail('MarkdownView.swift must pass contextDirectories to MarkdownBlockView')

    # Finding 3: anchorless openURL missing links fall back to window pointer anchor popover.
    if not re.search(r'\bfunc\s+fallbackAnchor\s*\(', link_paragraph):
        fail('LinkParagraphView.swift MarkdownLinkOpener must provide fallbackAnchor() for anchorless missing links')
    if not re.search(r'\belse\s+if\s+let\s+fallback\s*=\s*fallbackAnchor\s*\(\)', link_paragraph):
        fail('LinkParagraphView.swift MarkdownLinkOpener.open must show LinkPopover via fallbackAnchor()')


def check_resolved_row(label: str, actual: object, expected_kind: str, expected_value: str) -> None:
    if not isinstance(actual, dict):
        fail(f'{label}: malformed output {actual!r}')
    actual_kind = actual.get('kind')
    actual_value = actual.get('value')
    if not isinstance(actual_kind, str) or not isinstance(actual_value, str):
        fail(f'{label}: malformed output {actual!r}')
    if actual_kind != expected_kind:
        fail(
            f'{label}: expected {expected_kind}({expected_value!r}), '
            f'got {actual_kind}({actual_value!r})'
        )
    if expected_kind in ('file', 'missing'):
        if not has_dot_segments(expected_value) and has_dot_segments(actual_value):
            fail(f'{label}: unstandardized dot segments in {actual_kind}({actual_value!r})')
        if canonical_path(actual_value) != canonical_path(expected_value):
            fail(
                f'{label}: expected {expected_kind}({canonical_path(expected_value)!r}), '
                f'got {actual_kind}({canonical_path(actual_value)!r}) (raw: {actual_value!r})'
            )
    elif actual_value != expected_value:
        fail(
            f'{label}: expected web({expected_value!r}), '
            f'got web({actual_value!r})'
        )


def check_autolink_runs(label: str, expected_runs: list, actual_runs: object) -> None:
    if not isinstance(actual_runs, list) or len(actual_runs) != len(expected_runs):
        fail(
            f'{label}: expected {len(expected_runs)} links '
            f'{expected_runs!r}, got {actual_runs!r}'
        )
    for run_index, (expected_run, actual_run) in enumerate(zip(expected_runs, actual_runs)):
        if not isinstance(actual_run, dict):
            fail(f'{label} run {run_index}: malformed output {actual_run!r}')
        if actual_run.get('text') != expected_run['text'] or actual_run.get('isCode') != expected_run['isCode']:
            fail(f'{label} run {run_index}: expected {expected_run!r}, got {actual_run!r}')
        check_resolved_row(
            f'{label} run {run_index}',
            actual_run,
            expected_run['kind'],
            expected_run['value'],
        )


def main() -> None:
    if not TARGET.is_file():
        fail(f'missing source file: {TARGET.relative_to(ROOT)}')
    check_source_guards()

    with tempfile.TemporaryDirectory(prefix='tivano-markdown-links-') as temp:
        directory = Path(temp)
        base = directory / 'base'
        report = base / 'out' / 'report.pdf'
        notes_dir = base / 'notes dir'
        swift_file = base / 'src' / 'a.swift'
        space_file = base / 'My File.md'
        nope = base / 'out' / 'nope.pdf'
        shot = base / 'shot.png'
        space_video = base / 'My Video.mov'
        promo_video = base / 'promo' / 'renders' / 'cut.mp4'
        preview_html = base / 'docs' / 'preview' / 'index.html'
        cjk_doc = base / 'Docs' / '产品' / '欢迎.md'

        report.parent.mkdir(parents=True)
        report.write_bytes(b'%PDF-1.4\n')
        notes_dir.mkdir(parents=True)
        swift_file.parent.mkdir(parents=True)
        swift_file.write_text('let a = 1\n', encoding='utf-8')
        root_swift = base / 'Foo.swift'
        root_swift.write_text('let b = 2\n', encoding='utf-8')
        space_file.write_text('# My File\n', encoding='utf-8')
        shot.write_bytes(b'\x89PNG\r\n\x1a\n')
        space_video.write_bytes(b'ftypqt  ')
        promo_video.parent.mkdir(parents=True)
        promo_video.write_bytes(b'ftypisom')
        preview_html.parent.mkdir(parents=True)
        preview_html.write_text('<!doctype html>\n', encoding='utf-8')
        cjk_doc.parent.mkdir(parents=True)
        cjk_doc.write_text('# 欢迎\n', encoding='utf-8')

        wrapper = directory / 'wrapper'
        hushwood = wrapper / 'hushwood-studio'
        gallery = wrapper / 'private-artifacts' / 'gallery'
        gallery_index = gallery / 'index.html'
        review_round2 = gallery / 'review-round2.html'
        orphan = wrapper / 'orphan.html'
        empty_dir = directory / 'empty-existence'

        wt_wrapper = directory / 'wt-wrapper'
        repo_gitdir = wt_wrapper / 'repo' / '.git' / 'worktrees' / 'wt1'
        wt_shot = wt_wrapper / 'private-artifacts' / 'wt-shot.png'
        wt1 = directory / 'worktrees' / 'wt1'

        base_str = str(base)
        cases = [
            {
                'label': 'out/report.pdf with base',
                'url': 'out/report.pdf',
                'base': base_str,
                'expected': ('file', str(report)),
            },
            {
                'label': './out/../out/report.pdf with base',
                'url': './out/../out/report.pdf',
                'base': base_str,
                'expected': ('file', str(report)),
            },
            {
                'label': 'My%20File.md with base',
                'url': 'My%20File.md',
                'base': base_str,
                'expected': ('file', str(space_file)),
            },
            {
                'label': 'src/a.swift:12 with base',
                'url': 'src/a.swift:12',
                'base': base_str,
                'expected': ('file', str(swift_file)),
            },
            {
                'label': 'src/a.swift:12:3 with base',
                'url': 'src/a.swift:12:3',
                'base': base_str,
                'expected': ('file', str(swift_file)),
            },
            {
                'label': 'Foo.swift:12 with base (parsed as scheme Foo.swift)',
                'url': 'Foo.swift:12',
                'base': base_str,
                'expected': ('file', str(root_swift)),
            },
            {
                'label': 'Foo.swift:12:3 with base (parsed as scheme Foo.swift)',
                'url': 'Foo.swift:12:3',
                'base': base_str,
                'expected': ('file', str(root_swift)),
            },
            {
                'label': 'notes%20dir:3 with base (directory not stripped)',
                'url': 'notes%20dir:3',
                'base': base_str,
                'expected': ('missing', str(base / 'notes dir:3')),
            },
            {
                'label': 'notes%20dir with base (directory opens)',
                'url': 'notes%20dir',
                'base': base_str,
                'expected': ('file', str(notes_dir)),
            },
            {
                'label': 'out/report.pdf#page=2 with base',
                'url': 'out/report.pdf#page=2',
                'base': base_str,
                'expected': ('file', str(report)),
            },
            {
                'label': 'out/report.pdf?download=1#page=2 with base',
                'url': 'out/report.pdf?download=1#page=2',
                'base': base_str,
                'expected': ('file', str(report)),
            },
            {
                'label': 'absolute path of report.pdf',
                'url': quote(str(report), safe='/'),
                'base': base_str,
                'expected': ('file', str(report)),
            },
            {
                'label': 'file:// URL of report.pdf',
                'url': report.as_uri(),
                'base': base_str,
                'expected': ('file', str(report)),
            },
            {
                'label': 'out/report.pdf with base nil',
                'url': 'out/report.pdf',
                'base': None,
                'expected': ('missing', 'out/report.pdf'),
            },
            {
                'label': 'out/report.pdf with empty base',
                'url': 'out/report.pdf',
                'base': '',
                'expected': ('missing', 'out/report.pdf'),
            },
            {
                'label': 'out/nope.pdf with base',
                'url': 'out/nope.pdf',
                'base': base_str,
                'expected': ('missing', str(nope)),
            },
            {
                'label': 'out/nope.pdf:7 with base',
                'url': 'out/nope.pdf:7',
                'base': base_str,
                'expected': ('missing', str(base / 'out' / 'nope.pdf:7')),
            },
            {
                'label': 'https://example.com/a unchanged',
                'url': 'https://example.com/a',
                'base': base_str,
                'expected': ('web', 'https://example.com/a'),
            },
            {
                'label': 'mailto:a@b.c unchanged',
                'url': 'mailto:a@b.c',
                'base': base_str,
                'expected': ('web', 'mailto:a@b.c'),
            },
            {
                'label': '//example.com/a with host unchanged',
                'url': '//example.com/a',
                'base': base_str,
                'expected': ('web', '//example.com/a'),
            },
        ]

        synthetic_shot = '/Users/tivano-check-nonexistent/shot.png'
        synthetic_video = '/Users/tivano-check-nonexistent/My Video.mov'
        tilde_shot = '~/tivano-check-nonexistent/shot.png'
        autolink_cases = [
            {
                'label': 'prose /Users/.../shot.png after CJK text with trailing Chinese punctuation',
                'source': f'保存在{synthetic_shot}，请查看',
                'parseMarkdown': True,
                'base': base_str,
                'expected': [
                    {'text': synthetic_shot, 'isCode': False, 'kind': 'missing', 'value': synthetic_shot},
                ],
            },
            {
                'label': 'prose existing rooted shot.png after CJK text with trailing Chinese punctuation',
                'source': f'保存在{shot}，请查看',
                'parseMarkdown': True,
                'base': base_str,
                'expected': [
                    {'text': str(shot), 'isCode': False, 'kind': 'file', 'value': str(shot)},
                ],
            },
            {
                'label': 'inline code promo/renders/cut.mp4',
                'source': '成片在 `promo/renders/cut.mp4` 中',
                'parseMarkdown': True,
                'base': base_str,
                'expected': [
                    {'text': 'promo/renders/cut.mp4', 'isCode': True, 'kind': 'file', 'value': str(promo_video)},
                ],
            },
            {
                'label': 'inline code /Users/.../My Video.mov with spaces',
                'source': f'导出到 `{synthetic_video}` 完成',
                'parseMarkdown': True,
                'base': base_str,
                'expected': [
                    {'text': synthetic_video, 'isCode': True, 'kind': 'missing', 'value': synthetic_video},
                ],
            },
            {
                'label': 'inline code existing rooted My Video.mov with spaces',
                'source': f'导出到 `{space_video}` 完成',
                'parseMarkdown': True,
                'base': base_str,
                'expected': [
                    {'text': str(space_video), 'isCode': True, 'kind': 'file', 'value': str(space_video)},
                ],
            },
            {
                'label': 'prose relative docs/preview/index.html',
                'source': '打开 docs/preview/index.html，检查预览。',
                'parseMarkdown': True,
                'base': base_str,
                'expected': [
                    {'text': 'docs/preview/index.html', 'isCode': False, 'kind': 'file', 'value': str(preview_html)},
                ],
            },
            {
                'label': 'prose CJK relative path Docs/产品/欢迎.md',
                'source': '详见 Docs/产品/欢迎.md。',
                'parseMarkdown': True,
                'base': base_str,
                'expected': [
                    {'text': 'Docs/产品/欢迎.md', 'isCode': False, 'kind': 'file', 'value': str(cjk_doc)},
                ],
            },
            {
                'label': 'inline code CJK relative path Docs/产品/欢迎.md',
                'source': '查看 `Docs/产品/欢迎.md` 文档',
                'parseMarkdown': True,
                'base': base_str,
                'expected': [
                    {'text': 'Docs/产品/欢迎.md', 'isCode': True, 'kind': 'file', 'value': str(cjk_doc)},
                ],
            },
            {
                'label': 'inline code Foo.swift:12',
                'source': '错误在 `Foo.swift:12` 这一行',
                'parseMarkdown': True,
                'base': base_str,
                'expected': [
                    {'text': 'Foo.swift:12', 'isCode': True, 'kind': 'file', 'value': str(root_swift)},
                ],
            },
            {
                'label': 'prose tilde path expands through resolve',
                'source': f'保存在 {tilde_shot}，请查看',
                'parseMarkdown': True,
                'base': base_str,
                'expected': [
                    {'text': tilde_shot, 'isCode': False, 'kind': 'missing', 'value': os.path.expanduser(tilde_shot)},
                ],
            },
            {
                'label': 'prose bare localhost and 127.0.0.1 URLs',
                'source': '访问 http://localhost:3000/preview，或者 http://127.0.0.1:8080/app。',
                'parseMarkdown': False,
                'base': base_str,
                'expected': [
                    {'text': 'http://localhost:3000/preview', 'isCode': False, 'kind': 'web', 'value': 'http://localhost:3000/preview'},
                    {'text': 'http://127.0.0.1:8080/app', 'isCode': False, 'kind': 'web', 'value': 'http://127.0.0.1:8080/app'},
                ],
            },
            {
                'label': 'no false positive on unlinked https://example.com/a/b.png in prose',
                'source': 'https://example.com/a/b.png',
                'parseMarkdown': False,
                'base': base_str,
                'expected': [],
            },
            {
                'label': 'no false positive on https://example.com/a/b.png in inline code',
                'source': '`https://example.com/a/b.png`',
                'parseMarkdown': True,
                'base': base_str,
                'expected': [],
            },
            {
                'label': 'no false positive on and/or and CI/CD in prose',
                'source': 'Use and/or for CI/CD pipelines.',
                'parseMarkdown': True,
                'base': base_str,
                'expected': [],
            },
            {
                'label': 'no false positive on and/or and CI/CD in inline code',
                'source': '`and/or` and `CI/CD`',
                'parseMarkdown': True,
                'base': base_str,
                'expected': [],
            },
            {
                'label': 'no false positive on shell snippet ls -la out.png | head in prose',
                'source': 'Run ls -la out.png | head to inspect.',
                'parseMarkdown': True,
                'base': base_str,
                'expected': [],
            },
            {
                'label': 'no false positive on shell snippet ls -la out.png | head in inline code',
                'source': 'Run `ls -la out.png | head` to inspect.',
                'parseMarkdown': True,
                'base': base_str,
                'expected': [],
            },
        ]

        hushwood.mkdir(parents=True)
        gallery.mkdir(parents=True)
        gallery_index.write_text('<!doctype html>\n', encoding='utf-8')
        review_round2.write_text('<!doctype html>\n', encoding='utf-8')
        orphan.write_text('<!doctype html>\n', encoding='utf-8')
        empty_dir.mkdir(parents=True)
        repo_gitdir.mkdir(parents=True)
        (repo_gitdir / 'commondir').write_text('../..', encoding='utf-8')
        wt_shot.parent.mkdir(parents=True)
        wt_shot.write_bytes(b'\x89PNG\r\n\x1a\n')
        wt1.mkdir(parents=True)
        (wt1 / '.git').write_text(f'gitdir: {repo_gitdir}', encoding='utf-8')

        worktree_resolve_cases = [
            {
                'label': 'sibling parent-dir fallback',
                'url': 'private-artifacts/gallery/index.html',
                'base': str(hushwood),
                'expected': ('file', str(gallery_index)),
            },
            {
                'label': 'wrapper-prefixed fallback',
                'url': 'wrapper/private-artifacts/gallery/index.html',
                'base': str(hushwood),
                'expected': ('file', str(gallery_index)),
            },
            {
                'label': 'bare filename does not escape base to parent',
                'url': 'orphan.html',
                'base': str(hushwood),
                'expected': ('missing', str(hushwood / 'orphan.html')),
            },
            {
                'label': 'worktree sibling artifact fallback',
                'url': 'private-artifacts/wt-shot.png',
                'base': str(wt1),
                'expected': ('file', str(wt_shot)),
            },
            {
                'label': 'worktree parent artifact fallback',
                'url': '../private-artifacts/wt-shot.png',
                'base': str(wt1),
                'expected': ('file', str(wt_shot)),
            },
        ]

        existence_autolink_cases = [
            {
                'label': 'nonexistent bare inline code filenames are not linked',
                'source': 'See `verify.py` and `ghost.html`',
                'base': str(empty_dir),
                'expected': [],
            },
            {
                'label': 'screenshot inline code paths share sibling gallery directory',
                'source': '画廊入口是 `private-artifacts/gallery/index.html`，单张对比在同目录的 `review-round2.html`。',
                'base': str(hushwood),
                'expected': [
                    {'text': 'private-artifacts/gallery/index.html', 'isCode': True, 'kind': 'file', 'value': str(gallery_index)},
                    {'text': 'review-round2.html', 'isCode': True, 'kind': 'file', 'value': str(review_round2)},
                ],
            },
            {
                'label': 'existing bare inline code filename Foo.swift:12',
                'source': '错误在 `Foo.swift:12`',
                'base': base_str,
                'expected': [
                    {'text': 'Foo.swift:12', 'isCode': True, 'kind': 'file', 'value': str(root_swift)},
                ],
            },
            {
                'label': 'explicit markdown link to missing file stays linked',
                'source': '[Moved](file:///Users/tivano-check-nonexistent/moved.swift)',
                'base': base_str,
                'expected': [
                    {'text': 'Moved', 'isCode': False, 'kind': 'missing', 'value': '/Users/tivano-check-nonexistent/moved.swift'},
                ],
            },
        ]

        existence_context_cases = [
            {
                'label': 'cross-paragraph contextDirectories carries gallery directory',
                'paragraphs': [
                    '入口是 `private-artifacts/gallery/index.html`。',
                    '单张对比见 `review-round2.html`。',
                ],
                'base': str(hushwood),
                'expected': [
                    [
                        {'text': 'private-artifacts/gallery/index.html', 'isCode': True, 'kind': 'file', 'value': str(gallery_index)},
                    ],
                    [
                        {'text': 'review-round2.html', 'isCode': True, 'kind': 'file', 'value': str(review_round2)},
                    ],
                ],
            },
        ]

        # Issue #74: the words after a URL and a full-width comma went into the link, and the
        # link's short title then hid them. Each link is (text, url, shortened).
        bare_link_cases = [
            ('需要去他们的网站 https://gaming.scyrox.net/#settings/performance，能不能做一个菜单栏应用，可以直接显示电量',
             [('https://gaming.scyrox.net/#settings/performance',
               'https://gaming.scyrox.net/#settings/performance', True)]),
            ('看 https://a.com，再说', [('https://a.com', 'https://a.com', True)]),
            ('https://a.com/x，https://b.com/y。好',
             [('https://a.com/x', 'https://a.com/x', True), ('https://b.com/y', 'https://b.com/y', True)]),
            ('看 www.a.com/x、继续', [('www.a.com/x', 'http://www.a.com/x', False)]),
            # No punctuation to end at: the link keeps every word on screen.
            ('看 https://a.com/x然后继续',
             [('https://a.com/x然后继续', 'https://a.com/x' + quote('然后继续'), False)]),
            ('[说明，在此](https://a.com/x)', [('说明，在此', 'https://a.com/x', False)]),
            ('[https://a.com/x，y](https://b.com)', [('https://a.com/x，y', 'https://b.com', False)]),
            # Written out by the author, so the whole address stays the link.
            ('[https://a.com/x，y](https://a.com/x，y)',
             [('https://a.com/x，y', 'https://a.com/x' + quote('，y'), False)]),
            ('<https://a.com/x，y>', [('https://a.com/x，y', 'https://a.com/x' + quote('，y'), False)]),
            ('see https://a.com/x, then go', [('https://a.com/x', 'https://a.com/x', True)]),
        ]

        checks_swift = directory / 'Checks.swift'
        cases_json = directory / 'cases.json'
        binary = directory / 'checks'
        checks_swift.write_text(
            SWIFT_MAIN.replace('__IS_BARE_DISPLAY__', production_is_bare_display()), encoding='utf-8')
        cases_json.write_text(
            json.dumps({
                'resolveCases': [{'url': c['url'], 'base': c['base']} for c in cases],
                'autolinkCases': [
                    {'source': c['source'], 'parseMarkdown': c['parseMarkdown'], 'base': c['base']}
                    for c in autolink_cases
                ],
                'worktreeResolveCases': [
                    {'url': c['url'], 'base': c['base']} for c in worktree_resolve_cases
                ],
                'existenceCases': [
                    {'source': c['source'], 'base': c['base']} for c in existence_autolink_cases
                ],
                'contextCases': [
                    {'paragraphs': c['paragraphs'], 'base': c['base']}
                    for c in existence_context_cases
                ],
                'bareLinkSources': [source for source, _ in bare_link_cases],
            }),
            encoding='utf-8',
        )

        try:
            build = subprocess.run(
                [
                    'xcrun', 'swiftc', '-swift-version', '5', '-parse-as-library',
                    str(TARGET), str(checks_swift), '-o', str(binary),
                ],
                capture_output=True,
                text=True,
                timeout=120,
            )
        except (OSError, subprocess.SubprocessError) as error:
            fail(f'failed to invoke swiftc: {error}')
        if build.returncode != 0:
            detail = (build.stderr or build.stdout).strip()
            fail(f'failed to compile {TARGET.relative_to(ROOT)} (exit {build.returncode}):\n{detail}')

        try:
            run = subprocess.run(
                [str(binary), str(cases_json)],
                capture_output=True,
                text=True,
                timeout=30,
            )
        except (OSError, subprocess.SubprocessError) as error:
            fail(f'failed to execute compiled check binary: {error}')
        if run.returncode != 0:
            detail = (run.stderr or run.stdout).strip()
            fail(f'check binary failed (exit {run.returncode}):\n{detail}')

        try:
            payload = json.loads(run.stdout)
        except json.JSONDecodeError as error:
            fail(f'invalid JSON output {run.stdout!r}: {error}')

        resolve_rows = payload.get('resolve')
        autolink_rows = payload.get('autolink')
        if not isinstance(resolve_rows, list) or len(resolve_rows) != len(cases):
            fail(f'expected {len(cases)} resolve results, got {resolve_rows!r}')
        if not isinstance(autolink_rows, list) or len(autolink_rows) != len(autolink_cases):
            fail(f'expected {len(autolink_cases)} autolink results, got {autolink_rows!r}')

        for index, (case, actual) in enumerate(zip(cases, resolve_rows)):
            actual_kind = actual.get('kind')
            actual_value = actual.get('value')
            if not isinstance(actual_kind, str) or not isinstance(actual_value, str):
                fail(f"case {index} ({case['label']}): malformed output {actual!r}")

            expected_kind, expected_value = case['expected']
            if actual_kind != expected_kind:
                fail(
                    f"case {index} ({case['label']}): expected {expected_kind}({expected_value!r}), "
                    f"got {actual_kind}({actual_value!r})"
                )
            if expected_kind in ('file', 'missing'):
                if not has_dot_segments(expected_value) and has_dot_segments(actual_value):
                    fail(
                        f"case {index} ({case['label']}): unstandardized dot segments in "
                        f"{actual_kind}({actual_value!r})"
                    )
                if canonical_path(actual_value) != canonical_path(expected_value):
                    fail(
                        f"case {index} ({case['label']}): expected {expected_kind}({canonical_path(expected_value)!r}), "
                        f"got {actual_kind}({canonical_path(actual_value)!r}) (raw: {actual_value!r})"
                    )
            elif actual_value != expected_value:
                fail(
                    f"case {index} ({case['label']}): expected web({expected_value!r}), "
                    f"got web({actual_value!r})"
                )

        for index, (case, actual_runs) in enumerate(zip(autolink_cases, autolink_rows)):
            expected_runs = case['expected']
            if not isinstance(actual_runs, list) or len(actual_runs) != len(expected_runs):
                fail(
                    f"autolink case {index} ({case['label']}): expected {len(expected_runs)} links "
                    f"{expected_runs!r}, got {actual_runs!r}"
                )
            for run_index, (expected_run, actual_run) in enumerate(zip(expected_runs, actual_runs)):
                if actual_run.get('text') != expected_run['text'] or actual_run.get('isCode') != expected_run['isCode']:
                    fail(
                        f"autolink case {index} ({case['label']}) run {run_index}: "
                        f"expected {expected_run!r}, got {actual_run!r}"
                    )
                expected_kind = expected_run['kind']
                expected_value = expected_run['value']
                actual_kind = actual_run.get('kind')
                actual_value = actual_run.get('value')
                if actual_kind != expected_kind:
                    fail(
                        f"autolink case {index} ({case['label']}) run {run_index}: "
                        f"expected {expected_kind}({expected_value!r}), got {actual_kind}({actual_value!r})"
                    )
                if expected_kind in ('file', 'missing'):
                    if canonical_path(actual_value) != canonical_path(expected_value):
                        fail(
                            f"autolink case {index} ({case['label']}) run {run_index}: "
                            f"expected {expected_kind}({canonical_path(expected_value)!r}), "
                            f"got {actual_kind}({canonical_path(actual_value)!r}) (raw: {actual_value!r})"
                        )
                elif actual_value != expected_value:
                    fail(
                        f"autolink case {index} ({case['label']}) run {run_index}: "
                        f"expected web({expected_value!r}), got web({actual_value!r})"
                    )

        worktree_rows = payload.get('worktreeResolve')
        if not isinstance(worktree_rows, list) or len(worktree_rows) != len(worktree_resolve_cases):
            fail(
                f'expected {len(worktree_resolve_cases)} worktree resolve results, '
                f'got {worktree_rows!r}'
            )
        for index, (case, actual) in enumerate(zip(worktree_resolve_cases, worktree_rows)):
            expected_kind, expected_value = case['expected']
            check_resolved_row(
                f"worktree resolve case {index} ({case['label']})",
                actual,
                expected_kind,
                expected_value,
            )

        existence_rows = payload.get('existence')
        if not isinstance(existence_rows, list) or len(existence_rows) != len(existence_autolink_cases):
            fail(
                f'expected {len(existence_autolink_cases)} existence autolink results, '
                f'got {existence_rows!r}'
            )
        for index, (case, actual_runs) in enumerate(zip(existence_autolink_cases, existence_rows)):
            check_autolink_runs(
                f"existence case {index} ({case['label']})",
                case['expected'],
                actual_runs,
            )

        context_rows = payload.get('context')
        if not isinstance(context_rows, list) or len(context_rows) != len(existence_context_cases):
            fail(
                f'expected {len(existence_context_cases)} context autolink results, '
                f'got {context_rows!r}'
            )
        for index, (case, actual_paragraphs) in enumerate(zip(existence_context_cases, context_rows)):
            expected_paragraphs = case['expected']
            if not isinstance(actual_paragraphs, list) or len(actual_paragraphs) != len(expected_paragraphs):
                fail(
                    f"context case {index} ({case['label']}): expected {len(expected_paragraphs)} paragraphs, "
                    f'got {actual_paragraphs!r}'
                )
            for paragraph_index, (expected_runs, actual_runs) in enumerate(
                    zip(expected_paragraphs, actual_paragraphs)):
                check_autolink_runs(
                    f"context case {index} ({case['label']}) paragraph {paragraph_index}",
                    expected_runs,
                    actual_runs,
                )

        bare_link_rows = payload.get('bareLinks')
        if not isinstance(bare_link_rows, list) or len(bare_link_rows) != len(bare_link_cases):
            fail(f'expected {len(bare_link_cases)} bare link results, got {bare_link_rows!r}')
        for (source, expected_links), rows in zip(bare_link_cases, bare_link_rows):
            actual_links = [(row['text'], row['url'], row['shortened']) for row in rows]
            if actual_links != expected_links:
                fail(f'bare link case {source!r}: expected {expected_links!r}, got {actual_links!r}')

    print(
        f'PASS: MarkdownLinkTarget resolved {len(cases)} link cases, '
        f'{len(worktree_resolve_cases)} worktree/sibling cases, '
        f'autolinked {len(autolink_cases)} prose/code cases, '
        f'{len(existence_autolink_cases)} existence-gated cases, '
        f'{len(existence_context_cases)} context cases, '
        f'{len(bare_link_cases)} bare link cases, and passed source guards.'
    )


if __name__ == '__main__':
    main()
