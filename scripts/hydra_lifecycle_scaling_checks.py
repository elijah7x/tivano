#!/usr/bin/env python3
"""Offline source guards for Hydra lifecycle scaling and bounded markdown glyph caches.

Guards the scaling invariants introduced under the sub-agent scale commission:
1. AppModel.hydraTeam(of:) reads the parent's child list rather than filtering all threads.
2. AppModel.insertHydraHead(...) computes hydraTeam(of:) once per spawn.
3. AppModel.hasRunningTivanoHead and watchHydraHeads() iterate running heads via
   parentsWithRunningHeads and children(of:) rather than scanning all threads.
4. AppModel.finishHydraHead(...) clears isInPanel after the hold and, whatever the panel shows
   and however the head ended, starts scheduleFinishedHeadRelease(id), which retries
   releaseIdleRuntime(id) while a save or a closing session still refuses it.
5. TimelineBlockCache provides @MainActor static removeThread(_:) and removeAll().
6. LinkParagraphView.dragonCache and MarkdownBlockView.glyphCache are bounded cost-limited
   RecentCaches purged on memory pressure.
"""
from __future__ import annotations

import os
from pathlib import Path
import re
import sys

sys.dont_write_bytecode = True

ROOT = Path(os.environ.get('TIVANO_CHECK_ROOT') or Path(__file__).resolve().parents[1]).resolve()
APP_HYDRA = ROOT / 'Tivano/App/AppModel+Hydra.swift'
TIMELINE = ROOT / 'Tivano/App/Views/Chat/ThreadTimeline.swift'
LINK_PARAGRAPH = ROOT / 'Tivano/UI/Markdown/LinkParagraphView.swift'
MARKDOWN_VIEW = ROOT / 'Tivano/UI/Markdown/MarkdownView.swift'

SWIFT_TOKEN = re.compile(r'"|#+"|//|/\*')
RAW_STRING_OPENING = re.compile(r'#+"')


def skip_swift_string(text, index):
    hashes = 0
    while text.startswith('#', index + hashes):
        hashes += 1
    start = index + hashes
    multi_line = text.startswith('"""', start)
    quote = '"""' if multi_line else '"'
    closing = quote + '#' * hashes
    escape = '\\' + '#' * hashes
    position = start + len(quote)
    while position < len(text):
        if text.startswith(closing, position):
            return position + len(closing)
        if text.startswith(escape, position):
            position += len(escape)
            if text.startswith('(', position):
                position = skip_swift_interpolation(text, position + 1)
            else:
                position += 1
            continue
        if text[position] == '\n' and not multi_line:
            return position
        position += 1
    return len(text)


def skip_swift_interpolation(text, index):
    depth = 1
    position = index
    while position < len(text):
        if text[position] == '"' or RAW_STRING_OPENING.match(text, position):
            position = skip_swift_string(text, position)
            continue
        if text[position] == '(':
            depth += 1
        elif text[position] == ')':
            depth -= 1
            if depth == 0:
                return position + 1
        position += 1
    return len(text)


def skip_block_comment(text, index):
    depth = 0
    position = index
    while position < len(text):
        if text.startswith('/*', position):
            depth += 1
            position += 2
        elif text.startswith('*/', position):
            depth -= 1
            position += 2
            if depth == 0:
                return position
        else:
            position += 1
    return len(text)


def swift_code(text):
    """Strip Swift comments and empty string literals so comments never satisfy or trip markers."""
    out = []
    position = 0
    while True:
        match = SWIFT_TOKEN.search(text, position)
        if match is None:
            out.append(text[position:])
            return ''.join(out)
        out.append(text[position:match.start()])
        token = match.group()
        if token == '//':
            end = text.find('\n', match.start())
            position = len(text) if end < 0 else end
            out.append(' ')
        elif token == '/*':
            position = skip_block_comment(text, match.start())
            out.append(' ')
        else:
            position = skip_swift_string(text, match.start())
            out.append('""')


def find_matching_brace(text, open_index):
    if open_index < 0 or open_index >= len(text) or text[open_index] != '{':
        return -1
    depth = 0
    for index in range(open_index, len(text)):
        ch = text[index]
        if ch == '{':
            depth += 1
        elif ch == '}':
            depth -= 1
            if depth == 0:
                return index
    return -1


