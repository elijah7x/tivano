#!/usr/bin/env python3
"""Offline static checks for pausing hidden sidebar animations and UsageLimitTab's clock.

Enforces five invariants across the sidebar visibility wiring and animation views:
1. `SidebarVisibility` follows the `ChatColumnVisibility` stable-object `@Entry` pattern
   (defaulting to `alwaysShown` outside the main sidebar so non-sidebar callers are unchanged).
2. `RootSidebarContainer` passes `\\.sidebarVisibility` into `SidebarView()` and updates
   `isShown` via `SidebarVisibilitySync` only inside `.onChange(..., initial: true)` (never
   mutating state during layout or subscribing `RootView.body`), requiring `!settingsShown`,
   `sidebar.renderedWidth > 0`, and `FrontMonitor.shared.isVisible`.
3. `SidebarView` forwards `inPopover ? .alwaysShown : sidebarVisibility` to its body and
   `ShelfPopover` without reading `sidebarVisibility.isShown` in `SidebarView.body`.
4. `HydraBreathRing`, `WorkingSpinner`, and `MiniSpinner` gate `animated` on both
   `columnVisibility.isShown` and `sidebarVisibility.isShown`, and their layer views remove
   Core Animation animations when `animated` is false and restore them when true.
5. `UsageLimitTab` gates every `TimelineView` on `columnVisibility.isShown` and
   `FrontMonitor.shared.isVisible` with a non-ticking fallback branch.
"""
from __future__ import annotations

from pathlib import Path
import re
import sys

sys.dont_write_bytecode = True

ROOT = Path(__file__).resolve().parents[1]

ROOT_VIEW = 'Tivano/App/Views/RootView.swift'
SIDEBAR_VIEW = 'Tivano/App/Views/Sidebar/SidebarView.swift'
HYDRA_GLYPH = 'Tivano/UI/Common/HydraGlyph.swift'
WORKING_INDICATORS = 'Tivano/UI/Common/WorkingIndicators.swift'
USAGE_LIMIT_TAB = 'Tivano/App/Views/Composer/UsageLimitTab.swift'


