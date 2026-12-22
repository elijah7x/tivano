#!/usr/bin/env python3
"""Offline static checks for narrowing sidebar invalidation.

Enforces invariants across SidebarView, HydraGlyph, ThreadRuntime, and AppModel:
1. `HeadCardsRow` conforms to `Equatable` (excluding closures), its call sites apply
   `.equatable()`, its `body` does not call `model.isSelected` or `model.existingRuntime`
   directly, and avatar rendering lives in an `Equatable` `HeadAvatarTile` leaf view.
2. `HeadCardsRow` seeds width from `model.sidebar.width` minus horizontal insets, keeps
   `.onGeometryChange` as correction, avoids `ForEach(rows, id: \\.first?.id)` in favor
   of stable row index identity (`ForEach(rows.indices, id: \\.self)`), and suppresses
   the `cardRows` animation on initial measurement.
3. `SidebarView` does not store or read `isListScrolling` in its `body`; scroll hit
   testing is isolated to `SidebarScrollHitTesting` backed by `ObservedValue`, and
   `SidebarScrollState` updates `magnifier.setDisabled(...)` directly on scroll/settle.
4. `PlacementCache` exposes a monotonic `UInt64` generation and `SidebarItemCache`
   compares `UInt64` generations instead of `[ThreadPlacement]` arrays; `ProjectRow`
   conforms to `Equatable` and applies `.equatable()` at call sites. `SidebarItemCache.Key`
   does not carry `parentsShowingHeads`, and `PlacementCache.generation(for:)` tracks
   `foldedParentsWithHeads` from each thread's `foldsHelpers`.
5. `HydraBreathRingView.configure` early-returns before `CATransaction.begin()` when
   `color`, `lineWidth`, and `animated` are unchanged.
6. `ThreadRuntime.hasWorkingHelpers` walks `app.childIDs(of:)` (ids only) rather than
   `app.children(of:)`, so a lead's sidebar badge does not depend on every sub-agent's
   thread cell, and `AppModel.childIDs(of:)` is not `private`.
7. `SidebarView` has no helper-stub row path (`HelperStubRow`, `HelperStubFace`, or
   `case helperStub`) and no `.animation(..., value: model.threadCount)` invalidation;
   `helperItems` checks `foldsHelpers` and returns `[]` when folded;
   `SidebarThreadInteraction` keeps `showsFold = showsActions && onToggleFold != nil`
   hover-only.
8. `AppModel.placementChanged` compares `previous.isInPanel != thread.isInPanel` only
   after its `if thread.isHydraHead { return false }` early return, because a head's
   position never depends on panel membership.
"""
from __future__ import annotations

from pathlib import Path
import re
import sys

sys.dont_write_bytecode = True

ROOT = Path(__file__).resolve().parents[1]

SIDEBAR_VIEW = 'Tivano/App/Views/Sidebar/SidebarView.swift'
HYDRA_GLYPH = 'Tivano/UI/Common/HydraGlyph.swift'
THREAD_RUNTIME = 'Tivano/App/Runtime/ThreadRuntime.swift'
APP_MODEL = 'Tivano/App/AppModel.swift'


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


def has_folds_guard_returning_empty(masked: str) -> bool:
    for match in re.finditer(r'\b(guard|if)\b', masked):
        keyword = match.group(1)
        if keyword == 'guard':
            else_match = re.search(r'\belse\s*\{', masked[match.end():])
            if else_match is None:
                continue
            condition_end = match.end() + else_match.start()
            open_brace = match.end() + else_match.end() - 1
        else:
            open_brace = masked.find('{', match.end())
            if open_brace == -1:
                continue
            condition_end = open_brace
        if not re.search(r'\bthread\s*\.\s*foldsHelpers\b', masked[match.end():condition_end]):
            continue
        try:
            close_brace = find_matching_delim(masked, open_brace, '{', '}', 'foldsHelpers branch')
        except ValueError:
            continue
        if re.search(r'\breturn\s*\[\s*\]', masked[open_brace:close_brace + 1]):
            return True
    return False


def check_call_sites_equatable(
    masked: str,
    raw: str,
    rel: str,
    type_name: str,
    failures: list[str],
) -> None:
    matches = list(re.finditer(rf'\b{re.escape(type_name)}\s*\(', masked))
    if not matches:
        failures.append(f'{rel}: expected at least 1 call site of {type_name}(...)')
        return
    for match in matches:
        open_paren = match.end() - 1
        try:
            pos = find_matching_delim(masked, open_paren, '(', ')', f'{type_name}(...)') + 1
            while pos < len(masked) and masked[pos].isspace():
                pos += 1
            if pos < len(masked) and masked[pos] == '{':
                pos = find_matching_delim(masked, pos, '{', '}', f'{type_name} trailing closure') + 1
                while pos < len(masked) and masked[pos].isspace():
                    pos += 1
        except ValueError as exc:
            failures.append(f'{rel}: {exc}')
            continue
        if not re.match(r'\.\s*equatable\s*\(\s*\)', masked[pos:]):
            line = raw[:match.start()].count('\n') + 1
            failures.append(f'{rel}:{line}: {type_name} call site must apply `.equatable()`')


