#!/usr/bin/env python3
"""Offline guard: overhanging badges on glass chrome buttons sit outside glass clipping bounds.

Wrapping adjacent glass buttons in a shared `ChromeGlassEffectContainer`, or placing an
overhanging badge inside `.chromeGlassCircle()` / `ChromeCapsule`, clips the badge when a
button or its neighbor is pressed. This read-only check strips comments and enforces four
structural invariants:
1. ChatChromeRow.chromeRowContent does not wrap `topControls` in `ChromeGlassEffectContainer`,
   and ChatChromeRow.topControls places `UpdateAvailableDot(` after the Settings
   `ChromeCapsule { ... }` block closes.
2. HydraButton.body applies `.chromeGlassCircle()` before `HydraSendWorkingBadge(`.
3. RootView.swift places `UpdateAvailableDot(` after the Settings `ChromeCapsule { ... }`
   block closes.
4. UpdateAvailableDot in AboutUpdateViews.swift uses a non-inline offset of (-0.5, -0.5).
"""
from pathlib import Path
import re
import sys

sys.dont_write_bytecode = True

ROOT = Path(__file__).resolve().parents[1]

CHAT_VIEW = 'Tivano/App/Views/Chat/ChatView.swift'
HYDRA_BUTTON = 'Tivano/App/Views/Chat/HydraButton.swift'
ROOT_VIEW = 'Tivano/App/Views/RootView.swift'
ABOUT_UPDATE_VIEWS = 'Tivano/App/Views/Settings/AboutUpdateViews.swift'

NUM_RE = re.compile(r'^[+-]?(?:\d+(?:\.\d+)?|\.\d+)$')


def strip_comments_and_mask_strings(source):
    """Return (code, masked) of identical length to source.

    `code` replaces // and /* ... */ comments with spaces (preserving newlines)
    while keeping string literals intact. `masked` also replaces string and regex
    literal interiors with spaces so delimiter matching ignores literal contents.
    """
    code_chars = []
    mask_chars = []
    interp_stack = []
    in_string = None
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
                    interp_stack[-1][1] += 1
                elif ch == ')':
                    interp_stack[-1][1] -= 1
                    if interp_stack[-1][1] == 0:
                        in_string = interp_stack.pop()[0]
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


def read_swift(rel, failures):
    path = ROOT / rel
    if not path.is_file():
        failures.append(f'{rel}: file not found')
        return None
    return strip_comments_and_mask_strings(path.read_text(encoding='utf-8'))


def find_matching_delim(masked, open_index, open_char, close_char, label):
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


def find_block_by_pattern(code, masked, pattern, label):
    matches = list(re.finditer(pattern, masked))
    if not matches:
        raise ValueError(f'{label} not found')
    if len(matches) > 1:
        raise ValueError(f'expected 1 {label}, found {len(matches)}')
    open_idx = matches[0].end() - 1
    close_idx = find_matching_delim(masked, open_idx, '{', '}', label)
    return open_idx, close_idx, code[open_idx:close_idx + 1], masked[open_idx:close_idx + 1]


def find_chrome_capsules(code, masked, label):
    capsules = []
    for match in re.finditer(r'\bChromeCapsule\b', masked):
        pos = match.end()
        while pos < len(masked) and masked[pos].isspace():
            pos += 1
        if pos < len(masked) and masked[pos] == '(':
            close_paren = find_matching_delim(masked, pos, '(', ')', f'{label} ChromeCapsule(...)')
            pos = close_paren + 1
            while pos < len(masked) and masked[pos].isspace():
                pos += 1
        if pos < len(masked) and masked[pos] == '{':
            close_brace = find_matching_delim(masked, pos, '{', '}', f'{label} ChromeCapsule {{ ... }}')
            capsules.append((pos, close_brace, code[pos:close_brace + 1], masked[pos:close_brace + 1]))
    return capsules


def is_settings_capsule(block_code):
    return '"gearshape"' in block_code or 'showSettings(' in block_code


def check_settings_dot_outside_capsule(rel, scope_label, code, masked, failures):
    capsules = find_chrome_capsules(code, masked, scope_label)
    settings_capsules = [cap for cap in capsules if is_settings_capsule(cap[2])]
    if len(settings_capsules) != 1:
        failures.append(
            f'{rel}: expected 1 Settings ChromeCapsule in {scope_label}, found {len(settings_capsules)}'
        )
        return
    dots = list(re.finditer(r'\bUpdateAvailableDot\s*\(', masked))
    if not dots:
        failures.append(f'{rel}: UpdateAvailableDot( not found in {scope_label}')
        return
    cap_open, cap_close, _, _ = settings_capsules[0]
    for dot in dots:
        pos = dot.start()
        if cap_open < pos < cap_close:
            failures.append(
                f'{rel}: UpdateAvailableDot( is inside Settings ChromeCapsule {{ ... }} in {scope_label}; '
                'overlay it after the capsule closes'
            )
        elif pos <= cap_close:
            failures.append(
                f'{rel}: UpdateAvailableDot( must appear after Settings ChromeCapsule {{ ... }} closes '
                f'in {scope_label}'
            )


