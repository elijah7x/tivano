#!/usr/bin/env python3
"""Offline source guards for popover chrome, archive buttons, Skip copy, Genie, and diff colors.

Read-only check enforcing five invariants:
1. PromptEditorPopover's NSHostingController rootView in PromptEditor.swift applies
   .presentedChrome().
2. ArchiveThreadPopover in SidebarView.swift has no .foregroundStyle(.red) and no
   .controlSize(.small), and styles Delete (role: .destructive) and Archive (prominent: true)
   with .chromePillButton.
3. QuestionTab.swift has no Button("Skip") and QuestionSheet uses Button("Don't Answer").
4. Genie.swift and Genie.metal are gone, no Swift file under Tivano/ references
   GenieAnimator or GenieLayer, and SidebarView's ghost helpers are removed.
5. Diff views draw in theme colors: DiffInspector.swift and DiffStatLabel in
   Components.swift avoid fixed system/semantic colors, DiffInspector.swift uses
   Chrome.diffAddition/diffDeletion/diffAdditionFill/diffDeletionFill, and
   Chrome+Diff.swift resolves diffAddition/diffDeletion from success/danger.
"""
from __future__ import annotations

from pathlib import Path
import re
import sys

sys.dont_write_bytecode = True

ROOT = Path(__file__).resolve().parents[1]
SOURCES = ROOT / 'Tivano'

PROMPT_EDITOR = 'Tivano/App/Views/Composer/PromptEditor.swift'
SIDEBAR_VIEW = 'Tivano/App/Views/Sidebar/SidebarView.swift'
QUESTION_TAB = 'Tivano/App/Views/Composer/QuestionTab.swift'
GENIE_SWIFT = 'Tivano/UI/Common/Genie.swift'
GENIE_METAL = 'Tivano/UI/Common/Genie.metal'
DIFF_INSPECTOR = 'Tivano/App/Views/Diff/DiffInspector.swift'
CHROME_DIFF = 'Tivano/UI/Chrome/Chrome+Diff.swift'
COMPONENTS = 'Tivano/UI/Common/Components.swift'

DIFF_BANNED_COLOR_PATTERNS: tuple[re.Pattern[str], ...] = (
    re.compile(r'(?<![\w.])\.(green|red|blue|orange|yellow|mint|teal)\b'),
    re.compile(
        r'\bColor\.(green|red|blue|orange|yellow|mint|teal|accentColor|primary|secondary)\b'
    ),
    re.compile(r'\bNSColor\.system\w+'),
    re.compile(r'(?<![\w.])\.(primary|secondary|tertiary|quaternary)\b'),
)
DIFF_REQUIRED_CHROME_MEMBERS: tuple[str, ...] = (
    'diffAddition',
    'diffDeletion',
    'diffAdditionFill',
    'diffDeletionFill',
)


def strip_comments_and_mask_strings(source: str) -> tuple[str, str]:
    """Return (code, masked) of identical length to source.

    `code` replaces // and /* ... */ comments with spaces (preserving newlines)
    while keeping string literals intact. `masked` also replaces string and regex
    literal interiors with spaces so delimiter matching ignores literal contents.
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
            if two == '#/':
                code_chars.extend(('#', '/'))
                mask_chars.extend((' ', ' '))
                i += 2
                while i < n:
                    if source[i:i + 2] == '/#':
                        code_chars.extend(('/', '#'))
                        mask_chars.extend((' ', ' '))
                        i += 2
                        break
                    ch = source[i]
                    code_chars.append(ch)
                    mask_chars.append('\n' if ch == '\n' else ' ')
                    i += 1
                continue
            if source[i] == '#':
                hashes = 0
                while i + hashes < n and source[i + hashes] == '#':
                    hashes += 1
                if i + hashes < n and source[i + hashes] == '"':
                    quote_len = 3 if source[i + hashes:i + hashes + 3] == '"""' else 1
                    open_len = hashes + quote_len
                    closer = ('"' * quote_len) + ('#' * hashes)
                    esc = '\\' + ('#' * hashes)
                    code_chars.extend(source[i:i + open_len])
                    mask_chars.extend(' ' * open_len)
                    i += open_len
                    while i < n:
                        if source.startswith(esc, i) and i + len(esc) < n:
                            nxt = source[i + len(esc)]
                            code_chars.extend(source[i:i + len(esc) + 1])
                            mask_chars.extend(' ' * len(esc))
                            mask_chars.append('\n' if nxt == '\n' else ' ')
                            i += len(esc) + 1
                            continue
                        if source.startswith(closer, i):
                            code_chars.extend(closer)
                            mask_chars.extend(' ' * len(closer))
                            i += len(closer)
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
                top = interp_stack[-1]
                depth_val = int(top[1])  # type: ignore[arg-type]
                if ch == '(':
                    top[1] = depth_val + 1
                elif ch == ')':
                    depth_val -= 1
                    top[1] = depth_val
                    if depth_val == 0:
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

    code = ''.join(code_chars)
    masked = ''.join(mask_chars)
    if len(code) != n or len(masked) != n:
        raise RuntimeError(f'scanner length mismatch: source={n}, code={len(code)}, masked={len(masked)}')
    return code, masked


