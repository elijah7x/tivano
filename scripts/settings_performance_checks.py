#!/usr/bin/env python3
"""Offline static checks for Settings and composer menu performance invariants.

Enforces invariants across ConversationSettingsPage, CodexVoicePreview,
ChimeraPresetsSection, SettingsView, AppearanceSettingsPage, and EffortSlider:
1. `CodexVoicePreviewController` exposes a process-lifetime `.shared` holder, reuses its
   loaded catalog while `loadedFingerprint` matches, clears cached preview audio under
   `.memoryPressure`, and supports deferred loading; `ConversationSettingsPage` no longer
   owns a page-local `@State CodexVoicePreviewController` and defers its `.onAppear` load.
2. `ChimeraRoutingRow` attaches `.onGeometryChange(for: RowScrollGeometry.self)` only inside
   `if pendingScrollToMe`, drops `@State rowScrollGeometry`, and drops per-row
   `GeometryReader` in favor of one card-level width measurement passed as `trackWidth`.
3. `ChimeraPresetsSection` no longer keeps a top-level `@State hoveredColumn` passed as
   `@Binding` to every row; column hover lives in `ChimeraColumnHover` backed by
   `ObservedValue<Bool>` and is read only by `ChimeraColumnHeaderButton` and
   `ChimeraRoutingDotButton`, while `.task(id: catalogTargetProviders)` stays intact.
4. `SettingsPageScroll` uses `LazyVStack` for non-sticky-sidebar pages (keeping `VStack`
   for `.providers` and `.models`), avoids recreating `ScrollView` via `.id(page)`, scopes
   `.id(displayedPage)` to `pageStack`, and resets `scrollPosition` in an unanimated
   transaction when changing pages.
5. `AppearanceSplitCircleButton` applies `mode = mode.next` outside `withAnimation` and
   animates only its split-circle glyph locally with `.animation(..., value: mode)`.
6. `ModelList.body` computes `groupedCategoryRows` at most once and derives grouped body
   height without calling `groupedCategoryRows` again.
"""
from __future__ import annotations

from pathlib import Path
import re
import sys

sys.dont_write_bytecode = True

ROOT = Path(__file__).resolve().parents[1]

CONVERSATION_PAGE = 'Tivano/App/Views/Settings/ConversationSettingsPage.swift'
CODEX_VOICE_PREVIEW = 'Tivano/App/Runtime/CodexVoicePreview.swift'
CHIMERA_PRESETS = 'Tivano/App/Views/Settings/ChimeraPresetsSection.swift'
SETTINGS_VIEW = 'Tivano/App/Views/Settings/SettingsView.swift'
APPEARANCE_PAGE = 'Tivano/App/Views/Settings/AppearanceSettingsPage.swift'
EFFORT_SLIDER = 'Tivano/App/Views/Composer/EffortSlider.swift'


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