def check_sidebar_view_source(raw: str) -> list[str]:
    failures: list[str] = []
    code, masked = strip_comments_and_mask_strings(raw)

    # 1. No unstable row identity in ForEach(rows, id: \.first?.id)
    if re.search(r'\bForEach\s*\(\s*rows\s*,\s*id\s*:\s*\\\.\s*first\?\.\s*id\s*\)', masked):
        failures.append(
            f'{SIDEBAR_VIEW}: must not use `ForEach(rows, id: \\.first?.id)` '
            '(use stable row index identity instead)'
        )

    # 2. HeadCardsRow: Equatable, .equatable() call sites, leaf HeadAvatarTile, width seeding
    try:
        _, _, head_cards_code, head_cards_masked = find_block(
            code,
            masked,
            r'\bstruct\s+HeadCardsRow\s*:\s*View\s*,\s*Equatable\s*\{',
            'struct HeadCardsRow: View, Equatable',
        )
        _, _, head_cards_body, head_cards_body_masked = find_block(
            head_cards_code,
            head_cards_masked,
            r'\bvar\s+body\s*:\s*some\s+View\s*\{',
            'HeadCardsRow.body',
        )
    except ValueError as exc:
        failures.append(f'{SIDEBAR_VIEW}: {exc}')
    else:
        if not re.search(r'\bstatic\s+func\s+==\s*\(', head_cards_masked):
            failures.append(f'{SIDEBAR_VIEW}: HeadCardsRow must implement explicit `static func ==`')
        if re.search(r'\bmodel\s*\.\s*isSelected\b', head_cards_body_masked):
            failures.append(
                f'{SIDEBAR_VIEW}: HeadCardsRow.body must not call `model.isSelected` directly '
                '(delegate to HeadAvatarTile)'
            )
        if re.search(r'\bmodel\s*\.\s*existingRuntime\b', head_cards_body_masked):
            failures.append(
                f'{SIDEBAR_VIEW}: HeadCardsRow.body must not call `model.existingRuntime` directly '
                '(delegate to HeadAvatarTile)'
            )
        if not re.search(r'\bForEach\s*\(\s*rows\s*\.\s*indices\s*,\s*id\s*:\s*\\\.\s*self\s*\)', head_cards_body_masked):
            failures.append(
                f'{SIDEBAR_VIEW}: HeadCardsRow.body must iterate rows with stable index identity '
                '`ForEach(rows.indices, id: \\.self)`'
            )
        if not re.search(r'\bmodel\s*\.\s*sidebar\s*\.\s*width\b', head_cards_body_masked):
            failures.append(f'{SIDEBAR_VIEW}: HeadCardsRow must seed width from `model.sidebar.width`')
        if not re.search(r'\bChrome\s*\.\s*listInset\b', head_cards_masked) or not re.search(
            r'\bThreadRowMetrics\s*\.\s*folderIndent\b', head_cards_masked
        ):
            failures.append(
                f'{SIDEBAR_VIEW}: HeadCardsRow width seeding must account for `Chrome.listInset` '
                'and `ThreadRowMetrics.folderIndent`'
            )
        if not re.search(r'\.onGeometryChange\s*\(', head_cards_body_masked):
            failures.append(f'{SIDEBAR_VIEW}: HeadCardsRow must keep `.onGeometryChange` width correction')
        if not re.search(
            r'\.animation\s*\(\s*widthState\s*\.\s*hasMeasured\s*\?\s*\.snappy\s*\(\s*duration\s*:\s*0\.18\s*\)\s*:\s*nil\s*,\s*value\s*:\s*cardRows\s*\)',
            head_cards_body_masked,
        ):
            failures.append(
                f'{SIDEBAR_VIEW}: HeadCardsRow must gate the `cardRows` animation on initial measurement'
            )
        if not re.search(r'\bHeadAvatarTile\s*\(', head_cards_body_masked):
            failures.append(f'{SIDEBAR_VIEW}: HeadCardsRow.body must render heads via `HeadAvatarTile`')

    check_call_sites_equatable(masked, raw, SIDEBAR_VIEW, 'HeadCardsRow', failures)
    check_call_sites_equatable(masked, raw, SIDEBAR_VIEW, 'HeadAvatarTile', failures)

    try:
        _, _, tile_code, tile_masked = find_block(
            code,
            masked,
            r'\bstruct\s+HeadAvatarTile\s*:\s*View\s*,\s*Equatable\s*\{',
            'struct HeadAvatarTile: View, Equatable',
        )
    except ValueError as exc:
        failures.append(f'{SIDEBAR_VIEW}: {exc}')
    else:
        for label, pattern in (
            ('static func ==', r'\bstatic\s+func\s+==\s*\('),
            ('model.thread(...)', r'\bmodel\s*\.\s*thread\s*\('),
            ('model.isSelected(...)', r'\bmodel\s*\.\s*isSelected\s*\('),
            ('model.existingRuntime(for:)', r'\bmodel\s*\.\s*existingRuntime\s*\(\s*for\s*:'),
        ):
            if not re.search(pattern, tile_masked):
                failures.append(f'{SIDEBAR_VIEW}: HeadAvatarTile missing {label}')

    # 3. SidebarView scroll freeze: no isListScrolling in SidebarView.body; ObservedValue modifier instead
    try:
        _, _, sidebar_code, sidebar_masked = find_block(
            code, masked, r'\bstruct\s+SidebarView\s*:\s*View\s*\{', 'struct SidebarView'
        )
        _, _, sidebar_body, sidebar_body_masked = find_block(
            sidebar_code, sidebar_masked, r'\bvar\s+body\s*:\s*some\s+View\s*\{', 'SidebarView.body'
        )
    except ValueError as exc:
        failures.append(f'{SIDEBAR_VIEW}: {exc}')
    else:
        if re.search(r'\bisListScrolling\b', sidebar_masked):
            failures.append(
                f'{SIDEBAR_VIEW}: SidebarView must not use `@State isListScrolling` '
                '(keep scroll freeze in SidebarScrollState / ObservedValue)'
            )
        if re.search(r'\bscrollState\s*\.\s*isScrolling\s*\.\s*value\b', sidebar_body_masked):
            failures.append(
                f'{SIDEBAR_VIEW}: SidebarView.body must not read `scrollState.isScrolling.value` directly'
            )
        if not re.search(r'\.modifier\s*\(\s*SidebarScrollHitTesting\s*\(', sidebar_body_masked):
            failures.append(
                f'{SIDEBAR_VIEW}: SidebarView.body must attach `.modifier(SidebarScrollHitTesting(...))`'
            )

    try:
        _, _, hit_code, hit_masked = find_block(
            code,
            masked,
            r'\bstruct\s+SidebarScrollHitTesting\s*:\s*ViewModifier\s*\{',
            'struct SidebarScrollHitTesting',
        )
    except ValueError as exc:
        failures.append(f'{SIDEBAR_VIEW}: {exc}')
    else:
        if not re.search(r'\bObservedValue\s*<\s*Bool\s*>', hit_masked):
            failures.append(f'{SIDEBAR_VIEW}: SidebarScrollHitTesting must read `ObservedValue<Bool>`')
        if not re.search(r'\.allowsHitTesting\s*\(\s*!\s*isScrolling\s*\.\s*value\s*\)', hit_masked):
            failures.append(
                f'{SIDEBAR_VIEW}: SidebarScrollHitTesting must apply `.allowsHitTesting(!isScrolling.value)`'
            )

    try:
        _, _, scroll_state_code, scroll_state_masked = find_block(
            code,
            masked,
            r'\bfinal\s+class\s+SidebarScrollState\b[^{]*\{',
            'final class SidebarScrollState',
        )
    except ValueError as exc:
        failures.append(f'{SIDEBAR_VIEW}: {exc}')
    else:
        if not re.search(r'\bObservedValue\s*\(\s*false\s*\)', scroll_state_masked):
            failures.append(f'{SIDEBAR_VIEW}: SidebarScrollState must back `isScrolling` with `ObservedValue(false)`')
        if not re.search(r'\bmagnifier\s*\.\s*setDisabled\s*\(', scroll_state_masked):
            failures.append(f'{SIDEBAR_VIEW}: SidebarScrollState must update `magnifier.setDisabled(...)` directly')

    # 4. PlacementCache generation + SidebarItemCache UInt64 keys
    try:
        _, _, placement_cache_code, placement_cache_masked = find_block(
            code, masked, r'\bfinal\s+class\s+PlacementCache\b[^{]*\{', 'final class PlacementCache'
        )
        _, _, item_cache_code, item_cache_masked = find_block(
            code, masked, r'\bfinal\s+class\s+SidebarItemCache\b[^{]*\{', 'final class SidebarItemCache'
        )
    except ValueError as exc:
        failures.append(f'{SIDEBAR_VIEW}: {exc}')
    else:
        if not re.search(r'\bfunc\s+generation\s*\(\s*for\s+model\s*:\s*AppModel\s*\)\s*->\s*UInt64\b', placement_cache_masked):
            failures.append(f'{SIDEBAR_VIEW}: PlacementCache must expose `func generation(for model: AppModel) -> UInt64`')
        if not re.search(r'\bvar\s+foldedParentsWithHeads\b', placement_cache_masked):
            failures.append(f'{SIDEBAR_VIEW}: PlacementCache must track `foldedParentsWithHeads`')
        try:
            _, _, generation_code, generation_masked = find_block(
                placement_cache_code,
                placement_cache_masked,
                r'\bfunc\s+generation\s*\(\s*for\s+model\s*:\s*AppModel\s*\)\s*->\s*UInt64\s*\{',
                'PlacementCache.generation(for:)',
            )
        except ValueError as exc:
            failures.append(f'{SIDEBAR_VIEW}: {exc}')
        else:
            if not re.search(r'\bfoldsHelpers\b', generation_masked):
                failures.append(
                    f'{SIDEBAR_VIEW}: PlacementCache.generation(for:) must derive folded parents '
                    'from `foldsHelpers`'
                )
            if not re.search(r'\bfoldedParentsWithHeads\s*==|==\s*foldedParentsWithHeads\b', generation_masked):
                failures.append(
                    f'{SIDEBAR_VIEW}: PlacementCache.generation(for:) must compare `foldedParentsWithHeads`'
                )
            if not re.search(r'\bfoldedParentsWithHeads\s*=(?!=)', generation_masked):
                failures.append(
                    f'{SIDEBAR_VIEW}: PlacementCache.generation(for:) must update `foldedParentsWithHeads`'
                )
            if not re.search(r'!\s*threads\s*\[\s*index\s*\]\s*\.\s*isArchived\b', generation_masked):
                failures.append(
                    f'{SIDEBAR_VIEW}: PlacementCache.generation(for:) must skip archived threads in place'
                )
            if not re.search(r'\bliveThreads\s*=(?!=)', generation_masked):
                failures.append(
                    f'{SIDEBAR_VIEW}: PlacementCache.generation(for:) must cache non-archived `liveThreads` once per placement revision'
                )
        if re.search(r'\[\s*ThreadPlacement\s*\]', item_cache_masked):
            failures.append(
                f'{SIDEBAR_VIEW}: SidebarItemCache must key by placement generation (`UInt64`), '
                'not `[ThreadPlacement]` arrays'
            )
        for label, pattern in (
            ('Key.placements: UInt64', r'\bvar\s+placements\s*:\s*UInt64\b'),
            ('tasks(for placements: UInt64, ...)', r'\bfunc\s+tasks\s*\(\s*for\s+placements\s*:\s*UInt64\b'),
            ('helpers(for placements: UInt64, ...)', r'\bfunc\s+helpers\s*\(\s*for\s+placements\s*:\s*UInt64\b'),
            ('dual-mode normalKey', r'\bvar\s+normalKey\b'),
            ('dual-mode normalItems', r'\bvar\s+normalItems\b'),
            ('dual-mode focusKey', r'\bvar\s+focusKey\b'),
            ('dual-mode focusItems', r'\bvar\s+focusItems\b'),
            ('focus expiry invalidation', r'\bCurrentFocus\s*\.\s*hasExpired\s*\(\s*nextFocusExpiry\s*,\s*at\s*:'),
        ):
            if not re.search(pattern, item_cache_masked):
                failures.append(f'{SIDEBAR_VIEW}: SidebarItemCache missing {label}')
        try:
            _, _, key_code, key_masked = find_block(
                item_cache_code,
                item_cache_masked,
                r'\bstruct\s+Key\s*:\s*Equatable\s*\{',
                'SidebarItemCache.Key',
            )
        except ValueError as exc:
            failures.append(f'{SIDEBAR_VIEW}: {exc}')
        else:
            if re.search(r'\bparentsShowingHeads\b', key_masked):
                failures.append(
                    f'{SIDEBAR_VIEW}: SidebarItemCache.Key must not contain `parentsShowingHeads`'
                )

    # 5. ProjectRow: Equatable + .equatable() at all call sites; no helper-stub row path
    for row_type in ('ProjectRow',):
        try:
            _, _, row_code, row_masked = find_block(
                code,
                masked,
                rf'\bstruct\s+{row_type}\s*:\s*View\s*,\s*Equatable\s*\{{',
                f'struct {row_type}: View, Equatable',
            )
        except ValueError as exc:
            failures.append(f'{SIDEBAR_VIEW}: {exc}')
        else:
            if not re.search(r'\bstatic\s+func\s+==\s*\(', row_masked):
                failures.append(f'{SIDEBAR_VIEW}: {row_type} must implement `static func ==`')
        check_call_sites_equatable(masked, raw, SIDEBAR_VIEW, row_type, failures)

    for forbidden in ('HelperStubRow', 'HelperStubFace'):
        if re.search(rf'\b{forbidden}\b', masked):
            failures.append(f'{SIDEBAR_VIEW}: must not define or use `{forbidden}`')
    if re.search(r'\bcase\s+helperStub\b', masked):
        failures.append(f'{SIDEBAR_VIEW}: must not define or use `case helperStub`')

    # 6. No `.animation(..., value: model.threadCount)` invalidation
    for match in re.finditer(r'\.animation\s*\(', masked):
        open_paren = match.end() - 1
        try:
            close_paren = find_matching_delim(masked, open_paren, '(', ')', '.animation(...)')
        except ValueError as exc:
            failures.append(f'{SIDEBAR_VIEW}: {exc}')
            continue
        arguments = masked[open_paren:close_paren + 1]
        if re.search(r'\bvalue\s*:\s*model\s*\.\s*threadCount\b', arguments):
            line = raw[:match.start()].count('\n') + 1
            failures.append(
                f'{SIDEBAR_VIEW}:{line}: must not use `.animation(..., value: model.threadCount)`'
            )

    # 7. helperItems folds helpers; SidebarThreadInteraction shows fold only on hover
    try:
        _, _, sidebar_code, sidebar_masked = find_block(
            code, masked, r'\bstruct\s+SidebarView\s*:\s*View\s*\{', 'struct SidebarView'
        )
        _, _, helper_code, helper_masked = find_block(
            sidebar_code,
            sidebar_masked,
            r'\bfunc\s+helperItems\s*\([^{]*\{',
            'SidebarView.helperItems',
        )
    except ValueError as exc:
        failures.append(f'{SIDEBAR_VIEW}: {exc}')
    else:
        if not has_folds_guard_returning_empty(helper_masked):
            failures.append(
                f'{SIDEBAR_VIEW}: SidebarView.helperItems must return [] when `thread.foldsHelpers` is set'
            )

    try:
        _, _, interaction_code, interaction_masked = find_block(
            code,
            masked,
            r'\bstruct\s+SidebarThreadInteraction\b[^{]*\{',
            'struct SidebarThreadInteraction',
        )
    except ValueError as exc:
        failures.append(f'{SIDEBAR_VIEW}: {exc}')
    else:
        if not re.search(
            r'\blet\s+showsFold\s*=\s*showsActions\s*&&\s*onToggleFold\s*!=\s*nil\b',
            interaction_masked,
        ):
            failures.append(
                f'{SIDEBAR_VIEW}: SidebarThreadInteraction must keep '
                '`showsFold = showsActions && onToggleFold != nil` (hover-only)'
            )
        if not re.search(
            r'\blet\s+showsActions\s*=\s*\(?\s*isHovering\s*\|\|\s*isMenuPresented\s*\)?\s*&&\s*!\s*isDragged\b',
            interaction_masked,
        ):
            failures.append(
                f'{SIDEBAR_VIEW}: SidebarThreadInteraction.showsActions must stay hover-only '
                '(`isHovering` or menu presentation, not dragged)'
            )
        if re.search(r'\btagWidth\b', interaction_masked):
            failures.append(
                f'{SIDEBAR_VIEW}: SidebarThreadInteraction must not hold `tagWidth` state (single-pass layout)'
            )
        if not re.search(r'\bSidebarTrailingClearanceLayout\s*\(', interaction_masked):
            failures.append(
                f'{SIDEBAR_VIEW}: SidebarThreadInteraction must lay out tag clearance in one pass via `SidebarTrailingClearanceLayout`'
            )

    # 7b. SidebarTagLabel has no onGeometryChange or onWidth callback
    try:
        _, _, _, tag_label_masked = find_block(
            code, masked, r'\bstruct\s+SidebarTagLabel\s*:\s*View\s*\{', 'struct SidebarTagLabel'
        )
    except ValueError as exc:
        failures.append(f'{SIDEBAR_VIEW}: {exc}')
    else:
        if re.search(r'\.onGeometryChange\s*\(', tag_label_masked) or re.search(r'\bonWidth\b', tag_label_masked):
            failures.append(
                f'{SIDEBAR_VIEW}: SidebarTagLabel must not measure via onGeometryChange/onWidth'
            )

    # 7c. Builders reuse cached liveThreads instead of scanning model.threadsUnobserved; projectItems filters candidates
    try:
        _, _, sidebar_code, sidebar_masked = find_block(
            code, masked, r'\bstruct\s+SidebarView\s*:\s*View\s*\{', 'struct SidebarView'
        )
        for fn_name, fn_pattern in (
            ('buildHelpersByParent', r'\bfunc\s+buildHelpersByParent\s*\([^{]*\{'),
            ('unobservedThreads', r'\bfunc\s+unobservedThreads\s*\([^{]*\{'),
            ('projectItems', r'\bfunc\s+projectItems\s*\([^{]*\{'),
            ('listItems', r'\bfunc\s+listItems\s*\([^{]*\{'),
        ):
            _, _, _, fn_masked = find_block(sidebar_code, sidebar_masked, fn_pattern, f'SidebarView.{fn_name}')
            if re.search(r'\bthreadsUnobserved\b', fn_masked):
                failures.append(
                    f'{SIDEBAR_VIEW}: SidebarView.{fn_name} must read cached liveThreads instead of scanning threadsUnobserved'
                )
            if fn_name == 'projectItems' and not re.search(r'\bwhere\s+thread\s*\.\s*isStandaloneListCandidate\b', fn_masked):
                failures.append(
                    f'{SIDEBAR_VIEW}: SidebarView.projectItems must filter liveThreads with `where thread.isStandaloneListCandidate`'
                )
    except ValueError as exc:
        failures.append(f'{SIDEBAR_VIEW}: {exc}')

    # 7d. Row popovers mount lazily in .background via DeferredPopoverAnchor and stay mounted until onDisappear
    try:
        _, _, _, anchor_masked = find_block(
            code, masked, r'\bstruct\s+DeferredPopoverAnchor\b[^{]*\{', 'struct DeferredPopoverAnchor'
        )
    except ValueError as exc:
        failures.append(f'{SIDEBAR_VIEW}: {exc}')
    else:
        for label, pattern in (
            ('Color.clear anchor', r'\bColor\s*\.\s*clear\b'),
            ('.popover(', r'\.\s*popover\s*\('),
            ('.onAppear', r'\.\s*onAppear\b'),
            ('.onDisappear', r'\.\s*onDisappear\b'),
        ):
            if not re.search(pattern, anchor_masked):
                failures.append(f'{SIDEBAR_VIEW}: DeferredPopoverAnchor missing {label}')

    try:
        _, _, _, proj_row_masked = find_block(
            code, masked, r'\bstruct\s+ProjectRow\s*:\s*View\s*,\s*Equatable\s*\{', 'struct ProjectRow'
        )
    except ValueError as exc:
        failures.append(f'{SIDEBAR_VIEW}: {exc}')
    else:
        if re.search(r'\.\s*popover\s*\(', proj_row_masked):
            failures.append(f'{SIDEBAR_VIEW}: ProjectRow must mount icon popover lazily via DeferredPopoverAnchor, not bare .popover(')
        if not re.search(r'\bDeferredPopoverAnchor\s*\(', proj_row_masked) or not re.search(r'\bisIconPopoverMounted\b', proj_row_masked):
            failures.append(f'{SIDEBAR_VIEW}: ProjectRow must guard icon DeferredPopoverAnchor with isIconPopoverMounted')

    try:
        _, _, sidebar_code, sidebar_masked = find_block(
            code, masked, r'\bstruct\s+SidebarView\s*:\s*View\s*\{', 'struct SidebarView'
        )
        for fn_name, fn_pattern, mounted_pattern, mounted_desc in (
            (
                'threadPopoverAnchors',
                r'\bfunc\s+threadPopoverAnchors\s*\([^{]*\{',
                r'\|\|\s*mountedDeletePopoverIDs\s*\.\s*contains\s*\(',
                'mountedDeletePopoverIDs.contains(...) mount guard',
            ),
            (
                'projectDeletePopoverAnchor',
                r'\bfunc\s+projectDeletePopoverAnchor\s*\([^{]*\{',
                r'\|\|\s*mountedProjectDeletePopoverKeys\s*\.\s*contains\s*\(',
                'mountedProjectDeletePopoverKeys.contains(...) mount guard',
            ),
            (
                'headCardsPopoverAnchors',
                r'\bfunc\s+headCardsPopoverAnchors\s*\([^{]*\{',
                r'\?\?\s*mountedHeadDeleteTargets\s*\[',
                'mountedHeadDeleteTargets[...] mount guard',
            ),
        ):
            _, _, _, fn_masked = find_block(sidebar_code, sidebar_masked, fn_pattern, f'SidebarView.{fn_name}')
            if not re.search(r'\bDeferredPopoverAnchor\s*\(', fn_masked):
                failures.append(f'{SIDEBAR_VIEW}: SidebarView.{fn_name} must mount popovers through DeferredPopoverAnchor')
            if not re.search(mounted_pattern, fn_masked):
                failures.append(f'{SIDEBAR_VIEW}: SidebarView.{fn_name} must keep anchor mounted via {mounted_desc} until onDisappear')
        for fn_name, fn_pattern in (
            ('threadRow', r'\bfunc\s+threadRow\s*\([^{]*\{'),
            ('headCards', r'\bfunc\s+headCards\s*\([^{]*\{'),
        ):
            _, _, _, fn_masked = find_block(sidebar_code, sidebar_masked, fn_pattern, f'SidebarView.{fn_name}')
            if re.search(r'\.\s*popover\s*\(', fn_masked):
                failures.append(f'{SIDEBAR_VIEW}: SidebarView.{fn_name} must not attach bare .popover( directly to every row')
    except ValueError as exc:
        failures.append(f'{SIDEBAR_VIEW}: {exc}')

    return failures