def read_swift(rel: str, failures: list[str]) -> tuple[str, str, str] | None:
    path = ROOT / rel
    if not path.is_file():
        failures.append(f'{rel}: file not found')
        return None
    raw = path.read_text(encoding='utf-8')
    code, masked = strip_comments_and_mask_strings(raw)
    return raw, code, masked


def find_matching_delim(masked: str, open_index: int, open_char: str, close_char: str, label: str) -> int:
    if open_index < 0 or open_index >= len(masked) or masked[open_index] != open_char:
        raise ValueError(f'expected {open_char!r} for {label}')
    depth = 0
    for pos in range(open_index, len(masked)):
        ch = masked[pos]
        if ch == open_char:
            depth += 1
        elif ch == close_char:
            depth -= 1
            if depth == 0:
                return pos
    raise ValueError(f'unbalanced {open_char}{close_char} in {label}')


def find_block_by_pattern(
    code: str, masked: str, pattern: str, label: str
) -> tuple[int, int, str, str]:
    matches = list(re.finditer(pattern, masked))
    if not matches:
        raise ValueError(f'{label} not found')
    if len(matches) > 1:
        raise ValueError(f'expected 1 {label}, found {len(matches)}')
    open_idx = matches[0].end() - 1
    close_idx = find_matching_delim(masked, open_idx, '{', '}', label)
    return open_idx, close_idx, code[open_idx:close_idx + 1], masked[open_idx:close_idx + 1]


def check_prompt_editor(failures: list[str]) -> None:
    loaded = read_swift(PROMPT_EDITOR, failures)
    if loaded is None:
        return
    _, code, masked = loaded
    try:
        _, _, pop_code, pop_masked = find_block_by_pattern(
            code, masked, r'\bclass\s+PromptEditorPopover\b[^{]*\{', 'class PromptEditorPopover'
        )
    except ValueError as exc:
        failures.append(f'{PROMPT_EDITOR}: {exc}')
        return

    hosts = list(re.finditer(r'\bNSHostingController\s*\(', pop_masked))
    if len(hosts) != 1:
        failures.append(
            f'{PROMPT_EDITOR}: expected 1 NSHostingController(...) in PromptEditorPopover, '
            f'found {len(hosts)}'
        )
        return

    open_paren = hosts[0].end() - 1
    try:
        close_paren = find_matching_delim(
            pop_masked, open_paren, '(', ')', 'PromptEditorPopover NSHostingController(...)'
        )
    except ValueError as exc:
        failures.append(f'{PROMPT_EDITOR}: {exc}')
        return

    host_masked = pop_masked[open_paren:close_paren + 1]
    if not re.search(r'\.\s*presentedChrome\s*\(\s*\)', host_masked):
        failures.append(
            f'{PROMPT_EDITOR}: PromptEditorPopover NSHostingController rootView must apply '
            '.presentedChrome()'
        )


