#!/usr/bin/env python3
"""Offline check that the folded archive index finds what the old per-thread search found.

Compiles `struct ArchiveSearchText` from ArchiveSearchText.swift and compares it, over seeded
random texts and queries, with `String.range(of:options:)` run on each field, which
`ArchiveFilter.matchesSearch` uses for a single thread. Also checks that nothing matches across
two fields, that an empty query matches all, that a rebuild reuses and drops entries, and that
CommandPalette's `results` no longer walks every archived thread per keystroke. The control is
an index that joins its fields without a separator: the check must catch it.
"""
from __future__ import annotations

import os
from pathlib import Path
import re
import subprocess
import sys
import tempfile

ROOT = Path(os.environ.get('TIVANO_CHECK_ROOT') or Path(__file__).resolve().parents[1]).resolve()
INDEX = ROOT / 'Tivano/App/Views/Settings/ArchiveSearchText.swift'
PALETTE = ROOT / 'Tivano/App/Views/Palette/CommandPalette.swift'
START = 'struct ArchiveSearchText: Sendable {'
END = '\n}\n'
SEPARATOR = 'bytes.append(fieldSeparator)'

HARNESS = r"""
struct Generator: RandomNumberGenerator {
    var state: UInt64
    mutating func next() -> UInt64 {
        state &+= 0x9E3779B97F4A7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58476D1CE4E5B9
        z = (z ^ (z >> 27)) &* 0x94D049BB133111EB
        return z ^ (z >> 31)
    }
}

@main struct Harness {
    static func main() {
        var random = Generator(state: 20261222)
        let pieces = ["fix", "Fix", "ÉCOLE", "école", "Über", "naïve", "侧栏", "切换", "卡顿", "🚀", "a", "B", " ", "-", "/", "diff", "Timeline", "Ş", "ñ", "한국"]
        func text(_ count: Int) -> String { (0..<count).map { _ in pieces.randomElement(using: &random)! }.joined() }
        let snapshots = (0..<400).map { index in
            ArchiveSearchText.Snapshot(id: UUID(), displayTitle: text(4),
                personaName: index % 2 == 0 ? text(2) : nil, task: index % 3 == 0 ? nil : text(30))
        }
        guard let index = ArchiveSearchText.build(from: snapshots) else { fatalError("no index") }
        let options: String.CompareOptions = [.caseInsensitive, .diacriticInsensitive]
        var failures = 0
        for _ in 0..<400 {
            let query = text(Int.random(in: 1...3, using: &random)).trimmingCharacters(in: .whitespacesAndNewlines)
            if query.isEmpty { continue }
            let expected = Set(snapshots.filter { item in
                [item.displayTitle, item.personaName, item.task].contains { $0?.range(of: query, options: options) != nil }
            }.map(\.id))
            if index.matchingIDs(for: query) != expected { failures += 1; print("MISMATCH \(query)") }
        }
        let split = ArchiveSearchText.Snapshot(id: UUID(), displayTitle: "alpha", personaName: "beta", task: "gamma")
        let one = ArchiveSearchText.build(from: [split])!
        if one.matchingIDs(for: "alphabeta")?.isEmpty != true || one.matchingIDs(for: "betagamma")?.isEmpty != true {
            failures += 1; print("MISMATCH across fields")
        }
        if index.matchingIDs(for: "  ")?.count != snapshots.count { failures += 1; print("MISMATCH empty query") }
        let renamed = ArchiveSearchText.Snapshot(id: snapshots[0].id, displayTitle: "zzrenamed", personaName: nil, task: nil)
        let rebuilt = ArchiveSearchText.build(from: [renamed] + snapshots[2...], reusing: index)!
        if rebuilt.matchingIDs(for: "ZZRENAMED") != [renamed.id] || rebuilt.entries.contains(where: { $0.id == snapshots[1].id }) {
            failures += 1; print("MISMATCH rebuild")
        }
        print("failures \(failures)")
        exit(failures == 0 ? 0 : 1)
    }
}
"""


