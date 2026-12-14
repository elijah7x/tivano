#!/usr/bin/env python3
"""Offline regression checks for lid-close sleep support, localization, and chrome indicators.

100% offline: never invokes sudo, osascript, pmset, network, Keychain, or user data.
- Part A compiles a temporary Swift 6 harness against Tivano/Core/Support/LidSleepSupport.swift
  using `xcrun swiftc` and verifies LidSleepStateMachine transitions, pmset -g parsing,
  AppleScript generation/escaping, and AppleScript failure classification.
- Part B runs read-only checks on Tivano/Resources/Localizable.xcstrings (all 14 lid-sleep keys
  present with non-empty zh-Hans stringUnit values) and structural invariants in ChatView.swift,
  RootView.swift, and SettingsView.swift.
"""
from __future__ import annotations

from dataclasses import dataclass
import json
import os
from pathlib import Path
import platform
import re
import subprocess
import sys
import tempfile

sys.dont_write_bytecode = True

ROOT = Path(__file__).resolve().parents[1]

LID_SLEEP_SUPPORT = 'Tivano/Core/Support/LidSleepSupport.swift'
LOCALIZABLE_CATALOG = 'Tivano/Resources/Localizable.xcstrings'
CHAT_VIEW = 'Tivano/App/Views/Chat/ChatView.swift'
ROOT_VIEW = 'Tivano/App/Views/RootView.swift'
SETTINGS_VIEW = 'Tivano/App/Views/Settings/SettingsView.swift'

REQUIRED_LOCALIZATION_KEYS = (
    'Prevents idle sleep while tasks run; \u201cKeep Mac and screen awake\u201d also keeps the display lit. Closing the lid still sleeps unless on power with an external display.',
    'Prevents idle sleep while tasks run. System lid-close sleep is currently turned off below.',
    'Disable sleep on lid close',
    'Keeps tasks running after closing the lid, even unplugged, with auto screen-off. Needs admin auth.',
    'System sleep stays off even if you quit Tivano or restart. Restore before putting your Mac in a bag to avoid heat or battery drain.',
    'Turn on\u2026',
    'Restore sleep\u2026',
    'Active',
    'Active \u00b7 %lldm',
    'Another app restored normal sleep (for example, a remote desktop agent). Turn this back on if needed.',
    'Lid-close sleep is off',
    'Tivano needs permission to disable macOS lid-close sleep. Restore it in Settings when done.',
    'Tivano needs permission to restore normal macOS sleep.',
    'System power settings did not update.',
    "Couldn't change sleep settings: %@",
)

SNAPSHOT_FIELDS = ('hasClamshell', 'isLidClosed', 'isSleepDisabled')


@dataclass(frozen=True)
class SwiftParam:
    label: str
    name: str
    type_name: str
    has_default: bool


@dataclass(frozen=True)
class SwiftFunc:
    name: str
    params: tuple[SwiftParam, ...]
    return_type: str
    is_static: bool
    is_private: bool
    is_mutating: bool


@dataclass(frozen=True)
class SwiftTypeInfo:
    kind: str
    name: str
    qualified: str
    open_brace: int
    close_brace: int
    funcs: tuple[SwiftFunc, ...]
    inits: tuple[SwiftFunc, ...]
    stored_props: tuple[tuple[str, str, bool], ...]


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


def read_swift(rel: str, failures: list[str]) -> tuple[str, str] | None:
    path = ROOT / rel
    if not path.is_file():
        failures.append(f'{rel}: file not found')
        return None
    return strip_comments_and_mask_strings(path.read_text(encoding='utf-8'))


def find_matching_delim(
    masked: str,
    open_index: int,
    open_char: str,
    close_char: str,
    label: str,
) -> int:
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
    code: str,
    masked: str,
    pattern: str,
    label: str,
) -> tuple[int, int, str, str]:
    matches = list(re.finditer(pattern, masked))
    if not matches:
        raise ValueError(f'{label} not found')
    if len(matches) > 1:
        raise ValueError(f'expected 1 {label}, found {len(matches)}')
    open_idx = matches[0].end() - 1
    close_idx = find_matching_delim(masked, open_idx, '{', '}', label)
    return open_idx, close_idx, code[open_idx:close_idx + 1], masked[open_idx:close_idx + 1]


def find_chrome_capsules(
    code: str,
    masked: str,
    label: str,
) -> list[tuple[int, int, str, str]]:
    capsules: list[tuple[int, int, str, str]] = []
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


def is_settings_capsule(block_code: str) -> bool:
    return '"gearshape"' in block_code or 'showSettings(' in block_code


def split_top_level(raw: str, masked: str, sep: str) -> list[tuple[str, str]]:
    parts: list[tuple[str, str]] = []
    paren = bracket = brace = angle = 0
    start = 0
    i = 0
    n = len(masked)
    while i < n:
        if masked[i:i + 2] == '->':
            i += 2
            continue
        ch = masked[i]
        if ch == sep and paren == 0 and bracket == 0 and brace == 0 and angle == 0:
            parts.append((raw[start:i], masked[start:i]))
            start = i + 1
        elif ch == '(':
            paren += 1
        elif ch == ')':
            paren = max(0, paren - 1)
        elif ch == '[':
            bracket += 1
        elif ch == ']':
            bracket = max(0, bracket - 1)
        elif ch == '{':
            brace += 1
        elif ch == '}':
            brace = max(0, brace - 1)
        elif ch == '<':
            angle += 1
        elif ch == '>':
            angle = max(0, angle - 1)
        i += 1
    parts.append((raw[start:], masked[start:]))
    return parts


def find_top_level_char(masked: str, target: str) -> int:
    paren = bracket = brace = angle = 0
    i = 0
    n = len(masked)
    while i < n:
        if masked[i:i + 2] == '->':
            i += 2
            continue
        ch = masked[i]
        if ch == target and paren == 0 and bracket == 0 and brace == 0 and angle == 0:
            return i
        if ch == '(':
            paren += 1
        elif ch == ')':
            paren = max(0, paren - 1)
        elif ch == '[':
            bracket += 1
        elif ch == ']':
            bracket = max(0, bracket - 1)
        elif ch == '{':
            brace += 1
        elif ch == '}':
            brace = max(0, brace - 1)
        elif ch == '<':
            angle += 1
        elif ch == '>':
            angle = max(0, angle - 1)
        i += 1
    return -1


def parse_swift_params(params_raw: str, params_masked: str) -> tuple[SwiftParam, ...]:
    parsed: list[SwiftParam] = []
    for raw_item, mask_item in split_top_level(params_raw, params_masked, ','):
        if not raw_item.strip():
            continue
        eq_pos = find_top_level_char(mask_item, '=')
        if eq_pos >= 0:
            has_default = True
            decl_raw = raw_item[:eq_pos]
            decl_mask = mask_item[:eq_pos]
        else:
            has_default = False
            decl_raw = raw_item
            decl_mask = mask_item
        colon_pos = find_top_level_char(decl_mask, ':')
        if colon_pos < 0:
            raise ValueError(f'malformed Swift parameter: {raw_item.strip()!r}')
        lhs = decl_raw[:colon_pos].strip()
        rhs = decl_raw[colon_pos + 1:].strip()
        rhs = re.sub(
            r'^(?:@[A-Za-z_][A-Za-z0-9_]*(?:\([^)]*\))?\s+|(?:inout|borrowing|consuming|isolated|some|any)\s+)*',
            '',
            rhs,
        ).strip()
        tokens = lhs.split()
        if len(tokens) == 1:
            label = name = tokens[0]
        elif len(tokens) == 2:
            label, name = tokens[0], tokens[1]
        else:
            raise ValueError(f'unexpected Swift parameter header: {lhs!r}')
        parsed.append(SwiftParam(label=label, name=name, type_name=rhs, has_default=has_default))
    return tuple(parsed)


