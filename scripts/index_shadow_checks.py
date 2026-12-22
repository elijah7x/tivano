#!/usr/bin/env python3
"""Offline static check for positions shadowed by another index of the same name.

3.5.0 crashed while replies streamed: `ForEach(Array(segments.enumerated())) { index, segment in`
held `case .block(let index, let block)`, so `contexts[index]` used a block index to read an
array with one entry per segment. The compiler allows it, so this check does not: inside the
body of an `enumerated()`, `indices` or integer-range loop, nothing may bind the loop's
position name again. Rename one of the two (`position`, `blockIndex`).
"""
from __future__ import annotations

from pathlib import Path
import re
import sys

sys.dont_write_bytecode = True

ROOT = Path(__file__).resolve().parents[1]
SOURCE = ROOT / 'Tivano'
MASK = re.compile(r'//[^\n]*|/\*[\s\S]*?\*/|"""[\s\S]*?"""|"(?:\\.|[^"\\\n])*"')
LOOP = re.compile(r'\bfor\s+(?:\(\s*(\w+)\s*,[^)]*\)|(\w+))\s+in\s+([^{\n]*)')
CLOSURE = re.compile(r'\{\s*(?:\[[^\]]*\]\s*)?\(?\s*(\w+)(?:\s*:\s*\w+)?\s*(?:,\s*\w+\s*)*\)?\s+in\b')
POSITIONS = re.compile(r'\.enumerated\(\)|\.indices\b|\.\.<|\.\.\.')


def mask(source: str) -> str:
    return MASK.sub(lambda match: re.sub(r'[^\n]', ' ', match[0]), source)


def body_end(text: str, opening: int) -> int:
    depth = 0
    for offset in range(opening, len(text)):
        depth += (text[offset] == '{') - (text[offset] == '}')
        if depth == 0:
            return offset
    raise ValueError('unbalanced braces')


def bodies(text: str):
    """Yield `(name, start, end)` for each loop body that names a position."""
    for match in LOOP.finditer(text):
        name = match[1] or match[2]
        opening = text.find('{', match.end())
        if opening >= 0 and name != '_' and POSITIONS.search(match[3]):
            if match[1] is None and '.enumerated()' in match[3]:
                continue
            yield name, opening + 1, body_end(text, opening)
    for match in CLOSURE.finditer(text):
        # The receiver sits on the same statement, in front of the closure.
        head = text[text.rfind('\n', 0, match.start()) + 1:match.start()]
        if match[1] != '_' and POSITIONS.search(head):
            yield match[1], match.end(), body_end(text, match.start())


def findings(source: str) -> list[tuple[int, str]]:
    text = mask(source)
    found = set()
    for name, start, end in bodies(text):
        again = re.compile(
            rf'\b(?:let|var)\s+{name}\b(?!\s*=\s*{name}\b)'
            rf'|\blet\s*\.?\w*\s*\([^)\n]*\b{name}\b[^)\n]*\)\s*(?::|=|where)'
            rf'|\bfor\s+(?:\(\s*)?{name}\b'
            rf'|\{{\s*\(?\s*{name}\s*(?:,\s*\w+\s*)*\)?\s+in\b')
        for match in again.finditer(text, start, end):
            found.add((text.count('\n', 0, match.start()) + 1, name))
    return sorted(found)


CONTROLS = (
    # The shipped 3.5.0 form.
    ('ForEach(Array(segments.enumerated()), id: \\.element.id) { index, segment in\n'
     '    switch segment {\n    case .block(let index, let block): Row(block, contexts[index])\n    }\n}\n', 1),
    ('for (index, item) in items.enumerated() {\n    if case let .block(index, _) = item { use(index) }\n}\n', 1),
    ('for index in items.indices {\n    for index in others.indices { use(index) }\n}\n', 1),
    # The fixed form, and a second loop that comes after the first.
    ('ForEach(Array(segments.enumerated()), id: \\.element.id) { position, segment in\n'
     '    switch segment {\n    case .block(let blockIndex, let block): Row(block, contexts[position])\n    }\n}\n', 0),
    ('for index in a.indices { use(index) }\nfor index in b.indices { use(index) }\n', 0),
)


def main() -> None:
    for number, (source, expected) in enumerate(CONTROLS, 1):
        if len(findings(source)) != expected:
            sys.exit(f'FAIL: control {number} expected {expected} finding(s), got {findings(source)}')
    files = sorted(SOURCE.rglob('*.swift'))
    if not files:
        sys.exit('FAIL: no Swift sources found')
    failures = []
    for path in files:
        try:
            failures += [f'{path.relative_to(ROOT)}:{line}: `{name}` rebinds the position of an enclosing loop'
                         for line, name in findings(path.read_text())]
        except ValueError as error:
            failures.append(f'{path.relative_to(ROOT)}: {error}')
    if failures:
        sys.exit('FAIL: shadowed positions\n' + '\n'.join(failures))
    print(f'PASS index shadow checks ({len(files)} files)')


if __name__ == '__main__':
    main()
