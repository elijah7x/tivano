#!/usr/bin/env python3
"""Offline static check for SwiftUI view @State object closure retain cycles.

Scans `Tivano/App` and `Tivano/UI` for closures or bound instance methods assigned
to a property of a reference-type object (`class`) held in the same view's `@State`
which strongly capture `self`.

Accepted forms:
1. Closures that do not capture `self` (e.g. capturing only `Binding`s via
   `let presented = $isPresented` or `[presented = $isPresented]`, or value snapshots).
2. Closures using a weak capture (`[weak self]` or weak captures of every referenced
   object without referencing `self` or view members).
3. Closures or bound methods whose `(stateObject, property)` has a matching reset
   in the view's `.onDisappear` (either direct `obj.prop = nil` / no-op closure `{}`,
   or calling a method on `obj` such as `unbind()` that resets `prop` to `nil` or a
   no-op closure).

Includes built-in negative controls for the historical leak forms
(`coordinator.onDismiss = { isPresented = false }` and `revealBox.action = revealEnd`
without an `.onDisappear` reset) and reports every flagged site without an allowlist.
"""
from __future__ import annotations

from dataclasses import dataclass
from pathlib import Path
import re
import sys

sys.dont_write_bytecode = True

ROOT = Path(__file__).resolve().parents[1]
SCAN_DIRS = (ROOT / 'Tivano/App', ROOT / 'Tivano/UI')
CLASS_DIRS = (
    ROOT / 'Tivano/Core',
    ROOT / 'Tivano/Services',
    ROOT / 'Tivano/UI',
    ROOT / 'Tivano/App',
)

SWIFT_KEYWORDS = frozenset({
    'as', 'associatedtype', 'async', 'await', 'break', 'case', 'catch', 'class',
    'continue', 'default', 'defer', 'deinit', 'do', 'else', 'enum', 'extension',
    'fallthrough', 'false', 'fileprivate', 'final', 'for', 'func', 'get', 'guard',
    'if', 'import', 'in', 'init', 'inout', 'internal', 'is', 'lazy', 'let',
    'mutating', 'nil', 'nonisolated', 'nonmutating', 'open', 'operator', 'override',
    'private', 'protocol', 'public', 'repeat', 'required', 'rethrows', 'return',
    'Self', 'set', 'some', 'static', 'struct', 'subscript', 'super', 'switch',
    'throw', 'throws', 'true', 'try', 'typealias', 'unowned', 'var', 'weak',
    'where', 'while', 'any', 'sending', 'consuming', 'borrowing', 'isolated',
})

CLASS_DECL_RE = re.compile(
    r'(?:^|[^\w.])(?:(?:final|open|public|private|fileprivate|internal|@MainActor|@Observable)\s+)*'
    r'\bclass\s+(?!(?:func|var|let|override)\b)([A-Z]\w*)\b'
)
EXTENSION_DECL_RE = re.compile(
    r'(?:^|[^\w.])(?:(?:public|private|fileprivate|internal)\s+)*\bextension\s+([A-Z]\w*)\b'
)
STRUCT_DECL_RE = re.compile(
    r'(?:^|[^\w.])(?:(?:public|private|fileprivate|internal|@MainActor)\s+)*\bstruct\s+([A-Z]\w*)\b'
)
NESTED_TYPE_RE = re.compile(
    r'\b(?:struct|class|enum|actor)\s+(?!(?:func|var|let|override|case)\b)[A-Z]\w*\b'
)
FUNC_DECL_RE = re.compile(r'\bfunc\s+(\w+)\s*(?:<[^>]*>)?\s*\(')
STATE_VAR_RE = re.compile(
    r'@State\s+(?:(?:private|fileprivate|internal|public)\s+)*var\s+(\w+)\s*'
    r'(?::\s*([A-Z]\w*)(?:<[^>]*>)?\??\s*)?'
    r'(?:=\s*([A-Z]\w*)(?:<[^>]*>)?\s*\()?'
)
PROP_DECL_RE = re.compile(r'\b(?:var|let)\s+(\w+)\b')
IDENT_RE = re.compile(r'\b([A-Za-z_]\w*)\b')
LOCAL_BINDING_RE = re.compile(
    r'\b(?:let|var)\s+(\w+)\s*(?::\s*[^=\n]+)?=\s*(?:self\.)?\$(\w+)'
)
LOCAL_DECL_RE = re.compile(r'\b(?:let|var)\s+(\w+)\s*(?::\s*[^=\n]+)?=\s*([^\n;]+)')
CLOSURE_LOCAL_RE = re.compile(
    r'\b(?:(?:let|var)\s+(\w+)|for\s+(\w+)\s+in\b)'
)


@dataclass
class Finding:
    path: str
    line: int
    view_name: str
    state_var: str
    prop_name: str
    reason: str