def check_sidebar_view(failures: list[str]) -> None:
    loaded = read_swift(SIDEBAR_VIEW, failures)
    if loaded is None:
        return
    raw, _, _ = loaded
    failures.extend(check_sidebar_view_source(raw))

    # 8. AppModel.placementChanged early-returns for Hydra heads before isInPanel comparison
    model_loaded = read_swift(APP_MODEL, failures)
    if model_loaded is not None:
        _, model_code, model_masked = model_loaded
        try:
            _, _, placement_code, placement_masked = find_block(
                model_code,
                model_masked,
                r'\bfunc\s+placementChanged\s*\([^{]*\{',
                'AppModel.placementChanged',
            )
        except ValueError as exc:
            failures.append(f'{APP_MODEL}: {exc}')
        else:
            head_guard = re.search(
                r'\bif\s+thread\s*\.\s*isHydraHead\s*\{\s*return\s+false\s*\}',
                placement_masked,
            )
            panel_comparisons = list(re.finditer(
                r'\bprevious\s*\.\s*isInPanel\s*!=\s*thread\s*\.\s*isInPanel\b',
                placement_masked,
            ))
            if head_guard is None:
                failures.append(
                    f'{APP_MODEL}: AppModel.placementChanged must keep '
                    '`if thread.isHydraHead { return false }`'
                )
            if not panel_comparisons:
                failures.append(
                    f'{APP_MODEL}: AppModel.placementChanged must compare '
                    '`previous.isInPanel != thread.isInPanel`'
                )
            elif head_guard is not None and any(
                match.start() < head_guard.end() for match in panel_comparisons
            ):
                failures.append(
                    f'{APP_MODEL}: AppModel.placementChanged must compare '
                    '`previous.isInPanel != thread.isInPanel` after the Hydra head early return'
                )