def extract_return_type(header_raw: str, header_masked: str) -> str:
    paren = bracket = angle = 0
    arrow_end: int | None = None
    i = 0
    n = len(header_masked)
    while i < n:
        if header_masked[i:i + 2] == '->' and paren == 0 and bracket == 0 and angle == 0:
            arrow_end = i + 2
            break
        ch = header_masked[i]
        if ch == '(':
            paren += 1
        elif ch == ')':
            paren = max(0, paren - 1)
        elif ch == '[':
            bracket += 1
        elif ch == ']':
            bracket = max(0, bracket - 1)
        elif ch == '<':
            angle += 1
        elif ch == '>':
            angle = max(0, angle - 1)
        i += 1
    if arrow_end is None:
        return 'Void'
    ret_raw = header_raw[arrow_end:]
    ret_masked = header_masked[arrow_end:]
    where_match = re.search(r'\bwhere\b', ret_masked)
    if where_match:
        ret_raw = ret_raw[:where_match.start()]
    return ' '.join(ret_raw.split())


def find_top_level_open_brace(masked: str, start: int, end: int, label: str) -> int:
    paren = bracket = 0
    i = start
    while i < end:
        ch = masked[i]
        if ch == '{' and paren == 0 and bracket == 0:
            return i
        if ch == '(':
            paren += 1
        elif ch == ')':
            paren = max(0, paren - 1)
        elif ch == '[':
            bracket += 1
        elif ch == ']':
            bracket = max(0, bracket - 1)
        i += 1
    raise ValueError(f'missing opening brace for {label}')


def scan_declarations(
    code: str,
    masked: str,
    start: int,
    end: int,
    enclosing: tuple[str, ...] = (),
) -> tuple[list[SwiftFunc], list[SwiftFunc], list[tuple[str, str, bool]], list[SwiftTypeInfo]]:
    """Scan Swift declarations at depth 0 inside a file or type body."""
    funcs: list[SwiftFunc] = []
    inits: list[SwiftFunc] = []
    stored_props: list[tuple[str, str, bool]] = []
    types: list[SwiftTypeInfo] = []
    modifiers: list[str] = []
    i = start

    modifier_words = frozenset((
        'public', 'internal', 'open', 'final', 'mutating', 'nonmutating',
        'nonisolated', 'indirect', 'convenience', 'required', 'override',
        'lazy', 'weak', 'unowned', 'static',
    ))

    while i < end:
        while i < end and masked[i].isspace():
            i += 1
        if i >= end:
            break

        ch = masked[i]
        if ch == ';':
            modifiers.clear()
            i += 1
            continue
        if ch == '@':
            i += 1
            while i < end and (masked[i].isalnum() or masked[i] in ('_', '.')):
                i += 1
            if i < end and masked[i] == '(':
                i = find_matching_delim(masked, i, '(', ')', '@attribute(...)') + 1
            continue
        if ch == '#':
            while i < end and masked[i] != '\n':
                i += 1
            continue
        if ch == '{':
            i = find_matching_delim(masked, i, '{', '}', 'block') + 1
            modifiers.clear()
            continue
        if ch == '(':
            i = find_matching_delim(masked, i, '(', ')', 'group') + 1
            modifiers.clear()
            continue
        if ch == '[':
            i = find_matching_delim(masked, i, '[', ']', 'brackets') + 1
            modifiers.clear()
            continue

        if ch.isalpha() or ch == '_':
            j = i + 1
            while j < end and (masked[j].isalnum() or masked[j] == '_'):
                j += 1
            ident = masked[i:j]

            if ident in modifier_words:
                modifiers.append(ident)
                i = j
                continue

            if ident in ('private', 'fileprivate'):
                k = j
                while k < end and masked[k] in (' ', '\t'):
                    k += 1
                if k < end and masked[k] == '(':
                    close_p = find_matching_delim(masked, k, '(', ')', f'{ident}(...)')
                    modifiers.append(ident + '(set)')
                    i = close_p + 1
                    continue
                modifiers.append(ident)
                i = j
                continue

            if ident == 'class':
                k = j
                while k < end and masked[k].isspace():
                    k += 1
                nxt_match = re.match(r'[A-Za-z_][A-Za-z0-9_]*', masked[k:end])
                if nxt_match and nxt_match.group(0) in ('func', 'var', 'let', 'subscript'):
                    modifiers.append('static')
                    i = j
                    continue

            if ident in ('struct', 'enum', 'class', 'extension', 'actor', 'protocol'):
                k = j
                while k < end and masked[k].isspace():
                    k += 1
                name_match = re.match(r'[A-Za-z_][A-Za-z0-9_.]*', masked[k:end])
                if not name_match:
                    modifiers.clear()
                    i = j
                    continue
                type_name = name_match.group(0)
                open_brace = find_top_level_open_brace(masked, k + name_match.end(), end, f'{ident} {type_name}')
                close_brace = find_matching_delim(masked, open_brace, '{', '}', f'{ident} {type_name}')
                if ident != 'protocol':
                    if ident == 'extension':
                        qualified = type_name
                        child_enclosing = tuple(type_name.split('.'))
                    else:
                        child_enclosing = (*enclosing, type_name)
                        qualified = '.'.join(child_enclosing)
                    c_funcs, c_inits, c_props, c_types = scan_declarations(
                        code, masked, open_brace + 1, close_brace, child_enclosing
                    )
                    types.append(
                        SwiftTypeInfo(
                            kind=ident,
                            name=type_name.split('.')[-1],
                            qualified=qualified,
                            open_brace=open_brace,
                            close_brace=close_brace,
                            funcs=tuple(c_funcs),
                            inits=tuple(c_inits),
                            stored_props=tuple(c_props),
                        )
                    )
                    types.extend(c_types)
                modifiers.clear()
                i = close_brace + 1
                continue

            if ident == 'func':
                k = j
                while k < end and masked[k].isspace():
                    k += 1
                fn_match = re.match(r'(?:[A-Za-z_][A-Za-z0-9_]*|[=+\-*/<>!&|^~.%?]+)', masked[k:end])
                if not fn_match:
                    modifiers.clear()
                    i = j
                    continue
                fn_name = fn_match.group(0)
                k += fn_match.end()
                while k < end and masked[k].isspace():
                    k += 1
                if k < end and masked[k] == '<':
                    k = find_matching_delim(masked, k, '<', '>', f'func {fn_name}<...>') + 1
                    while k < end and masked[k].isspace():
                        k += 1
                if k >= end or masked[k] != '(':
                    modifiers.clear()
                    i = k
                    continue
                open_paren = k
                close_paren = find_matching_delim(masked, open_paren, '(', ')', f'func {fn_name}(...)')
                params = parse_swift_params(
                    code[open_paren + 1:close_paren],
                    masked[open_paren + 1:close_paren],
                )
                body_open = find_top_level_open_brace(masked, close_paren + 1, end, f'func {fn_name}')
                body_close = find_matching_delim(masked, body_open, '{', '}', f'func {fn_name}')
                ret_type = extract_return_type(
                    code[close_paren + 1:body_open],
                    masked[close_paren + 1:body_open],
                )
                funcs.append(
                    SwiftFunc(
                        name=fn_name,
                        params=params,
                        return_type=ret_type,
                        is_static=('static' in modifiers),
                        is_private=('private' in modifiers or 'fileprivate' in modifiers),
                        is_mutating=('mutating' in modifiers),
                    )
                )
                modifiers.clear()
                i = body_close + 1
                continue

            if ident == 'init':
                k = j
                if k < end and masked[k] in ('?', '!'):
                    k += 1
                while k < end and masked[k].isspace():
                    k += 1
                if k < end and masked[k] == '<':
                    k = find_matching_delim(masked, k, '<', '>', 'init<...>') + 1
                    while k < end and masked[k].isspace():
                        k += 1
                if k < end and masked[k] == '(':
                    open_paren = k
                    close_paren = find_matching_delim(masked, open_paren, '(', ')', 'init(...)')
                    params = parse_swift_params(
                        code[open_paren + 1:close_paren],
                        masked[open_paren + 1:close_paren],
                    )
                    body_open = find_top_level_open_brace(masked, close_paren + 1, end, 'init')
                    body_close = find_matching_delim(masked, body_open, '{', '}', 'init')
                    inits.append(
                        SwiftFunc(
                            name='init',
                            params=params,
                            return_type='Self',
                            is_static=False,
                            is_private=('private' in modifiers or 'fileprivate' in modifiers),
                            is_mutating=False,
                        )
                    )
                    modifiers.clear()
                    i = body_close + 1
                    continue
                modifiers.clear()
                i = j
                continue

            if ident in ('var', 'let'):
                k = j
                while k < end and masked[k].isspace():
                    k += 1
                prop_match = re.match(r'[A-Za-z_][A-Za-z0-9_]*', masked[k:end])
                if not prop_match:
                    modifiers.clear()
                    i = j
                    continue
                prop_name = prop_match.group(0)
                p = k + prop_match.end()
                while p < end and masked[p] in (' ', '\t'):
                    p += 1
                type_name = ''
                if p < end and masked[p] == ':':
                    p += 1
                    type_start = p
                    paren = bracket = angle = 0
                    while p < end:
                        if masked[p:p + 2] == '->':
                            p += 2
                            continue
                        c = masked[p]
                        if paren == 0 and bracket == 0 and angle == 0 and c in ('\n', '=', '{', ';'):
                            break
                        if c == '(':
                            paren += 1
                        elif c == ')':
                            paren = max(0, paren - 1)
                        elif c == '[':
                            bracket += 1
                        elif c == ']':
                            bracket = max(0, bracket - 1)
                        elif c == '<':
                            angle += 1
                        elif c == '>':
                            angle = max(0, angle - 1)
                        p += 1
                    type_name = ' '.join(code[type_start:p].split())
                    while p < end and masked[p] in (' ', '\t'):
                        p += 1
                has_default = False
                is_stored = True
                if p < end and masked[p] == '=':
                    has_default = True
                    p += 1
                    while p < end and masked[p].isspace():
                        p += 1
                    paren = bracket = brace = 0
                    while p < end:
                        c = masked[p]
                        if paren == 0 and bracket == 0 and brace == 0 and c in ('\n', ';'):
                            break
                        if c == '(':
                            paren += 1
                        elif c == ')':
                            paren = max(0, paren - 1)
                        elif c == '[':
                            bracket += 1
                        elif c == ']':
                            bracket = max(0, bracket - 1)
                        elif c == '{':
                            brace += 1
                        elif c == '}':
                            brace = max(0, brace - 1)
                        p += 1
                else:
                    q = p
                    while q < end and masked[q].isspace():
                        q += 1
                    if q < end and masked[q] == '{':
                        brace_close = find_matching_delim(masked, q, '{', '}', f'{ident} {prop_name}')
                        brace_body = masked[q + 1:brace_close]
                        is_stored = bool(re.search(r'\b(?:willSet|didSet)\b', brace_body))
                        p = brace_close + 1
                if is_stored and 'static' not in modifiers:
                    stored_props.append((prop_name, type_name, has_default))
                modifiers.clear()
                i = p
                continue

            if ident in ('deinit', 'subscript'):
                body_open = find_top_level_open_brace(masked, j, end, ident)
                body_close = find_matching_delim(masked, body_open, '{', '}', ident)
                modifiers.clear()
                i = body_close + 1
                continue

            # Other statement (import, case, typealias, etc.): skip to end of statement.
            modifiers.clear()
            p = j
            paren = bracket = brace = 0
            while p < end:
                c = masked[p]
                if paren == 0 and bracket == 0 and brace == 0 and c in ('\n', ';'):
                    break
                if c == '(':
                    paren += 1
                elif c == ')':
                    paren = max(0, paren - 1)
                elif c == '[':
                    bracket += 1
                elif c == ']':
                    bracket = max(0, bracket - 1)
                elif c == '{':
                    brace += 1
                elif c == '}':
                    brace = max(0, brace - 1)
                p += 1
            i = p
            continue

        modifiers.clear()
        i += 1

    return funcs, inits, stored_props, types


