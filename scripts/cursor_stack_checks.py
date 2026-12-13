#!/usr/bin/env python3
"""Offline guard: cursor ownership, declarative hover cursors, and single-owner I-beam teardown.

NSCursor.push/pop in hover handlers restores whatever cursor was underneath on pop (often the
text I-beam), after the pointer has already left for chrome with no cursor rects, so the
I-beam sticks app-wide. Only the AppKit drag handle, which pairs push/pop around one drag in
mouseDown/mouseUp, may use the stack.

AppKit text controls set the I-beam natively while SwiftUI `.pointerStyle` only updates when its
own style changes. `CursorReclaimer` (installed at the start of `applicationDidFinishLaunching`,
before `CaptureRun.isEnabled`) is the single owner that takes down an AppKit I-beam on exit: it
samples pointer/key/scroll events, classifies unhidden AppKit text geometry like cursor rects
(never `hitTest(`, which scroll freezes disable) inside the window AppKit delivered the latest
pointer event to (never a per-event WindowServer lookup), and respects SwiftUI text claims recorded via
`CursorClaims` (`LinkHover.swift`). Per-view `NSCursor.*.set()` and `addCursorRect(` calls
outside the explicit allowlists fail.

Also enforces cursor-claim invariants: floating chrome surfaces and standalone panels claim
`.pointerStyle(.default)`, `NoWindowDragView` installs a cursor rect, `LinkHover.swift`
resets hover state in `.onDisappear`, and `MarkdownView(` is never wrapped directly in
container-level `.textSelection(.enabled)`.
"""
from pathlib import Path
import re
import sys

sys.dont_write_bytecode = True

ROOT = Path(__file__).resolve().parents[1]
TIVANO_DIR = ROOT / 'Tivano'
ALLOWED = {'Tivano/UI/Chrome/DragHandle.swift'}
STACK_CALL = re.compile(r'NSCursor\s*\.\s*pop\s*\(|\.push\s*\(\s*\)')
SET_ALLOWED = {
    'Tivano/App/Window/CursorReclaimer.swift',
    'Tivano/UI/Chrome/DragHandle.swift',
    'Tivano/UI/Markdown/LinkParagraphView.swift',
    'Tivano/App/Views/Composer/ComposerTextView.swift',
}
CURSOR_SET_CALL = re.compile(r'\.set\(\s*\)')
CURSOR_RECT_ALLOWED = {
    'Tivano/UI/Chrome/DragHandle.swift',
    'Tivano/UI/Chrome/Chrome.swift',
}
HOVER_FILES = ('Tivano/UI/Markdown/LinkHover.swift', 'Tivano/UI/Common/PointingHandCursor.swift')

CLAIMS = (
    ('Tivano/UI/Chrome/Chrome.swift', 'ChromeGlassSurface'),
    ('Tivano/UI/Chrome/Chrome.swift', 'FloatingGlassSurface'),
    ('Tivano/UI/Chrome/Chrome.swift', 'SidebarTrayModifier'),
    ('Tivano/UI/Chrome/Chrome.swift', 'ChromeIconButton'),
    ('Tivano/UI/Chrome/Chrome.swift', 'ChromeMenuButton'),
    ('Tivano/UI/Chrome/Chrome.swift', 'ChromeCircleButton'),
    ('Tivano/UI/Chrome/Popovers.swift', 'presentedChrome'),
    ('Tivano/UI/Chrome/Popovers.swift', 'PopoverItem'),
    ('Tivano/UI/Markdown/MarkdownView.swift', 'CopyButton'),
    ('Tivano/App/Views/Chat/ChatView.swift', 'ChatChromeRow'),
    ('Tivano/App/Views/Chat/SubagentPanel.swift', 'SubagentPanel'),
    ('Tivano/App/Views/Chat/SubagentPanel.swift', 'SubagentWorkingBox'),
    ('Tivano/App/Views/Chat/HydraPanel.swift', 'HydraPanel'),
    ('Tivano/App/Views/Chat/HydraPanel.swift', 'HydraHeadsButton'),
    ('Tivano/App/Views/Chat/HydraPanel.swift', 'HydraHeadFooter'),
    ('Tivano/App/Views/Palette/CommandPalette.swift', 'CommandPalette'),
    ('Tivano/App/Views/Composer/UsageLimitTab.swift', 'UsageLimitTabSurface'),
    ('Tivano/App/Views/Composer/FollowUpQueueTab.swift', 'FollowUpQueueTab'),
    ('Tivano/App/Views/Composer/RequestCards.swift', 'ApprovalCard'),
    ('Tivano/App/Views/Terminal/TerminalPanel.swift', 'TerminalPanel'),
    ('Tivano/App/Views/Settings/SettingsView.swift', 'SettingsPageChrome'),
)