def strip_comments_and_mask_strings(source: str) -> str:
    """Mask Swift comments, string interiors, and regex literals with spaces, preserving newlines."""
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
                    mask_chars.append(' ')
                    i += 1
                continue
            if two == '/*':
                depth = 1
                mask_chars.extend((' ', ' '))
                i += 2
                while i < n and depth > 0:
                    pair = source[i:i + 2]
                    if pair == '/*':
                        depth += 1
                        mask_chars.extend((' ', ' '))
                        i += 2
                    elif pair == '*/':
                        depth -= 1
                        mask_chars.extend((' ', ' '))
                        i += 2
                    else:
                        mask_chars.append('\n' if source[i] == '\n' else ' ')
                        i += 1
                continue
            if two == '#/':
                mask_chars.extend((' ', ' '))
                i += 2
                while i < n:
                    if source[i:i + 2] == '/#':
                        mask_chars.extend((' ', ' '))
                        i += 2
                        break
                    mask_chars.append('\n' if source[i] == '\n' else ' ')
                    i += 1
                continue
            if source[i:i + 4] == '#"""':
                mask_chars.extend((' ', ' ', ' ', ' '))
                i += 4
                while i < n:
                    if source[i:i + 4] == '"""#':
                        mask_chars.extend((' ', ' ', ' ', ' '))
                        i += 4
                        break
                    mask_chars.append('\n' if source[i] == '\n' else ' ')
                    i += 1
                continue
            if two == '#"':
                mask_chars.extend((' ', ' '))
                i += 2
                while i < n:
                    if source[i:i + 2] == '"#':
                        mask_chars.extend((' ', ' '))
                        i += 2
                        break
                    mask_chars.append('\n' if source[i] == '\n' else ' ')
                    i += 1
                continue
            if source[i:i + 3] == '"""':
                mask_chars.extend((' ', ' ', ' '))
                i += 3
                in_string = 'multi'
                continue
            if source[i] == '"':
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
                        mask_chars.append(' ')
                        i += 1
                        continue
            mask_chars.append(ch)
            i += 1
        else:
            if in_string == 'multi' and source[i:i + 3] == '"""':
                mask_chars.extend((' ', ' ', ' '))
                i += 3
                in_string = None
                continue
            if in_string == 'single' and source[i] == '"':
                mask_chars.append(' ')
                i += 1
                in_string = None
                continue
            if source[i] == '\\' and i + 1 < n:
                nxt = source[i + 1]
                if nxt == '(':
                    mask_chars.extend((' ', ' '))
                    i += 2
                    interp_stack.append([in_string, 1])
                    in_string = None
                    continue
                mask_chars.extend((' ', '\n' if nxt == '\n' else ' '))
                i += 2
                continue
            ch = source[i]
            if in_string == 'single' and ch == '\n':
                in_string = None
                mask_chars.append(ch)
            else:
                mask_chars.append('\n' if ch == '\n' else ' ')
            i += 1

    return ''.join(mask_chars)


def find_matching(text: str, open_idx: int, open_ch: str, close_ch: str) -> int | None:
    if open_idx < 0 or open_idx >= len(text) or text[open_idx] != open_ch:
        return None
    depth = 0
    for pos in range(open_idx, len(text)):
        ch = text[pos]
        if ch == open_ch:
            depth += 1
        elif ch == close_ch:
            depth -= 1
            if depth == 0:
                return pos
    return None


def skip_generic_clause(text: str, pos: int) -> int:
    n = len(text)
    while pos < n and text[pos].isspace():
        pos += 1
    if pos >= n or text[pos] != '<':
        return pos
    depth = 0
    while pos < n:
        ch = text[pos]
        if ch == '<':
            depth += 1
        elif ch == '>':
            depth -= 1
            if depth == 0:
                return pos + 1
        pos += 1
    return pos


def find_decl_open_brace(text: str, start: int) -> int | None:
    pos = skip_generic_clause(text, start)
    n = len(text)
    paren = 0
    while pos < n:
        ch = text[pos]
        if ch == '(':
            paren += 1
        elif ch == ')':
            paren = max(0, paren - 1)
        elif ch == '{' and paren == 0:
            return pos
        elif ch == ';' and paren == 0:
            return None
        pos += 1
    return None


def is_noop_closure(closure_masked: str) -> bool:
    """Return True for empty closures like `{}` or `{ _ in }` / `{ _, _ in }`."""
    if not (closure_masked.startswith('{') and closure_masked.endswith('}')):
        return False
    inner = closure_masked[1:-1].strip()
    if not inner:
        return True
    if re.fullmatch(r'(?:\([^)]*\)|[A-Za-z0-9_,\s]+)\s+in', inner):
        return True
    return False


