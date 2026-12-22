#!/usr/bin/env python3
"""Offline checks for honest cache cost functions, limits, idle trim, and memory-pressure hooks.

Verifies:
1. `RecentCache` documents its two-generation bound and exposes `dropOlderGeneration()`.
2. Markdown/prose/Hydra caches use honest storage cost factors (`12` for `AttributedString`,
   `16` for `NSAttributedString`, `4` for parsed Markdown blocks/segments, `3` for report
   digests/parsed notes) and stay <= 150 MB total across both generations (`2 * sum(costLimit)`).
3. `DiffDetailCache` and `HydraDelegationBlock.readingCache` have cost limits and clear on
   `.memoryPressure`; streaming caches (`streamingParses`, `streamingPretty`, `streamingScaled`,
   `MarkdownTableSolver.streamingSlots`) enforce byte bounds and release finished slots.
4. `ProseRunRepresentable.append` interns `NSParagraphStyle` in a bounded table and never
   instantiates `NSMutableParagraphStyle()` per paragraph.
5. `MarkdownIdleTrim` trims older generations after 5 minutes of inactivity or no input on a
   repeating timer >= 60 s, skips while streaming, and does not touch on-screen views.
6. `FileIndex` charges 260 B/entry with a limit holding at least two 25,000-file repositories
   and shares one reference `Snapshot` across live indexes of the same directory.
7. `DocumentPrefetch` charges 3x JSON size, keeps `limit: Int = 12`, drops entries unused for
   60 s without a repeating timer, and clears under memory pressure; `ThumbnailCache` and
   `ThumbnailMemory` clear under memory pressure; `PreviewImages.attachments` is bounded at 256.
8. `ThreadSearchIndex` releases page caches with `sqlite3_db_release_memory` on each owning
   queue after backfill and on memory pressure.
9. `ComposerNSTextView` caps `levelsOfUndo` at 100 on its own `UndoManager` and clears only
   its own undo history after sending a message.

Includes built-in negative controls for every major invariant.
"""
from __future__ import annotations

import ast
from pathlib import Path
import re
import sys

sys.dont_write_bytecode = True

ROOT = Path(__file__).resolve().parents[1]

RECENT_CACHE = 'Tivano/Core/Support/RecentCache.swift'
THUMBNAIL_CACHE = 'Tivano/Core/Support/ThumbnailCache.swift'
DOCUMENT_PREFETCH = 'Tivano/Services/Store/DocumentPrefetch.swift'
THREAD_SEARCH = 'Tivano/Services/Store/ThreadSearchIndex.swift'
HYDRA2 = 'Tivano/Core/Models/Hydra2.swift'
ATTACHMENT_PREVIEW = 'Tivano/UI/Common/AttachmentPreview.swift'
TABLE_LAYOUT = 'Tivano/UI/Markdown/MarkdownTableLayout.swift'
LINK_PARAGRAPH = 'Tivano/UI/Markdown/LinkParagraphView.swift'
PROSE_RUN = 'Tivano/UI/Markdown/ProseRunView.swift'
MARKDOWN_VIEW = 'Tivano/UI/Markdown/MarkdownView.swift'
TIMELINE_ROWS = 'Tivano/App/Views/Chat/TimelineRows.swift'
COMPOSER_VIEW = 'Tivano/App/Views/Composer/ComposerView.swift'
COMPOSER_TEXT_VIEW = 'Tivano/App/Views/Composer/ComposerTextView.swift'

MIB = 1024 * 1024
MAX_COMBINED_TWO_GEN_BYTES = 150 * MIB