def check_codex_voice_preview(failures: list[str]) -> None:
    preview_loaded = read_swift(CODEX_VOICE_PREVIEW, failures)
    if preview_loaded is not None:
        _, preview_code, preview_masked = preview_loaded
        try:
            _, _, controller_code, controller_masked = find_block(
                preview_code,
                preview_masked,
                r'\bfinal\s+class\s+CodexVoicePreviewController\s*\{',
                'final class CodexVoicePreviewController',
            )
            _, _, load_code, load_masked = find_block(
                controller_code,
                controller_masked,
                r'\bfunc\s+loadCatalogIfNeeded\s*\([^{]*\{',
                'CodexVoicePreviewController.loadCatalogIfNeeded',
            )
        except ValueError as exc:
            failures.append(f'{CODEX_VOICE_PREVIEW}: {exc}')
        else:
            if not re.search(
                r'\bstatic\s+let\s+shared\s*=\s*CodexVoicePreviewController\s*\(\s*\)',
                controller_masked,
            ):
                failures.append(
                    f'{CODEX_VOICE_PREVIEW}: CodexVoicePreviewController must expose a process-lifetime '
                    '`static let shared = CodexVoicePreviewController()` holder'
                )
            if not re.search(r'\.memoryPressure\b', controller_masked):
                failures.append(
                    f'{CODEX_VOICE_PREVIEW}: process-lifetime CodexVoicePreviewController must clear '
                    'cached audio clips on `.memoryPressure`'
                )
            if not re.search(r'\bloadedFingerprint\s*==\s*fingerprint\b', load_masked):
                failures.append(
                    f'{CODEX_VOICE_PREVIEW}: loadCatalogIfNeeded must reuse the loaded catalog when '
                    '`loadedFingerprint == fingerprint`'
                )
            if not re.search(r'\bdeferred\s*:\s*Bool\b', load_masked):
                failures.append(
                    f'{CODEX_VOICE_PREVIEW}: loadCatalogIfNeeded must accept a `deferred: Bool` flag'
                )
            if not re.search(r'\bTask\s*\.\s*sleep\s*\(\s*for\s*:', load_masked):
                failures.append(
                    f'{CODEX_VOICE_PREVIEW}: deferred loadCatalogIfNeeded must delay the first probe '
                    'with `Task.sleep(for:)`'
                )

    page_loaded = read_swift(CONVERSATION_PAGE, failures)
    if page_loaded is not None:
        _, page_code, page_masked = page_loaded
        try:
            _, _, conv_code, conv_masked = find_block(
                page_code,
                page_masked,
                r'\bstruct\s+ConversationSettingsPage\s*:\s*View\s*\{',
                'struct ConversationSettingsPage: View',
            )
        except ValueError as exc:
            failures.append(f'{CONVERSATION_PAGE}: {exc}')
        else:
            if re.search(r'@State\b[^\n]*\bCodexVoicePreviewController\b', conv_masked):
                failures.append(
                    f'{CONVERSATION_PAGE}: ConversationSettingsPage must not own a page-local '
                    '`@State` CodexVoicePreviewController (use process-lifetime `.shared`)'
                )
            if not re.search(
                r'\bCodexVoicePreviewController\s*(?:\.\s*shared\b|\{\s*\.\s*shared\s*\})',
                conv_masked,
            ):
                failures.append(
                    f'{CONVERSATION_PAGE}: ConversationSettingsPage must use process-lifetime '
                    '`CodexVoicePreviewController.shared`'
                )

        try:
            _, _, voice_row_code, voice_row_masked = find_block(
                page_code,
                page_masked,
                r'\bstruct\s+VoiceStyleRow\s*:\s*View\s*\{',
                'struct VoiceStyleRow: View',
            )
        except ValueError as exc:
            failures.append(f'{CONVERSATION_PAGE}: {exc}')
        else:
            if not re.search(
                r'\.onAppear\s*\{[^}]*\bloadCatalogIfNeeded\s*\([^)]*\bdeferred\s*:\s*true\b',
                voice_row_masked,
            ):
                failures.append(
                    f'{CONVERSATION_PAGE}: VoiceStyleRow.onAppear must defer catalog loading via '
                    '`loadCatalogIfNeeded(model: model, deferred: true)`'
                )