def blank_nested_types(body_masked: str) -> str:
    """Replace nested struct/class/enum/actor bodies with spaces (preserving newlines)."""
    chars = list(body_masked)
    i = 0
    n = len(body_masked)
    while i < n:
        match = NESTED_TYPE_RE.search(body_masked, i)
        if not match:
            break
        open_idx = find_decl_open_brace(body_masked, match.end())
        if open_idx is None:
            i = match.end()
            continue
        close_idx = find_matching(body_masked, open_idx, '{', '}')
        if close_idx is None:
            i = open_idx + 1
            continue
        for k in range(match.start(), close_idx + 1):
            if chars[k] != '\n':
                chars[k] = ' '
        i = close_idx + 1
    return ''.join(chars)


def collect_class_info(
    masked_by_path: dict[str, str],
) -> tuple[set[str], dict[str, dict[str, set[str]]]]:
    """Collect all class names and the properties each method resets to nil/no-op."""
    class_names: set[str] = set()
    method_bodies: dict[str, dict[str, str]] = {}

    for masked in masked_by_path.values():
        for match in CLASS_DECL_RE.finditer(masked):
            name = match.group(1)
            open_idx = find_decl_open_brace(masked, match.end())
            if open_idx is None:
                continue
            close_idx = find_matching(masked, open_idx, '{', '}')
            if close_idx is None:
                continue
            class_names.add(name)
            body = blank_nested_types(masked[open_idx + 1:close_idx])
            _extract_class_methods(name, body, method_bodies)

    for masked in masked_by_path.values():
        for match in EXTENSION_DECL_RE.finditer(masked):
            name = match.group(1)
            if name not in class_names:
                continue
            open_idx = find_decl_open_brace(masked, match.end())
            if open_idx is None:
                continue
            close_idx = find_matching(masked, open_idx, '{', '}')
            if close_idx is None:
                continue
            body = blank_nested_types(masked[open_idx + 1:close_idx])
            _extract_class_methods(name, body, method_bodies)

    class_resets: dict[str, dict[str, set[str]]] = {}
    for cls_name, methods in method_bodies.items():
        resets_for_cls: dict[str, set[str]] = {}
        for m_name, m_body in methods.items():
            resets_for_cls[m_name] = _find_self_property_resets(m_body)
        # Propagate one level of helper calls within the same class (e.g. close() -> clear()).
        for _ in range(2):
            for m_name, m_body in methods.items():
                for other_name, other_resets in resets_for_cls.items():
                    if other_name != m_name and other_resets:
                        if re.search(rf'\b{re.escape(other_name)}\s*\(', m_body):
                            resets_for_cls[m_name].update(other_resets)
        class_resets[cls_name] = resets_for_cls

    return class_names, class_resets


def _extract_class_methods(
    cls_name: str,
    shallow_body: str,
    method_bodies: dict[str, dict[str, str]],
) -> None:
    depth = 0
    i = 0
    n = len(shallow_body)
    while i < n:
        ch = shallow_body[i]
        if ch == '{':
            depth += 1
            i += 1
            continue
        if ch == '}':
            depth = max(0, depth - 1)
            i += 1
            continue
        if depth == 0 and shallow_body.startswith('func', i):
            prev = shallow_body[i - 1] if i > 0 else ' '
            if not (prev.isalnum() or prev == '_'):
                m = FUNC_DECL_RE.match(shallow_body, i)
                if m:
                    m_name = m.group(1)
                    paren_open = m.end() - 1
                    paren_close = find_matching(shallow_body, paren_open, '(', ')')
                    if paren_close is not None:
                        brace_open = find_decl_open_brace(shallow_body, paren_close + 1)
                        if brace_open is not None:
                            brace_close = find_matching(shallow_body, brace_open, '{', '}')
                            if brace_close is not None:
                                method_bodies.setdefault(cls_name, {})[m_name] = shallow_body[brace_open + 1:brace_close]
                                i = brace_close + 1
                                continue
        i += 1


def _find_self_property_resets(body: str) -> set[str]:
    resets: set[str] = set()
    for m in re.finditer(r'(?<![.\w])(?:self\.)?([a-z_]\w*)\s*=(?!=)', body):
        prop = m.group(1)
        if prop in SWIFT_KEYWORDS:
            continue
        pos = m.end()
        while pos < len(body) and body[pos].isspace():
            pos += 1
        if pos >= len(body):
            continue
        if body[pos:pos + 3] == 'nil' and (pos + 3 >= len(body) or not (body[pos + 3].isalnum() or body[pos + 3] == '_')):
            resets.add(prop)
        elif body[pos] == '{':
            end = find_matching(body, pos, '{', '}')
            if end is not None and is_noop_closure(body[pos:end + 1]):
                resets.add(prop)
    return resets


def _line_of(text: str, offset: int) -> int:
    return text.count('\n', 0, offset) + 1