def check_hydra_glyph(failures: list[str]) -> None:
    loaded = read_swift(HYDRA_GLYPH, failures)
    if loaded is None:
        return
    _, code, masked = loaded

    try:
        _, _, view_code, view_masked = find_block(
            code, masked, r'\bfinal\s+class\s+HydraBreathRingView\s*:\s*NSView\s*\{', 'final class HydraBreathRingView'
        )
        _, _, configure_code, configure_masked = find_block(
            view_code, view_masked, r'\bfunc\s+configure\s*\([^{]*\{', 'HydraBreathRingView.configure'
        )
    except ValueError as exc:
        failures.append(f'{HYDRA_GLYPH}: {exc}')
        return

    guard_match = re.search(
        r'\bguard\s+colorChanged\s*\|\|\s*resized\s*\|\|\s*animatedChanged\s+else\s*\{\s*return\s*\}',
        configure_masked,
    )
    tx_match = re.search(r'\bCATransaction\s*\.\s*begin\s*\(\s*\)', configure_masked)
    if guard_match is None:
        failures.append(
            f'{HYDRA_GLYPH}: HydraBreathRingView.configure must early-return when color, lineWidth, '
            'and animated are unchanged'
        )
    elif tx_match is None or guard_match.start() >= tx_match.start():
        failures.append(
            f'{HYDRA_GLYPH}: HydraBreathRingView.configure early-return must precede CATransaction.begin()'
        )