def run(source: str, folder: Path, name: str) -> tuple[int, str]:
    path = folder / f'{name}.swift'
    path.write_text('import Darwin\nimport Foundation\n\n' + source + HARNESS, encoding='utf-8')
    binary = folder / name
    built = subprocess.run(['xcrun', 'swiftc', '-O', '-parse-as-library', '-swift-version', '6', str(path), '-o', str(binary)],
                           capture_output=True, text=True, timeout=150)
    if built.returncode != 0:
        raise SystemExit(f'FAIL: swiftc ({name}):\n{built.stderr[-3000:]}')
    ran = subprocess.run([str(binary)], capture_output=True, text=True, timeout=60)
    return ran.returncode, ran.stdout


def strip_comments_and_mask_strings(source: str) -> tuple[str, str]:
    code_chars: list[str] = []
    mask_chars: list[str] = []
    in_string = False
    i = 0
    n = len(source)
    while i < n:
        ch = source[i]
        nxt = source[i + 1] if i + 1 < n else ''
        if not in_string:
            if ch == '/' and nxt == '/':
                while i < n and source[i] != '\n':
                    code_chars.append(' ')
                    mask_chars.append(' ')
                    i += 1
                continue
            if ch == '/' and nxt == '*':
                depth = 1
                code_chars.extend((' ', ' '))
                mask_chars.extend((' ', ' '))
                i += 2
                while i < n and depth > 0:
                    pair = source[i:i + 2]
                    if pair == '/*':
                        depth += 1
                        code_chars.extend((' ', ' '))
                        mask_chars.extend((' ', ' '))
                        i += 2
                    elif pair == '*/':
                        depth -= 1
                        code_chars.extend((' ', ' '))
                        mask_chars.extend((' ', ' '))
                        i += 2
                    else:
                        c = '\n' if source[i] == '\n' else ' '
                        code_chars.append(c)
                        mask_chars.append(c)
                        i += 1
                continue
            if ch == '"':
                in_string = True
                code_chars.append('"')
                mask_chars.append(' ')
                i += 1
                continue
            code_chars.append(ch)
            mask_chars.append(ch)
            i += 1
        else:
            if ch == '\\' and i + 1 < n:
                code_chars.extend(('\\', nxt))
                mask_chars.extend((' ', '\n' if nxt == '\n' else ' '))
                i += 2
                continue
            if ch == '"':
                in_string = False
                code_chars.append('"')
                mask_chars.append(' ')
                i += 1
                continue
            if ch == '\n':
                in_string = False
            code_chars.append(ch)
            mask_chars.append('\n' if ch == '\n' else ' ')
            i += 1
    return ''.join(code_chars), ''.join(mask_chars)


def find_block(masked: str, pattern: str, label: str) -> str:
    matches = list(re.finditer(pattern, masked))
    if len(matches) != 1:
        raise ValueError(f'expected 1 {label}, found {len(matches)}')
    open_idx = matches[0].end() - 1
    depth = 0
    for pos in range(open_idx, len(masked)):
        ch = masked[pos]
        if ch == '{':
            depth += 1
        elif ch == '}':
            depth -= 1
            if depth == 0:
                return masked[matches[0].start():pos + 1]
    raise ValueError(f'unbalanced braces in {label}')


def has_top_level_call(block: str, call_pattern: str) -> bool:
    open_idx = block.find('{')
    if open_idx < 0:
        return False
    depths: list[int] = [0] * len(block)
    depth = 0
    for idx in range(open_idx, len(block)):
        ch = block[idx]
        if ch == '{':
            depth += 1
        depths[idx] = depth
        if ch == '}':
            depth -= 1
    for match in re.finditer(call_pattern, block):
        if depths[match.start()] == 1:
            return True
    return False