def mask_comments_and_strings(source: str) -> str:
    """Replace Swift comments and string interiors with spaces while preserving newlines."""
    out: list[str] = []
    in_string: str | None = None
    i = 0
    n = len(source)
    while i < n:
        if in_string is None:
            two = source[i:i + 2]
            if two == '//':
                while i < n and source[i] != '\n':
                    out.append(' ')
                    i += 1
                continue
            if two == '/*':
                depth = 1
                out.extend((' ', ' '))
                i += 2
                while i < n and depth > 0:
                    pair = source[i:i + 2]
                    if pair == '/*':
                        depth += 1
                        out.extend((' ', ' '))
                        i += 2
                    elif pair == '*/':
                        depth -= 1
                        out.extend((' ', ' '))
                        i += 2
                    else:
                        out.append('\n' if source[i] == '\n' else ' ')
                        i += 1
                continue
            if source[i:i + 3] == '"""':
                out.extend((' ', ' ', ' '))
                i += 3
                in_string = 'multi'
                continue
            if source[i] == '"':
                out.append(' ')
                i += 1
                in_string = 'single'
                continue
            out.append(source[i])
            i += 1
        else:
            if in_string == 'multi' and source[i:i + 3] == '"""':
                out.extend((' ', ' ', ' '))
                i += 3
                in_string = None
                continue
            if in_string == 'single' and source[i] == '"':
                out.append(' ')
                i += 1
                in_string = None
                continue
            if source[i] == '\\' and i + 1 < n:
                out.extend((' ', '\n' if source[i + 1] == '\n' else ' '))
                i += 2
                continue
            ch = source[i]
            if in_string == 'single' and ch == '\n':
                in_string = None
                out.append(ch)
            else:
                out.append('\n' if ch == '\n' else ' ')
            i += 1
    return ''.join(out)


def find_block(text: str, pattern: str, label: str) -> str:
    matches = list(re.finditer(pattern, text))
    if len(matches) != 1:
        raise ValueError(f'expected 1 {label}, found {len(matches)}')
    open_idx = matches[0].end() - 1
    depth = 0
    for pos in range(open_idx, len(text)):
        if text[pos] == '{':
            depth += 1
        elif text[pos] == '}':
            depth -= 1
            if depth == 0:
                return text[matches[0].start():pos + 1]
    raise ValueError(f'unbalanced braces in {label}')


def eval_int_expr(expr: str) -> int:
    cleaned = expr.replace('_', '').strip()
    node = ast.parse(cleaned, mode='eval').body

    def _eval(n: ast.AST) -> int:
        if isinstance(n, ast.Constant) and isinstance(n.value, int):
            return int(n.value)
        if isinstance(n, ast.BinOp) and isinstance(n.op, ast.Mult):
            return _eval(n.left) * _eval(n.right)
        if isinstance(n, ast.BinOp) and isinstance(n.op, ast.Add):
            return _eval(n.left) + _eval(n.right)
        if isinstance(n, ast.BinOp) and isinstance(n.op, ast.Sub):
            return _eval(n.left) - _eval(n.right)
        raise ValueError(f'unsupported integer expression: {expr!r}')

    return _eval(node)


def extract_const_int(block: str, name: str, label: str) -> int:
    m = re.search(rf'\blet\s+{re.escape(name)}\s*(?::\s*Int\s*)?=\s*([0-9_* \t+-]+)', block)
    if not m:
        raise ValueError(f'missing integer constant `{name}` in {label}')
    return eval_int_expr(m.group(1))


def check_all_inserts(
    rel: str,
    block: str,
    cache_expr: str,
    cost_pattern: str,
    message: str,
    failures: list[str],
) -> None:
    pattern = re.compile(rf'\b{re.escape(cache_expr)}\s*\.\s*insert\s*\(')
    matches = list(pattern.finditer(block))
    if not matches:
        failures.append(f'{rel}: no `{cache_expr}.insert(...)` calls found ({message})')
        return
    for match in matches:
        open_paren = match.end() - 1
        depth = 0
        close_paren = None
        for pos in range(open_paren, len(block)):
            ch = block[pos]
            if ch == '(':
                depth += 1
            elif ch == ')':
                depth -= 1
                if depth == 0:
                    close_paren = pos
                    break
        if close_paren is None:
            failures.append(f'{rel}: unbalanced `{cache_expr}.insert(` call')
            return
        call_args = block[open_paren:close_paren + 1]
        if not re.search(cost_pattern, call_args):
            failures.append(f'{rel}: {message}')
            return