def extract_unique_block(code, pattern, label, failures):
    matches = list(re.finditer(pattern, code))
    if len(matches) != 1:
        failures.append(f'{label}: expected 1 match for {pattern!r}, found {len(matches)}; update the extraction marker')
        return None
    match = matches[0]
    search_from = match.end() - (1 if match.group(0).endswith('{') else 0)
    opening = code.find('{', search_from)
    closing = find_matching_brace(code, opening)
    if closing < 0:
        failures.append(f'{label}: could not find balanced braces after {pattern!r}')
        return None
    return code[match.start():closing + 1]


def check_hydra_model(code, failures):
    team_body = extract_unique_block(
        code,
        r'(?m)^[ \t]*func\s+hydraTeam\s*\(\s*of\s+parentID\s*:\s*UUID\s*\)\s*->\s*\[ChatThread\]',
        'AppModel.hydraTeam(of:)',
        failures,
    )
    if team_body is not None:
        if 'children(of: parentID)' not in team_body and 'childCells' not in team_body:
            failures.append('AppModel.hydraTeam(of:) must read children(of: parentID) or childCells')
        if re.search(r'\b(?:threads|threadStorage|threadsUnobserved)\b', team_body):
            failures.append('AppModel.hydraTeam(of:) must not scan all threads')

    insert_body = extract_unique_block(
        code,
        r'(?m)^[ \t]*private\s+func\s+insertHydraHead\s*\(',
        'AppModel.insertHydraHead(...)',
        failures,
    )
    if insert_body is not None:
        calls = len(re.findall(r'\bhydraTeam\s*\(\s*of\s*:', insert_body))
        if calls != 1:
            failures.append(f'AppModel.insertHydraHead(...) must call hydraTeam(of:) once, found {calls}')

    has_running_body = extract_unique_block(
        code,
        r'(?m)^[ \t]*private\s+var\s+hasRunningTivanoHead\s*:\s*Bool\b',
        'AppModel.hasRunningTivanoHead',
        failures,
    )
    if has_running_body is not None:
        if 'parentsWithRunningHeads' not in has_running_body:
            failures.append('AppModel.hasRunningTivanoHead must query parentsWithRunningHeads')
        if 'children(of:' not in has_running_body and 'childCells' not in has_running_body:
            failures.append('AppModel.hasRunningTivanoHead must read each running parent\'s child list')
        if re.search(r'\b(?:threads|threadStorage|threadsUnobserved)\b', has_running_body):
            failures.append('AppModel.hasRunningTivanoHead must not scan all threads')

    watch_body = extract_unique_block(
        code,
        r'(?m)^[ \t]*private\s+func\s+watchHydraHeads\s*\(\s*\)',
        'AppModel.watchHydraHeads()',
        failures,
    )
    if watch_body is not None:
        if 'parentsWithRunningHeads' not in watch_body:
            failures.append('AppModel.watchHydraHeads() must iterate parentsWithRunningHeads')
        if 'children(of:' not in watch_body and 'childCells' not in watch_body:
            failures.append('AppModel.watchHydraHeads() must inspect running parents\' child lists')
        if re.search(r'\b(?:threads|threadStorage|threadsUnobserved)\b', watch_body):
            failures.append('AppModel.watchHydraHeads() must not iterate all threads')
        for marker in ('HydraWatchdog.abandonedAfter', 'HydraWatchdog.stalledAfter', 'HydraWatchdog.thinkingAfter'):
            if marker not in watch_body:
                failures.append(f'AppModel.watchHydraHeads() is missing timeout marker {marker}')

    finish_body = extract_unique_block(
        code,
        r'(?m)^[ \t]*func\s+finishHydraHead\s*\(',
        'AppModel.finishHydraHead(...)',
        failures,
    )
    if finish_body is not None:
        hold_pos = finish_body.find('HydraPanel.finishHold')
        if hold_pos < 0:
            failures.append('AppModel.finishHydraHead(...) is missing the HydraPanel.finishHold marker')
        else:
            task_matches = list(re.finditer(r'\bTask\s*\{', finish_body[:hold_pos]))
            if not task_matches:
                failures.append('AppModel.finishHydraHead(...) is missing the Task block around HydraPanel.finishHold')
            else:
                task_open = task_matches[-1].end() - 1
                task_close = find_matching_brace(finish_body, task_open)
                if task_close < 0 or hold_pos >= task_close:
                    failures.append('AppModel.finishHydraHead(...) panel-clear Task block does not enclose HydraPanel.finishHold')
                else:
                    panel_task = finish_body[task_matches[-1].start():task_close + 1]
                    clear_pos = panel_task.find('$0.isInPanel = false')
                    if clear_pos < 0:
                        failures.append('AppModel.finishHydraHead(...) panel-clear Task must clear $0.isInPanel = false')
                    outside = finish_body[:task_matches[-1].start()] + finish_body[task_close + 1:]
                    if not re.search(r'(?m)^        scheduleFinishedHeadRelease\s*\(\s*id\s*\)', outside):
                        failures.append('AppModel.finishHydraHead(...) must call scheduleFinishedHeadRelease(id) outside the panel-clear Task and any condition')
    release_body = extract_unique_block(
        code,
        r'\bfunc\s+scheduleFinishedHeadRelease\b',
        'AppModel.scheduleFinishedHeadRelease(...)',
        failures,
    )
    if release_body is not None:
        if not re.search(r'\bfor\s+delay\s+in\s+\[[^\]]+(?:,[^\]]+){2,}\]', release_body):
            failures.append('AppModel.scheduleFinishedHeadRelease(...) must retry over several delays')
        if not re.search(r'\bif\s+self\.releaseIdleRuntime\s*\(\s*id\s*\)\s*\{\s*break\s*\}', release_body):
            failures.append('AppModel.scheduleFinishedHeadRelease(...) must stop only once releaseIdleRuntime(id) succeeds')
        if not re.search(r'isFinished\s*==\s*true', release_body):
            failures.append('AppModel.scheduleFinishedHeadRelease(...) must leave a head that runs again alone')