def _extract_top_level_view_members(
    shallow_body: str,
    class_names: set[str],
) -> tuple[dict[str, str], set[str], set[str], dict[str, str]]:
    """Return `(state_objects, view_props, view_methods, method_bodies)` at depth 0."""
    state_objects: dict[str, str] = {}
    view_props: set[str] = set()
    view_methods: set[str] = set()
    method_bodies: dict[str, str] = {}

    # Build a top-level slice where all `{ ... }` blocks inside members are blanked out
    # so member declarations are parsed cleanly without diving into bodies.
    depth = 0
    top_chars = list(shallow_body)
    i = 0
    n = len(shallow_body)
    while i < n:
        ch = shallow_body[i]
        if ch == '{':
            close_idx = find_matching(shallow_body, i, '{', '}')
            if close_idx is None:
                break
            for k in range(i, close_idx + 1):
                if top_chars[k] != '\n':
                    top_chars[k] = ' '
            i = close_idx + 1
            continue
        i += 1
    top_text = ''.join(top_chars)

    for m in STATE_VAR_RE.finditer(top_text):
        var_name = m.group(1)
        ty = m.group(2) or m.group(3)
        if ty and ty in class_names:
            state_objects[var_name] = ty

    for m in PROP_DECL_RE.finditer(top_text):
        prop_name = m.group(1)
        line_start = top_text.rfind('\n', 0, m.start()) + 1
        prefix = top_text[line_start:m.start()]
        if re.search(r'\bstatic\b', prefix):
            continue
        # Ignore `let` inside `func` parameter lists (not valid Swift anyway) or `case`
        if re.search(r'\bfunc\b', prefix):
            continue
        view_props.add(prop_name)

    # Extract top-level methods and their bodies.
    i = 0
    depth = 0
    while i < n:
        ch = shallow_body[i]
        if ch == '{':
            depth += 1
            i += 1
            continue
        if ch == '}':
            depth = max(0, depth - 1)
            i += 1
            continue
        if depth == 0 and shallow_body.startswith('func', i):
            prev = shallow_body[i - 1] if i > 0 else ' '
            if not (prev.isalnum() or prev == '_'):
                m = FUNC_DECL_RE.match(shallow_body, i)
                if m:
                    line_start = shallow_body.rfind('\n', 0, i) + 1
                    prefix = shallow_body[line_start:i]
                    is_static = bool(re.search(r'\bstatic\b', prefix))
                    m_name = m.group(1)
                    paren_open = m.end() - 1
                    paren_close = find_matching(shallow_body, paren_open, '(', ')')
                    if paren_close is not None:
                        brace_open = find_decl_open_brace(shallow_body, paren_close + 1)
                        if brace_open is not None:
                            brace_close = find_matching(shallow_body, brace_open, '{', '}')
                            if brace_close is not None:
                                if not is_static:
                                    view_methods.add(m_name)
                                    method_bodies[m_name] = shallow_body[brace_open + 1:brace_close]
                                i = brace_close + 1
                                continue
        i += 1

    return state_objects, view_props, view_methods, method_bodies


def _collect_on_disappear_resets(
    shallow_body: str,
    state_objects: dict[str, str],
    method_bodies: dict[str, str],
    class_resets: dict[str, dict[str, set[str]]],
) -> set[tuple[str, str]]:
    """Find `(state_var, prop)` pairs reset directly or via a class reset method in `.onDisappear`."""
    blocks: list[str] = []
    for m in re.finditer(r'\.onDisappear\s*(?:\(\s*perform\s*:\s*)?(\{|\w+\s*\))', shallow_body):
        token = m.group(1)
        if token == '{':
            open_idx = m.end() - 1
            close_idx = find_matching(shallow_body, open_idx, '{', '}')
            if close_idx is not None:
                blocks.append(shallow_body[open_idx + 1:close_idx])
        else:
            fn_name = token.rstrip(')').strip()
            if fn_name in method_bodies:
                blocks.append(method_bodies[fn_name])

    # Expand calls to same-view helper methods from `.onDisappear` up to 2 hops.
    seen_helpers: set[str] = set()
    frontier = list(blocks)
    for _ in range(2):
        next_frontier: list[str] = []
        for code in frontier:
            for m_name, m_body in method_bodies.items():
                if m_name in seen_helpers:
                    continue
                if re.search(rf'(?<![.\w])(?:self\.)?\b{re.escape(m_name)}\s*\(', code):
                    seen_helpers.add(m_name)
                    blocks.append(m_body)
                    next_frontier.append(m_body)
        frontier = next_frontier

    resets: set[tuple[str, str]] = set()
    for code in blocks:
        for state_var, cls_name in state_objects.items():
            # Direct resets: stateVar.prop = nil / {} / { _ in }
            for m in re.finditer(
                rf'(?<![.\w])(?:self\.)?\b{re.escape(state_var)}\.(\w+)\s*=(?!=)',
                code,
            ):
                prop = m.group(1)
                pos = m.end()
                while pos < len(code) and code[pos].isspace():
                    pos += 1
                if pos >= len(code):
                    continue
                if code[pos:pos + 3] == 'nil' and (
                    pos + 3 >= len(code) or not (code[pos + 3].isalnum() or code[pos + 3] == '_')
                ):
                    resets.add((state_var, prop))
                elif code[pos] == '{':
                    end = find_matching(code, pos, '{', '}')
                    if end is not None and is_noop_closure(code[pos:end + 1]):
                        resets.add((state_var, prop))

            # Reset method calls: stateVar.unbind(), stateVar.clear(), etc.
            cls_methods = class_resets.get(cls_name, {})
            if cls_methods:
                for m in re.finditer(
                    rf'(?<![.\w])(?:self\.)?\b{re.escape(state_var)}\.(\w+)\s*\(',
                    code,
                ):
                    method_name = m.group(1)
                    for prop in cls_methods.get(method_name, ()):
                        resets.add((state_var, prop))

    return resets


