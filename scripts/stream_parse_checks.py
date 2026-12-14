#!/usr/bin/env python3
"""Offline static checks for minimap and Hydra report parse caches.

Enforces invariants across TimelineMinimap, HydraReportRow, HydraReportNotes,
and AppModel+Hydra so sub-agent streaming does not re-split full user messages,
compare full `[DisplayBlock]` arrays, or re-parse Hydra reports repeatedly:

1. `TimelineMinimap.entryCache` is a bounded `RecentCache<EntryCacheKey, TimelineMinimapEntry>`
   keyed by block `id` plus `UserMessageFingerprint` with `.memoryPressure` eviction,
   reads only `.user` entries via `userBlockSlot(in:)` (never `compactMap` over
   streaming assistant/tool entries), and avoids full-string `split` / `count` in
   `firstWords`, `preview`, and `weight`.
2. `TimelineMinimapColumn.==` compares only user-message block slots (`sameUserBlocks`)
   rather than `lhs.blocks == rhs.blocks`, and `EntriesMemo` tracks `[UserBlockKey]`
   instead of retaining `sourceBlocks` or comparing `[DisplayBlock]` arrays.
3. `HydraReportRow.DigestCache` backs its 1-slot fast path with a bounded static
   `RecentCache<String, Parsed>` (keyed by exact report text, cleared on `.memoryPressure`)
   that caches both `HydraReportDigest.parse(text)` and `HydraReportRow.reportOutcomes(in: text)`,
   and `HydraReportRow.reportSummary` consumes cached `outcomes` instead of re-scanning text.
4. `HydraReportNotes.parse(_:)` delegates to a bounded exact-key `ParseCache` with a
   `TivanoMemoryPressure` observer, and `parseUncached(_:)` avoids `components(separatedBy:)`
   and per-line `CharacterSet` allocations.
5. `AppModel.hydraHeadTurnFinished` pre-parses `HydraReportNotes.parse(report)` (off-main
   via `Task.detached` for large reports) and passes `preparsedNotes` to `finishHydraHead`.
"""
from __future__ import annotations

from pathlib import Path
import re
import sys

sys.dont_write_bytecode = True

ROOT = Path(__file__).resolve().parents[1]

TIMELINE_MINIMAP = 'Tivano/App/Views/Chat/TimelineMinimap.swift'
TIMELINE_ROWS = 'Tivano/App/Views/Chat/TimelineRows.swift'
HYDRA2 = 'Tivano/Core/Models/Hydra2.swift'
APP_MODEL_HYDRA = 'Tivano/App/AppModel+Hydra.swift'