def check_chimera_presets_section(failures: list[str]) -> None:
    loaded = read_swift(CHIMERA_PRESETS, failures)
    if loaded is None:
        return
    _, code, masked = loaded

    # 1. ChimeraPresetsSection: no top-level @State hoveredColumn / $hoveredColumn,
    #    card-level trackWidth measurement, and preserved .task(id: catalogTargetProviders).
    try:
        _, _, section_code, section_masked = find_block(
            code,
            masked,
            r'\bstruct\s+ChimeraPresetsSection\s*:\s*View\s*\{',
            'struct ChimeraPresetsSection: View',
        )
        _, _, section_body_code, section_body_masked = find_block(
            section_code,
            section_masked,
            r'\bvar\s+body\s*:\s*some\s+View\s*\{',
            'ChimeraPresetsSection.body',
        )
    except ValueError as exc:
        failures.append(f'{CHIMERA_PRESETS}: {exc}')
    else:
        if re.search(r'@State\b[^\n]*\bhoveredColumn\b', section_masked):
            failures.append(
                f'{CHIMERA_PRESETS}: ChimeraPresetsSection must not store top-level '
                '`@State hoveredColumn`'
            )
        if re.search(r'\$hoveredColumn\b', section_masked):
            failures.append(
                f'{CHIMERA_PRESETS}: ChimeraPresetsSection must not pass `$hoveredColumn` binding '
                'to header or rows'
            )
        if not re.search(r'\bChimeraColumnHover\s*\(', section_masked):
            failures.append(
                f'{CHIMERA_PRESETS}: ChimeraPresetsSection must hold column hover state in '
                '`ChimeraColumnHover`'
            )
        if not re.search(r'\.onGeometryChange\s*\(\s*for\s*:\s*CGFloat\s*\.\s*self\s*\)', section_body_masked):
            failures.append(
                f'{CHIMERA_PRESETS}: ChimeraPresetsSection must measure `trackWidth` once at the '
                'card level via `.onGeometryChange(for: CGFloat.self)`'
            )
        if not re.search(r'\btrackWidth\s*:\s*trackWidth\b', section_masked):
            failures.append(
                f'{CHIMERA_PRESETS}: ChimeraPresetsSection must pass `trackWidth` down to ChimeraRoutingRow'
            )
        if not re.search(r'\.task\s*\(\s*id\s*:\s*catalogTargetProviders\s*\)', section_body_masked):
            failures.append(
                f'{CHIMERA_PRESETS}: ChimeraPresetsSection must keep `.task(id: catalogTargetProviders)`'
            )

    # 2. ChimeraColumnHover: backed by ObservedValue<Bool>.
    try:
        _, _, hover_code, hover_masked = find_block(
            code,
            masked,
            r'\bfinal\s+class\s+ChimeraColumnHover\b[^{]*\{',
            'final class ChimeraColumnHover',
        )
    except ValueError as exc:
        failures.append(f'{CHIMERA_PRESETS}: {exc}')
    else:
        if not re.search(r'\bObservedValue\s*<\s*Bool\s*>', hover_masked):
            failures.append(
                f'{CHIMERA_PRESETS}: ChimeraColumnHover must isolate per-column hover state with '
                '`ObservedValue<Bool>`'
            )

    # 3. ChimeraRoutingHeaderRow & ChimeraColumnHeaderButton: no @Binding hoveredColumn,
    #    hover reads isolated in leaf header button.
    try:
        _, _, header_code, header_masked = find_block(
            code,
            masked,
            r'\bstruct\s+ChimeraRoutingHeaderRow\s*:\s*View\s*\{',
            'struct ChimeraRoutingHeaderRow: View',
        )
        _, _, header_body_code, header_body_masked = find_block(
            header_code,
            header_masked,
            r'\bvar\s+body\s*:\s*some\s+View\s*\{',
            'ChimeraRoutingHeaderRow.body',
        )
    except ValueError as exc:
        failures.append(f'{CHIMERA_PRESETS}: {exc}')
    else:
        if re.search(r'@Binding\b[^\n]*\bhoveredColumn\b', header_masked):
            failures.append(
                f'{CHIMERA_PRESETS}: ChimeraRoutingHeaderRow must not accept `@Binding hoveredColumn`'
            )
        if re.search(r'\bcolumnHover\s*\.\s*isHovered\s*\(', header_body_masked):
            failures.append(
                f'{CHIMERA_PRESETS}: ChimeraRoutingHeaderRow.body must not read `columnHover.isHovered` '
                'directly (delegate to ChimeraColumnHeaderButton)'
            )
        if not re.search(r'\bChimeraColumnHeaderButton\s*\(', header_body_masked):
            failures.append(
                f'{CHIMERA_PRESETS}: ChimeraRoutingHeaderRow.body must render headers via '
                '`ChimeraColumnHeaderButton`'
            )

    try:
        _, _, header_btn_code, header_btn_masked = find_block(
            code,
            masked,
            r'\bstruct\s+ChimeraColumnHeaderButton\s*:\s*View\s*\{',
            'struct ChimeraColumnHeaderButton: View',
        )
    except ValueError as exc:
        failures.append(f'{CHIMERA_PRESETS}: {exc}')
    else:
        if not re.search(r'\bcolumnHover\s*\.\s*isHovered\s*\(', header_btn_masked):
            failures.append(
                f'{CHIMERA_PRESETS}: ChimeraColumnHeaderButton must read `columnHover.isHovered(...)`'
            )
        if not re.search(r'\bcolumnHover\s*\.\s*setHovered\s*\(', header_btn_masked):
            failures.append(
                f'{CHIMERA_PRESETS}: ChimeraColumnHeaderButton must update `columnHover.setHovered(...)`'
            )

    # 4. ChimeraRoutingRow & ChimeraRoutingDotButton: no @Binding hoveredColumn, no per-row
    #    GeometryReader, no @State rowScrollGeometry, conditional RowScrollGeometry probe.
    try:
        _, _, row_code, row_masked = find_block(
            code,
            masked,
            r'\bstruct\s+ChimeraRoutingRow\s*:\s*View\s*\{',
            'struct ChimeraRoutingRow: View',
        )
        _, _, row_body_code, row_body_masked = find_block(
            row_code,
            row_masked,
            r'\bvar\s+body\s*:\s*some\s+View\s*\{',
            'ChimeraRoutingRow.body',
        )
    except ValueError as exc:
        failures.append(f'{CHIMERA_PRESETS}: {exc}')
    else:
        if re.search(r'@Binding\b[^\n]*\bhoveredColumn\b', row_masked):
            failures.append(
                f'{CHIMERA_PRESETS}: ChimeraRoutingRow must not accept `@Binding hoveredColumn`'
            )
        if re.search(r'@State\b[^\n]*\browScrollGeometry\b', row_masked):
            failures.append(
                f'{CHIMERA_PRESETS}: ChimeraRoutingRow must not store `@State rowScrollGeometry` '
                '(measure scroll geometry only while `pendingScrollToMe` is true)'
            )
        if re.search(r'\bGeometryReader\b', row_masked):
            failures.append(
                f'{CHIMERA_PRESETS}: ChimeraRoutingRow must not wrap each row track in its own '
                '`GeometryReader` (use card-level `trackWidth`)'
            )
        if re.search(r'\bcolumnHover\s*\.\s*isHovered\s*\(', row_body_masked):
            failures.append(
                f'{CHIMERA_PRESETS}: ChimeraRoutingRow.body must not read `columnHover.isHovered` '
                'directly (delegate to ChimeraRoutingDotButton)'
            )
        if not re.search(r'\bChimeraRoutingDotButton\s*\(', row_body_masked):
            failures.append(
                f'{CHIMERA_PRESETS}: ChimeraRoutingRow.body must render slot dots via '
                '`ChimeraRoutingDotButton`'
            )

        geo_matches = list(
            re.finditer(r'\.onGeometryChange\s*\(\s*for\s*:\s*RowScrollGeometry\s*\.\s*self\s*\)', row_body_masked)
        )
        if len(geo_matches) != 1:
            failures.append(
                f'{CHIMERA_PRESETS}: expected 1 `.onGeometryChange(for: RowScrollGeometry.self)` in '
                f'ChimeraRoutingRow.body, found {len(geo_matches)}'
            )
        else:
            try:
                cond_start, cond_end, _, _ = find_block(
                    row_body_code,
                    row_body_masked,
                    r'\bif\s+pendingScrollToMe\s*\{',
                    'if pendingScrollToMe',
                )
            except ValueError as exc:
                failures.append(f'{CHIMERA_PRESETS}: ChimeraRoutingRow.body {exc}')
            else:
                geo_pos = geo_matches[0].start()
                if not (cond_start < geo_pos < cond_end):
                    failures.append(
                        f'{CHIMERA_PRESETS}: `.onGeometryChange(for: RowScrollGeometry.self)` in '
                        'ChimeraRoutingRow.body must be gated inside `if pendingScrollToMe { ... }`'
                    )

    try:
        _, _, dot_code, dot_masked = find_block(
            code,
            masked,
            r'\bstruct\s+ChimeraRoutingDotButton\s*:\s*View\s*\{',
            'struct ChimeraRoutingDotButton: View',
        )
    except ValueError as exc:
        failures.append(f'{CHIMERA_PRESETS}: {exc}')
    else:
        if re.search(r'\bcolumnHover\s*\.\s*isHovered\s*\(', dot_masked):
            failures.append(
                f'{CHIMERA_PRESETS}: ChimeraRoutingDotButton must not read `columnHover.isHovered(...)` '
                '(only the hovered dot lights up; column header highlights via `setHovered`)'
            )
        if not re.search(r'\bcolumnHover\s*\.\s*setHovered\s*\(', dot_masked):
            failures.append(
                f'{CHIMERA_PRESETS}: ChimeraRoutingDotButton must update `columnHover.setHovered(...)`'
            )