def collect_merged_types(code: str, masked: str) -> dict[str, SwiftTypeInfo]:
    _, _, _, raw_types = scan_declarations(code, masked, 0, len(masked))
    merged: dict[str, SwiftTypeInfo] = {}
    extensions: list[SwiftTypeInfo] = []
    for info in raw_types:
        if info.kind == 'extension':
            extensions.append(info)
        else:
            merged[info.qualified] = info
    for ext in extensions:
        base = merged.get(ext.qualified)
        if base is None:
            merged[ext.qualified] = ext
        else:
            merged[ext.qualified] = SwiftTypeInfo(
                kind=base.kind,
                name=base.name,
                qualified=base.qualified,
                open_brace=base.open_brace,
                close_brace=base.close_brace,
                funcs=base.funcs + ext.funcs,
                inits=base.inits + ext.inits,
                stored_props=base.stored_props,
            )
    return merged


def format_arg(label: str, expr: str) -> str:
    return expr if label == '_' else f'{label}: {expr}'


def resolve_type_info(
    type_name: str,
    enclosing_qualified: str,
    types: dict[str, SwiftTypeInfo],
) -> SwiftTypeInfo | None:
    clean = type_name.rstrip('?').strip()
    candidates = (
        f'{enclosing_qualified}.{clean}',
        f'LidSleepStateMachine.{clean}',
        f'LidSleepSupport.{clean}',
        clean,
    )
    for key in candidates:
        if key in types:
            return types[key]
    short = clean.split('.')[-1]
    matches = [info for info in types.values() if info.name == short]
    if len(matches) == 1:
        return matches[0]
    return None


def snapshot_struct_args(info: SwiftTypeInfo) -> list[tuple[str, str]] | None:
    needed = set(SNAPSHOT_FIELDS)
    for init_fn in info.inits:
        if init_fn.is_private:
            continue
        mapped: list[tuple[str, str]] = []
        found: set[str] = set()
        ok = True
        for param in init_fn.params:
            field = param.label if param.label in needed else (param.name if param.name in needed else None)
            if field is not None:
                mapped.append((param.label, field))
                found.add(field)
            elif not param.has_default:
                ok = False
                break
        if ok and found == needed:
            return mapped

    prop_names = {name for name, _, _ in info.stored_props}
    if needed.issubset(prop_names):
        if all(has_default for name, _, has_default in info.stored_props if name not in needed):
            return [(name, name) for name, _, _ in info.stored_props if name in needed]
    return None