def strip_comments_and_mask_strings(source: str) -> tuple[str, str]:
    """Return `(code, masked)` of identical length to `source`.

    `code` replaces `//` and `/* ... */` comments with spaces while preserving newlines
    and string literals. `masked` also replaces string literal interiors with spaces so
    brace/paren matching never trips on literal contents.
    """
    code_chars: list[str] = []
    mask_chars: list[str] = []
    interp_stack: list[list[object]] = []
    in_string: str | None = None
    i = 0
    n = len(source)

    while i < n:
        if in_string is None:
            two = source[i:i + 2]
            if two == '//':
                while i < n and source[i] != '\n':
                    code_chars.append(' ')
                    mask_chars.append(' ')
                    i += 1
                continue
            if two == '/*':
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
                        ch = '\n' if source[i] == '\n' else ' '
                        code_chars.append(ch)
                        mask_chars.append(ch)
                        i += 1
                continue
            if source[i:i + 4] == '#"""':
                code_chars.extend(source[i:i + 4])
                mask_chars.extend((' ', ' ', ' ', ' '))
                i += 4
                while i < n:
                    if source[i:i + 4] == '"""#':
                        code_chars.extend(source[i:i + 4])
                        mask_chars.extend((' ', ' ', ' ', ' '))
                        i += 4
                        break
                    ch = source[i]
                    code_chars.append(ch)
                    mask_chars.append('\n' if ch == '\n' else ' ')
                    i += 1
                continue
            if two == '#"':
                code_chars.extend(('#', '"'))
                mask_chars.extend((' ', ' '))
                i += 2
                while i < n:
                    if source[i:i + 2] == '"#':
                        code_chars.extend(('"', '#'))
                        mask_chars.extend((' ', ' '))
                        i += 2
                        break
                    ch = source[i]
                    code_chars.append(ch)
                    mask_chars.append('\n' if ch == '\n' else ' ')
                    i += 1
                continue
            if source[i:i + 3] == '"""':
                code_chars.extend(('"', '"', '"'))
                mask_chars.extend((' ', ' ', ' '))
                i += 3
                in_string = 'multi'
                continue
            if source[i] == '"':
                code_chars.append('"')
                mask_chars.append(' ')
                i += 1
                in_string = 'single'
                continue
            ch = source[i]
            if interp_stack:
                if ch == '(':
                    interp_stack[-1][1] = int(interp_stack[-1][1]) + 1
                elif ch == ')':
                    interp_stack[-1][1] = int(interp_stack[-1][1]) - 1
                    if interp_stack[-1][1] == 0:
                        in_string = str(interp_stack.pop()[0])
                        code_chars.append(')')
                        mask_chars.append(' ')
                        i += 1
                        continue
            code_chars.append(ch)
            mask_chars.append(ch)
            i += 1
        else:
            if in_string == 'multi' and source[i:i + 3] == '"""':
                code_chars.extend(('"', '"', '"'))
                mask_chars.extend((' ', ' ', ' '))
                i += 3
                in_string = None
                continue
            if in_string == 'single' and source[i] == '"':
                code_chars.append('"')
                mask_chars.append(' ')
                i += 1
                in_string = None
                continue
            if source[i] == '\\' and i + 1 < n:
                nxt = source[i + 1]
                if nxt == '(':
                    code_chars.extend(('\\', '('))
                    mask_chars.extend((' ', ' '))
                    i += 2
                    interp_stack.append([in_string, 1])
                    in_string = None
                    continue
                code_chars.extend(('\\', nxt))
                mask_chars.extend((' ', '\n' if nxt == '\n' else ' '))
                i += 2
                continue
            ch = source[i]
            if in_string == 'single' and ch == '\n':
                in_string = None
                code_chars.append(ch)
                mask_chars.append(ch)
            else:
                code_chars.append(ch)
                mask_chars.append('\n' if ch == '\n' else ' ')
            i += 1

    return ''.join(code_chars), ''.join(mask_chars)


def read_swift(rel: str, failures: list[str]) -> tuple[str, str, str] | None:
    path = ROOT / rel
    if not path.is_file():
        failures.append(f'{rel}: file not found')
        return None
    raw = path.read_text(encoding='utf-8')
    code, masked = strip_comments_and_mask_strings(raw)
    return raw, code, masked


def find_matching_delim(masked: str, open_index: int, open_ch: str, close_ch: str, label: str) -> int:
    if open_index < 0 or open_index >= len(masked) or masked[open_index] != open_ch:
        raise ValueError(f'expected {open_ch!r} for {label}')
    depth = 0
    for pos in range(open_index, len(masked)):
        ch = masked[pos]
        if ch == open_ch:
            depth += 1
        elif ch == close_ch:
            depth -= 1
            if depth == 0:
                return pos
    raise ValueError(f'unbalanced {open_ch}{close_ch} in {label}')


def find_block(code: str, masked: str, pattern: str, label: str) -> tuple[int, int, str, str]:
    matches = list(re.finditer(pattern, masked))
    if len(matches) != 1:
        raise ValueError(f'expected 1 {label}, found {len(matches)}')
    start = matches[0].start()
    open_idx = matches[0].end() - 1
    close_idx = find_matching_delim(masked, open_idx, '{', '}', label)
    return start, close_idx, code[start:close_idx + 1], masked[start:close_idx + 1]