def check_sources(sources: dict[str, str]) -> list[str]:
    failures: list[str] = []

    def masked(rel: str) -> str:
        return mask_comments_and_strings(sources[rel])

    # 1. RecentCache two-generation doc & dropOlderGeneration()
    rc_raw = sources[RECENT_CACHE]
    rc_masked = masked(RECENT_CACHE)
    if 'two-generation' not in rc_raw.lower() or '2 * limit' not in rc_raw:
        failures.append(f'{RECENT_CACHE}: RecentCache must document its two-generation bound (`2 * limit`)')
    try:
        drop_block = find_block(rc_masked, r'\bmutating\s+func\s+dropOlderGeneration\s*\(\s*\)\s*\{', 'dropOlderGeneration')
    except ValueError as exc:
        failures.append(f'{RECENT_CACHE}: {exc}')
    else:
        if 'previous.removeAll' not in drop_block or 'previousCost = 0' not in drop_block:
            failures.append(f'{RECENT_CACHE}: dropOlderGeneration must clear previous and reset previousCost')
        if 'current' in drop_block:
            failures.append(f'{RECENT_CACHE}: dropOlderGeneration must not touch current generation')

    # 2. Honest cost factors & combined <= 150 MB across both generations
    md_masked = masked(MARKDOWN_VIEW)
    pr_masked = masked(PROSE_RUN)
    lp_masked = masked(LINK_PARAGRAPH)
    tr_masked = masked(TIMELINE_ROWS)
    h2_masked = masked(HYDRA2)
    h2_raw = sources[HYDRA2]

    budget_limits: dict[str, int] = {}
    try:
        md_struct = find_block(md_masked, r'\bstruct\s+MarkdownView\s*:\s*View\s*,\s*Equatable\s*\{', 'MarkdownView')
        rich_enum = find_block(md_masked, r'\benum\s+RichLink\s*\{', 'RichLink')
        table_struct = find_block(md_masked, r'\bstruct\s+TableBlock\s*:\s*View\s*\{', 'TableBlock')
        prose_struct = find_block(pr_masked, r'\bstruct\s+ProseRunRepresentable\s*:\s*NSViewRepresentable\s*\{', 'ProseRunRepresentable')
        link_struct = find_block(lp_masked, r'\bstruct\s+LinkParagraphView\s*:\s*NSViewRepresentable\s*\{', 'LinkParagraphView')
        digest_cls = find_block(tr_masked, r'\bfinal\s+class\s+DigestCache\s*\{', 'HydraReportRow.DigestCache')
        review_enum = find_block(tr_masked, r'\benum\s+HydraReviewCache\s*\{', 'HydraReviewCache')
        parse_cls = find_block(h2_masked, r'\bprivate\s+final\s+class\s+ParseCache\b[^{]*\{', 'HydraReportNotes.ParseCache')

        budget_limits['MarkdownView.blockCache'] = extract_const_int(md_struct, 'blockCacheCostLimit', 'MarkdownView')
        budget_limits['MarkdownView.segmentCache'] = extract_const_int(md_struct, 'segmentCacheCostLimit', 'MarkdownView')
        budget_limits['RichLink.prettyCache'] = extract_const_int(rich_enum, 'prettyCacheCostLimit', 'RichLink')
        budget_limits['RichLink.scaledCache'] = extract_const_int(rich_enum, 'scaledCacheCostLimit', 'RichLink')
        budget_limits['TableBlock.cellCache'] = extract_const_int(table_struct, 'cellCacheCostLimit', 'TableBlock')
        budget_limits['ProseRunRepresentable.preparedCache'] = extract_const_int(prose_struct, 'preparedCacheCostLimit', 'ProseRunRepresentable')
        budget_limits['LinkParagraphView.attributedCache'] = extract_const_int(link_struct, 'attributedCacheCostLimit', 'LinkParagraphView')
        budget_limits['HydraReviewCache.inlineCache'] = extract_const_int(review_enum, 'inlineCacheCostLimit', 'HydraReviewCache')
        budget_limits['HydraReviewCache.itemsCache'] = extract_const_int(review_enum, 'itemsCacheCostLimit', 'HydraReviewCache')
        budget_limits['HydraReportRow.DigestCache'] = extract_const_int(digest_cls, 'cacheCostLimit', 'DigestCache')
        budget_limits['HydraReportNotes.ParseCache'] = extract_const_int(parse_cls, 'costLimit', 'ParseCache')

        insert_assertions = [
            (MARKDOWN_VIEW, md_struct, 'blockCache', r'utf8\.count\s*\*\s*4\b', 'every blockCache.insert must charge 4 bytes per UTF-8 byte'),
            (MARKDOWN_VIEW, md_struct, 'segmentCache', r'utf8\.count\s*\*\s*4\b', 'every segmentCache.insert must charge 4 bytes per UTF-8 byte'),
            (MARKDOWN_VIEW, rich_enum, 'prettyCache', r'source\.utf8\.count\s*\*\s*12\b', 'every RichLink.prettyCache.insert must charge 12 bytes per UTF-8 byte'),
            (MARKDOWN_VIEW, rich_enum, 'scaledCache', r'source\.utf8\.count\s*\*\s*12\b', 'every RichLink.scaledCache.insert must charge 12 bytes per UTF-8 byte'),
            (MARKDOWN_VIEW, table_struct, 'cellCache', r'normalized\.utf8\.count\s*\*\s*12\b', 'every TableBlock.cellCache.insert must charge 12 bytes per UTF-8 byte'),
            (PROSE_RUN, prose_struct, 'preparedCache', r'\.length\s*\*\s*16\b', 'every ProseRunRepresentable.preparedCache.insert must charge 16 bytes per UTF-16 unit'),
            (LINK_PARAGRAPH, link_struct, 'attributedCache', r'frozen\.length\s*\*\s*16\b', 'every LinkParagraphView.attributedCache.insert must charge 16 bytes per UTF-16 unit'),
            (TIMELINE_ROWS, review_enum, 'inlineCache', r'text\.utf8\.count\s*\*\s*12\b', 'every HydraReviewCache.inlineCache.insert must charge 12 bytes per UTF-8 byte'),
            (TIMELINE_ROWS, review_enum, 'itemsCache', r'reply\.utf8\.count\s*\*\s*3\b', 'every HydraReviewCache.itemsCache.insert must charge 3 bytes per UTF-8 byte'),
            (TIMELINE_ROWS, digest_cls, 'sharedCache', r'text\.utf8\.count\s*\*\s*3\b', 'every HydraReportRow.DigestCache.sharedCache.insert must charge 3 bytes per UTF-8 byte'),
        ]
        for rel, block, cache_expr, cost_pattern, message in insert_assertions:
            check_all_inserts(rel, block, cache_expr, cost_pattern, message, failures)
        if not re.search(r'reply\.utf8\.count\s*\*\s*3\b', parse_cls):
            failures.append(f'{HYDRA2}: HydraReportNotes.ParseCache must charge 3 bytes per UTF-8 byte')
        if 'Notification.Name("TivanoMemoryPressure")' not in h2_raw:
            failures.append(f'{HYDRA2}: ParseCache must observe TivanoMemoryPressure')

        two_gen_total = sum(budget_limits.values()) * 2
        if two_gen_total > MAX_COMBINED_TWO_GEN_BYTES:
            failures.append(
                f'Combined two-generation cache bound {two_gen_total / MIB:.1f} MB exceeds '
                f'{MAX_COMBINED_TWO_GEN_BYTES / MIB:.0f} MB'
            )

        # 3. DiffDetailCache, readingCache, and streaming caches
        diff_enum = find_block(tr_masked, r'\bprivate\s+enum\s+DiffDetailCache\s*\{', 'DiffDetailCache')
        if extract_const_int(diff_enum, 'cacheCostLimit', 'DiffDetailCache') <= 0:
            failures.append(f'{TIMELINE_ROWS}: DiffDetailCache must define a positive cacheCostLimit')
        if 'forName: .memoryPressure' not in diff_enum:
            failures.append(f'{TIMELINE_ROWS}: DiffDetailCache must clear under .memoryPressure')

        deleg_struct = find_block(tr_masked, r'\bstruct\s+HydraDelegationBlock\s*:\s*View\s*\{', 'HydraDelegationBlock')
        if extract_const_int(deleg_struct, 'readingCacheCostLimit', 'HydraDelegationBlock') <= 0:
            failures.append(f'{TIMELINE_ROWS}: HydraDelegationBlock.readingCache must define a positive readingCacheCostLimit')
        if 'forName: .memoryPressure' not in deleg_struct:
            failures.append(f'{TIMELINE_ROWS}: HydraDelegationBlock.readingCache must clear under .memoryPressure')

        if extract_const_int(md_struct, 'streamingParsesCostLimit', 'MarkdownView') <= 0:
            failures.append(f'{MARKDOWN_VIEW}: streamingParses must enforce a byte cost limit')
        if 'releaseStreamingSlots' not in md_struct:
            failures.append(f'{MARKDOWN_VIEW}: MarkdownView must release streaming slots when streaming finishes')
        if extract_const_int(rich_enum, 'streamingPrettyCostLimit', 'RichLink') <= 0:
            failures.append(f'{MARKDOWN_VIEW}: RichLink.streamingPretty must enforce a byte cost limit')
        if extract_const_int(rich_enum, 'streamingScaledCostLimit', 'RichLink') <= 0:
            failures.append(f'{MARKDOWN_VIEW}: RichLink.streamingScaled must enforce a byte cost limit')
        if 'releaseStreamingSlots' not in rich_enum:
            failures.append(f'{MARKDOWN_VIEW}: RichLink must expose releaseStreamingSlots')

        tl_masked = masked(TABLE_LAYOUT)
        solver_enum = find_block(tl_masked, r'\benum\s+MarkdownTableSolver\s*\{', 'MarkdownTableSolver')
        if extract_const_int(solver_enum, 'streamingCostLimit', 'MarkdownTableSolver') <= 0:
            failures.append(f'{TABLE_LAYOUT}: MarkdownTableSolver.streamingSlots must enforce a byte cost limit')

        # 4. ProseRunRepresentable.append paragraph style interning
        append_fn = find_block(prose_struct, r'\bstatic\s+func\s+append\s*\([^{]*\{', 'ProseRunRepresentable.append')
        if 'NSMutableParagraphStyle(' in append_fn:
            failures.append(f'{PROSE_RUN}: ProseRunRepresentable.append must not allocate NSMutableParagraphStyle per paragraph')
        if 'internedParagraphStyle(' not in append_fn:
            failures.append(f'{PROSE_RUN}: ProseRunRepresentable.append must use internedParagraphStyle')
        intern_fn = find_block(prose_struct, r'\bprivate\s+static\s+func\s+internedParagraphStyle\s*\([^{]*\{', 'internedParagraphStyle')
        if 'style.copy() as! NSParagraphStyle' not in intern_fn:
            failures.append(f'{PROSE_RUN}: internedParagraphStyle must freeze an immutable NSParagraphStyle copy')
        if not re.search(r'paragraphStyles\s*=\s*RecentCache<ParagraphStyleKey,\s*NSParagraphStyle>\s*\(\s*limit\s*:', prose_struct):
            failures.append(f'{PROSE_RUN}: ProseRunRepresentable.paragraphStyles must be a bounded RecentCache')

        # 5. Idle trim helper in MarkdownView.swift
        idle_enum = find_block(md_masked, r'\bprivate\s+enum\s+MarkdownIdleTrim\s*\{', 'MarkdownIdleTrim')
        idle_threshold_m = re.search(r'\blet\s+idleThreshold\s*:\s*TimeInterval\s*=\s*([0-9_]+)', idle_enum)
        check_interval_m = re.search(r'\blet\s+checkInterval\s*:\s*TimeInterval\s*=\s*([0-9_]+)', idle_enum)
        if not idle_threshold_m or int(idle_threshold_m.group(1).replace('_', '')) < 300:
            failures.append(f'{MARKDOWN_VIEW}: MarkdownIdleTrim.idleThreshold must be >= 300 seconds (5 minutes)')
        if not check_interval_m or int(check_interval_m.group(1).replace('_', '')) < 60:
            failures.append(f'{MARKDOWN_VIEW}: MarkdownIdleTrim.checkInterval must be >= 60 seconds')
        if 'activeStreamingCount == 0' not in idle_enum:
            failures.append(f'{MARKDOWN_VIEW}: MarkdownIdleTrim must skip while messages are streaming')
        if 'trimOlderGeneration()' not in idle_enum:
            failures.append(f'{MARKDOWN_VIEW}: MarkdownIdleTrim must trim only older generations')
        if 'clearCaches()' in idle_enum or 'assetGeneration' in idle_enum or 'TextHeightMeasurer' in idle_enum:
            failures.append(f'{MARKDOWN_VIEW}: MarkdownIdleTrim must not clear active caches or touch on-screen views')

        # 6. FileIndex in ComposerView.swift
        cv_masked = masked(COMPOSER_VIEW)
        fi_cls = find_block(cv_masked, r'\bfinal\s+class\s+FileIndex\s*\{', 'FileIndex')
        entry_cost = extract_const_int(fi_cls, 'entryCostBytes', 'FileIndex')
        built_cost = extract_const_int(fi_cls, 'builtCacheCostLimit', 'FileIndex')
        if entry_cost < 240 or entry_cost > 300:
            failures.append(f'{COMPOSER_VIEW}: FileIndex.entryCostBytes should be ~260 bytes (got {entry_cost})')
        if built_cost < 2 * 25_000 * entry_cost:
            failures.append(f'{COMPOSER_VIEW}: FileIndex.builtCacheCostLimit ({built_cost}) cannot fit two 25,000-file repos')
        if not re.search(r'\bfinal\s+class\s+Snapshot\b', fi_cls):
            failures.append(f'{COMPOSER_VIEW}: FileIndex.Snapshot must be a reference class shared by live indexes')
        if 'forName: .memoryPressure' not in fi_cls:
            failures.append(f'{COMPOSER_VIEW}: FileIndex must clear its cache under .memoryPressure')

        # 7. DocumentPrefetch, ThumbnailCache, AttachmentPreview
        dp_raw = sources[DOCUMENT_PREFETCH]
        dp_masked = masked(DOCUMENT_PREFETCH)
        dp_cls = find_block(dp_masked, r'\bfinal\s+class\s+DocumentPrefetch\s*:\s*Sendable\s*\{', 'DocumentPrefetch')
        if extract_const_int(dp_cls, 'costMultiplier', 'DocumentPrefetch') != 3:
            failures.append(f'{DOCUMENT_PREFETCH}: DocumentPrefetch.costMultiplier must be 3')
        if not re.search(r'\blimit\s*:\s*Int\s*=\s*12\b', dp_cls):
            failures.append(f'{DOCUMENT_PREFETCH}: DocumentPrefetch must keep default limit = 12')
        if not re.search(r'\bdefaultUnusedLifetime\s*:\s*TimeInterval\s*=\s*60\b', dp_cls):
            failures.append(f'{DOCUMENT_PREFETCH}: DocumentPrefetch must drop entries unused for 60 s')
        if 'Timer.scheduledTimer' in dp_cls or 'repeats: true' in dp_cls:
            failures.append(f'{DOCUMENT_PREFETCH}: DocumentPrefetch must not use a repeating timer')
        if 'Notification.Name("TivanoMemoryPressure")' not in dp_raw:
            failures.append(f'{DOCUMENT_PREFETCH}: DocumentPrefetch must clear under memory pressure')

        tc_masked = masked(THUMBNAIL_CACHE)
        tc_actor = find_block(tc_masked, r'\bactor\s+ThumbnailCache\s*\{', 'ThumbnailCache')
        if 'forName: .memoryPressure' not in tc_actor:
            failures.append(f'{THUMBNAIL_CACHE}: ThumbnailCache must clear under .memoryPressure')
        tm_enum = find_block(tc_masked, r'\benum\s+ThumbnailMemory\s*\{', 'ThumbnailMemory')
        if 'forName: .memoryPressure' not in tm_enum:
            failures.append(f'{THUMBNAIL_CACHE}: ThumbnailMemory must clear under .memoryPressure')

        ap_masked = masked(ATTACHMENT_PREVIEW)
        pi_enum = find_block(ap_masked, r'\benum\s+PreviewImages\s*\{', 'PreviewImages')
        att_m = re.search(
            r'\bvar\s+attachments\s*=\s*RecentCache<String,\s*Attachment>\s*\(\s*limit\s*:\s*(\d+)\s*,\s*costLimit\s*:\s*(\d+)\s*\)',
            pi_enum,
        )
        if not att_m or int(att_m.group(2)) > 256:
            failures.append(f'{ATTACHMENT_PREVIEW}: PreviewImages.attachments must be bounded at <= 256 entries')

        # 8. ThreadSearchIndex sqlite3_db_release_memory
        ts_raw = sources[THREAD_SEARCH]
        ts_masked = masked(THREAD_SEARCH)
        if 'sqlite3_db_release_memory' not in ts_masked:
            failures.append(f'{THREAD_SEARCH}: ThreadSearchIndex must call sqlite3_db_release_memory')
        if 'Notification.Name("TivanoMemoryPressure")' not in ts_raw:
            failures.append(f'{THREAD_SEARCH}: ThreadSearchIndex must observe TivanoMemoryPressure')
        if 'releaseWritePageCacheOnWriteQueue()' not in ts_masked or 'releaseReadPageCacheOnReadQueue()' not in ts_masked:
            failures.append(f'{THREAD_SEARCH}: ThreadSearchIndex must release both connections on their owning queues')

        # 9. ComposerTextView undo limit & post-send clear
        ct_masked = masked(COMPOSER_TEXT_VIEW)
        tv_cls = find_block(ct_masked, r'\bfinal\s+class\s+ComposerNSTextView\s*:\s*NSTextView\s*\{', 'ComposerNSTextView')
        if extract_const_int(tv_cls, 'undoLevelLimit', 'ComposerNSTextView') != 100:
            failures.append(f'{COMPOSER_TEXT_VIEW}: ComposerNSTextView.undoLevelLimit must be 100')
        if 'manager.levelsOfUndo = ComposerNSTextView.undoLevelLimit' not in tv_cls:
            failures.append(f'{COMPOSER_TEXT_VIEW}: ComposerNSTextView must set levelsOfUndo to 100')
        if 'override var undoManager: UndoManager?' not in tv_cls or 'func clearUndoHistory()' not in tv_cls:
            failures.append(f'{COMPOSER_TEXT_VIEW}: ComposerNSTextView must isolate its UndoManager and expose clearUndoHistory()')
        # Undo entries hold ranges in the text they were recorded for: undoing one after a
        # shorter draft took its place raises NSRangeException, so replacing text drops them.
        update_fn = find_block(ct_masked, r'\bfunc\s+updateNSView\s*\([^)]*\)\s*\{', 'ComposerTextView.updateNSView')
        replaced = [line.strip() for line in update_fn.splitlines() if line.strip()]
        replacements = [index for index, line in enumerate(replaced) if line == 'textView.setModelText(text)']
        if not replacements or any(replaced[index + 1] != 'textView.clearUndoHistory()' for index in replacements):
            failures.append(f'{COMPOSER_TEXT_VIEW}: updateNSView must clear the undo history right after every setModelText')
        send_fn = find_block(cv_masked, r'\bprivate\s+func\s+send\s*\(\s*\)\s*\{', 'ComposerView.send')
        if 'controller.clearUndoHistory()' not in send_fn:
            failures.append(f'{COMPOSER_VIEW}: ComposerView.send must call controller.clearUndoHistory() after sending')

    except ValueError as exc:
        failures.append(str(exc))

    return failures