def evaluate_command_palette(source: str) -> list[str]:
    failures: list[str] = []
    code, masked = strip_comments_and_mask_strings(source)

    if 'matchesSearch' in code or 'ArchiveSearchTextCache.shared.matchingIDs' not in code:
        failures.append('CommandPalette must search archived texts through ArchiveSearchTextCache')

    try:
        recent_block = find_block(masked, r'\bfunc\s+recentActiveThreads\s*\([^{]*\{', 'recentActiveThreads')
    except ValueError as exc:
        failures.append(f'CommandPalette: {exc}')
    else:
        if re.search(r'\.\s*sort(?:ed)?\b', recent_block) or re.search(r'\.\s*lowercased\s*\(', recent_block):
            failures.append('CommandPalette.recentActiveThreads must select recent chats in one pass without sorting or lowercasing all threads')
        if not re.search(r'\bisStandaloneListCandidate\b', recent_block):
            failures.append('CommandPalette.recentActiveThreads must filter by `isStandaloneListCandidate`')

    try:
        library_block = find_block(masked, r'\.\s*onChange\s*\(\s*of\s*:\s*LibraryKey\b[^{]*\{', 'LibraryKey onChange')
    except ValueError as exc:
        failures.append(f'CommandPalette: {exc}')
    else:
        if not re.search(r'\btrimmedQuery\s*\.\s*isEmpty\b', library_block) or not re.search(r'\bsyncRecentThreadsIfNeeded\s*\(', library_block):
            failures.append('CommandPalette LibraryKey onChange must use the empty-query fast path (`syncRecentThreadsIfNeeded`)')
        if not re.search(r'\bsyncCandidatesIfNeeded\s*\(', library_block):
            failures.append('CommandPalette LibraryKey onChange must update candidates lazily via `syncCandidatesIfNeeded`')
        if (
            re.search(r'\bbuildThreadCandidates\s*\(', library_block)
            or re.search(r'\.\s*sort(?:ed)?\b', library_block)
            or re.search(r'\.\s*lowercased\s*\(', library_block)
        ):
            failures.append('CommandPalette LibraryKey onChange must not eagerly sort, lowercase, or build full candidates on open')

    try:
        stamps_block = find_block(masked, r'\bfunc\s+matchesBuiltThreads\s*\([^{]*\{', 'matchesBuiltThreads')
    except ValueError as exc:
        failures.append(f'CommandPalette: {exc}')
    else:
        for field in ('id', 'isArchived', 'isInPanel', 'isHydraHead', 'projectID', 'title', 'updatedAt'):
            if not re.search(rf'\.\s*{field}\b', stamps_block):
                failures.append(f'CommandPalette.matchesBuiltThreads must compare `{field}`')
        for unrelated in ('hasUnread', 'lastStatus'):
            if re.search(rf'\.\s*{unrelated}\b', stamps_block):
                failures.append(f'CommandPalette.matchesBuiltThreads must not rebuild on unrelated field `{unrelated}`')

    try:
        sync_block = find_block(masked, r'\bfunc\s+syncCandidatesIfNeeded\s*\([^{]*\{', 'syncCandidatesIfNeeded')
    except ValueError as exc:
        failures.append(f'CommandPalette: {exc}')
    else:
        if not re.search(r'\bmatchesBuiltThreads\s*\(', sync_block):
            failures.append('CommandPalette.syncCandidatesIfNeeded must reuse candidates when `matchesBuiltThreads` holds')
        if not re.search(r'\blastCheckedThreadsRevision\b', sync_block) or not re.search(r'\bbuiltProjectsRevision\b', sync_block):
            failures.append('CommandPalette.syncCandidatesIfNeeded must short-circuit unchanged revisions')

    try:
        repo_block = find_block(masked, r'\.\s*task\s*\(\s*id\s*:\s*repositoryContext\s*\)\s*\{', 'repositoryContext task')
    except ValueError as exc:
        failures.append(f'CommandPalette: {exc}')
    else:
        if has_top_level_call(repo_block, r'\brefreshItems\s*\('):
            failures.append('CommandPalette repositoryContext task must only call `refreshItems` when repository state actually changed')

    return failures


def evaluate_archive_page(storage: str, index: str) -> list[str]:
    failures: list[str] = []
    settled = re.search(r'let isSettled = (.*?)\n\n', storage, re.S)
    if not settled or not all(part in settled[1] for part in (
        'filter.query', 'textMatchedQuery == trimmedQuery', 'bodyMatchedQuery == trimmedQuery'
    )) or '.disabled(threadIDs.isEmpty || !isSettled)' not in storage:
        failures.append('Bulk delete must stay disabled until the typed query has been searched')
    if 'model.threadsRevision' in index or 'model.archivedSearchRevision' not in index:
        failures.append('ArchiveSearchTextCache must follow archivedSearchRevision, not every chat update')
    if re.search(r'TaskKey\(\s*threadsRevision:', storage):
        failures.append('Archive searches must not restart on every chat update')
    return failures