def _enclosing_locals(shallow_body: str, assign_pos: int) -> tuple[set[str], set[str]]:
    """Collect local binding variables (`let x = $prop`) and non-self locals in enclosing blocks."""
    binding_locals: set[str] = set()
    non_self_locals: set[str] = set()

    # Walk backward from assign_pos to find enclosing `{` positions.
    depth = 0
    enclosing_starts: list[int] = []
    pos = assign_pos - 1
    while pos >= 0:
        ch = shallow_body[pos]
        if ch == '}':
            depth += 1
        elif ch == '{':
            if depth == 0:
                enclosing_starts.append(pos)
            else:
                depth -= 1
        pos -= 1

    # Inspect declarations inside each enclosing block up to the next inner boundary.
    prev_end = assign_pos
    for open_pos in enclosing_starts:
        segment = shallow_body[open_pos + 1:prev_end]
        for m in LOCAL_BINDING_RE.finditer(segment):
            binding_locals.add(m.group(1))
            non_self_locals.add(m.group(1))
        for m in LOCAL_DECL_RE.finditer(segment):
            name = m.group(1)
            rhs = m.group(2).strip()
            if rhs != 'self' and not re.match(r'^self\b', rhs):
                non_self_locals.add(name)
        prev_end = open_pos

    return binding_locals, non_self_locals


def _split_top_level(text: str, sep: str = ',') -> list[str]:
    parts: list[str] = []
    start = 0
    paren = bracket = brace = angle = 0
    for idx, ch in enumerate(text):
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
        elif ch == sep and paren == 0 and bracket == 0 and brace == 0 and angle == 0:
            parts.append(text[start:idx])
            start = idx + 1
    parts.append(text[start:])
    return parts


def _find_closure_header_in(inner: str) -> int | None:
    """Return the index of the closure header's `in` keyword at depth 0, if present."""
    paren = bracket = brace = 0
    i = 0
    n = len(inner)
    while i < n:
        ch = inner[i]
        if ch == '{':
            # A nested `{` before `in` means there is no closure header `in`.
            return None
        if ch == '(':
            paren += 1
        elif ch == ')':
            paren = max(0, paren - 1)
        elif ch == '[':
            bracket += 1
        elif ch == ']':
            bracket = max(0, bracket - 1)
        elif ch == '\n' and paren == 0 and bracket == 0:
            # Header lines can wrap only if inside parens/brackets; if we already saw
            # statement tokens like `=`, stop looking for `in`.
            prefix = inner[:i].strip()
            if prefix and not prefix.startswith('[') and '=' in prefix:
                return None
        elif paren == 0 and bracket == 0 and inner.startswith('in', i):
            before = inner[i - 1] if i > 0 else ' '
            after = inner[i + 2] if i + 2 < n else ' '
            if not (before.isalnum() or before == '_') and not (after.isalnum() or after == '_'):
                candidate = inner[:i].strip()
                if candidate.startswith('['):
                    end_b = find_matching(candidate, 0, '[', ']')
                    if end_b is None:
                        return None
                    candidate = candidate[end_b + 1:].strip()
                if re.search(r'\b(?:for|if|guard|while|switch|return|let|var|do|try|await|case|break|continue)\b', candidate):
                    return None
                if ';' in candidate or '=' in candidate:
                    return None
                return i
        i += 1
    return None