def check_working_helpers(failures: list[str]) -> None:
    runtime = read_swift(THREAD_RUNTIME, failures)
    model = read_swift(APP_MODEL, failures)
    if runtime is None or model is None:
        return
    runtime_code = runtime[1]
    match = re.search(r'var\s+hasWorkingHelpers\s*:\s*Bool\s*\{', runtime_code)
    if match is None:
        failures.append(f'{THREAD_RUNTIME}: hasWorkingHelpers marker not found')
        return
    try:
        close = find_matching_delim(runtime[2], match.end() - 1, '{', '}', 'hasWorkingHelpers')
    except ValueError as error:
        failures.append(f'{THREAD_RUNTIME}: {error}')
        return
    body = runtime_code[match.end():close]
    if re.search(r'\bchildren\s*\(\s*of\s*:', body):
        failures.append(
            f'{THREAD_RUNTIME}: hasWorkingHelpers must not call children(of:) '
            '(it reads every sub-agent thread cell); walk childIDs(of:) instead'
        )
    if not re.search(r'\bchildIDs\s*\(\s*of\s*:', body):
        failures.append(f'{THREAD_RUNTIME}: hasWorkingHelpers must walk app.childIDs(of:)')
    if re.search(r'\bprivate\s+func\s+childIDs\s*\(\s*of\b', model[1]):
        failures.append(f'{APP_MODEL}: childIDs(of:) must not be private (hasWorkingHelpers reads it)')
    elif not re.search(r'\bfunc\s+childIDs\s*\(\s*of\b', model[1]):
        failures.append(f'{APP_MODEL}: childIDs(of:) marker not found')