DECL_BOUNDARY = re.compile(
    r'^(?P<indent>[ \t]*)(?:(?:struct|class|enum|extension|func|private|fileprivate|final)\b|@|//\s*MARK\b)'
)
MARKDOWN_VIEW_CALL = re.compile(r'MarkdownView\(')


def declaration_span(text, name):
    lines = text.splitlines()
    start_pattern = re.compile(
        rf'^(?P<indent>[ \t]*)(?:(?:private|fileprivate|final)\s+)*(?:struct|class|enum|extension|func)\s+{re.escape(name)}\b'
    )
    start_index = None
    start_indent = 0
    for idx, line in enumerate(lines):
        match = start_pattern.match(line)
        if match:
            start_index = idx
            start_indent = len(match.group('indent'))
            break
    if start_index is None:
        return None
    end_index = len(lines)
    for idx in range(start_index + 1, len(lines)):
        boundary = DECL_BOUNDARY.match(lines[idx])
        if boundary and len(boundary.group('indent')) <= start_indent:
            end_index = idx
            break
    return '\n'.join(lines[start_index:end_index])


def strip_line_comments(text):
    return '\n'.join(line.split('//', 1)[0] for line in text.splitlines())


def main():
    if not TIVANO_DIR.is_dir():
        print('FAIL: Tivano/ source directory not found')
        return 1
    failures = []
    texts = {}
    cursor_set_count = 0
    cursor_rect_count = 0
    for path in sorted(TIVANO_DIR.rglob('*.swift')):
        rel = path.relative_to(ROOT).as_posix()
        text = path.read_text(encoding='utf-8')
        texts[rel] = text
        lines = text.splitlines()
        code_lines = [line.split('//', 1)[0] for line in lines]
        if rel not in ALLOWED:
            for number, (line, code) in enumerate(zip(lines, code_lines), 1):
                if STACK_CALL.search(code) and ('NSCursor' in code or 'cursor' in code.lower()):
                    failures.append(f'{rel}:{number}: {line.strip()}')
        for number, (line, code) in enumerate(zip(lines, code_lines), 1):
            if CURSOR_SET_CALL.search(code) and 'NSCursor' in code:
                cursor_set_count += 1
                if rel not in SET_ALLOWED:
                    failures.append(
                        f'{rel}:{number}: {line.strip()} '
                        '(do not call NSCursor.set per view; CursorReclaimer owns AppKit I-beam teardown)'
                    )
            if 'addCursorRect(' in code:
                cursor_rect_count += 1
                if rel not in CURSOR_RECT_ALLOWED:
                    failures.append(
                        f'{rel}:{number}: {line.strip()} '
                        '(do not add cursor rects; use SwiftUI pointerStyle and CursorReclaimer)'
                    )
        for idx, code in enumerate(code_lines):
            if MARKDOWN_VIEW_CALL.search(code):
                if any('.textSelection(.enabled)' in candidate for candidate in code_lines[idx:idx + 4]):
                    failures.append(f'{rel}:{idx + 1}: MarkdownView( followed by .textSelection(.enabled)')

    def read_rel(rel):
        if rel in texts:
            return texts[rel]
        path = ROOT / rel
        if not path.is_file():
            return None
        text = path.read_text(encoding='utf-8')
        texts[rel] = text
        return text

    for rel in HOVER_FILES:
        text = read_rel(rel)
        if text is None:
            failures.append(f'{rel}: missing (hover cursor modifier moved; update this check)')
        elif 'pointerStyle(' not in text:
            failures.append(f'{rel}: no pointerStyle( (hover cursor must be declarative)')

    for rel, name in CLAIMS:
        text = read_rel(rel)
        if text is None:
            failures.append(f'{rel}: missing (cannot check {name})')
            continue
        span = declaration_span(text, name)
        if span is None:
            failures.append(f'{rel}: declaration {name} not found')
        elif 'pointerStyle(.default)' not in strip_line_comments(span):
            failures.append(f'{rel}: {name} missing pointerStyle(.default)')

    chrome_rel = 'Tivano/UI/Chrome/Chrome.swift'
    chrome_text = read_rel(chrome_rel)
    if chrome_text is None:
        failures.append(f'{chrome_rel}: missing (cannot check NoWindowDragView)')
    else:
        span = declaration_span(chrome_text, 'NoWindowDragView')
        if span is None:
            failures.append(f'{chrome_rel}: declaration NoWindowDragView not found')
        elif 'addCursorRect' not in strip_line_comments(span):
            failures.append(f'{chrome_rel}: NoWindowDragView missing addCursorRect')
        reveal_span = declaration_span(chrome_text, 'ChromeReveal')
        if reveal_span is None:
            failures.append(f'{chrome_rel}: declaration ChromeReveal not found')
        else:
            reveal_code = strip_line_comments(reveal_span)
            for marker in ('.allowsHitTesting(isExpanded)', '.task(id: isExpanded)'):
                if marker not in reveal_code:
                    failures.append(f'{chrome_rel}: ChromeReveal missing {marker}')

    link_hover_rel = 'Tivano/UI/Markdown/LinkHover.swift'
    link_hover_text = read_rel(link_hover_rel)
    if link_hover_text is None:
        failures.append(f'{link_hover_rel}: missing (cannot check .onDisappear)')
    elif '.onDisappear' not in strip_line_comments(link_hover_text):
        failures.append(f'{link_hover_rel}: missing .onDisappear')

    # The composer's AppKit text view puts up the I-beam; the SwiftUI around it never sets the
    # arrow back (its pointer style does not change), so the field must restore it on exit.
    composer_rel = 'Tivano/App/Views/Composer/ComposerTextView.swift'
    composer_text = read_rel(composer_rel)
    if composer_text is None:
        failures.append(f'{composer_rel}: missing (cannot check the I-beam hand-back)')
    else:
        span = declaration_span(composer_text, 'ComposerNSTextView')
        code = strip_line_comments(span or '')
        if 'override func mouseExited' not in code or 'NSCursor.arrow.set()' not in code:
            failures.append(f'{composer_rel}: ComposerNSTextView must restore the arrow when the pointer leaves it')
        for marker in ('LinkTextView', 'isEditable', 'isSelectable'):
            if marker not in code:
                failures.append(f'{composer_rel}: ComposerNSTextView missing {marker}')

    reclaimer_rel = 'Tivano/App/Window/CursorReclaimer.swift'
    reclaimer_text = read_rel(reclaimer_rel)
    if reclaimer_text is None:
        failures.append(f'{reclaimer_rel}: missing (cannot check CursorReclaimer)')
    else:
        reclaimer_code = strip_line_comments(reclaimer_text)
        for marker in (
            'addLocalMonitorForEvents',
            'NSCursor.arrow.set()',
            'LinkTextView',
            'CursorClaims.eventSerial',
            'textClaimedInLatestEvent',
            '.keyDown',
            '.scrollWheel',
            'pointerWindow = event.window',
            '.leftMouseDown',
            '.leftMouseDragged',
            '.mouseEntered',
            '.mouseExited',
            '.cursorUpdate',
            'acceptsInteraction',
            'alphaValue',
            'hasFrozenText',
            'sawClaimedText',
            'isOverClaimedText',
            'CursorClaims.activeTextView',
        ):
            if marker not in reclaimer_code:
                failures.append(f'{reclaimer_rel}: missing {marker}')
        for marker in ('windowNumber(at:', 'CGWindowListCopyWindowInfo'):
            if marker in reclaimer_code:
                failures.append(
                    f'{reclaimer_rel}: contains {marker} '
                    '(a WindowServer round trip on every pointer event; classify in the event window)'
                )
        if 'hitTest(' in reclaimer_code:
            failures.append(
                f'{reclaimer_rel}: contains hitTest( '
                '(SwiftUI hit testing is switched off while lists scroll; classify like AppKit cursor rects)'
            )

    if link_hover_text is None:
        failures.append(f'{link_hover_rel}: missing (cannot check CursorClaims.claimText())')
    else:
        link_hover_code = strip_line_comments(link_hover_text)
        for marker in ('CursorClaims.claimText()', 'timelineHitTestingFrozen', 'setActiveTextView', 'releaseActiveTextView'):
            if marker not in link_hover_code:
                failures.append(f'{link_hover_rel}: missing {marker}')

    claims_rel = 'Tivano/UI/Common/CursorClaims.swift'
    claims_text = read_rel(claims_rel)
    if claims_text is None:
        failures.append(f'{claims_rel}: missing (cannot check CursorClaims)')
    else:
        claims_code = strip_line_comments(claims_text)
        for marker in ('textClaimedInLatestEvent', 'activeTextView', 'releaseActiveTextView'):
            if marker not in claims_code:
                failures.append(f'{claims_rel}: missing {marker}')

    app_delegate_rel = 'Tivano/App/AppDelegate.swift'
    app_delegate_text = read_rel(app_delegate_rel)
    if app_delegate_text is None:
        failures.append(f'{app_delegate_rel}: missing (cannot check applicationDidFinishLaunching)')
    else:
        span = declaration_span(app_delegate_text, 'applicationDidFinishLaunching')
        if span is None:
            failures.append(f'{app_delegate_rel}: declaration applicationDidFinishLaunching not found')
        else:
            code = strip_line_comments(span)
            install_marker = 'CursorReclaimer.install()'
            capture_marker = 'CaptureRun.isEnabled'
            if install_marker not in code:
                failures.append(f'{app_delegate_rel}: applicationDidFinishLaunching missing {install_marker}')
            elif capture_marker not in code:
                failures.append(f'{app_delegate_rel}: applicationDidFinishLaunching missing {capture_marker}')
            elif code.index(install_marker) > code.index(capture_marker):
                failures.append(
                    f'{app_delegate_rel}: {install_marker} must appear before {capture_marker} in applicationDidFinishLaunching'
                )

    for rel in sorted(SET_ALLOWED):
        if read_rel(rel) is None:
            failures.append(f'{rel}: missing (in NSCursor.set allowlist; update this check)')
    if cursor_set_count == 0:
        failures.append('found no NSCursor .set() calls under Tivano/ (CursorReclaimer marker drifted)')

    for rel in sorted(CURSOR_RECT_ALLOWED):
        if read_rel(rel) is None:
            failures.append(f'{rel}: missing (in addCursorRect allowlist; update this check)')
    if cursor_rect_count == 0:
        failures.append('found no addCursorRect( calls under Tivano/ (cursor-rect marker drifted)')

    if failures:
        print('FAIL: cursor_stack_checks:')
        for failure in failures:
            print('  ' + failure)
        return 1
    print('PASS: cursor_stack_checks')
    return 0


if __name__ == '__main__':
    sys.exit(main())