def _closure_captures_self(
    closure_masked: str,
    view_props: set[str],
    view_methods: set[str],
    enclosing_binding_locals: set[str],
    enclosing_non_self_locals: set[str],
) -> tuple[bool, str]:
    """Return `(captures_self, detail)` for a closure literal."""
    inner = closure_masked[1:-1]
    in_pos = _find_closure_header_in(inner)

    safe_captures: set[str] = set()
    closure_params: set[str] = set()
    body = inner

    if in_pos is not None:
        header = inner[:in_pos].strip()
        body = inner[in_pos + 2:]

        # Parse capture list `[...]` if present at start of header.
        if header.startswith('['):
            end_bracket = find_matching(header, 0, '[', ']')
            if end_bracket is not None:
                capture_text = header[1:end_bracket]
                header = header[end_bracket + 1:].strip()
                for raw_item in _split_top_level(capture_text, ','):
                    item = raw_item.strip()
                    if not item:
                        continue
                    weak_m = re.match(r'^weak\s+(?:(?:let|var)\s+)?(\w+)(?:\s*=\s*(.+))?$', item)
                    if weak_m:
                        cap_name = weak_m.group(1)
                        if cap_name == 'self':
                            return False, 'weak self'
                        safe_captures.add(cap_name)
                        continue
                    bind_m = re.match(r'^(?:(?:let|var)\s+)?(\w+)\s*=\s*(?:self\.)?\$\w+', item)
                    if bind_m:
                        safe_captures.add(bind_m.group(1))
                        continue
                    if item == 'self':
                        return True, 'strong [self] capture'
                    alias_m = re.match(r'^(?:(?:let|var)\s+)?(\w+)\s*=\s*(.+)$', item)
                    if alias_m:
                        alias_name = alias_m.group(1)
                        alias_rhs = alias_m.group(2).strip()
                        if alias_rhs == 'self':
                            return True, f'strong capture [{alias_name} = self]'
                        safe_captures.add(alias_name)
                        continue
                    bare_m = re.match(r'^(\w+)$', item)
                    if bare_m:
                        # Capturing a view property/value by name (`[text]`) snapshots that
                        # property rather than retaining `self`.
                        safe_captures.add(bare_m.group(1))

        # Parse closure parameters before `in` (strip return type `-> ...`).
        header = re.split(r'->', header, maxsplit=1)[0].strip()
        if header.startswith('(') and header.endswith(')'):
            header = header[1:-1]
        for raw_param in _split_top_level(header, ','):
            param = raw_param.strip()
            if not param or param == '_':
                continue
            param_name = param.split(':', 1)[0].strip().split()[-1]
            if re.fullmatch(r'[A-Za-z_]\w*', param_name) and param_name != '_':
                closure_params.add(param_name)

    closure_locals = set(closure_params) | safe_captures
    for m in CLOSURE_LOCAL_RE.finditer(body):
        name = m.group(1) or m.group(2)
        if name:
            closure_locals.add(name)

    for m in IDENT_RE.finditer(body):
        ident = m.group(1)
        if ident in SWIFT_KEYWORDS or ident[0].isupper():
            continue
        start, end = m.start(), m.end()

        # Skip member names after `.` (e.g. `.wrappedValue`, `.selected`).
        prev_idx = start - 1
        while prev_idx >= 0 and body[prev_idx] in ' \t':
            prev_idx -= 1
        if prev_idx >= 0 and body[prev_idx] == '.':
            continue

        # Skip call argument labels (`label: value`).
        next_idx = end
        while next_idx < len(body) and body[next_idx] in ' \t':
            next_idx += 1
        if next_idx < len(body) and body[next_idx] == ':' and body[next_idx:next_idx + 2] != '::':
            if prev_idx >= 0 and body[prev_idx] in '(,':
                continue

        if ident in closure_locals or ident in enclosing_binding_locals:
            continue
        if ident == 'self':
            return True, 'references self'
        if ident in view_props or ident in view_methods:
            if ident in enclosing_non_self_locals:
                continue
            kind = 'method' if ident in view_methods else 'property'
            return True, f'captures self via {kind} `{ident}`'

    return False, ''