def strip_comments_and_mask_strings(source: str) -> tuple[str, str]:
    """Return `(code, masked)` of identical length to `source`.

    `code` replaces `//` and `/* ... */` comments with spaces while preserving newlines
    and string literals. `masked` also replaces string and regex literal interiors with
    spaces so brace/paren matching never trips on literal contents.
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


def check_working_indicators(failures: list[str]) -> None:
    loaded = read_swift(WORKING_INDICATORS, failures)
    if loaded is None:
        return
    _, code, masked = loaded

    # 1. SidebarVisibility declaration + EnvironmentValues.@Entry
    try:
        vis_start, _, vis_code, _ = find_block(
            code, masked, r'\bfinal\s+class\s+SidebarVisibility\b[^{]*\{', 'final class SidebarVisibility'
        )
    except ValueError as exc:
        failures.append(f'{WORKING_INDICATORS}: {exc}')
    else:
        prefix = code[max(0, vis_start - 40):vis_start]
        if '@Observable' not in prefix:
            failures.append(f'{WORKING_INDICATORS}: SidebarVisibility must be annotated @Observable')
        if '@MainActor' in prefix:
            failures.append(
                f'{WORKING_INDICATORS}: SidebarVisibility must not be @MainActor '
                '(EnvironmentValues.@Entry default requires nonisolated access, matching ChatColumnVisibility)'
            )
        if not re.search(r'\bvar\s+isShown\s*:\s*Bool\b', vis_code):
            failures.append(f'{WORKING_INDICATORS}: SidebarVisibility missing `var isShown: Bool`')
        if not re.search(
            r'\bnonisolated\s*\(\s*unsafe\s*\)\s+static\s+let\s+alwaysShown\s*=\s*SidebarVisibility\s*\(\s*isShown\s*:\s*true\s*\)',
            vis_code,
        ):
            failures.append(
                f'{WORKING_INDICATORS}: SidebarVisibility missing '
                '`nonisolated(unsafe) static let alwaysShown = SidebarVisibility(isShown: true)`'
            )

    if not re.search(
        r'@Entry\s+var\s+sidebarVisibility\s*:\s*SidebarVisibility\s*=\s*\.alwaysShown\b',
        code,
    ):
        failures.append(
            f'{WORKING_INDICATORS}: missing `@Entry var sidebarVisibility: SidebarVisibility = .alwaysShown`'
        )

    # 2. WorkingSpinner and MiniSpinner gate animated on columnVisibility.isShown && sidebarVisibility.isShown
    for spinner_name in ('WorkingSpinner', 'MiniSpinner'):
        try:
            _, _, spinner_code, _ = find_block(
                code, masked, rf'\bstruct\s+{spinner_name}\s*:\s*View\s*\{{', f'struct {spinner_name}'
            )
        except ValueError as exc:
            failures.append(f'{WORKING_INDICATORS}: {exc}')
            continue
        if not re.search(r'@Environment\s*\(\s*\\\.chatColumnVisibility\s*\)', spinner_code):
            failures.append(f'{WORKING_INDICATORS}: {spinner_name} must read @Environment(\\.chatColumnVisibility)')
        if not re.search(r'@Environment\s*\(\s*\\\.sidebarVisibility\s*\)', spinner_code):
            failures.append(f'{WORKING_INDICATORS}: {spinner_name} must read @Environment(\\.sidebarVisibility)')
        animated_match = re.search(r'\banimated\s*:\s*([^,\n)]+)', spinner_code)
        if not animated_match:
            failures.append(f'{WORKING_INDICATORS}: {spinner_name} missing `animated:` argument on SpinnerCells')
        else:
            expr = ' '.join(animated_match.group(1).split())
            for term in ('!reduceMotion', 'columnVisibility.isShown', 'sidebarVisibility.isShown'):
                if term not in expr:
                    failures.append(
                        f'{WORKING_INDICATORS}: {spinner_name} `animated:` must require {term!r}, got {expr!r}'
                    )

    # 3. SpinnerLayerView removes and restores CAKeyframeAnimation when `animated` flips
    try:
        _, _, layer_code, layer_masked = find_block(
            code, masked, r'\bfinal\s+class\s+SpinnerLayerView\s*:\s*NSView\s*\{', 'final class SpinnerLayerView'
        )
        _, _, configure_code, _ = find_block(
            layer_code, layer_masked, r'\bfunc\s+configure\s*\([^{]*\{', 'SpinnerLayerView.configure'
        )
        _, _, pause_code, _ = find_block(
            layer_code, layer_masked, r'\bprivate\s+func\s+pauseAnimations\s*\(\s*\)\s*\{', 'SpinnerLayerView.pauseAnimations'
        )
        _, _, install_code, _ = find_block(
            layer_code, layer_masked, r'\bprivate\s+func\s+installAnimations\s*\(\s*\)\s*\{', 'SpinnerLayerView.installAnimations'
        )
    except ValueError as exc:
        failures.append(f'{WORKING_INDICATORS}: {exc}')
    else:
        if 'animated != self.animated' not in configure_code or 'syncAnimations(force: true)' not in configure_code:
            failures.append(
                f'{WORKING_INDICATORS}: SpinnerLayerView.configure must re-sync animations when `animated` changes'
            )
        if 'layer.removeAnimation(forKey: Self.animationKey)' not in pause_code:
            failures.append(
                f'{WORKING_INDICATORS}: SpinnerLayerView.pauseAnimations must remove Self.animationKey from cell layers'
            )
        if 'layer.add(animation, forKey: Self.animationKey)' not in install_code:
            failures.append(
                f'{WORKING_INDICATORS}: SpinnerLayerView.installAnimations must add Self.animationKey to cell layers'
            )


def check_hydra_glyph(failures: list[str]) -> None:
    loaded = read_swift(HYDRA_GLYPH, failures)
    if loaded is None:
        return
    _, code, masked = loaded

    try:
        _, _, ring_code, _ = find_block(
            code, masked, r'\bstruct\s+HydraBreathRing\s*:\s*View\s*\{', 'struct HydraBreathRing'
        )
    except ValueError as exc:
        failures.append(f'{HYDRA_GLYPH}: {exc}')
    else:
        if not re.search(r'@Environment\s*\(\s*\\\.chatColumnVisibility\s*\)', ring_code):
            failures.append(f'{HYDRA_GLYPH}: HydraBreathRing must read @Environment(\\.chatColumnVisibility)')
        if not re.search(r'@Environment\s*\(\s*\\\.sidebarVisibility\s*\)', ring_code):
            failures.append(f'{HYDRA_GLYPH}: HydraBreathRing must read @Environment(\\.sidebarVisibility)')
        call_match = re.search(r'\bRepresentable\s*\([^)]*\banimated\s*:\s*([^,\n)]+)', ring_code)
        if not call_match:
            failures.append(f'{HYDRA_GLYPH}: HydraBreathRing.body missing `Representable(..., animated: ...)`')
        else:
            expr = ' '.join(call_match.group(1).split())
            for term in ('columnVisibility.isShown', 'sidebarVisibility.isShown'):
                if term not in expr:
                    failures.append(
                        f'{HYDRA_GLYPH}: HydraBreathRing `animated:` must require {term!r}, got {expr!r}'
                    )

    try:
        _, _, view_code, view_masked = find_block(
            code, masked, r'\bfinal\s+class\s+HydraBreathRingView\s*:\s*NSView\s*\{', 'final class HydraBreathRingView'
        )
        _, _, configure_code, _ = find_block(
            view_code, view_masked, r'\bfunc\s+configure\s*\([^{]*\{', 'HydraBreathRingView.configure'
        )
        _, _, pause_code, _ = find_block(
            view_code, view_masked, r'\bprivate\s+func\s+pauseAnimation\s*\(\s*\)\s*\{', 'HydraBreathRingView.pauseAnimation'
        )
        _, _, install_code, _ = find_block(
            view_code, view_masked, r'\bprivate\s+func\s+installAnimation\s*\(\s*\)\s*\{', 'HydraBreathRingView.installAnimation'
        )
    except ValueError as exc:
        failures.append(f'{HYDRA_GLYPH}: {exc}')
    else:
        if 'if animatedChanged { syncAnimation() }' not in ' '.join(configure_code.split()):
            failures.append(
                f'{HYDRA_GLYPH}: HydraBreathRingView.configure must call syncAnimation() when `animated` changes'
            )
        if 'ring.removeAnimation(forKey: Self.animationKey)' not in pause_code:
            failures.append(
                f'{HYDRA_GLYPH}: HydraBreathRingView.pauseAnimation must remove Self.animationKey from ring'
            )
        if 'ring.add(breath, forKey: Self.animationKey)' not in install_code:
            failures.append(
                f'{HYDRA_GLYPH}: HydraBreathRingView.installAnimation must add Self.animationKey to ring'
            )


def check_root_view(failures: list[str]) -> None:
    loaded = read_swift(ROOT_VIEW, failures)
    if loaded is None:
        return
    _, code, masked = loaded

    # RootView itself must stay isolated from sidebar width and FrontMonitor observation.
    try:
        _, _, root_code, _ = find_block(
            code, masked, r'\bstruct\s+RootView\s*:\s*View\s*\{', 'struct RootView'
        )
    except ValueError as exc:
        failures.append(f'{ROOT_VIEW}: {exc}')
    else:
        for forbidden in ('SidebarVisibility', 'sidebarVisibility', 'FrontMonitor'):
            if re.search(rf'\b{forbidden}\b', root_code):
                failures.append(
                    f'{ROOT_VIEW}: RootView must not reference {forbidden} directly '
                    '(keep sidebar visibility observation inside RootSidebarContainer / SidebarVisibilitySync)'
                )

    try:
        _, _, container_code, container_masked = find_block(
            code, masked, r'\bprivate\s+struct\s+RootSidebarContainer\s*:\s*View\s*\{', 'RootSidebarContainer'
        )
    except ValueError as exc:
        failures.append(f'{ROOT_VIEW}: {exc}')
    else:
        if not re.search(
            r'@State\s+private\s+var\s+sidebarVisibility\s*=\s*SidebarVisibility\s*\(\s*isShown\s*:\s*true\s*\)',
            container_code,
        ):
            failures.append(
                f'{ROOT_VIEW}: RootSidebarContainer must own '
                '`@State private var sidebarVisibility = SidebarVisibility(isShown: true)`'
            )
        if not re.search(r'\.environment\s*\(\s*\\\.sidebarVisibility\s*,\s*sidebarVisibility\s*\)', container_code):
            failures.append(
                f'{ROOT_VIEW}: RootSidebarContainer must pass `.environment(\\.sidebarVisibility, sidebarVisibility)` '
                'into SidebarView()'
            )
        if not re.search(r'\.modifier\s*\(\s*SidebarVisibilitySync\s*\(', container_code):
            failures.append(f'{ROOT_VIEW}: RootSidebarContainer must attach `.modifier(SidebarVisibilitySync(...))`')
        if re.search(r'\bsidebarVisibility\s*\.\s*isShown\s*=', container_masked):
            failures.append(
                f'{ROOT_VIEW}: RootSidebarContainer.body must never mutate `sidebarVisibility.isShown` directly during layout'
            )

    try:
        _, _, sync_code, sync_masked = find_block(
            code, masked, r'\bprivate\s+struct\s+SidebarVisibilitySync\s*:\s*ViewModifier\s*\{', 'SidebarVisibilitySync'
        )
    except ValueError as exc:
        failures.append(f'{ROOT_VIEW}: {exc}')
    else:
        normalized_sync = ' '.join(sync_code.split())
        for gate in ('!settingsShown', 'sidebar.renderedWidth > 0', 'FrontMonitor.shared.isVisible'):
            if gate not in normalized_sync:
                failures.append(f'{ROOT_VIEW}: SidebarVisibilitySync must gate visibility on `{gate}`')

        on_change_spans: list[tuple[int, int]] = []
        for match in re.finditer(r'\.onChange\s*\(', sync_masked):
            open_paren = match.end() - 1
            try:
                close_paren = find_matching_delim(
                    sync_masked, open_paren, '(', ')', 'SidebarVisibilitySync .onChange(...)'
                )
            except ValueError as exc:
                failures.append(f'{ROOT_VIEW}: {exc}')
                return
            args_text = sync_code[open_paren + 1:close_paren]
            if not re.search(r'\binitial\s*:\s*true\b', args_text):
                failures.append(f'{ROOT_VIEW}: SidebarVisibilitySync .onChange must pass `initial: true`')
            pos = close_paren + 1
            while pos < len(sync_masked) and sync_masked[pos].isspace():
                pos += 1
            if pos >= len(sync_masked) or sync_masked[pos] != '{':
                failures.append(f'{ROOT_VIEW}: SidebarVisibilitySync .onChange missing trailing action closure')
                return
            try:
                close_brace = find_matching_delim(
                    sync_masked, pos, '{', '}', 'SidebarVisibilitySync .onChange { ... }'
                )
            except ValueError as exc:
                failures.append(f'{ROOT_VIEW}: {exc}')
                return
            on_change_spans.append((pos, close_brace))

        writes = list(re.finditer(r'\bvisibility\s*\.\s*isShown\s*=', sync_masked))
        if not writes:
            failures.append(f'{ROOT_VIEW}: SidebarVisibilitySync must update `visibility.isShown` inside .onChange')
        for write in writes:
            if not any(start < write.start() < end for start, end in on_change_spans):
                failures.append(
                    f'{ROOT_VIEW}: `visibility.isShown = ...` must only run inside `.onChange(..., initial: true)` '
                    '(never during body/layout)'
                )


def check_sidebar_view(failures: list[str]) -> None:
    loaded = read_swift(SIDEBAR_VIEW, failures)
    if loaded is None:
        return
    _, code, masked = loaded

    try:
        _, _, sidebar_code, _ = find_block(
            code, masked, r'\bstruct\s+SidebarView\s*:\s*View\s*\{', 'struct SidebarView'
        )
    except ValueError as exc:
        failures.append(f'{SIDEBAR_VIEW}: {exc}')
        return

    if not re.search(r'@Environment\s*\(\s*\\\.sidebarVisibility\s*\)\s+private\s+var\s+sidebarVisibility\b', sidebar_code):
        failures.append(f'{SIDEBAR_VIEW}: SidebarView must declare `@Environment(\\.sidebarVisibility) private var sidebarVisibility`')
    if re.search(r'\bsidebarVisibility\s*\.\s*isShown\b', sidebar_code):
        failures.append(
            f'{SIDEBAR_VIEW}: SidebarView must not read `sidebarVisibility.isShown` '
            '(only leaf animation views read `isShown`, so flips do not re-evaluate the sidebar list)'
        )
    forward_matches = re.findall(
        r'\.environment\s*\(\s*\\\.sidebarVisibility\s*,\s*inPopover\s*\?\s*\.alwaysShown\s*:\s*sidebarVisibility\s*\)',
        sidebar_code,
    )
    if len(forward_matches) < 2:
        failures.append(
            f'{SIDEBAR_VIEW}: SidebarView must forward `inPopover ? .alwaysShown : sidebarVisibility` '
            f'to its root stack and ShelfPopover (found {len(forward_matches)})'
        )


def check_usage_limit_tab(failures: list[str]) -> None:
    loaded = read_swift(USAGE_LIMIT_TAB, failures)
    if loaded is None:
        return
    raw, code, masked = loaded

    try:
        _, _, tab_code, tab_masked = find_block(
            code, masked, r'\bstruct\s+UsageLimitTab\s*:\s*View\s*\{', 'struct UsageLimitTab'
        )
    except ValueError as exc:
        failures.append(f'{USAGE_LIMIT_TAB}: {exc}')
        return

    if not re.search(r'@Environment\s*\(\s*\\\.chatColumnVisibility\s*\)\s+private\s+var\s+columnVisibility\b', tab_code):
        failures.append(f'{USAGE_LIMIT_TAB}: UsageLimitTab must read `@Environment(\\.chatColumnVisibility)`')

    timeline_matches = list(re.finditer(r'\bTimelineView\s*\(', tab_masked))
    if not timeline_matches:
        failures.append(f'{USAGE_LIMIT_TAB}: expected periodic TimelineView in UsageLimitTab')
        return

    gated_spans: list[tuple[int, int]] = []
    for if_match in re.finditer(r'\bif\b([^{};]+)\{', tab_masked):
        cond = ' '.join(if_match.group(1).split())
        if 'columnVisibility.isShown' in cond and 'FrontMonitor.shared.isVisible' in cond:
            open_brace = if_match.end() - 1
            try:
                close_brace = find_matching_delim(
                    tab_masked, open_brace, '{', '}', 'UsageLimitTab visibility if-block'
                )
            except ValueError as exc:
                failures.append(f'{USAGE_LIMIT_TAB}: {exc}')
                return
            after = tab_masked[close_brace + 1:].lstrip()
            if not after.startswith('else'):
                failures.append(f'{USAGE_LIMIT_TAB}: visibility-gated TimelineView must keep a non-ticking `else` fallback')
            gated_spans.append((open_brace, close_brace))

    for tv_match in timeline_matches:
        pos = tv_match.start()
        if not any(start < pos < end for start, end in gated_spans):
            line = raw[:raw.find('struct UsageLimitTab')].count('\n') + tab_code[:pos].count('\n') + 1
            failures.append(
                f'{USAGE_LIMIT_TAB}:{line}: TimelineView must be gated on both '
                '`columnVisibility.isShown` and `FrontMonitor.shared.isVisible`'
            )


def main() -> int:
    failures: list[str] = []
    check_working_indicators(failures)
    check_hydra_glyph(failures)
    check_root_view(failures)
    check_sidebar_view(failures)
    check_usage_limit_tab(failures)

    if failures:
        for failure in failures:
            print('FAIL: ' + failure, file=sys.stderr)
        return 1

    print(
        'PASS: sidebar_visibility_checks '
        '(SidebarVisibility @Entry, RootSidebarContainer/SidebarVisibilitySync gates, '
        'SidebarView forwarding, HydraBreathRing & SpinnerLayerView pause/restore, '
        'UsageLimitTab TimelineView gate)'
    )
    return 0


if __name__ == '__main__':
    raise SystemExit(main())