def check_timeline_minimap(failures: list[str]) -> None:
    loaded = read_swift(TIMELINE_MINIMAP, failures)
    if loaded is None:
        return
    _, code, masked = loaded

    try:
        _, _, minimap_code, minimap_masked = find_block(
            code, masked, r'\benum\s+TimelineMinimap\s*\{', 'enum TimelineMinimap'
        )
    except ValueError as exc:
        failures.append(f'{TIMELINE_MINIMAP}: {exc}')
    else:
        if not re.search(r'\bstruct\s+UserMessageFingerprint\s*:\s*Hashable\s*\{', minimap_masked):
            failures.append(f'{TIMELINE_MINIMAP}: TimelineMinimap must define `struct UserMessageFingerprint: Hashable`')
        try:
            _, _, key_code, key_masked = find_block(
                minimap_code,
                minimap_masked,
                r'\bstruct\s+EntryCacheKey\s*:\s*Hashable\s*\{',
                'TimelineMinimap.EntryCacheKey',
            )
        except ValueError as exc:
            failures.append(f'{TIMELINE_MINIMAP}: {exc}')
        else:
            if not re.search(r'\blet\s+id\s*:\s*String\b', key_masked):
                failures.append(f'{TIMELINE_MINIMAP}: EntryCacheKey must include `id: String`')
            if not re.search(r'\blet\s+fingerprint\s*:\s*UserMessageFingerprint\b', key_masked):
                failures.append(f'{TIMELINE_MINIMAP}: EntryCacheKey must include `fingerprint: UserMessageFingerprint`')

        if re.search(r'\bRecentCache\s*<\s*String\s*,\s*TimelineMinimapEntry\s*>', minimap_masked):
            failures.append(
                f'{TIMELINE_MINIMAP}: TimelineMinimap.entryCache must key on `EntryCacheKey` (id + fingerprint), not `String`'
            )
        if not re.search(
            r'\bentryCache\s*=\s*RecentCache\s*<\s*EntryCacheKey\s*,\s*TimelineMinimapEntry\s*>\s*\(',
            minimap_masked,
        ):
            failures.append(
                f'{TIMELINE_MINIMAP}: TimelineMinimap.entryCache must be a bounded `RecentCache<EntryCacheKey, TimelineMinimapEntry>`'
            )
        if not re.search(r'\bforName\s*:\s*\.memoryPressure\b', minimap_masked):
            failures.append(f'{TIMELINE_MINIMAP}: TimelineMinimap.entryCache must subscribe to `.memoryPressure`')

        try:
            _, _, slot_code, slot_masked = find_block(
                minimap_code,
                minimap_masked,
                r'\bfunc\s+userBlockSlot\s*\([^{]*\{',
                'TimelineMinimap.userBlockSlot',
            )
        except ValueError as exc:
            failures.append(f'{TIMELINE_MINIMAP}: {exc}')
        else:
            if not re.search(r'\.kind\s*==\s*\.user\b', slot_masked):
                failures.append(f'{TIMELINE_MINIMAP}: userBlockSlot must locate user entries by `kind == .user`')
            if re.search(r'\.compactMap\b', slot_masked) or re.search(r'\.item\b', slot_masked):
                failures.append(
                    f'{TIMELINE_MINIMAP}: userBlockSlot must not call `compactMap` or read `.item` on non-user entries'
                )

        try:
            _, _, entry_code, entry_masked = find_block(
                minimap_code,
                minimap_masked,
                r'\bprivate\s+static\s+func\s+entry\s*\(\s*for\s+block\s*:\s*DisplayBlock\s*\)[^{]*\{',
                'TimelineMinimap.entry(for:)',
            )
        except ValueError as exc:
            failures.append(f'{TIMELINE_MINIMAP}: {exc}')
        else:
            if re.search(r'\.compactMap\b', entry_masked):
                failures.append(
                    f'{TIMELINE_MINIMAP}: entry(for:) must not use `compactMap` over turn entries '
                    '(would observe streaming assistant/tool entries)'
                )
            if not re.search(r'\buserBlockSlot\s*\(', entry_masked):
                failures.append(f'{TIMELINE_MINIMAP}: entry(for:) must delegate slot lookup to `userBlockSlot(in:)`')

        for fn_name, fn_pattern, forbidden, reason in (
            ('firstWords', r'\bprivate\s+static\s+func\s+firstWords\s*\([^{]*\{', r'\.split\s*\(', 'full-string `.split(...)`'),
            ('preview', r'\bprivate\s+static\s+func\s+preview\s*\([^{]*\{', r'\.split\s*\(', 'full-string `.split(...)`'),
            ('weight', r'\bprivate\s+static\s+func\s+weight\s*\([^{]*\{', r'\btext\s*\.\s*count\b', 'full-string `text.count`'),
        ):
            try:
                _, _, _, fn_masked = find_block(minimap_code, minimap_masked, fn_pattern, f'TimelineMinimap.{fn_name}')
            except ValueError as exc:
                failures.append(f'{TIMELINE_MINIMAP}: {exc}')
            else:
                if re.search(forbidden, fn_masked):
                    failures.append(f'{TIMELINE_MINIMAP}: TimelineMinimap.{fn_name} must not perform {reason}')

    try:
        _, _, col_code, col_masked = find_block(
            code,
            masked,
            r'\bstruct\s+TimelineMinimapColumn\s*:\s*View\s*,\s*Equatable\s*\{',
            'struct TimelineMinimapColumn: View, Equatable',
        )
    except ValueError as exc:
        failures.append(f'{TIMELINE_MINIMAP}: {exc}')
        return

    try:
        _, _, eq_code, eq_masked = find_block(
            col_code, col_masked, r'\bstatic\s+func\s+==\s*\([^{]*\{', 'TimelineMinimapColumn.=='
        )
    except ValueError as exc:
        failures.append(f'{TIMELINE_MINIMAP}: {exc}')
    else:
        if re.search(r'\blhs\s*\.\s*blocks\s*==\s*rhs\s*\.\s*blocks\b', eq_masked):
            failures.append(
                f'{TIMELINE_MINIMAP}: TimelineMinimapColumn.== must not compare full `lhs.blocks == rhs.blocks` arrays'
            )
        if not re.search(r'\bsameUserBlocks\s*\(\s*lhs\s*\.\s*blocks\s*,\s*rhs\s*\.\s*blocks\s*\)', eq_masked):
            failures.append(
                f'{TIMELINE_MINIMAP}: TimelineMinimapColumn.== must compare user blocks via `sameUserBlocks(lhs.blocks, rhs.blocks)`'
            )

    try:
        _, _, memo_code, memo_masked = find_block(
            col_code, col_masked, r'\bfinal\s+class\s+EntriesMemo\s*\{', 'TimelineMinimapColumn.EntriesMemo'
        )
    except ValueError as exc:
        failures.append(f'{TIMELINE_MINIMAP}: {exc}')
    else:
        if re.search(r'\bsourceBlocks\b', memo_masked) or re.search(r'\[\s*DisplayBlock\s*\]\s*\?', memo_masked):
            failures.append(
                f'{TIMELINE_MINIMAP}: EntriesMemo must not retain `sourceBlocks: [DisplayBlock]?` for full-array equality'
            )
        if re.search(r'\bblocks\s*[!=]=\s*', memo_masked) or re.search(r'[!=]=\s*blocks\b', memo_masked):
            failures.append(f'{TIMELINE_MINIMAP}: EntriesMemo must not compare `[DisplayBlock]` arrays directly')
        if not re.search(r'\bcachedKeys\s*:\s*\[\s*TimelineMinimap\s*\.\s*UserBlockKey\s*\]', memo_masked):
            failures.append(f'{TIMELINE_MINIMAP}: EntriesMemo must track `[TimelineMinimap.UserBlockKey]`')
        if not re.search(r'\bmatchesCachedKeys\s*\(\s*blocks\s*\)', memo_masked):
            failures.append(f'{TIMELINE_MINIMAP}: EntriesMemo must validate against `matchesCachedKeys(blocks)`')
        if not re.search(r'\bUserMessageFingerprint\s*\(', memo_masked):
            failures.append(f'{TIMELINE_MINIMAP}: EntriesMemo must compare `UserMessageFingerprint` so edited messages update')