def scan_source(
    rel_path: str,
    source: str,
    class_names: set[str],
    class_resets: dict[str, dict[str, set[str]]],
) -> list[Finding]:
    masked = strip_comments_and_mask_strings(source)
    findings: list[Finding] = []

    # Collect same-file extensions by type name so extension methods/onDisappear are included.
    extensions_by_name: dict[str, list[tuple[int, str]]] = {}
    for ext_m in EXTENSION_DECL_RE.finditer(masked):
        ext_name = ext_m.group(1)
        open_idx = find_decl_open_brace(masked, ext_m.end())
        if open_idx is None:
            continue
        close_idx = find_matching(masked, open_idx, '{', '}')
        if close_idx is None:
            continue
        extensions_by_name.setdefault(ext_name, []).append(
            (open_idx + 1, blank_nested_types(masked[open_idx + 1:close_idx]))
        )

    for m in STRUCT_DECL_RE.finditer(masked):
        view_name = m.group(1)
        after_generics = skip_generic_clause(masked, m.end())
        open_idx = find_decl_open_brace(masked, after_generics)
        if open_idx is None:
            continue
        conformance = masked[after_generics:open_idx]
        if ':' not in conformance:
            continue
        protocols = conformance.split(':', 1)[1]
        if not re.search(r'\b(?:View|ViewModifier)\b', protocols):
            continue
        close_idx = find_matching(masked, open_idx, '{', '}')
        if close_idx is None:
            continue

        raw_body = masked[open_idx + 1:close_idx]
        shallow_body = blank_nested_types(raw_body)
        base_offset = open_idx + 1

        # Include any local classes defined inside this view.
        local_classes = set(class_names)
        for cls_m in CLASS_DECL_RE.finditer(raw_body):
            local_classes.add(cls_m.group(1))

        state_objects, view_props, view_methods, method_bodies = _extract_top_level_view_members(
            shallow_body, local_classes
        )

        # Merge same-file extensions for this view.
        ext_chunks = extensions_by_name.get(view_name, [])
        combined_for_resets = shallow_body
        for _, ext_shallow in ext_chunks:
            ext_states, ext_props, ext_methods, ext_method_bodies = _extract_top_level_view_members(
                ext_shallow, local_classes
            )
            state_objects.update(ext_states)
            view_props.update(ext_props)
            view_methods.update(ext_methods)
            method_bodies.update(ext_method_bodies)
            combined_for_resets += '\n' + ext_shallow

        if not state_objects:
            continue

        resets = _collect_on_disappear_resets(
            combined_for_resets, state_objects, method_bodies, class_resets
        )

        chunks_to_scan = [(base_offset, shallow_body)] + ext_chunks
        for chunk_offset, chunk_body in chunks_to_scan:
            for state_var in state_objects:
                assign_re = re.compile(
                    rf'(?<![.\w])(?:self\.)?\b{re.escape(state_var)}\.(\w+)\s*=(?!=)'
                )
                for am in assign_re.finditer(chunk_body):
                    prop = am.group(1)
                    pos = am.end()
                    while pos < len(chunk_body) and chunk_body[pos].isspace():
                        pos += 1
                    if pos >= len(chunk_body):
                        continue

                    if chunk_body[pos] == '{':
                        end_idx = find_matching(chunk_body, pos, '{', '}')
                        if end_idx is None:
                            continue
                        closure_text = chunk_body[pos:end_idx + 1]
                        if is_noop_closure(closure_text):
                            continue
                        binding_locals, non_self_locals = _enclosing_locals(chunk_body, am.start())
                        captures_self, detail = _closure_captures_self(
                            closure_text,
                            view_props,
                            view_methods,
                            binding_locals,
                            non_self_locals,
                        )
                        if captures_self and (state_var, prop) not in resets:
                            findings.append(
                                Finding(
                                    path=rel_path,
                                    line=_line_of(masked, chunk_offset + am.start()),
                                    view_name=view_name,
                                    state_var=state_var,
                                    prop_name=prop,
                                    reason=f'{detail} without matching onDisappear reset',
                                )
                            )
                    else:
                        bound_m = re.match(r'(?:self\.)?([a-z_]\w*)\b', chunk_body[pos:])
                        if not bound_m:
                            continue
                        target_name = bound_m.group(1)
                        if target_name in SWIFT_KEYWORDS or target_name not in view_methods:
                            continue
                        after_pos = pos + bound_m.end()
                        while after_pos < len(chunk_body) and chunk_body[after_pos] in ' \t':
                            after_pos += 1
                        # Calling `method(...)` or accessing `prop.foo` is not a bound method.
                        if after_pos < len(chunk_body) and chunk_body[after_pos] in '(.':
                            continue
                        _, non_self_locals = _enclosing_locals(chunk_body, am.start())
                        if target_name in non_self_locals and not chunk_body[pos:].startswith('self.'):
                            continue
                        if (state_var, prop) not in resets:
                            findings.append(
                                Finding(
                                    path=rel_path,
                                    line=_line_of(masked, chunk_offset + am.start()),
                                    view_name=view_name,
                                    state_var=state_var,
                                    prop_name=prop,
                                    reason=f'binds instance method `{target_name}` capturing self without matching onDisappear reset',
                                )
                            )

    return findings