def run_negative_controls(sources: dict[str, str]) -> list[str]:
    failures: list[str] = []

    mutations = [
        (
            'old understated prettyCache cost (3x instead of 12x)',
            MARKDOWN_VIEW,
            'prettyCache.insert(value, for: key, cost: max(64, source.utf8.count * 12))',
            'prettyCache.insert(value, for: key, cost: source.utf8.count * 3)',
        ),
        (
            'old understated preparedCache cost (4x instead of 16x)',
            PROSE_RUN,
            'preparedCache.insert(prepared, for: key, cost: max(64, frozen.length * 16))',
            'preparedCache.insert(prepared, for: key, cost: max(64, frozen.length * 4))',
        ),
        (
            'combined cache limits exceeding 150 MB two-gen budget',
            PROSE_RUN,
            'private static let preparedCacheCostLimit = 20 * 1024 * 1024',
            'private static let preparedCacheCostLimit = 80 * 1024 * 1024',
        ),
        (
            'missing memoryPressure hook on DiffDetailCache',
            TIMELINE_ROWS,
            'private static func armMemoryPressureIfNeeded() {\n        guard memoryPressureObserver == nil else { return }\n        memoryPressureObserver = NotificationCenter.default.addObserver(\n            forName: .memoryPressure, object: nil, queue: .main\n        ) { _ in\n            MainActor.assumeIsolated {\n                cache = RecentCache(',
            'private static func armMemoryPressureIfNeeded() {\n        guard memoryPressureObserver == nil else { return }\n        memoryPressureObserver = NotificationCenter.default.addObserver(\n            forName: .init("other"), object: nil, queue: .main\n        ) { _ in\n            MainActor.assumeIsolated {\n                cache = RecentCache(',
        ),
        (
            'direct NSMutableParagraphStyle allocation in ProseRunRepresentable.append',
            PROSE_RUN,
            'let style = internedParagraphStyle(\n                firstLineHeadIndent: indent,',
            'let style = NSMutableParagraphStyle(); _ = internedParagraphStyle(\n                firstLineHeadIndent: indent,',
        ),
        (
            'idle trim repeating timer faster than 60 s',
            MARKDOWN_VIEW,
            'static let checkInterval: TimeInterval = 60',
            'static let checkInterval: TimeInterval = 15',
        ),
        (
            'old FileIndex 96-byte cost per entry',
            COMPOSER_VIEW,
            'private static let entryCostBytes = 260',
            'private static let entryCostBytes = 96',
        ),
        (
            'missing memoryPressure hook on ThumbnailCache',
            THUMBNAIL_CACHE,
            'forName: .memoryPressure,\n            object: nil,\n            queue: nil',
            'forName: .init("noop"),\n            object: nil,\n            queue: nil',
        ),
        (
            'missing sqlite3_db_release_memory in ThreadSearchIndex',
            THREAD_SEARCH,
            'sqlite3_db_release_memory(db)',
            '_ = db',
        ),
        (
            'missing undoLevelLimit = 100 in ComposerNSTextView',
            COMPOSER_TEXT_VIEW,
            'static let undoLevelLimit = 100',
            'static let undoLevelLimit = 0',
        ),
        (
            'undo history kept when another draft replaces the text',
            COMPOSER_TEXT_VIEW,
            '            textView.clearUndoHistory()\n            let end =',
            '            if text.isEmpty { textView.clearUndoHistory() }\n            let end =',
        ),
    ]

    for label, rel, old, new in mutations:
        if old not in sources[rel]:
            failures.append(f'negative control setup broken ({label}): marker not found in {rel}')
            continue
        mutated = dict(sources)
        mutated[rel] = sources[rel].replace(old, new)
        result = check_sources(mutated)
        if not result:
            failures.append(f'negative control failed ({label}): mutated source unexpectedly passed')

    return failures