def check_hydra_report_row(failures: list[str]) -> None:
    loaded = read_swift(TIMELINE_ROWS, failures)
    if loaded is None:
        return
    _, code, masked = loaded

    try:
        _, _, row_code, row_masked = find_block(
            code, masked, r'\bstruct\s+HydraReportRow\s*:\s*View\s*\{', 'struct HydraReportRow'
        )
    except ValueError as exc:
        failures.append(f'{TIMELINE_ROWS}: {exc}')
        return

    try:
        _, _, cache_code, cache_masked = find_block(
            row_code, row_masked, r'\bfinal\s+class\s+DigestCache\s*\{', 'HydraReportRow.DigestCache'
        )
    except ValueError as exc:
        failures.append(f'{TIMELINE_ROWS}: {exc}')
    else:
        for label, pattern in (
            ('bounded shared RecentCache<String, Parsed>', r'\bRecentCache\s*<\s*String\s*,\s*Parsed\s*>\s*\('),
            ('.memoryPressure observer', r'\bforName\s*:\s*\.memoryPressure\b'),
            ('HydraReportDigest.parse(text)', r'\bHydraReportDigest\s*\.\s*parse\s*\(\s*text\s*\)'),
            ('HydraReportRow.reportOutcomes(in: text)', r'\bHydraReportRow\s*\.\s*reportOutcomes\s*\(\s*in\s*:\s*text\s*\)'),
        ):
            if not re.search(pattern, cache_masked):
                failures.append(f'{TIMELINE_ROWS}: HydraReportRow.DigestCache missing {label}')

    try:
        _, _, body_code, body_masked = find_block(
            row_code, row_masked, r'\bvar\s+body\s*:\s*some\s+View\s*\{', 'HydraReportRow.body'
        )
    except ValueError as exc:
        failures.append(f'{TIMELINE_ROWS}: {exc}')
    else:
        # `body` is a result builder, so the label is computed in `titleAndBody`.
        if not re.search(r'\btitleAndBody\s*\(', body_masked):
            failures.append(f'{TIMELINE_ROWS}: HydraReportRow.body must take its label from `titleAndBody(...)`')
        if re.search(r'\bHydraReportDigest\s*\.\s*parse\s*\(|\breportOutcomes\s*\(', body_masked):
            failures.append(f'{TIMELINE_ROWS}: HydraReportRow.body must not parse the report directly (use DigestCache)')
    try:
        _, _, label_code, label_masked = find_block(
            row_code,
            row_masked,
            r'\bprivate\s+func\s+titleAndBody\s*\([^{]*\{',
            'HydraReportRow.titleAndBody',
        )
    except ValueError as exc:
        failures.append(f'{TIMELINE_ROWS}: {exc}')
    else:
        if not re.search(r'\bdigestCache\s*\.\s*parsed\s*\(\s*for\s*:\s*message\s*\.\s*text\s*\)', label_masked):
            failures.append(
                f'{TIMELINE_ROWS}: HydraReportRow.titleAndBody must fetch cached digest + outcomes via `digestCache.parsed(for: message.text)`'
            )
        if not re.search(
            r'\bSelf\s*\.\s*reportSummary\s*\(\s*names\s*:\s*names\s*,\s*digest\s*:\s*parsed\s*\.\s*digest\s*,\s*outcomes\s*:\s*parsed\s*\.\s*outcomes\s*\)',
            label_masked,
        ):
            failures.append(
                f'{TIMELINE_ROWS}: HydraReportRow.titleAndBody must pass cached `parsed.digest` and `parsed.outcomes` to `Self.reportSummary`'
            )
        if re.search(r'\bHydraReportDigest\s*\.\s*parse\s*\(|\breportOutcomes\s*\(', label_masked):
            failures.append(f'{TIMELINE_ROWS}: HydraReportRow.titleAndBody must not parse the report directly (use DigestCache)')

    try:
        _, _, summary_code, summary_masked = find_block(
            row_code,
            row_masked,
            r'\bprivate\s+static\s+func\s+reportSummary\s*\([^{]*\{',
            'HydraReportRow.reportSummary',
        )
    except ValueError as exc:
        failures.append(f'{TIMELINE_ROWS}: {exc}')
    else:
        if re.search(r'\breportOutcomes\s*\(', summary_masked):
            failures.append(
                f'{TIMELINE_ROWS}: HydraReportRow.reportSummary must not call `reportOutcomes(in:)` directly '
                '(use cached outcomes from DigestCache.Parsed)'
            )