def bind_state_machine(
    code: str,
    types: dict[str, SwiftTypeInfo],
) -> tuple[str, str, str]:
    machine = types.get('LidSleepStateMachine')
    if machine is None:
        raise ValueError(f'{LID_SLEEP_SUPPORT}: missing LidSleepStateMachine declaration')

    enabled_fns = [f for f in machine.funcs if f.name == 'markTivanoEnabled' and not f.is_private and not f.is_static]
    if len(enabled_fns) != 1:
        raise ValueError(
            f'{LID_SLEEP_SUPPORT}: expected 1 LidSleepStateMachine.markTivanoEnabled, found {len(enabled_fns)}'
        )
    enabled_fn = enabled_fns[0]
    if len(enabled_fn.params) == 1:
        mark_enabled_call = f'machine.markTivanoEnabled({format_arg(enabled_fn.params[0].label, "date")})'
    else:
        raise ValueError(
            f'{LID_SLEEP_SUPPORT}: LidSleepStateMachine.markTivanoEnabled expected 1 Date parameter, '
            f'got {len(enabled_fn.params)}'
        )

    restored_fns = [f for f in machine.funcs if f.name == 'markTivanoRestored' and not f.is_private and not f.is_static]
    if len(restored_fns) != 1:
        raise ValueError(
            f'{LID_SLEEP_SUPPORT}: expected 1 LidSleepStateMachine.markTivanoRestored, found {len(restored_fns)}'
        )
    if any(not p.has_default for p in restored_fns[0].params):
        raise ValueError(f'{LID_SLEEP_SUPPORT}: LidSleepStateMachine.markTivanoRestored has unexpected required params')
    mark_restored_call = 'machine.markTivanoRestored()'

    dismiss_fns = [
        f for f in machine.funcs
        if f.name == 'dismissExternalResetNotice' and not f.is_private and not f.is_static
    ]
    if len(dismiss_fns) != 1:
        raise ValueError(
            f'{LID_SLEEP_SUPPORT}: expected 1 LidSleepStateMachine.dismissExternalResetNotice, found {len(dismiss_fns)}'
        )
    if any(not p.has_default for p in dismiss_fns[0].params):
        raise ValueError(
            f'{LID_SLEEP_SUPPORT}: LidSleepStateMachine.dismissExternalResetNotice has unexpected required params'
        )

    reserved = frozenset(('markTivanoEnabled', 'markTivanoRestored', 'dismissExternalResetNotice'))
    candidates = [
        f for f in machine.funcs
        if f.name not in reserved and not f.is_private and not f.is_static
    ]

    needed = set(SNAPSHOT_FIELDS)
    apply_matches: list[tuple[SwiftFunc, str]] = []
    for fn in candidates:
        # Pattern 1: snapshot struct parameter
        snap_args_list: list[str] = []
        snap_param_matched = False
        snap_ok = True
        snap_ctor_line = ''
        for param in fn.params:
            tinfo = resolve_type_info(param.type_name, 'LidSleepStateMachine', types)
            ctor_fields = snapshot_struct_args(tinfo) if tinfo is not None else None
            if tinfo is not None and ctor_fields is not None and not snap_param_matched:
                snap_param_matched = True
                ctor_args = ', '.join(format_arg(lbl, expr) for lbl, expr in ctor_fields)
                snap_ctor_line = f'let snapshot = {tinfo.qualified}({ctor_args})'
                snap_args_list.append(format_arg(param.label, 'snapshot'))
            elif param.type_name.rstrip('?') == 'Date' and not param.has_default:
                snap_args_list.append(format_arg(param.label, 'now'))
            elif param.has_default:
                continue
            else:
                snap_ok = False
                break
        if snap_param_matched and snap_ok:
            call_expr = f'machine.{fn.name}({", ".join(snap_args_list)})'
            apply_matches.append((fn, f'{snap_ctor_line}\n    {call_expr}'))
            continue

        # Pattern 2: direct (hasClamshell, isLidClosed, isSleepDisabled) parameters
        direct_args: list[str] = []
        found_fields: set[str] = set()
        direct_ok = True
        for param in fn.params:
            field = param.label if param.label in needed else (param.name if param.name in needed else None)
            if field is not None:
                direct_args.append(format_arg(param.label, field))
                found_fields.add(field)
            elif param.type_name.rstrip('?') == 'Date' and not param.has_default:
                direct_args.append(format_arg(param.label, 'now'))
            elif param.has_default:
                continue
            else:
                direct_ok = False
                break
        if direct_ok and found_fields == needed:
            call_expr = f'machine.{fn.name}({", ".join(direct_args)})'
            apply_matches.append((fn, call_expr))

    if len(apply_matches) != 1:
        names = [f.name for f in candidates]
        raise ValueError(
            f'{LID_SLEEP_SUPPORT}: expected 1 snapshot-ingestion method on LidSleepStateMachine, '
            f'matched {len(apply_matches)} (candidates: {names})'
        )

    apply_fn, setup_and_call = apply_matches[0]
    lines = setup_and_call.split('\n    ')
    prefix = '\n    '.join(lines[:-1])
    call_expr = lines[-1]
    prefix_block = (prefix + '\n    ') if prefix else ''

    ret = apply_fn.return_type
    if ret == 'Bool':
        apply_body = f'{prefix_block}return {call_expr}'
    elif ret == 'Void':
        apply_body = f'{prefix_block}{call_expr}\n    return machine.shouldSleepDisplayNow'
    else:
        ret_info = resolve_type_info(ret, 'LidSleepStateMachine', types)
        has_field_in_tuple = 'shouldSleepDisplayNow' in ret
        has_field_in_type = (
            ret_info is not None
            and 'shouldSleepDisplayNow' in code[ret_info.open_brace:ret_info.close_brace + 1]
        )
        if not (has_field_in_tuple or has_field_in_type):
            raise ValueError(
                f'{LID_SLEEP_SUPPORT}: LidSleepStateMachine.{apply_fn.name} returns {ret!r} '
                'without a shouldSleepDisplayNow member'
            )
        apply_body = f'{prefix_block}let outcome = {call_expr}\n    return outcome.shouldSleepDisplayNow'

    return apply_body, mark_enabled_call, mark_restored_call


def bind_support_functions(types: dict[str, SwiftTypeInfo]) -> tuple[str, str, str, str, bool]:
    support = types.get('LidSleepSupport')
    if support is None:
        raise ValueError(f'{LID_SLEEP_SUPPORT}: missing LidSleepSupport declaration')

    # 1. parsePmsetSleepDisabled
    parse_fns = [f for f in support.funcs if f.name == 'parsePmsetSleepDisabled' and f.is_static and not f.is_private]
    if len(parse_fns) != 1:
        raise ValueError(
            f'{LID_SLEEP_SUPPORT}: expected 1 LidSleepSupport.parsePmsetSleepDisabled, found {len(parse_fns)}'
        )
    parse_fn = parse_fns[0]
    if len(parse_fn.params) != 1 or parse_fn.params[0].type_name != 'String':
        raise ValueError(
            f'{LID_SLEEP_SUPPORT}: LidSleepSupport.parsePmsetSleepDisabled expected 1 String parameter, '
            f'got {parse_fn.params!r}'
        )
    if parse_fn.return_type.replace(' ', '') not in ('Bool?', 'Optional<Bool>'):
        raise ValueError(
            f'{LID_SLEEP_SUPPORT}: LidSleepSupport.parsePmsetSleepDisabled expected Bool? return, '
            f'got {parse_fn.return_type!r}'
        )
    parse_call = f'LidSleepSupport.parsePmsetSleepDisabled({format_arg(parse_fn.params[0].label, "output")})'

    # 2. appleScriptSource
    script_fns = [f for f in support.funcs if f.name == 'appleScriptSource' and f.is_static and not f.is_private]
    if len(script_fns) != 1:
        raise ValueError(
            f'{LID_SLEEP_SUPPORT}: expected 1 LidSleepSupport.appleScriptSource, found {len(script_fns)}'
        )
    script_fn = script_fns[0]
    if script_fn.return_type != 'String':
        raise ValueError(
            f'{LID_SLEEP_SUPPORT}: LidSleepSupport.appleScriptSource expected String return, '
            f'got {script_fn.return_type!r}'
        )

    string_params = [p for p in script_fn.params if p.type_name.rstrip('?') == 'String']
    non_string_params = [p for p in script_fn.params if p.type_name.rstrip('?') != 'String']
    prompt_keywords = ('prompt', 'message', 'reason', 'text')
    prompt_param = next(
        (p for p in string_params if any(k in p.label.lower() or k in p.name.lower() for k in prompt_keywords)),
        string_params[0] if len(string_params) == 1 else None,
    )
    req_non_string = [p for p in non_string_params if not p.has_default]
    action_param = (
        req_non_string[0] if len(req_non_string) == 1
        else (non_string_params[0] if len(non_string_params) == 1 else None)
    )
    if action_param is None or action_param.type_name == 'Bool' or prompt_param is None:
        raise ValueError(
            f'{LID_SLEEP_SUPPORT}: LidSleepSupport.appleScriptSource expected an action enum (.disable/.restore) '
            f'and a String prompt parameter, got {script_fn.params!r}'
        )

    def build_script_call(action_case: str) -> str:
        args: list[str] = []
        for param in script_fn.params:
            if param is action_param:
                args.append(format_arg(param.label, action_case))
            elif param is prompt_param:
                args.append(format_arg(param.label, 'prompt'))
            elif param.has_default:
                continue
            else:
                raise ValueError(
                    f'{LID_SLEEP_SUPPORT}: LidSleepSupport.appleScriptSource has unexpected required param {param!r}'
                )
        return f'LidSleepSupport.appleScriptSource({", ".join(args)})'

    disable_call = build_script_call('.disable')
    restore_call = build_script_call('.restore')

    # 3. classifyAppleScriptFailure
    classify_fns = [
        f for f in support.funcs
        if f.name == 'classifyAppleScriptFailure' and f.is_static and not f.is_private
    ]
    if len(classify_fns) != 1:
        raise ValueError(
            f'{LID_SLEEP_SUPPORT}: expected 1 LidSleepSupport.classifyAppleScriptFailure, found {len(classify_fns)}'
        )
    classify_fn = classify_fns[0]
    if classify_fn.return_type == 'Void':
        raise ValueError(f'{LID_SLEEP_SUPPORT}: LidSleepSupport.classifyAppleScriptFailure cannot return Void')

    classify_string_params = [p for p in classify_fn.params if p.type_name.rstrip('?') == 'String']
    stderr_param = next(
        (p for p in classify_string_params if 'err' in p.label.lower() or 'err' in p.name.lower()),
        classify_string_params[0] if len(classify_string_params) == 1 else None,
    )
    if stderr_param is None:
        raise ValueError(
            f'{LID_SLEEP_SUPPORT}: LidSleepSupport.classifyAppleScriptFailure expected a stderr String parameter, '
            f'got {classify_fn.params!r}'
        )

    classify_args: list[str] = []
    for param in classify_fn.params:
        if param is stderr_param:
            classify_args.append(format_arg(param.label, 'stderr'))
        elif param.type_name.rstrip('?') == 'String' and ('out' in param.label.lower() or 'out' in param.name.lower()):
            classify_args.append(format_arg(param.label, '""'))
        elif param.type_name.rstrip('?') in ('Int', 'Int32', 'Int64'):
            classify_args.append(format_arg(param.label, '1'))
        elif param.has_default:
            continue
        else:
            raise ValueError(
                f'{LID_SLEEP_SUPPORT}: LidSleepSupport.classifyAppleScriptFailure has unexpected required param {param!r}'
            )
    classify_call = f'LidSleepSupport.classifyAppleScriptFailure({", ".join(classify_args)})'
    classify_optional = classify_fn.return_type.endswith('?')

    return parse_call, disable_call, restore_call, classify_call, classify_optional