def main() -> int:
    rel_paths = (
        RECENT_CACHE,
        THUMBNAIL_CACHE,
        DOCUMENT_PREFETCH,
        THREAD_SEARCH,
        HYDRA2,
        ATTACHMENT_PREVIEW,
        TABLE_LAYOUT,
        LINK_PARAGRAPH,
        PROSE_RUN,
        MARKDOWN_VIEW,
        TIMELINE_ROWS,
        COMPOSER_VIEW,
        COMPOSER_TEXT_VIEW,
    )
    sources: dict[str, str] = {}
    for rel in rel_paths:
        path = ROOT / rel
        if not path.is_file():
            print(f'FAIL: missing file {rel}', file=sys.stderr)
            return 1
        sources[rel] = path.read_text(encoding='utf-8')

    failures = check_sources(sources)
    if failures:
        for failure in failures:
            print('FAIL: ' + failure, file=sys.stderr)
        return 1

    control_failures = run_negative_controls(sources)
    if control_failures:
        for failure in control_failures:
            print('FAIL: ' + failure, file=sys.stderr)
        return 1

    print(
        'PASS: cache_cost_checks '
        '(honest cost multipliers, <=150 MB 2-gen budget, memory-pressure & idle-trim hooks, '
        'paragraph style interning, FileIndex sharing, DocumentPrefetch 60s expiry, '
        'SQLite page cache release, Composer undo cap + 10 negative controls)'
    )
    return 0


if __name__ == '__main__':
    raise SystemExit(main())
