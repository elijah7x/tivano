#!/usr/bin/env python3
"""Run the MCP bridge's tool-result mapping under JavaScriptCore (osascript -l JavaScript).

Extracts contentText, the caller lines that turn a validated tools/call result into text,
and the helpers they use from the bridge source in MCPBridgeSource.swift, then maps every
MCP content type and results whose items render to nothing but carry structuredContent.
JavaScriptCore ships with macOS, so there is no Node prerequisite; nothing here touches the
network, Keychain or user data.
"""
import json
from pathlib import Path
import subprocess
import sys
import tempfile

sys.dont_write_bytecode = True
ROOT = Path(__file__).resolve().parents[1]
BRIDGE = ROOT / 'Tivano/Services/MCP/MCPBridgeSource.swift'
OSASCRIPT = '/usr/bin/osascript'
SOURCE_OPEN = 'static let mcpBridgeSource: String = #"""\n'
SOURCE_CLOSE = '\n    """#'
CALLER_START = 'const isError = !!result.isError;'
CALLER_END = 'return { text: '
RESULT_PREFIX = 'RESULT '

IMAGE = {'type': 'image', 'data': 'aGk=', 'mimeType': 'image/png'}
AUDIO = {'type': 'audio', 'data': 'aGk=', 'mimeType': 'audio/wav'}
EMPTY_TEXT = {'type': 'text', 'text': ''}

# (label, content items, expected text, whether the bridge's validContent must accept every item;
# None leaves an item the bridge rejects before mapping unchecked)
CONTENT_CASES = (
    ('text', [{'type': 'text', 'text': 'hello'}], 'hello', True),
    ('image', [IMAGE], '[image]', True),
    ('audio', [AUDIO], '[audio]', True),
    ('text resource',
     [{'type': 'resource', 'resource': {'uri': 'file:///notes.txt', 'mimeType': 'text/plain', 'text': 'note body'}}],
     'note body', True),
    ('blob resource',
     [{'type': 'resource', 'resource': {'uri': 'file:///photo.png', 'mimeType': 'image/png', 'blob': 'aGk='}}],
     '[resource: file:///photo.png]', True),
    ('resource_link with title and name uses the title',
     [{'type': 'resource_link', 'uri': 'file:///src/main.rs', 'name': 'main.rs', 'title': 'Main source'}],
     '[resource link: Main source file:///src/main.rs]', True),
    ('resource_link with a name only',
     [{'type': 'resource_link', 'uri': 'file:///src/lib.rs', 'name': 'lib.rs'}],
     '[resource link: lib.rs file:///src/lib.rs]', True),
    ('resource_link with an empty title and a name',
     [{'type': 'resource_link', 'uri': 'file:///README.md', 'name': 'README.md', 'title': ''}],
     '[resource link: README.md file:///README.md]', True),
    ('resource_link with an empty name only',
     [{'type': 'resource_link', 'uri': 'file:///notes', 'name': ''}],
     '[resource link: file:///notes]', True),
    ('unknown type', [{'type': 'widget', 'value': 1}], '[widget]', None),
    ('mixed items, one per line', [{'type': 'text', 'text': 'a'}, IMAGE, AUDIO], 'a\n[image]\n[audio]', True),
)

# (label, tools/call result, expected text, expected isError)
CALLER_CASES = (
    ('structuredContent-only result',
     {'content': [], 'structuredContent': {'temperature': 21.5, 'unit': 'C'}},
     '{"temperature":21.5,"unit":"C"}', False),
    ('structuredContent-only error result',
     {'content': [], 'structuredContent': {'error': 'quota'}, 'isError': True},
     '{"error":"quota"}', True),
    ('empty text item plus structuredContent',
     {'content': [EMPTY_TEXT], 'structuredContent': {'temperature': 21.5, 'unit': 'C'}},
     '{"temperature":21.5,"unit":"C"}', False),
    ('empty text item plus structuredContent, isError',
     {'content': [EMPTY_TEXT], 'structuredContent': {'error': 'quota'}, 'isError': True},
     '{"error":"quota"}', True),
    ('two empty text items plus structuredContent',
     {'content': [EMPTY_TEXT, EMPTY_TEXT], 'structuredContent': {'ok': True}},
     '{"ok":true}', False),
    ('content wins over structuredContent',
     {'content': [{'type': 'text', 'text': '21.5 C'}], 'structuredContent': {'temperature': 21.5}},
     '21.5 C', False),
    ('audio result through the caller', {'content': [AUDIO]}, '[audio]', False),
    ('empty error result keeps its fallback', {'content': [], 'isError': True}, 'tool failed', True),
    ('empty text error result keeps its fallback', {'content': [EMPTY_TEXT], 'isError': True}, 'tool failed', True),
    ('empty result stays empty', {'content': []}, '', False),
)


def fail(message):
    print(f'FAIL: {message}', file=sys.stderr)
    sys.exit(1)


def bridge_javascript(swift):
    start = swift.find(SOURCE_OPEN)
    if start < 0:
        fail(f'{BRIDGE}: missing bridge source marker {SOURCE_OPEN.strip()!r}')
    start += len(SOURCE_OPEN)
    end = swift.find(SOURCE_CLOSE, start)
    if end < 0:
        fail(f'{BRIDGE}: missing the end of the bridge source literal {SOURCE_CLOSE.strip()!r}')
    lines = []
    for line in swift[start:end].split('\n'):
        if line.strip() and not line.startswith('    '):
            fail(f'{BRIDGE}: bridge source line is not indented like its literal: {line!r}')
        lines.append(line[4:])
    return '\n'.join(lines)