def run_negative_controls() -> list[str]:
    failures: list[str] = []

    cases = [
        (
            'negative: old coordinator.onDismiss = { isPresented = false }',
            """
            final class FakeCoordinator {
                var onDismiss: (() -> Void)?
                func close() {}
            }
            struct OldPopoverModifier: ViewModifier {
                @Binding var isPresented: Bool
                @State private var coordinator = FakeCoordinator()
                func body(content: Content) -> some View {
                    content
                        .onAppear { coordinator.onDismiss = { isPresented = false } }
                        .onDisappear { coordinator.close() }
                }
            }
            """,
            True,
        ),
        (
            'negative: old revealBox.action = revealEnd without reset',
            """
            final class FakeRevealBox {
                var action: () -> Void = {}
            }
            struct OldTimeline: View {
                @State private var revealBox = FakeRevealBox()
                func revealEnd() {}
                var body: some View {
                    let _ = { revealBox.action = revealEnd }()
                    EmptyView()
                }
            }
            """,
            True,
        ),
        (
            'negative: suggestionMenuBox.onPick without unbind in onDisappear',
            """
            final class FakeMenuBox {
                var onPick: (String) -> Void = { _ in }
                func unbind() { onPick = { _ in } }
            }
            struct OldComposer: View {
                @State private var suggestionMenuBox = FakeMenuBox()
                func pick(_ item: String) {}
                var body: some View {
                    EmptyView().onAppear {
                        suggestionMenuBox.onPick = { item in pick(item) }
                    }
                }
            }
            """,
            True,
        ),
        (
            'positive: binding-only capture passes',
            """
            final class FakeCoordinator {
                var onDismiss: (() -> Void)?
            }
            struct FixedPopoverModifier: ViewModifier {
                @Binding var isPresented: Bool
                @State private var coordinator = FakeCoordinator()
                func body(content: Content) -> some View {
                    content.onAppear {
                        let presented = $isPresented
                        coordinator.onDismiss = { presented.wrappedValue = false }
                    }
                }
            }
            """,
            False,
        ),
        (
            'positive: weak capture passes',
            """
            final class FakeCoordinator {
                var onEvent: (() -> Void)?
                func ping() {}
            }
            struct WeakCaptureView: View {
                @State private var coordinator = FakeCoordinator()
                var body: some View {
                    EmptyView().onAppear {
                        let box = coordinator
                        coordinator.onEvent = { [weak box] in box?.ping() }
                    }
                }
            }
            """,
            False,
        ),
        (
            'positive: matching unbind reset in onDisappear passes',
            """
            final class FakeRevealBox {
                var action: () -> Void = {}
                func unbind() { action = {} }
            }
            struct FixedTimeline: View {
                @State private var revealBox = FakeRevealBox()
                func revealEnd() {}
                var body: some View {
                    EmptyView()
                        .onAppear { revealBox.action = revealEnd }
                        .onDisappear { revealBox.unbind() }
                }
            }
            """,
            False,
        ),
    ]

    for label, snippet, expect_flagged in cases:
        masked = strip_comments_and_mask_strings(snippet)
        cls_names, cls_resets = collect_class_info({'<control>': masked})
        findings = scan_source('<control>', snippet, cls_names, cls_resets)
        flagged = len(findings) > 0
        if expect_flagged and not flagged:
            failures.append(f'control failed ({label}): expected violation, got none')
        elif not expect_flagged and flagged:
            details = '; '.join(f'{f.state_var}.{f.prop_name}: {f.reason}' for f in findings)
            failures.append(f'control failed ({label}): expected pass, got {details}')

    return failures


def main() -> int:
    control_failures = run_negative_controls()
    if control_failures:
        for failure in control_failures:
            print('FAIL: ' + failure, file=sys.stderr)
        return 1

    all_swift: dict[str, str] = {}
    masked_by_path: dict[str, str] = {}
    for directory in CLASS_DIRS:
        if not directory.is_dir():
            continue
        for path in sorted(directory.rglob('*.swift')):
            rel = path.relative_to(ROOT).as_posix()
            raw = path.read_text(encoding='utf-8')
            all_swift[rel] = raw
            masked_by_path[rel] = strip_comments_and_mask_strings(raw)

    class_names, class_resets = collect_class_info(masked_by_path)

    findings: list[Finding] = []
    scanned_count = 0
    for directory in SCAN_DIRS:
        if not directory.is_dir():
            print(f'FAIL: missing scan directory {directory}', file=sys.stderr)
            return 1
        for path in sorted(directory.rglob('*.swift')):
            rel = path.relative_to(ROOT).as_posix()
            scanned_count += 1
            findings.extend(scan_source(rel, all_swift[rel], class_names, class_resets))

    if findings:
        for finding in findings:
            print(
                f'FAIL: {finding.path}:{finding.line}: {finding.view_name}: '
                f'{finding.state_var}.{finding.prop_name} {finding.reason}',
                file=sys.stderr,
            )
        print(f'{len(findings)} view @State closure leak(s) found across {scanned_count} files.', file=sys.stderr)
        return 1

    print(
        f'PASS: view_closure_leak_checks '
        f'(scanned {scanned_count} Swift files under Tivano/App and Tivano/UI; '
        f'6 built-in negative/positive controls passed)'
    )
    return 0


if __name__ == '__main__':
    raise SystemExit(main())