def check_hydra_report_notes(failures: list[str]) -> None:
    loaded = read_swift(HYDRA2, failures)
    if loaded is None:
        return
    _, code, masked = loaded

    try:
        _, _, notes_code, notes_masked = find_block(
            code,
            masked,
            r'\bstruct\s+HydraReportNotes\s*:\s*Codable\s*,\s*Hashable\s*,\s*Sendable\s*\{',
            'struct HydraReportNotes',
        )
    except ValueError as exc:
        failures.append(f'{HYDRA2}: {exc}')
        return

    try:
        _, _, cache_code, cache_masked = find_block(
            notes_code,
            notes_masked,
            r'\bprivate\s+final\s+class\s+ParseCache\b[^{]*\{',
            'HydraReportNotes.ParseCache',
        )
    except ValueError as exc:
        failures.append(f'{HYDRA2}: {exc}')
    else:
        for label, pattern in (
            ('exact String-keyed current cache', r'\bvar\s+current\s*:\s*\[\s*String\s*:\s*Entry\s*\]'),
            ('exact String-keyed previous cache', r'\bvar\s+previous\s*:\s*\[\s*String\s*:\s*Entry\s*\]'),
            ('entry count limit', r'\blet\s+limit\s*='),
            ('byte costLimit', r'\blet\s+costLimit\s*='),
            ('entryCostLimit', r'\blet\s+entryCostLimit\s*='),
        ):
            if not re.search(pattern, cache_masked):
                failures.append(f'{HYDRA2}: HydraReportNotes.ParseCache missing {label}')
        if not re.search(r'Notification\s*\.\s*Name\s*\(\s*"TivanoMemoryPressure"\s*\)', cache_code):
            failures.append(
                f'{HYDRA2}: HydraReportNotes.ParseCache must subscribe to `Notification.Name("TivanoMemoryPressure")`'
            )

    try:
        _, _, parse_code, parse_masked = find_block(
            notes_code,
            notes_masked,
            r'\bstatic\s+func\s+parse\s*\(\s*_\s+reply\s*:\s*String\s*\)\s*->\s*HydraReportNotes\?\s*\{',
            'HydraReportNotes.parse(_:)',
        )
    except ValueError as exc:
        failures.append(f'{HYDRA2}: {exc}')
    else:
        if not re.search(r'\bParseCache\s*\.\s*shared\s*\.\s*parse\s*\(\s*reply\s*\)', parse_masked):
            failures.append(f'{HYDRA2}: HydraReportNotes.parse(_:) must look up `ParseCache.shared.parse(reply)`')

    try:
        _, _, uncached_code, uncached_masked = find_block(
            notes_code,
            notes_masked,
            r'\bprivate\s+static\s+func\s+parseUncached\s*\(\s*_\s+reply\s*:\s*String\s*\)\s*->\s*HydraReportNotes\?\s*\{',
            'HydraReportNotes.parseUncached(_:)',
        )
    except ValueError as exc:
        failures.append(f'{HYDRA2}: {exc}')
    else:
        if re.search(r'\.components\s*\(\s*separatedBy\s*:', uncached_masked):
            failures.append(
                f'{HYDRA2}: HydraReportNotes.parseUncached(_:) must not bridge via `components(separatedBy:)`'
            )
        if re.search(r'\bCharacterSet\s*\(', uncached_masked):
            failures.append(
                f'{HYDRA2}: HydraReportNotes.parseUncached(_:) must not allocate `CharacterSet(...)` per call/line'
            )