def verify_negative_control(
    label: str,
    raw: str,
    old: str,
    new: str,
    checker,
    failures: list[str],
) -> None:
    if old not in raw:
        failures.append(f'negative control anchor missing ({label})')
        return
    mutated = raw.replace(old, new, 1)
    if mutated == raw:
        failures.append(f'negative control made no change ({label})')
        return
    code, masked = strip_comments_and_mask_strings(mutated)
    if not checker(code, masked):
        failures.append(f'negative control not caught: {label}')


def evaluate_settings_page_scroll(code: str, masked: str) -> list[str]:
    failures: list[str] = []
    try:
        _, _, scroll_struct_code, scroll_struct_masked = find_block(
            code,
            masked,
            r'\bstruct\s+SettingsPageScroll\s*:\s*View\s*\{',
            'struct SettingsPageScroll: View',
        )
        _, _, body_code, body_masked = find_block(
            scroll_struct_code,
            scroll_struct_masked,
            r'\bvar\s+body\s*:\s*some\s+View\s*\{',
            'SettingsPageScroll.body',
        )
        _, _, lazy_flag_code, lazy_flag_masked = find_block(
            scroll_struct_code,
            scroll_struct_masked,
            r'\bvar\s+usesLazyPageStack\s*:\s*Bool\s*\{',
            'SettingsPageScroll.usesLazyPageStack',
        )
        _, _, stack_code, stack_masked = find_block(
            scroll_struct_code,
            scroll_struct_masked,
            r'\bvar\s+pageStack\s*:\s*some\s+View\s*\{',
            'SettingsPageScroll.pageStack',
        )
        _, _, page_scroll_code, page_scroll_masked = find_block(
            scroll_struct_code,
            scroll_struct_masked,
            r'\bvar\s+pageScroll\s*:\s*some\s+View\s*\{',
            'SettingsPageScroll.pageScroll',
        )
        _, scroll_end, scroll_body_code, scroll_body_masked = find_block(
            page_scroll_code,
            page_scroll_masked,
            r'\bScrollView\s*\{',
            'SettingsPageScroll.pageScroll ScrollView',
        )
    except ValueError as exc:
        failures.append(f'{SETTINGS_VIEW}: {exc}')
        return failures

    if not re.search(r'\.providers\b', lazy_flag_masked) or not re.search(r'\.models\b', lazy_flag_masked):
        failures.append(
            f'{SETTINGS_VIEW}: SettingsPageScroll.usesLazyPageStack must exclude `.providers` and `.models`'
        )
    if not re.search(
        r'\bLazyVStack\s*\(\s*alignment\s*:\s*\.leading\s*,\s*spacing\s*:\s*Chrome\s*\.\s*pageSectionSpacing\s*\)',
        stack_masked,
    ):
        failures.append(
            f'{SETTINGS_VIEW}: SettingsPageScroll.pageStack must use `LazyVStack(alignment: .leading, '
            'spacing: Chrome.pageSectionSpacing)`'
        )
    if not re.search(
        r'\bVStack\s*\(\s*alignment\s*:\s*\.leading\s*,\s*spacing\s*:\s*Chrome\s*\.\s*pageSectionSpacing\s*\)',
        stack_masked,
    ):
        failures.append(
            f'{SETTINGS_VIEW}: SettingsPageScroll.pageStack must keep eager `VStack` for sticky-sidebar pages'
        )
    if not re.search(r'\bpageStack\s*\.\s*id\s*\(\s*displayedPage\s*\)', scroll_body_masked):
        failures.append(
            f'{SETTINGS_VIEW}: SettingsPageScroll must attach `.id(displayedPage)` to `pageStack` inside ScrollView'
        )

    scroll_tail_masked = page_scroll_masked[scroll_end + 1:]
    if re.search(r'\.\s*id\s*\(\s*(?:page|displayedPage)\s*\)', scroll_tail_masked):
        failures.append(
            f'{SETTINGS_VIEW}: SettingsPageScroll must not recreate ScrollView with `.id(page)`'
        )

    try:
        _, _, tx_code, tx_masked = find_block(
            body_code,
            body_masked,
            r'\bwithTransaction\s*\(\s*Transaction\s*\(\s*animation\s*:\s*nil\s*\)\s*\)\s*\{',
            'SettingsPageScroll.body unanimated page-switch transaction',
        )
    except ValueError as exc:
        failures.append(f'{SETTINGS_VIEW}: {exc}')
    else:
        if not re.search(
            r'\bscrollPosition\s*\.\s*scrollTo\s*\(\s*(?:edge\s*:\s*\.top|y\s*:\s*0)\s*\)',
            tx_masked,
        ):
            failures.append(
                f'{SETTINGS_VIEW}: SettingsPageScroll page switch must reset `scrollPosition` to top '
                'inside the unanimated transaction'
            )
        if not re.search(r'\bdisplayedPage\s*=\s*newPage\b', tx_masked):
            failures.append(
                f'{SETTINGS_VIEW}: SettingsPageScroll page switch must assign `displayedPage = newPage` '
                'together with the scroll reset'
            )

    return failures