def check_sidebar(failures: list[str]) -> None:
    loaded = read_swift(SIDEBAR_VIEW, failures)
    if loaded is None:
        return
    _, code, masked = loaded
    try:
        _, _, _, pop_masked = find_block_by_pattern(
            code, masked, r'\bstruct\s+ArchiveThreadPopover\b[^{]*\{', 'struct ArchiveThreadPopover'
        )
    except ValueError as exc:
        failures.append(f'{SIDEBAR_VIEW}: {exc}')
    else:
        if not re.search(r'\bonDelete\b', pop_masked) or not re.search(r'\bonArchive\b', pop_masked):
            failures.append(f'{SIDEBAR_VIEW}: ArchiveThreadPopover missing onDelete/onArchive markers')
        if re.search(r'\.\s*foregroundStyle\s*\(\s*(?:Color\s*)?\.\s*red\b', pop_masked):
            failures.append(f'{SIDEBAR_VIEW}: ArchiveThreadPopover must not use .foregroundStyle(.red)')
        if re.search(r'\.\s*controlSize\s*\(\s*(?:ControlSize\s*)?\.\s*small\b', pop_masked):
            failures.append(f'{SIDEBAR_VIEW}: ArchiveThreadPopover must not use .controlSize(.small)')
        if re.search(r'\.\s*chromeGlassButtonStyle\s*\(', pop_masked):
            failures.append(
                f'{SIDEBAR_VIEW}: ArchiveThreadPopover must use .chromePillButton instead of '
                '.chromeGlassButtonStyle'
            )
        pill_calls = list(re.finditer(r'\.\s*chromePillButton\s*\(', pop_masked))
        if len(pill_calls) < 2:
            failures.append(
                f'{SIDEBAR_VIEW}: ArchiveThreadPopover must style Delete and Archive with '
                f'.chromePillButton (found {len(pill_calls)})'
            )
        if not re.search(r'\brole\s*:\s*(?:ButtonRole\s*)?\.\s*destructive\b', pop_masked):
            failures.append(
                f'{SIDEBAR_VIEW}: ArchiveThreadPopover Delete button must use role: .destructive'
            )
        if not re.search(r'\bprominent\s*:\s*true\b', pop_masked):
            failures.append(
                f'{SIDEBAR_VIEW}: ArchiveThreadPopover Archive button must keep prominent: true'
            )

    try:
        find_block_by_pattern(
            code, masked, r'\bstruct\s+SidebarThreadRow\b[^{]*\{', 'struct SidebarThreadRow'
        )
    except ValueError as exc:
        failures.append(f'{SIDEBAR_VIEW}: {exc}')
    else:
        for ghost_symbol in ('archiveWithGenie', 'ThreadGhostBadge', 'FrameHolder'):
            if re.search(r'\b' + ghost_symbol + r'\b', masked):
                failures.append(
                    f'{SIDEBAR_VIEW}: unexpected Genie ghost remnant {ghost_symbol!r}'
                )


def check_question_tab(failures: list[str]) -> None:
    loaded = read_swift(QUESTION_TAB, failures)
    if loaded is None:
        return
    _, code, masked = loaded
    try:
        _, _, sheet_code, _ = find_block_by_pattern(
            code, masked, r'\bstruct\s+QuestionSheet\b[^{]*\{', 'struct QuestionSheet'
        )
    except ValueError as exc:
        failures.append(f'{QUESTION_TAB}: {exc}')
        return

    if re.search(r'\bButton\s*\(\s*"Skip"', code):
        failures.append(f'{QUESTION_TAB}: must not contain Button("Skip")')
    if not re.search(r'\bButton\s*\(\s*"Don\'t Answer"\s*[,)]', sheet_code):
        failures.append(f'{QUESTION_TAB}: QuestionSheet must contain Button("Don\'t Answer")')


def check_genie_removed(failures: list[str]) -> int:
    for rel in (GENIE_SWIFT, GENIE_METAL):
        if (ROOT / rel).exists():
            failures.append(f'{rel}: file must be deleted')

    swift_files = sorted(SOURCES.rglob('*.swift'))
    if not swift_files:
        failures.append('Tivano/: no Swift files found')
        return 0

    for path in swift_files:
        rel = path.relative_to(ROOT).as_posix()
        raw = path.read_text(encoding='utf-8')
        _, masked = strip_comments_and_mask_strings(raw)
        for match in re.finditer(r'\b(GenieAnimator|GenieLayer)\b', masked):
            line = raw.count('\n', 0, match.start()) + 1
            failures.append(f'{rel}:{line}: unexpected reference to {match.group(1)}')

    return len(swift_files)