HARNESS_TEMPLATE = r'''import Darwin
import Foundation

struct CheckFailure: Error, CustomStringConvertible {
    let description: String
    init(_ message: String) { description = message }
}

func require(_ condition: @autoclosure () -> Bool, _ message: String) throws {
    if !condition() { throw CheckFailure(message) }
}

@MainActor
func applySnapshot(
    _ machine: inout LidSleepStateMachine,
    hasClamshell: Bool,
    isLidClosed: Bool,
    isSleepDisabled: Bool,
    at now: Date = Date(timeIntervalSince1970: 1_760_000_060)
) -> Bool {
    __APPLY_SNAPSHOT_BODY__
}

@MainActor
func markEnabled(_ machine: inout LidSleepStateMachine, at date: Date) {
    __MARK_ENABLED_CALL__
}

@MainActor
func markRestored(_ machine: inout LidSleepStateMachine) {
    __MARK_RESTORED_CALL__
}

@MainActor
func parsePmset(_ output: String) -> Bool? {
    __PARSE_PMSET_CALL__
}

@MainActor
func makeDisableScript(_ prompt: String) -> String {
    __APPLE_SCRIPT_DISABLE_CALL__
}

@MainActor
func makeRestoreScript(_ prompt: String) -> String {
    __APPLE_SCRIPT_RESTORE_CALL__
}

@MainActor
func isCancelledFailure(_ stderr: String) -> Bool {
    __CLASSIFY_BINDING_BOOL__
    if case .cancelled = result { return true }
    return false
}

@MainActor
func failedMessage(_ stderr: String) -> String? {
    __CLASSIFY_BINDING_STRING__
    if case .failed(let message) = result { return message }
    return nil
}

struct AppleScriptScan {
    var balanced: Bool
    var insideLiterals: String
    var outsideLiterals: String
}

func scanAppleScript(_ source: String) -> AppleScriptScan {
    let chars = Array(source)
    var i = 0
    var inString = false
    var inside = ""
    var outside = ""
    while i < chars.count {
        let ch = chars[i]
        if inString {
            if ch == "\\" {
                inside.append(ch)
                if i + 1 < chars.count {
                    i += 1
                    inside.append(chars[i])
                }
            } else if ch == "\"" {
                inString = false
            } else {
                inside.append(ch)
            }
        } else {
            if ch == "\"" {
                inString = true
            } else {
                outside.append(ch)
            }
        }
        i += 1
    }
    return AppleScriptScan(balanced: !inString, insideLiterals: inside, outsideLiterals: outside)
}

@MainActor
func testStateMachine() throws {
    let t0 = Date(timeIntervalSince1970: 1_760_000_000)

    // 1. Initial snapshot (hasClamshell: true, isLidClosed: false, isSleepDisabled: false)
    //    -> shouldSleepDisplayNow == false, wasExternallyReset == false.
    var initial = LidSleepStateMachine()
    let s0 = applySnapshot(&initial, hasClamshell: true, isLidClosed: false, isSleepDisabled: false, at: t0)
    try require(s0 == false, "initial snapshot: expected shouldSleepDisplayNow == false")
    try require(initial.wasExternallyReset == false, "initial snapshot: expected wasExternallyReset == false")
    try require(initial.isSleepDisabled == false, "initial snapshot: expected isSleepDisabled == false")

    // 2. Lid closes while sleep is NOT disabled -> shouldSleepDisplayNow == false.
    let s1 = applySnapshot(&initial, hasClamshell: true, isLidClosed: true, isSleepDisabled: false, at: t0.addingTimeInterval(5))
    try require(s1 == false, "lid close while sleep is enabled: expected shouldSleepDisplayNow == false")
    try require(initial.wasExternallyReset == false, "lid close while sleep is enabled: expected wasExternallyReset == false")

    // 3. markTivanoEnabled(at: t0), then snapshot (lid open -> lid closed)
    //    -> shouldSleepDisplayNow == true on rising edge, and false on second consecutive closed snapshot.
    var rising = LidSleepStateMachine()
    markEnabled(&rising, at: t0)
    let openAfterEnable = applySnapshot(&rising, hasClamshell: true, isLidClosed: false, isSleepDisabled: true, at: t0.addingTimeInterval(1))
    try require(openAfterEnable == false, "lid open after markTivanoEnabled: expected shouldSleepDisplayNow == false")
    try require(rising.isSleepDisabled == true, "after markTivanoEnabled + open snapshot: expected isSleepDisabled == true")
    try require(rising.enabledByTivano == true, "after markTivanoEnabled + open snapshot: expected enabledByTivano == true")
    try require(rising.enabledAt == t0, "after markTivanoEnabled + open snapshot: expected enabledAt == t0")

    let closedEdge = applySnapshot(&rising, hasClamshell: true, isLidClosed: true, isSleepDisabled: true, at: t0.addingTimeInterval(10))
    try require(closedEdge == true, "lid open -> closed while sleep disabled: expected shouldSleepDisplayNow == true")

    let closedRepeat = applySnapshot(&rising, hasClamshell: true, isLidClosed: true, isSleepDisabled: true, at: t0.addingTimeInterval(15))
    try require(closedRepeat == false, "second consecutive closed snapshot: expected shouldSleepDisplayNow == false")

    // 4. While enabledByTivano == true, snapshot flips isSleepDisabled to false
    //    -> wasExternallyReset == true, isSleepDisabled == false, enabledAt == nil, enabledByTivano == false.
    var extReset = LidSleepStateMachine()
    markEnabled(&extReset, at: t0)
    _ = applySnapshot(&extReset, hasClamshell: true, isLidClosed: false, isSleepDisabled: true, at: t0.addingTimeInterval(1))
    try require(extReset.enabledByTivano == true, "external reset precondition: enabledByTivano must be true")

    let resetEdge = applySnapshot(&extReset, hasClamshell: true, isLidClosed: false, isSleepDisabled: false, at: t0.addingTimeInterval(60))
    try require(resetEdge == false, "external reset snapshot: expected shouldSleepDisplayNow == false")
    try require(extReset.wasExternallyReset == true, "external reset: expected wasExternallyReset == true")
    try require(extReset.isSleepDisabled == false, "external reset: expected isSleepDisabled == false")
    try require(extReset.enabledAt == nil, "external reset: expected enabledAt == nil")
    try require(extReset.enabledByTivano == false, "external reset: expected enabledByTivano == false")

    // 5. dismissExternalResetNotice() clears wasExternallyReset.
    extReset.dismissExternalResetNotice()
    try require(extReset.wasExternallyReset == false, "dismissExternalResetNotice() must clear wasExternallyReset")

    // 6. markTivanoEnabled then markTivanoRestored then snapshot(isSleepDisabled: false)
    //    -> wasExternallyReset stays false.
    var restored = LidSleepStateMachine()
    markEnabled(&restored, at: t0)
    _ = applySnapshot(&restored, hasClamshell: true, isLidClosed: false, isSleepDisabled: true, at: t0.addingTimeInterval(1))
    markRestored(&restored)
    _ = applySnapshot(&restored, hasClamshell: true, isLidClosed: false, isSleepDisabled: false, at: t0.addingTimeInterval(20))
    try require(restored.wasExternallyReset == false, "Tivano restore must keep wasExternallyReset == false")
    try require(restored.isSleepDisabled == false, "Tivano restore: expected isSleepDisabled == false")
    try require(restored.enabledByTivano == false, "Tivano restore: expected enabledByTivano == false")
    try require(restored.enabledAt == nil, "Tivano restore: expected enabledAt == nil")

    var restoredDirect = LidSleepStateMachine()
    markEnabled(&restoredDirect, at: t0)
    markRestored(&restoredDirect)
    _ = applySnapshot(&restoredDirect, hasClamshell: true, isLidClosed: false, isSleepDisabled: false, at: t0.addingTimeInterval(5))
    try require(
        restoredDirect.wasExternallyReset == false,
        "direct markTivanoEnabled -> markTivanoRestored -> snapshot(false) must keep wasExternallyReset == false"
    )

    // 7. Externally enabled (snapshot isSleepDisabled: true without markTivanoEnabled)
    //    -> isSleepDisabled == true, enabledByTivano == false, enabledAt == nil.
    var extEnabled = LidSleepStateMachine()
    let extSleep = applySnapshot(&extEnabled, hasClamshell: true, isLidClosed: false, isSleepDisabled: true, at: t0)
    try require(extSleep == false, "externally enabled open lid: expected shouldSleepDisplayNow == false")
    try require(extEnabled.isSleepDisabled == true, "externally enabled: expected isSleepDisabled == true")
    try require(extEnabled.enabledByTivano == false, "externally enabled: expected enabledByTivano == false")
    try require(extEnabled.enabledAt == nil, "externally enabled: expected enabledAt == nil")
    try require(extEnabled.wasExternallyReset == false, "externally enabled: expected wasExternallyReset == false")

    print("PASS: LidSleepStateMachine transitions (initial, lid close, rising edge, external reset, dismiss, restore, external enable)")
}

@MainActor
func testParsePmsetSleepDisabled() throws {
    let enabledSnippet = """
    System-wide power settings:
     SleepDisabled\t\t0
    Currently in use:
     standby              1
     displaysleep         10
     sleep                1 (sleep prevented by powerd)
    """
    let disabledSnippet = """
    System-wide power settings:
     SleepDisabled\t\t1
    Currently in use:
     standby              1
     displaysleep         10
     sleep                1
    """
    let unrelatedSnippet = """
    System-wide power settings:
    Currently in use:
     standby              1
     displaysleep         10
     sleep                1
    """

    try require(parsePmset(enabledSnippet) == false, "pmset snippet with SleepDisabled\\t\\t0 must parse as false")
    try require(parsePmset(disabledSnippet) == true, "pmset snippet with SleepDisabled\\t\\t1 must parse as true")
    try require(parsePmset(unrelatedSnippet) == nil, "unrelated pmset text must parse as nil")
    try require(parsePmset("") == nil, "empty pmset text must parse as nil")

    print("PASS: LidSleepSupport.parsePmsetSleepDisabled (0 -> false, 1 -> true, unrelated/empty -> nil)")
}

@MainActor
func testAppleScriptSource() throws {
    let trickyPrompt = "Allow \"Tivano\" \\ path \\\"INJECT_QUOTE\nINJECT_LINE"
    let disableSource = makeDisableScript(trickyPrompt)

    try require(
        disableSource.contains("/usr/bin/pmset -a disablesleep 1"),
        ".disable AppleScript must embed '/usr/bin/pmset -a disablesleep 1'"
    )
    try require(
        disableSource.contains("with administrator privileges"),
        ".disable AppleScript must include 'with administrator privileges'"
    )
    try require(
        !disableSource.contains("\nINJECT_LINE"),
        ".disable AppleScript must escape or sanitize newlines in prompt"
    )

    let disableScan = scanAppleScript(disableSource)
    try require(disableScan.balanced, ".disable AppleScript has unbalanced double quotes: \(disableSource)")
    try require(
        !disableScan.insideLiterals.contains("\n") && !disableScan.insideLiterals.contains("\r"),
        ".disable AppleScript contains raw newline inside a string literal: \(disableSource)"
    )
    try require(
        disableScan.outsideLiterals.contains("with administrator privileges"),
        ".disable AppleScript 'with administrator privileges' must sit outside string literals"
    )
    for token in ["Tivano", "INJECT_QUOTE", "INJECT_LINE"] {
        try require(
            !disableScan.outsideLiterals.contains(token),
            ".disable AppleScript leaked prompt token '\(token)' outside string literals: \(disableSource)"
        )
        try require(
            disableScan.insideLiterals.contains(token),
            ".disable AppleScript dropped prompt token '\(token)' from string literals: \(disableSource)"
        )
    }

    let disableLines = disableSource.split(separator: "\n")
    try require(
        disableLines.contains { $0.contains("do shell script") && $0.contains("with administrator privileges") },
        ".disable AppleScript 'do shell script' and 'with administrator privileges' must stay on one line"
    )

    let restorePrompt = "Tivano needs permission to restore normal macOS sleep."
    let restoreSource = makeRestoreScript(restorePrompt)
    try require(
        restoreSource.contains("/usr/bin/pmset -a disablesleep 0"),
        ".restore AppleScript must embed '/usr/bin/pmset -a disablesleep 0'"
    )
    try require(
        restoreSource.contains("with administrator privileges"),
        ".restore AppleScript must include 'with administrator privileges'"
    )
    let restoreScan = scanAppleScript(restoreSource)
    try require(restoreScan.balanced, ".restore AppleScript has unbalanced double quotes: \(restoreSource)")
    try require(
        restoreScan.outsideLiterals.contains("with administrator privileges"),
        ".restore AppleScript 'with administrator privileges' must sit outside string literals"
    )

    print("PASS: LidSleepSupport.appleScriptSource (.disable command/escaping and .restore command)")
}

@MainActor
func testClassifyAppleScriptFailure() throws {
    try require(
        isCancelledFailure("36:128: execution error: User canceled. (-128)\n"),
        "stderr with 'User canceled. (-128)' must classify as .cancelled"
    )
    try require(
        isCancelledFailure("execution error: Operation aborted (-128)\n"),
        "stderr with '(-128)' must classify as .cancelled"
    )
    try require(
        isCancelledFailure("execution error: User canceled.\n"),
        "stderr with 'User canceled.' must classify as .cancelled"
    )

    let rawError = "  osascript: authorization failed  \n"
    try require(!isCancelledFailure(rawError), "non-cancel stderr must not classify as .cancelled")
    let trimmed = failedMessage(rawError)
    try require(
        trimmed == "osascript: authorization failed",
        "non-cancel stderr must classify as .failed(trimmed), got \(String(describing: trimmed))"
    )

    print("PASS: LidSleepSupport.classifyAppleScriptFailure ((-128)/User canceled. -> .cancelled, other -> .failed(trimmed))")
}

@MainActor
func testDecodeSnapshot() throws {
    try require(
        LidSleepSupport.decodeSnapshot(serviceAvailable: false, clamshellState: false, sleepDisabled: false) == nil,
        "missing IOPMrootDomain service must decode to nil (unknown)"
    )
    try require(
        LidSleepSupport.decodeSnapshot(serviceAvailable: true, clamshellState: false, sleepDisabled: nil) == nil,
        "missing SleepDisabled property must decode to nil (unknown)"
    )
    let laptopDisabled = LidSleepSupport.decodeSnapshot(serviceAvailable: true, clamshellState: true, sleepDisabled: true)
    try require(
        laptopDisabled == LidSleepSnapshot(hasClamshell: true, isLidClosed: true, isSleepDisabled: true),
        "valid clamshell + sleepDisabled=true must decode accurately"
    )
    let desktopEnabled = LidSleepSupport.decodeSnapshot(serviceAvailable: true, clamshellState: nil, sleepDisabled: false)
    try require(
        desktopEnabled == LidSleepSnapshot(hasClamshell: false, isLidClosed: false, isSleepDisabled: false),
        "desktop without AppleClamshellState must decode hasClamshell=false"
    )
    print("PASS: LidSleepSupport.decodeSnapshot (unknown read failures -> nil, valid snapshots decoded)")
}

@main
enum LidSleepChecksMain {
    @MainActor
    static func main() {
        do {
            try testStateMachine()
            try testParsePmsetSleepDisabled()
            try testAppleScriptSource()
            try testClassifyAppleScriptFailure()
            try testDecodeSnapshot()
        } catch {
            fputs("FAIL: \(error)\n", stderr)
            exit(1)
        }
    }
}
'''