def unique(js, marker):
    count = js.count(marker)
    if count != 1:
        fail(f'{BRIDGE}: expected exactly one {marker!r} in the bridge source, found {count}')
    return js.find(marker)


def line_of(js, marker):
    start = js.rfind('\n', 0, unique(js, marker)) + 1
    end = js.find('\n', start)
    if end < 0:
        fail(f'{BRIDGE}: unterminated line at {marker!r}')
    return js[start:end].strip()


def function(js, marker):
    start = unique(js, marker)
    depth = 0
    for index in range(start + len(marker) - 1, len(js)):
        if js[index] == '{':
            depth += 1
        elif js[index] == '}':
            depth -= 1
            if depth == 0:
                return js[start:index + 1]
    fail(f'{BRIDGE}: unterminated function at {marker!r}')


def caller(js):
    start = unique(js, CALLER_START)
    end = js.find(CALLER_END, start)
    if end < 0:
        fail(f'{BRIDGE}: no {CALLER_END!r} after {CALLER_START!r}')
    end = js.find('\n', end)
    if end < 0:
        fail(f'{BRIDGE}: unterminated return after {CALLER_START!r}')
    body = js[start:end]
    if 'contentText(result.content)' not in body:
        fail(f'{BRIDGE}: the tools/call caller no longer maps result.content through contentText')
    return body


def harness(js):
    pieces = {
        'own': line_of(js, 'const own = '),
        'object': line_of(js, 'const object = '),
        'contentText': function(js, 'function contentText(content) {'),
        'validContent': function(js, 'function validContent(item) {'),
        'caller': caller(js),
    }
    for name, piece in pieces.items():
        if '\\#(' in piece:
            fail(f'{BRIDGE}: extracted {name} interpolates Swift, which this check cannot evaluate')
    cases = [{'kind': 'content', 'input': items} for _, items, _, _ in CONTENT_CASES]
    cases += [{'kind': 'caller', 'input': result} for _, result, _, _ in CALLER_CASES]
    # One function scope keeps the extracted names clear of JXA's globals; its return value is
    # the script result osascript prints.
    return '\n'.join((
        '(() => {',
        pieces['own'],
        pieces['object'],
        pieces['contentText'],
        pieces['validContent'],
        'function callerText(result) {',
        pieces['caller'],
        '}',
        'const cases = ' + json.dumps(cases) + ';',
        'const outputs = cases.map((entry) => entry.kind === "content"',
        '  ? { text: contentText(entry.input), valid: entry.input.map((item) => validContent(item)) }',
        '  : callerText(entry.input));',
        'return ' + json.dumps(RESULT_PREFIX) + ' + JSON.stringify(outputs);',
        '})();',
        '',
    ))


def run(script):
    with tempfile.TemporaryDirectory(prefix='tivano-mcp-bridge-content-') as folder:
        path = Path(folder) / 'harness.js'
        path.write_text(script, encoding='utf-8')
        result = subprocess.run([OSASCRIPT, '-l', 'JavaScript', str(path)],
                                capture_output=True, text=True, timeout=60)
    if result.returncode != 0:
        fail(f'osascript exited with status {result.returncode}:\n{(result.stderr or result.stdout).strip()}')
    lines = [line for line in result.stdout.splitlines() if line.startswith(RESULT_PREFIX)]
    if len(lines) != 1:
        fail(f'osascript printed no single {RESULT_PREFIX.strip()} line:\n{result.stdout}{result.stderr}')
    outputs = json.loads(lines[0][len(RESULT_PREFIX):])
    if len(outputs) != len(CONTENT_CASES) + len(CALLER_CASES):
        fail(f'harness returned {len(outputs)} outputs for {len(CONTENT_CASES) + len(CALLER_CASES)} cases')
    return outputs


def main():
    if not BRIDGE.is_file():
        fail(f'missing required source file: {BRIDGE}')
    if not Path(OSASCRIPT).is_file():
        fail(f'missing {OSASCRIPT}; this check needs macOS JavaScriptCore')
    outputs = run(harness(bridge_javascript(BRIDGE.read_text(encoding='utf-8'))))
    failures = []
    for (label, _, expected, valid), output in zip(CONTENT_CASES, outputs):
        if output['text'] != expected:
            failures.append(f'contentText {label}: expected {expected!r}, got {output["text"]!r}')
        if valid is not None and all(output['valid']) != valid:
            failures.append(f'contentText {label}: validContent accepted {output["valid"]}, fixture must be valid MCP')
    for (label, _, expected, is_error), output in zip(CALLER_CASES, outputs[len(CONTENT_CASES):]):
        if output != {'text': expected, 'isError': is_error}:
            failures.append(f'caller {label}: expected {{text: {expected!r}, isError: {is_error}}}, got {output!r}')
    if failures:
        fail('\n'.join(failures))
    print(f'PASS: bridge maps {len(CONTENT_CASES)} content shapes by type and {len(CALLER_CASES)} '
          'tools/call results, including structuredContent-only, under JavaScriptCore')
    return 0


if __name__ == '__main__':
    sys.exit(main())