def scan_banned_diff_colors(
    rel: str,
    raw: str,
    region_masked: str,
    base_offset: int,
    failures: list[str],
) -> None:
    hits: list[tuple[int, int, str]] = []
    for pattern in DIFF_BANNED_COLOR_PATTERNS:
        for match in pattern.finditer(region_masked):
            hits.append((base_offset + match.start(), base_offset + match.end(), match.group(0)))
    hits.sort(key=lambda item: (item[0], item[1]))
    for start, _, matched in hits:
        line = raw.count('\n', 0, start) + 1
        failures.append(f'{rel}:{line}: unexpected non-theme color {matched}')


def check_diff_theme_colors(failures: list[str]) -> None:
    diff_loaded = read_swift(DIFF_INSPECTOR, failures)
    if diff_loaded is not None:
        diff_raw, diff_code, diff_masked = diff_loaded
        for struct_name in ('DiffFileCard', 'DiffLinesView'):
            try:
                find_block_by_pattern(
                    diff_code,
                    diff_masked,
                    rf'\bstruct\s+{struct_name}\b[^{{]*\{{',
                    f'struct {struct_name}',
                )
            except ValueError as exc:
                failures.append(f'{DIFF_INSPECTOR}: {exc}')

        scan_banned_diff_colors(DIFF_INSPECTOR, diff_raw, diff_masked, 0, failures)

        for member in DIFF_REQUIRED_CHROME_MEMBERS:
            if not re.search(rf'\bChrome\s*\.\s*{member}\b', diff_masked):
                failures.append(
                    f'{DIFF_INSPECTOR}: missing required theme token Chrome.{member}'
                )

    chrome_loaded = read_swift(CHROME_DIFF, failures)
    if chrome_loaded is not None:
        _, chrome_code, chrome_masked = chrome_loaded
        for prop_name, expected_ident in (('diffAddition', 'success'), ('diffDeletion', 'danger')):
            label = f'static var {prop_name}: Color'
            try:
                _, _, _, getter_masked = find_block_by_pattern(
                    chrome_code,
                    chrome_masked,
                    rf'\bstatic\s+var\s+{prop_name}\s*:\s*Color\s*\{{',
                    label,
                )
            except ValueError as exc:
                failures.append(f'{CHROME_DIFF}: {exc}')
            else:
                if not re.search(rf'\b{expected_ident}\b', getter_masked[1:-1]):
                    failures.append(
                        f'{CHROME_DIFF}: {label} getter must reference {expected_ident}'
                    )

    comp_loaded = read_swift(COMPONENTS, failures)
    if comp_loaded is not None:
        comp_raw, comp_code, comp_masked = comp_loaded
        try:
            stat_open, _, _, stat_masked = find_block_by_pattern(
                comp_code,
                comp_masked,
                r'\bstruct\s+DiffStatLabel\b[^{]*\{',
                'struct DiffStatLabel',
            )
        except ValueError as exc:
            failures.append(f'{COMPONENTS}: {exc}')
        else:
            scan_banned_diff_colors(
                COMPONENTS, comp_raw, stat_masked, stat_open, failures
            )


def main() -> int:
    failures: list[str] = []
    check_prompt_editor(failures)
    check_sidebar(failures)
    check_question_tab(failures)
    scanned = check_genie_removed(failures)
    check_diff_theme_colors(failures)

    if failures:
        for failure in failures:
            print('FAIL: ' + failure)
        return 1

    print(
        f'PASS: popover_chrome_checks '
        f'(PromptEditor .presentedChrome(), ArchiveThreadPopover pill buttons, '
        f'QuestionTab "Don\'t Answer", Genie removed across {scanned} Swift files, '
        f'Diff views draw in theme colors)'
    )
    return 0


if __name__ == '__main__':
    sys.exit(main())