def check_swift_harness(failures: list[str]) -> None:
    if sys.platform != 'darwin':
        failures.append('Part A requires macOS and xcrun swiftc')
        return

    support_path = ROOT / LID_SLEEP_SUPPORT
    if not support_path.is_file():
        failures.append(f'{LID_SLEEP_SUPPORT}: file not found')
        return

    code, masked = strip_comments_and_mask_strings(support_path.read_text(encoding='utf-8'))
    missing_markers = False
    for marker in (
        'LidSleepStateMachine',
        'markTivanoEnabled',
        'markTivanoRestored',
        'dismissExternalResetNotice',
        'wasExternallyReset',
        'isSleepDisabled',
        'enabledAt',
        'enabledByTivano',
        'LidSleepSupport',
        'parsePmsetSleepDisabled',
        'appleScriptSource',
        'classifyAppleScriptFailure',
    ):
        if marker not in masked:
            failures.append(f'{LID_SLEEP_SUPPORT}: missing required marker {marker!r}')
            missing_markers = True
    if missing_markers:
        return

    try:
        types = collect_merged_types(code, masked)
        apply_body, mark_enabled_call, mark_restored_call = bind_state_machine(code, types)
        parse_call, disable_call, restore_call, classify_call, classify_optional = bind_support_functions(types)
    except ValueError as exc:
        failures.append(str(exc))
        return

    classify_binding_bool = (
        f'guard let result = {classify_call} else {{ return false }}'
        if classify_optional else f'let result = {classify_call}'
    )
    classify_binding_string = (
        f'guard let result = {classify_call} else {{ return nil }}'
        if classify_optional else f'let result = {classify_call}'
    )

    harness_source = (
        HARNESS_TEMPLATE
        .replace('__APPLY_SNAPSHOT_BODY__', apply_body)
        .replace('__MARK_ENABLED_CALL__', mark_enabled_call)
        .replace('__MARK_RESTORED_CALL__', mark_restored_call)
        .replace('__PARSE_PMSET_CALL__', parse_call)
        .replace('__APPLE_SCRIPT_DISABLE_CALL__', disable_call)
        .replace('__APPLE_SCRIPT_RESTORE_CALL__', restore_call)
        .replace('__CLASSIFY_BINDING_BOOL__', classify_binding_bool)
        .replace('__CLASSIFY_BINDING_STRING__', classify_binding_string)
    )

    try:
        swiftc = subprocess.check_output(['xcrun', '--find', 'swiftc'], text=True, timeout=30).strip()
        sdk = subprocess.check_output(['xcrun', '--sdk', 'macosx', '--show-sdk-path'], text=True, timeout=30).strip()
    except (OSError, subprocess.SubprocessError) as error:
        failures.append(f'could not locate swiftc / macOS SDK via xcrun: {error}')
        return

    if not swiftc or not sdk:
        failures.append('xcrun returned an empty swiftc or macOS SDK path')
        return

    arch = platform.machine().strip() or 'arm64'

    with tempfile.TemporaryDirectory(prefix='tivano-lid-sleep-checks-') as temp:
        directory = Path(temp)
        harness_path = directory / 'Harness.swift'
        binary = directory / 'lid-sleep-checks'
        harness_path.write_text(harness_source, encoding='utf-8')

        compile_cmd = [
            swiftc,
            '-parse-as-library',
            '-swift-version', '6',
            '-sdk', sdk,
            '-target', f'{arch}-apple-macosx15.0',
            '-module-cache-path', str(directory / 'ModuleCache'),
            str(support_path),
            str(harness_path),
            '-o', str(binary),
        ]
        try:
            compiled = subprocess.run(compile_cmd, cwd=ROOT, capture_output=True, text=True, timeout=90)
        except (OSError, subprocess.TimeoutExpired) as error:
            failures.append(f'xcrun swiftc failed to finish: {error}')
            return

        if compiled.returncode != 0:
            detail = (compiled.stderr or compiled.stdout).strip()
            failures.append(f'xcrun swiftc exited {compiled.returncode}:\n{detail}')
            return

        try:
            ran = subprocess.run(
                [str(binary)],
                cwd=directory,
                env={
                    'PATH': os.environ.get('PATH', '/usr/bin:/bin'),
                    'HOME': str(directory),
                    'TMPDIR': str(directory),
                },
                capture_output=True,
                text=True,
                timeout=30,
            )
        except (OSError, subprocess.TimeoutExpired) as error:
            failures.append(f'compiled lid-sleep-checks harness failed to finish: {error}')
            return

        if ran.stdout:
            print(ran.stdout, end='')
        if ran.stderr:
            print(ran.stderr, end='', file=sys.stderr)
        if ran.returncode != 0:
            failures.append(f'compiled lid-sleep-checks harness exited with status {ran.returncode}')