def verify_archive_page() -> list[str]:
    storage = (ROOT / 'Tivano/App/Views/Settings/StorageArchivedChats.swift').read_text(encoding='utf-8')
    index = INDEX.read_text(encoding='utf-8')
    failures = evaluate_archive_page(storage, index)
    for label, mutated in (
        ('bulk delete ignores a pending query', (storage.replace(' || !isSettled', ''), index)),
        ('index follows every chat', (storage, index.replace('archivedSearchRevision', 'threadsRevision'))),
        ('search restarts on every chat', (storage.replace('archivedRevision: model.archivedSearchRevision', 'threadsRevision: model.threadsRevision'), index)),
    ):
        if not evaluate_archive_page(*mutated):
            failures.append(f'negative control not caught: {label}')
    return failures


def verify_palette_controls(palette: str) -> list[str]:
    failures = evaluate_command_palette(palette)
    controls = (
        (
            'recentActiveThreads sorts all threads',
            'for thread in threads where thread.isStandaloneListCandidate',
            'for thread in threads.sorted(by: { $0.updatedAt > $1.updatedAt }) where thread.isStandaloneListCandidate',
        ),
        (
            'LibraryKey onChange builds candidates on open',
            'if trimmedQuery.isEmpty {\n                if syncRecentThreadsIfNeeded() {\n                    refreshItems(preservingSelection: true)\n                }\n            } else if syncCandidatesIfNeeded() {\n                refreshItems(preservingSelection: true)\n            }',
            'buildThreadCandidates(from: model.threadsUnobserved)\n            refreshItems(preservingSelection: true)',
        ),
        (
            'matchesBuiltThreads rebuilds on unrelated hasUnread',
            '|| thread.title != stamp.title',
            '|| thread.title != stamp.title || thread.hasUnread',
        ),
        (
            'matchesBuiltThreads ignores the sort field',
            '\n                || thread.updatedAt != stamp.updatedAt',
            '',
        ),
        (
            'syncCandidatesIfNeeded skips matchesBuiltThreads guard',
            'if !hasBuiltCandidates || !matchesBuiltThreads(threads)',
            'if !hasBuiltCandidates || true',
        ),
        (
            'repositoryContext task refreshes unconditionally',
            'if clearedWorktree || clearedChanges {\n                refreshItems(preservingSelection: true)\n            }',
            'refreshItems(preservingSelection: true)',
        ),
    )
    for label, old, new in controls:
        if old not in palette:
            failures.append(f'negative control anchor missing ({label})')
            continue
        mutated = palette.replace(old, new, 1)
        if not evaluate_command_palette(mutated):
            failures.append(f'negative control not caught: {label}')
    return failures


def main() -> int:
    text = INDEX.read_text(encoding='utf-8')
    if text.count(START) != 1 or text.count(SEPARATOR) != 2:
        print('FAIL: ArchiveSearchText markers changed; update this check', file=sys.stderr)
        return 1
    begin = text.index(START)
    struct = text[begin:text.index(END, begin) + len(END)]
    palette = PALETTE.read_text(encoding='utf-8')
    palette_failures = verify_palette_controls(palette) + verify_archive_page()
    if palette_failures:
        for failure in palette_failures:
            print('FAIL: ' + failure, file=sys.stderr)
        return 1
    with tempfile.TemporaryDirectory(prefix='tivano-archive-search-') as name:
        folder = Path(name)
        code, output = run(struct, folder, 'index')
        if code != 0:
            print('FAIL: the index and the per-thread search disagree\n' + output[-2000:], file=sys.stderr)
            return 1
        code, _ = run(struct.replace(SEPARATOR, '_ = fieldSeparator'), folder, 'control')
        if code == 0:
            print('FAIL: the control without a separator was not caught', file=sys.stderr)
            return 1
    print('OK: archive_search_checks (index equals per-thread search, fields kept apart, CommandPalette lazy index & controls caught)')
    return 0


if __name__ == '__main__':
    sys.exit(main())