def check_settings_page_scroll(failures: list[str]) -> None:
    loaded = read_swift(SETTINGS_VIEW, failures)
    if loaded is None:
        return
    raw, code, masked = loaded
    failures.extend(evaluate_settings_page_scroll(code, masked))

    verify_negative_control(
        'SettingsPageScroll eager VStack only',
        raw,
        'LazyVStack(alignment: .leading, spacing: Chrome.pageSectionSpacing)',
        'VStack(alignment: .leading, spacing: Chrome.pageSectionSpacing)',
        evaluate_settings_page_scroll,
        failures,
    )
    verify_negative_control(
        'SettingsPageScroll .id(page) on ScrollView',
        raw,
        '.scrollDisabled(keepsakeOverlayShown)\n        .scrollIndicators(.never)',
        '.scrollDisabled(keepsakeOverlayShown)\n        .scrollIndicators(.never)\n        .id(page)',
        evaluate_settings_page_scroll,
        failures,
    )
    verify_negative_control(
        'SettingsPageScroll missing scroll reset on page change',
        raw,
        'scrollPosition.scrollTo(edge: .top)',
        '_ = scrollPosition',
        evaluate_settings_page_scroll,
        failures,
    )
    verify_negative_control(
        'SettingsPageScroll missing .id(displayedPage) on pageStack',
        raw,
        'pageStack\n                .id(displayedPage)',
        'pageStack',
        evaluate_settings_page_scroll,
        failures,
    )