def check_localizations(failures: list[str]) -> None:
    path = ROOT / LOCALIZABLE_CATALOG
    if not path.is_file():
        failures.append(f'{LOCALIZABLE_CATALOG}: file not found')
        return
    try:
        catalog = json.loads(path.read_text(encoding='utf-8'))
    except (OSError, ValueError) as error:
        failures.append(f'{LOCALIZABLE_CATALOG}: failed to load valid JSON ({error})')
        return

    strings = catalog.get('strings') if isinstance(catalog, dict) else None
    if not isinstance(strings, dict):
        failures.append(f'{LOCALIZABLE_CATALOG}: missing "strings" object')
        return

    missing_or_empty = 0
    for key in REQUIRED_LOCALIZATION_KEYS:
        entry = strings.get(key)
        if not isinstance(entry, dict):
            failures.append(f'{LOCALIZABLE_CATALOG}: missing key {key!r}')
            missing_or_empty += 1
            continue
        localizations = entry.get('localizations')
        zh_hans = localizations.get('zh-Hans') if isinstance(localizations, dict) else None
        unit = zh_hans.get('stringUnit') if isinstance(zh_hans, dict) else None
        value = unit.get('value') if isinstance(unit, dict) else None
        if not isinstance(value, str) or not value.strip():
            failures.append(f'{LOCALIZABLE_CATALOG}: key {key!r} is missing a non-empty zh-Hans stringUnit value')
            missing_or_empty += 1

    if missing_or_empty == 0:
        print(
            f'PASS: {LOCALIZABLE_CATALOG} contains all {len(REQUIRED_LOCALIZATION_KEYS)} lid-sleep keys '
            'with non-empty zh-Hans translations'
        )