def check_chat_view(failures):
    loaded = read_swift(CHAT_VIEW, failures)
    if loaded is None:
        return
    code, masked = loaded
    try:
        _, _, row_code, row_masked = find_block_by_pattern(
            code, masked, r'\bstruct\s+ChatChromeRow\b[^{]*\{', 'struct ChatChromeRow'
        )
    except ValueError as exc:
        failures.append(f'{CHAT_VIEW}: {exc}')
        return

    try:
        _, _, content_code, content_masked = find_block_by_pattern(
            row_code, row_masked, r'\bfunc\s+chromeRowContent\b[^{]*\{', 'ChatChromeRow.chromeRowContent'
        )
    except ValueError as exc:
        failures.append(f'{CHAT_VIEW}: {exc}')
    else:
        if not re.search(r'\btopControls\b', content_masked):
            failures.append(f'{CHAT_VIEW}: topControls not found inside ChatChromeRow.chromeRowContent')
        else:
            wrapped = False
            try:
                for match in re.finditer(r'\bChromeGlassEffectContainer\b', content_masked):
                    pos = match.end()
                    while pos < len(content_masked) and content_masked[pos].isspace():
                        pos += 1
                    if pos < len(content_masked) and content_masked[pos] == '(':
                        close_paren = find_matching_delim(
                            content_masked, pos, '(', ')', 'ChromeGlassEffectContainer(...)'
                        )
                        if re.search(r'\btopControls\b', content_masked[pos:close_paren + 1]):
                            wrapped = True
                            break
                        pos = close_paren + 1
                        while pos < len(content_masked) and content_masked[pos].isspace():
                            pos += 1
                    if pos < len(content_masked) and content_masked[pos] == '{':
                        close_brace = find_matching_delim(
                            content_masked, pos, '{', '}', 'ChromeGlassEffectContainer { ... }'
                        )
                        if re.search(r'\btopControls\b', content_masked[pos:close_brace + 1]):
                            wrapped = True
                            break
            except ValueError as exc:
                failures.append(f'{CHAT_VIEW}: {exc}')
            else:
                if wrapped:
                    failures.append(
                        f'{CHAT_VIEW}: ChatChromeRow.chromeRowContent must not wrap topControls in '
                        'ChromeGlassEffectContainer'
                    )

    try:
        _, _, top_code, top_masked = find_block_by_pattern(
            row_code, row_masked, r'\bvar\s+topControls\b[^{]*\{', 'ChatChromeRow.topControls'
        )
        check_settings_dot_outside_capsule(
            CHAT_VIEW, 'ChatChromeRow.topControls', top_code, top_masked, failures
        )
    except ValueError as exc:
        failures.append(f'{CHAT_VIEW}: {exc}')


def check_hydra_button(failures):
    loaded = read_swift(HYDRA_BUTTON, failures)
    if loaded is None:
        return
    code, masked = loaded
    try:
        _, _, button_code, button_masked = find_block_by_pattern(
            code, masked, r'\bstruct\s+HydraButton\b[^{]*\{', 'struct HydraButton'
        )
        _, _, _, body_masked = find_block_by_pattern(
            button_code, button_masked, r'\bvar\s+body\s*:\s*some\s+View\s*\{', 'HydraButton.body'
        )
    except ValueError as exc:
        failures.append(f'{HYDRA_BUTTON}: {exc}')
        return

    glass_matches = list(re.finditer(r'\.\s*chromeGlassCircle\s*\(\s*\)', body_masked))
    badge_matches = list(re.finditer(r'\bHydraSendWorkingBadge\s*\(', body_masked))
    if not glass_matches:
        failures.append(f'{HYDRA_BUTTON}: .chromeGlassCircle() not found in HydraButton.body')
    if not badge_matches:
        failures.append(f'{HYDRA_BUTTON}: HydraSendWorkingBadge( not found in HydraButton.body')
    if not glass_matches or not badge_matches:
        return

    glass_pos = glass_matches[0].start()
    if any(badge.start() <= glass_pos for badge in badge_matches):
        failures.append(
            f'{HYDRA_BUTTON}: HydraButton.body must apply .chromeGlassCircle() before '
            'HydraSendWorkingBadge( so the overhanging badge is overlaid outside the glass surface'
        )


def check_root_view(failures):
    loaded = read_swift(ROOT_VIEW, failures)
    if loaded is None:
        return
    code, masked = loaded
    try:
        check_settings_dot_outside_capsule(ROOT_VIEW, 'RootView.swift', code, masked, failures)
    except ValueError as exc:
        failures.append(f'{ROOT_VIEW}: {exc}')