def evaluate_appearance_split_circle(code: str, masked: str) -> list[str]:
    failures: list[str] = []
    try:
        _, _, button_struct_code, button_struct_masked = find_block(
            code,
            masked,
            r'\bstruct\s+AppearanceSplitCircleButton\s*:\s*View\s*\{',
            'struct AppearanceSplitCircleButton: View',
        )
        _, _, body_code, body_masked = find_block(
            button_struct_code,
            button_struct_masked,
            r'\bvar\s+body\s*:\s*some\s+View\s*\{',
            'AppearanceSplitCircleButton.body',
        )
        _, _, action_code, action_masked = find_block(
            body_code,
            body_masked,
            r'\bButton\s*\{',
            'AppearanceSplitCircleButton Button action',
        )
    except ValueError as exc:
        failures.append(f'{APPEARANCE_PAGE}: {exc}')
        return failures

    if not re.search(r'\bmode\s*=\s*mode\s*\.\s*next\b', action_masked):
        failures.append(
            f'{APPEARANCE_PAGE}: AppearanceSplitCircleButton must apply `mode = mode.next` in Button action'
        )
    if re.search(r'\bwithAnimation\b', action_masked):
        failures.append(
            f'{APPEARANCE_PAGE}: AppearanceSplitCircleButton must not wrap `mode = mode.next` in `withAnimation`'
        )
    has_local_mode_animation = False
    for match in re.finditer(r'\.\s*animation\s*\(', body_masked):
        open_paren = match.end() - 1
        try:
            close_paren = find_matching_delim(body_masked, open_paren, '(', ')', '.animation(...)')
        except ValueError as exc:
            failures.append(f'{APPEARANCE_PAGE}: {exc}')
            return failures
        if re.search(r'\bvalue\s*:\s*mode\b', body_masked[open_paren:close_paren + 1]):
            has_local_mode_animation = True
            break
    if not has_local_mode_animation:
        failures.append(
            f'{APPEARANCE_PAGE}: AppearanceSplitCircleButton must animate only its glyph with `.animation(..., value: mode)`'
        )
    return failures