def check_app_model_hydra(failures: list[str]) -> None:
    loaded = read_swift(APP_MODEL_HYDRA, failures)
    if loaded is None:
        return
    _, code, masked = loaded

    try:
        _, _, finish_code, finish_masked = find_block(
            code, masked, r'\bfunc\s+finishHydraHead\s*\([^{]*\{', 'AppModel.finishHydraHead'
        )
    except ValueError as exc:
        failures.append(f'{APP_MODEL_HYDRA}: {exc}')
    else:
        if not re.search(r'\bpreparsedNotes\s*:\s*HydraReportNotes\?\?', finish_masked):
            failures.append(f'{APP_MODEL_HYDRA}: finishHydraHead must accept optional `preparsedNotes: HydraReportNotes??`')
        if not re.search(r'\bif\s+let\s+preparsedNotes\b', finish_masked):
            failures.append(f'{APP_MODEL_HYDRA}: finishHydraHead must reuse `preparsedNotes` before calling `HydraReportNotes.parse`')

    try:
        _, _, turned_code, turned_masked = find_block(
            code, masked, r'\bfunc\s+hydraHeadTurnFinished\s*\([^{]*\{', 'AppModel.hydraHeadTurnFinished'
        )
    except ValueError as exc:
        failures.append(f'{APP_MODEL_HYDRA}: {exc}')
    else:
        if not re.search(r'\bTask\s*\.\s*detached\s*\(', turned_masked):
            failures.append(
                f'{APP_MODEL_HYDRA}: hydraHeadTurnFinished must offload large `HydraReportNotes.parse(report)` via `Task.detached`'
            )
        if not re.search(r'\bHydraReportNotes\s*\.\s*parse\s*\(\s*report\s*\)', turned_masked):
            failures.append(f'{APP_MODEL_HYDRA}: hydraHeadTurnFinished must call `HydraReportNotes.parse(report)`')
        if not re.search(r'\bfinishHydraHead\s*\([^)]*\bpreparsedNotes\s*:\s*preparsedNotes\b', turned_masked):
            failures.append(
                f'{APP_MODEL_HYDRA}: hydraHeadTurnFinished must pass `preparsedNotes: preparsedNotes` to `finishHydraHead`'
            )


def main() -> int:
    failures: list[str] = []
    check_timeline_minimap(failures)
    check_hydra_report_row(failures)
    check_hydra_report_notes(failures)
    check_app_model_hydra(failures)

    if failures:
        for failure in failures:
            print('FAIL: ' + failure, file=sys.stderr)
        return 1

    print(
        'PASS: stream_parse_checks '
        '(TimelineMinimap EntryCacheKey + UserBlockKey + O(prefix) cut + no full [DisplayBlock] equality, '
        'HydraReportRow.DigestCache shared RecentCache + cached outcomes, '
        'HydraReportNotes.ParseCache exact key + memory pressure + zero-bridging parse, '
        'AppModel+Hydra preparsedNotes offload)'
    )
    return 0


if __name__ == '__main__':
    raise SystemExit(main())