def parse_number(text):
    text = text.strip()
    if not NUM_RE.match(text):
        return None
    return float(text)


def resolve_non_inline_offset(expr, dot_code):
    expr = expr.strip()
    while expr.startswith('(') and expr.endswith(')'):
        expr = expr[1:-1].strip()
    if re.fullmatch(r'[A-Za-z_][A-Za-z0-9_]*', expr):
        binding = re.search(
            r'\b(?:let|var)\s+' + re.escape(expr) + r'\b[^=\n]*=\s*([^\n]+)',
            dot_code,
        )
        if not binding:
            return None, f'could not resolve offset binding {expr!r}'
        expr = binding.group(1).strip()

    match = re.match(r'^inline\s*\?\s*(?P<when_inline>[^:]+)\s*:\s*(?P<when_overlay>.+)$', expr, re.DOTALL)
    if match:
        inline_val = parse_number(match.group('when_inline'))
        overlay_val = parse_number(match.group('when_overlay'))
        if inline_val is None or overlay_val is None:
            return None, f'non-numeric ternary offset expression {expr!r}'
        if inline_val != 0.0:
            return None, f'inline offset must be 0, got {match.group("when_inline").strip()!r}'
        return overlay_val, None

    match = re.match(r'^!\s*inline\s*\?\s*(?P<when_overlay>[^:]+)\s*:\s*(?P<when_inline>.+)$', expr, re.DOTALL)
    if match:
        inline_val = parse_number(match.group('when_inline'))
        overlay_val = parse_number(match.group('when_overlay'))
        if inline_val is None or overlay_val is None:
            return None, f'non-numeric ternary offset expression {expr!r}'
        if inline_val != 0.0:
            return None, f'inline offset must be 0, got {match.group("when_inline").strip()!r}'
        return overlay_val, None

    literal = parse_number(expr)
    if literal is not None and re.search(r'\bif\s+!\s*inline\b', dot_code):
        return literal, None

    return None, f'unsupported offset expression {expr!r}'


def check_update_available_dot(failures):
    loaded = read_swift(ABOUT_UPDATE_VIEWS, failures)
    if loaded is None:
        return
    code, masked = loaded
    try:
        _, _, dot_code, dot_masked = find_block_by_pattern(
            code, masked, r'\bstruct\s+UpdateAvailableDot\b[^{]*\{', 'struct UpdateAvailableDot'
        )
    except ValueError as exc:
        failures.append(f'{ABOUT_UPDATE_VIEWS}: {exc}')
        return

    offset_matches = list(re.finditer(r'\.\s*offset\s*\(', dot_masked))
    if len(offset_matches) != 1:
        failures.append(
            f'{ABOUT_UPDATE_VIEWS}: expected 1 .offset(...) in UpdateAvailableDot, found {len(offset_matches)}'
        )
        return

    open_paren = offset_matches[0].end() - 1
    try:
        close_paren = find_matching_delim(dot_masked, open_paren, '(', ')', 'UpdateAvailableDot .offset(...)')
    except ValueError as exc:
        failures.append(f'{ABOUT_UPDATE_VIEWS}: {exc}')
        return

    args = dot_code[open_paren + 1:close_paren].strip()
    xy_match = re.match(r'^x\s*:\s*(?P<x>.+?)\s*,\s*y\s*:\s*(?P<y>.+?)$', args, re.DOTALL)
    if not xy_match:
        failures.append(
            f'{ABOUT_UPDATE_VIEWS}: UpdateAvailableDot .offset(...) must specify x: and y:, got {args!r}'
        )
        return

    x_val, x_err = resolve_non_inline_offset(xy_match.group('x'), dot_code)
    y_val, y_err = resolve_non_inline_offset(xy_match.group('y'), dot_code)
    if x_err:
        failures.append(f'{ABOUT_UPDATE_VIEWS}: UpdateAvailableDot x offset: {x_err}')
    if y_err:
        failures.append(f'{ABOUT_UPDATE_VIEWS}: UpdateAvailableDot y offset: {y_err}')
    if x_err or y_err:
        return

    if x_val != -0.5 or y_val != -0.5:
        failures.append(
            f'{ABOUT_UPDATE_VIEWS}: UpdateAvailableDot non-inline offset must be (-0.5, -0.5), '
            f'got ({x_val:g}, {y_val:g})'
        )


def main():
    failures = []
    check_chat_view(failures)
    check_hydra_button(failures)
    check_root_view(failures)
    check_update_available_dot(failures)

    if failures:
        for failure in failures:
            print('FAIL: ' + failure)
        return 1

    print(
        'PASS: chrome_badge_checks '
        '(ChatChromeRow topControls/Settings dot, HydraButton glass before badge, '
        'RootView Settings dot, UpdateAvailableDot -0.5/-0.5 offset)'
    )
    return 0


if __name__ == '__main__':
    sys.exit(main())