def check_appearance_split_circle(failures: list[str]) -> None:
    loaded = read_swift(APPEARANCE_PAGE, failures)
    if loaded is None:
        return
    raw, code, masked = loaded
    failures.extend(evaluate_appearance_split_circle(code, masked))

    verify_negative_control(
        'AppearanceSplitCircleButton wraps mode in withAnimation',
        raw,
        'mode = mode.next',
        'withAnimation(.snappy(duration: 0.2)) { mode = mode.next }',
        evaluate_appearance_split_circle,
        failures,
    )
    verify_negative_control(
        'AppearanceSplitCircleButton drops local glyph animation',
        raw,
        '.animation(.snappy(duration: 0.2), value: mode)',
        '',
        evaluate_appearance_split_circle,
        failures,
    )


def evaluate_effort_slider_model_list(code: str, masked: str) -> list[str]:
    failures: list[str] = []
    try:
        _, _, list_code, list_masked = find_block(
            code,
            masked,
            r'\bstruct\s+ModelList\s*:\s*View\s*\{',
            'struct ModelList: View',
        )
        _, _, body_code, body_masked = find_block(
            list_code,
            list_masked,
            r'\bvar\s+body\s*:\s*some\s+View\s*\{',
            'ModelList.body',
        )
        _, _, height_code, height_masked = find_block(
            list_code,
            list_masked,
            r'\bfunc\s+resolvedGroupedBodyHeight\s*\([^{]*\{',
            'ModelList.resolvedGroupedBodyHeight',
        )
    except ValueError as exc:
        failures.append(f'{EFFORT_SLIDER}: {exc}')
        return failures

    body_calls = re.findall(r'\bgroupedCategoryRows\s*\(', body_masked)
    if len(body_calls) != 1:
        failures.append(
            f'{EFFORT_SLIDER}: ModelList.body must call `groupedCategoryRows` exactly once, found {len(body_calls)}'
        )
    if re.search(r'\bgroupedCategoryRows\s*\(', height_masked):
        failures.append(
            f'{EFFORT_SLIDER}: ModelList.resolvedGroupedBodyHeight must derive heights without calling `groupedCategoryRows`'
        )
    return failures


def check_effort_slider_model_list(failures: list[str]) -> None:
    loaded = read_swift(EFFORT_SLIDER, failures)
    if loaded is None:
        return
    raw, code, masked = loaded
    failures.extend(evaluate_effort_slider_model_list(code, masked))

    verify_negative_control(
        'ModelList.body calls groupedCategoryRows more than once',
        raw,
        'resolvedGroupedBodyHeight(',
        'contentHeight(groupedCategoryRows(for: .all, groups: partitioned.groups, ungrouped: partitioned.ungrouped, pairs: pairs, activeTemporaryPair: activeTemporaryPair, showsOtherModels: false), rowHeight: rowHeight) + resolvedGroupedBodyHeight(',
        evaluate_effort_slider_model_list,
        failures,
    )
    verify_negative_control(
        'ModelList.resolvedGroupedBodyHeight calls groupedCategoryRows',
        raw,
        'groupedAllBaselineHeight(',
        'contentHeight(groupedCategoryRows(for: .all, groups: groups, ungrouped: ungrouped, pairs: pairs, activeTemporaryPair: activeTemporaryPair, showsOtherModels: false), rowHeight: rowHeight) + groupedAllBaselineHeight(',
        evaluate_effort_slider_model_list,
        failures,
    )


def main() -> int:
    failures: list[str] = []
    check_codex_voice_preview(failures)
    check_chimera_presets_section(failures)
    check_settings_page_scroll(failures)
    check_appearance_split_circle(failures)
    check_effort_slider_model_list(failures)

    if failures:
        for failure in failures:
            print('FAIL: ' + failure, file=sys.stderr)
        return 1

    print(
        'PASS: settings_performance_checks '
        '(process-lifetime deferred CodexVoicePreviewController.shared, '
        'conditional RowScrollGeometry probe under pendingScrollToMe, '
        'card-level trackWidth without per-row GeometryReader, '
        'ObservedValue-backed ChimeraColumnHover leaf isolation, '
        'lazy SettingsPageScroll with reused ScrollView, '
        'glyph-only AppearanceSplitCircleButton animation, '
        'single-pass ModelList groupedCategoryRows with negative controls)'
    )
    return 0


if __name__ == '__main__':
    raise SystemExit(main())