def check_timeline_block_cache(code, failures):
    cache_body = extract_unique_block(
        code,
        r'(?m)^[ \t]*@MainActor\s+final\s+class\s+TimelineBlockCache\b',
        'TimelineBlockCache',
        failures,
    )
    if cache_body is None:
        return

    remove_thread = extract_unique_block(
        cache_body,
        r'(?m)^[ \t]*(?:@MainActor\s+)?static\s+func\s+removeThread\s*\(\s*_\s+id\s*:\s*UUID\s*\)',
        'TimelineBlockCache.removeThread(_:)',
        failures,
    )
    if remove_thread is not None:
        if 'shared.removeValue(forKey: id)' not in remove_thread:
            failures.append('TimelineBlockCache.removeThread(_:) must remove id from shared')
        if 'order.removeAll' not in remove_thread:
            failures.append('TimelineBlockCache.removeThread(_:) must remove id from order')

    remove_all = extract_unique_block(
        cache_body,
        r'(?m)^[ \t]*(?:@MainActor\s+)?static\s+func\s+removeAll\s*\(\s*\)',
        'TimelineBlockCache.removeAll()',
        failures,
    )
    if remove_all is not None:
        if 'shared.removeAll(' not in remove_all:
            failures.append('TimelineBlockCache.removeAll() must clear shared')
        if 'order.removeAll(' not in remove_all:
            failures.append('TimelineBlockCache.removeAll() must clear order')