def run_negative_controls(failures: list[str]) -> None:
    loaded = read_swift(SIDEBAR_VIEW, failures)
    if loaded is None:
        return
    raw, _, _ = loaded
    controls = (
        (
            'PlacementCache scanning archived threads',
            'for index in threads.indices where !threads[index].isArchived {',
            'for index in threads.indices {',
        ),
        (
            'projectItems appending heads/panel threads to byProject',
            'for thread in liveThreads where thread.isStandaloneListCandidate {',
            'for thread in liveThreads {',
        ),
        (
            'buildHelpersByParent scanning model.threadsUnobserved',
            'for thread in liveThreads where !thread.isArchived && (!thread.isInPanel || thread.isHydraHead) {',
            'for thread in model.threadsUnobserved where !thread.isArchived && (!thread.isInPanel || thread.isHydraHead) {',
        ),
        (
            'SidebarItemCache ignoring focus expiry',
            'if wanted == focusKey, !CurrentFocus.hasExpired(nextFocusExpiry, at: now) {',
            'if wanted == focusKey {',
        ),
        (
            'ProjectRow bare .popover modifier',
            'if iconEditor.isPresented || isIconPopoverMounted {',
            'if iconEditor.isPresented {\n                    EmptyView().popover(isPresented: .constant(false)) { EmptyView() }',
        ),
        (
            'threadPopoverAnchors dropping mountedDeletePopoverIDs guard',
            'if pendingDeletionID == threadID || mountedDeletePopoverIDs.contains(threadID) {',
            'if pendingDeletionID == threadID {',
        ),
        (
            'SidebarTagLabel re-introducing onGeometryChange',
            '.help(Text(verbatim: "\\(text) · \\(RelativeTime.short(date, now: MinuteClock.shared.now))"))',
            '.onGeometryChange(for: CGFloat.self) { $0.size.width } action: { _ in }\n            .help(Text(verbatim: "\\(text) · \\(RelativeTime.short(date, now: MinuteClock.shared.now))"))',
        ),
        (
            'SidebarThreadInteraction re-introducing tagWidth',
            'let nonTagClearance = max(actionClearance, isDetailed ? 18 : 52)',
            'let tagWidth: CGFloat = 0; let nonTagClearance = max(actionClearance, isDetailed ? 18 : 52 + tagWidth)',
        ),
    )
    for label, old, new in controls:
        if raw.count(old) != 1:
            failures.append(f'{SIDEBAR_VIEW}: negative control anchor mismatch for {label} (count={raw.count(old)})')
            continue
        mutated = raw.replace(old, new, 1)
        if not check_sidebar_view_source(mutated):
            failures.append(f'{SIDEBAR_VIEW}: negative control failed — did not catch {label}')


def main() -> int:
    failures: list[str] = []
    check_sidebar_view(failures)
    check_hydra_glyph(failures)
    check_working_helpers(failures)
    if not failures:
        run_negative_controls(failures)

    if failures:
        for failure in failures:
            print('FAIL: ' + failure, file=sys.stderr)
        return 1

    print(
        'PASS: sidebar_performance_checks '
        '(HeadCardsRow/HeadAvatarTile Equatable & width seeding, stable row indices, '
        'SidebarScrollHitTesting ObservedValue isolation, PlacementCache generation & '
        'liveThreads/archived skip & foldedParentsWithHeads, dual-mode SidebarItemCache & '
        'focus expiry, lazy DeferredPopoverAnchor backgrounds, single-pass SidebarTagLabel, '
        'ProjectRow Equatable, no HelperStubRow/HelperStubFace/helperStub, '
        'no model.threadCount animation, Key without parentsShowingHeads, helperItems foldsHelpers, '
        'hover-only showsFold, HydraBreathRingView.configure early return, '
        'hasWorkingHelpers walks childIDs, placementChanged head guard before isInPanel)'
    )
    return 0


if __name__ == '__main__':
    raise SystemExit(main())