def check_lid_sleep_dot_outside_capsule(
    rel: str,
    scope_label: str,
    code: str,
    masked: str,
    failures: list[str],
) -> None:
    capsules = find_chrome_capsules(code, masked, scope_label)
    settings_capsules = [cap for cap in capsules if is_settings_capsule(cap[2])]
    if len(settings_capsules) != 1:
        failures.append(
            f'{rel}: expected 1 Settings ChromeCapsule in {scope_label}, found {len(settings_capsules)}'
        )
        return
    dots = list(re.finditer(r'\bLidSleepDisabledDot\s*\(', masked))
    if not dots:
        failures.append(f'{rel}: LidSleepDisabledDot( not found in {scope_label}')
        return
    cap_open, cap_close, _, _ = settings_capsules[0]
    bad = False
    for dot in dots:
        pos = dot.start()
        if any(c_open < pos < c_close for c_open, c_close, _, _ in capsules):
            failures.append(
                f'{rel}: LidSleepDisabledDot( is inside ChromeCapsule {{ ... }} in {scope_label}; '
                'overlay it after the Settings capsule closes'
            )
            bad = True
        elif pos <= cap_close:
            failures.append(
                f'{rel}: LidSleepDisabledDot( must appear after Settings ChromeCapsule {{ ... }} closes '
                f'in {scope_label}'
            )
            bad = True
    if not bad:
        print(f'PASS: {rel} places LidSleepDisabledDot( outside Settings ChromeCapsule in {scope_label}')


def check_chat_view(failures: list[str]) -> None:
    loaded = read_swift(CHAT_VIEW, failures)
    if loaded is None:
        return
    code, masked = loaded
    try:
        _, _, row_code, row_masked = find_block_by_pattern(
            code, masked, r'\bstruct\s+ChatChromeRow\b[^{]*\{', 'struct ChatChromeRow'
        )
        _, _, top_code, top_masked = find_block_by_pattern(
            row_code, row_masked, r'\bvar\s+topControls\b[^{]*\{', 'ChatChromeRow.topControls'
        )
        check_lid_sleep_dot_outside_capsule(
            CHAT_VIEW, 'ChatChromeRow.topControls', top_code, top_masked, failures
        )
    except ValueError as exc:
        failures.append(f'{CHAT_VIEW}: {exc}')


def check_root_view(failures: list[str]) -> None:
    loaded = read_swift(ROOT_VIEW, failures)
    if loaded is None:
        return
    code, masked = loaded
    try:
        check_lid_sleep_dot_outside_capsule(ROOT_VIEW, 'RootView.swift', code, masked, failures)
    except ValueError as exc:
        failures.append(f'{ROOT_VIEW}: {exc}')


def expr_links_conversation(masked: str, flag_pattern: str) -> bool:
    conv_eq = r'(?:[A-Za-z_][A-Za-z0-9_.]*\s*==\s*\.conversation\b|\.conversation\s*==\s*[A-Za-z_][A-Za-z0-9_.]*)'
    if re.search(conv_eq + r'\s*(?:&&|,|\?)\s*' + flag_pattern, masked):
        return True
    if re.search(flag_pattern + r'\s*(?:&&|,)\s*' + conv_eq, masked):
        return True
    for match in re.finditer(r'\bcase\s+\.conversation\s*:', masked):
        rest = masked[match.end():]
        stop = re.search(r'\b(?:case|default)\b|\}', rest)
        body = rest[:stop.start()] if stop else rest
        if re.search(flag_pattern, body):
            return True
    return False


def check_settings_view(failures: list[str]) -> None:
    loaded = read_swift(SETTINGS_VIEW, failures)
    if loaded is None:
        return
    _, masked = loaded
    ref_pattern = r'\bLidSleepController\s*\.\s*shared\s*\.\s*isSleepDisabled\b'
    if not re.search(ref_pattern, masked):
        failures.append(f'{SETTINGS_VIEW}: missing LidSleepController.shared.isSleepDisabled reference')
        return

    if expr_links_conversation(masked, ref_pattern):
        print(f'PASS: {SETTINGS_VIEW} references LidSleepController.shared.isSleepDisabled for .conversation')
        return

    forwarded_names: set[str] = set()
    for match in re.finditer(r'\b([A-Za-z_][A-Za-z0-9_]*)\s*:\s*' + ref_pattern, masked):
        forwarded_names.add(match.group(1))
    for match in re.finditer(r'\b(?:let|var)\s+([A-Za-z_][A-Za-z0-9_]*)\b[^=\n]*=\s*' + ref_pattern, masked):
        forwarded_names.add(match.group(1))

    for name in sorted(forwarded_names):
        if expr_links_conversation(masked, r'\b' + re.escape(name) + r'\b'):
            print(
                f'PASS: {SETTINGS_VIEW} wires LidSleepController.shared.isSleepDisabled '
                f'({name}) for .conversation'
            )
            return

    failures.append(f'{SETTINGS_VIEW}: LidSleepController.shared.isSleepDisabled is not wired to .conversation')


def check_controller(failures: list[str]) -> None:
    rel = 'Tivano/App/LidSleepController.swift'
    loaded = read_swift(rel, failures)
    if loaded is None:
        return
    _, masked = loaded
    if re.search(r'_\s*=\s*(?:self\.)?machine\.applySnapshot\s*\(', masked):
        failures.append(
            f'{rel}: must not discard machine.applySnapshot(...) effects (lid-close display sleep could be dropped)'
        )
    for marker in ('SCPreferencesSetCallback', 'IOServiceAddInterestNotification', 'hasPendingReadFailure'):
        if marker not in masked:
            failures.append(f'{rel}: missing expected observer/failure guard {marker!r}')
    if not any(f.startswith(rel) for f in failures):
        print(f'PASS: {rel} preserves applySnapshot effects, retries unknown reads, and observes power/clamshell events')


def main() -> int:
    if sys.flags.optimize:
        print('FAIL: run without -O or PYTHONOPTIMIZE; assertions must remain enabled', file=sys.stderr)
        return 1

    failures: list[str] = []
    check_localizations(failures)
    check_chat_view(failures)
    check_root_view(failures)
    check_settings_view(failures)
    check_controller(failures)
    check_swift_harness(failures)

    if failures:
        for failure in failures:
            print(f'FAIL: {failure}', file=sys.stderr)
        return 1

    print(
        f'PASS: lid_sleep_checks '
        f'(LidSleepSupport Swift harness, {len(REQUIRED_LOCALIZATION_KEYS)} Localizable.xcstrings entries, '
        f'ChatView/RootView LidSleepDisabledDot outside ChromeCapsule, SettingsView .conversation indicator)'
    )
    return 0


if __name__ == '__main__':
    sys.exit(main())
