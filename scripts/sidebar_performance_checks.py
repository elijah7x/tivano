#!/usr/bin/env python3
"""Offline static checks for narrowing sidebar invalidation.

Enforces five invariants across SidebarView and HydraGlyph:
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
   and `HelperStubRow` conform to `Equatable` and apply `.equatable()` at call sites.
5. `HydraBreathRingView.configure` early-returns before `CATransaction.begin()` when
   `color`, `lineWidth`, and `animated` are unchanged.

6. `ThreadRuntime.hasWorkingHelpers` walks `app.childIDs(of:)` (ids only) rather than
   `app.children(of:)`, so a lead's sidebar badge does not depend on every sub-agent's
   thread cell, and `AppModel.childIDs(of:)` is not `private`.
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


def check_sidebar_view(failures: list[str]) -> None:
    loaded = read_swift(SIDEBAR_VIEW, failures)
    if loaded is None:
        return
    raw, code, masked = loaded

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
        if re.search(r'\[\s*ThreadPlacement\s*\]', item_cache_masked):
            failures.append(
                f'{SIDEBAR_VIEW}: SidebarItemCache must key by placement generation (`UInt64`), '
                'not `[ThreadPlacement]` arrays'
            )
        for label, pattern in (
            ('Key.placements: UInt64', r'\bvar\s+placements\s*:\s*UInt64\b'),
            ('tasks(for placements: UInt64, ...)', r'\bfunc\s+tasks\s*\(\s*for\s+placements\s*:\s*UInt64\b'),
            ('helpers(for placements: UInt64, ...)', r'\bfunc\s+helpers\s*\(\s*for\s+placements\s*:\s*UInt64\b'),
        ):
            if not re.search(pattern, item_cache_masked):
                failures.append(f'{SIDEBAR_VIEW}: SidebarItemCache missing {label}')

    # 5. ProjectRow & HelperStubRow: Equatable + .equatable() at all call sites
    for row_type in ('ProjectRow', 'HelperStubRow'):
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


def main() -> int:
    failures: list[str] = []
    check_sidebar_view(failures)
    check_hydra_glyph(failures)
    check_working_helpers(failures)

    if failures:
        for failure in failures:
            print('FAIL: ' + failure, file=sys.stderr)
        return 1

    print(
        'PASS: sidebar_performance_checks '
        '(HeadCardsRow/HeadAvatarTile Equatable & width seeding, stable row indices, '
        'SidebarScrollHitTesting ObservedValue isolation, PlacementCache generation, '
        'ProjectRow/HelperStubRow Equatable, HydraBreathRingView.configure early return, '
        'hasWorkingHelpers walks childIDs)'
    )
    return 0


if __name__ == '__main__':
    raise SystemExit(main())