def check_bounded_markdown_caches(link_code, markdown_code, failures):
    link_body = extract_unique_block(
        link_code,
        r'(?m)^[ \t]*struct\s+LinkParagraphView\s*:\s*NSViewRepresentable\b',
        'LinkParagraphView',
        failures,
    )
    if link_body is not None:
        if re.search(r'\bvar\s+dragonCache\s*:\s*\[', link_body):
            failures.append('LinkParagraphView.dragonCache must not be an unbounded dictionary')
        if not re.search(
            r'@MainActor\s+private\s+static\s+var\s+dragonCache\s*=\s*RecentCache<\s*String\s*,\s*NSImage\s*>\s*\([^)]*\blimit\s*:[^)]*\bcostLimit\s*:',
            link_body,
        ):
            failures.append('LinkParagraphView.dragonCache must use a cost-limited RecentCache<String, NSImage>')

        dragon_image = extract_unique_block(
            link_body,
            r'(?m)^[ \t]*(?:@MainActor\s+)?private\s+static\s+func\s+dragonImage\s*\(',
            'LinkParagraphView.dragonImage(_:size:)',
            failures,
        )
        if dragon_image is not None:
            if 'dragonCache.value(for:' not in dragon_image:
                failures.append('LinkParagraphView.dragonImage(_:size:) must read dragonCache.value(for:)')
            if not re.search(r'\bdragonCache\.insert\s*\([^)]*\bcost\s*:', dragon_image):
                failures.append('LinkParagraphView.dragonImage(_:size:) must insert into dragonCache with an explicit cost')

        clear_link = extract_unique_block(
            link_body,
            r'(?m)^[ \t]*(?:@MainActor\s+)?static\s+func\s+clearCache\s*\(\s*\)',
            'LinkParagraphView.clearCache()',
            failures,
        )
        if clear_link is not None:
            if not re.search(
                r'\bdragonCache\s*=\s*RecentCache<\s*String\s*,\s*NSImage\s*>\s*\([^)]*\blimit\s*:[^)]*\bcostLimit\s*:',
                clear_link,
            ):
                failures.append('LinkParagraphView.clearCache() must purge dragonCache')

    block_body = extract_unique_block(
        markdown_code,
        r'(?m)^[ \t]*struct\s+MarkdownBlockView\s*:\s*View\s*,\s*Equatable\b',
        'MarkdownBlockView',
        failures,
    )
    if block_body is not None:
        if re.search(r'\bvar\s+glyphCache\s*:\s*\[', block_body):
            failures.append('MarkdownBlockView.glyphCache must not be an unbounded dictionary')
        if not re.search(
            r'@MainActor\s+private\s+static\s+var\s+glyphCache\s*=\s*RecentCache<\s*String\s*,\s*Image\s*>\s*\([^)]*\blimit\s*:[^)]*\bcostLimit\s*:',
            block_body,
        ):
            failures.append('MarkdownBlockView.glyphCache must use a cost-limited RecentCache<String, Image>')

        mention_glyph = extract_unique_block(
            block_body,
            r'(?m)^[ \t]*(?:@MainActor\s+)?static\s+func\s+mentionGlyph\s*\(',
            'MarkdownBlockView.mentionGlyph(_:size:)',
            failures,
        )
        if mention_glyph is not None:
            if 'glyphCache.value(for:' not in mention_glyph:
                failures.append('MarkdownBlockView.mentionGlyph(_:size:) must read glyphCache.value(for:)')
            if not re.search(r'\bglyphCache\.insert\s*\([^)]*\bcost\s*:', mention_glyph):
                failures.append('MarkdownBlockView.mentionGlyph(_:size:) must insert into glyphCache with an explicit cost')

        clear_block = extract_unique_block(
            block_body,
            r'(?m)^[ \t]*(?:@MainActor\s+)?fileprivate\s+static\s+func\s+clearCaches\s*\(\s*\)',
            'MarkdownBlockView.clearCaches()',
            failures,
        )
        if clear_block is not None:
            if not re.search(
                r'\bglyphCache\s*=\s*RecentCache<\s*String\s*,\s*Image\s*>\s*\([^)]*\blimit\s*:[^)]*\bcostLimit\s*:',
                clear_block,
            ):
                failures.append('MarkdownBlockView.clearCaches() must purge glyphCache')

    pressure_body = extract_unique_block(
        markdown_code,
        r'(?m)^[ \t]*private\s+enum\s+MarkdownMemoryPressure\b',
        'MarkdownMemoryPressure',
        failures,
    )
    if pressure_body is not None:
        for marker in ('.memoryPressure', 'MarkdownBlockView.clearCaches()', 'LinkParagraphView.clearCache()'):
            if marker not in pressure_body:
                failures.append(f'MarkdownMemoryPressure must invoke {marker}')


def main():
    failures = []
    sources = {}
    for path in (APP_HYDRA, TIMELINE, LINK_PARAGRAPH, MARKDOWN_VIEW):
        if not path.is_file():
            failures.append(f'missing source file: {path.relative_to(ROOT)}')
        else:
            sources[path] = swift_code(path.read_text(encoding='utf-8'))

    if APP_HYDRA in sources:
        check_hydra_model(sources[APP_HYDRA], failures)
    if TIMELINE in sources:
        check_timeline_block_cache(sources[TIMELINE], failures)
    if LINK_PARAGRAPH in sources and MARKDOWN_VIEW in sources:
        check_bounded_markdown_caches(sources[LINK_PARAGRAPH], sources[MARKDOWN_VIEW], failures)

    if failures:
        for failure in failures:
            print(f'FAIL: {failure}', file=sys.stderr)
        return 1

    print('OK: Hydra team lookups, watchdog iteration, finished-head release, TimelineBlockCache eviction, and bounded markdown glyph caches verified')
    return 0


if __name__ == '__main__':
    raise SystemExit(main())
