#!/usr/bin/env python3
"""Offline guard for idle-session background task retention and lost-task recovery."""
import json
from pathlib import Path
import re
import sys

ROOT = Path(__file__).resolve().parents[1]
APP_MODEL = ROOT / 'Tivano/App/AppModel.swift'
THREAD_RUNTIME = ROOT / 'Tivano/App/Runtime/ThreadRuntime.swift'
CATALOG = ROOT / 'Tivano/Resources/Localizable.xcstrings'
CLAUDE_SESSION = ROOT / 'Tivano/Services/Providers/ClaudeSession.swift'


def function_body(text, marker):
    start = text.find(marker)
    if start < 0:
        return None
    opening = text.find('{', start + len(marker))
    if opening < 0:
        return None
    depth = 0
    for index in range(opening, len(text)):
        if text[index] == '{':
            depth += 1
        elif text[index] == '}':
            depth -= 1
            if depth == 0:
                return text[start:index + 1]
    return None


STOP_TERM = 'stop'
PERSISTENCE_TERM = 'persistenceEnabled'
# What says background tasks were running: the flag releaseSession(stop:) binds, the test itself,
# or any other flag bound to either.
BACKGROUND_TASK_TERMS = ('hadBackgroundTasks', '!backgroundTasks.isEmpty')
REQUIRED_CONJUNCTS = (
    (STOP_TERM, 'stop'),
    ('a background-task term (hadBackgroundTasks, !backgroundTasks.isEmpty or a flag bound to one)', 'background'),
    (PERSISTENCE_TERM, 'persistence'),
)


def strip_line_comment(text):
    """The code of a statement without its trailing // comment, on one line with single spaces."""
    return ' '.join(text.split('//', 1)[0].split())


def statement_expression(body, start):
    """The expression starting at `start`, up to the newline that ends its statement. A line that
    leaves a bracket open or dangles an operator, or whose next line opens with one, continues."""
    depth = 0
    index = start
    while index < len(body):
        char = body[index]
        if char in '([{':
            depth += 1
        elif char in ')]}':
            depth = max(0, depth - 1)
        elif char == '\n' and depth == 0:
            line = body[start:index].rstrip()
            following = body[index + 1:].lstrip()
            dangling = re.search(r'(?:&&|\|\||[?:(,])$', line.split('//', 1)[0].rstrip())
            leading = following.startswith(('&&', '||', '?', ':'))
            if not dangling and not leading:
                return strip_line_comment(line)
        index += 1
    return strip_line_comment(body[start:].rstrip())


def let_bindings(body):
    """`let name = expression` statements by name, each expression read to the end of its statement."""
    bindings = {}
    for match in re.finditer(r'\blet\s+([A-Za-z_]\w*)\s*(?::[^=\n]*)?=\s*', body):
        bindings[match.group(1)] = statement_expression(body, match.end())
    return bindings


def normalize_term(text):
    """One boolean operand without line breaks, extra spaces, a `self.` or redundant parentheses."""
    term = ' '.join(text.split())
    while term.startswith('(') and closes_at_end(term):
        term = term[1:-1].strip()
    term = re.sub(r'\s*([!.])\s*', r'\1', term)
    return term[len('self.'):] if term.startswith('self.') else term


def closes_at_end(term):
    """Whether the parenthesis that opens `term` is the one that closes it, so the pair wraps all of it."""
    depth = 0
    for index, char in enumerate(term):
        if char == '(':
            depth += 1
        elif char == ')':
            depth -= 1
            if depth == 0:
                return index == len(term) - 1
    return False


def split_conjuncts(expression):
    """The operands of the top-level `&&`s; a parenthesis hides the `&&` it wraps."""
    operands = []
    depth = 0
    start = 0
    index = 0
    while index < len(expression):
        char = expression[index]
        if char == '(':
            depth += 1
        elif char == ')':
            depth -= 1
        elif depth == 0 and expression.startswith('&&', index):
            operands.append(expression[start:index])
            index += 2
            start = index
            continue
        index += 1
    operands.append(expression[start:])
    return operands


def term_kind(term, bindings):
    if term == STOP_TERM:
        return 'stop'
    if term == PERSISTENCE_TERM:
        return 'persistence'
    if is_background_task_term(term, bindings):
        return 'background'
    return 'other'


def is_background_task_term(term, bindings):
    """hadBackgroundTasks, !backgroundTasks.isEmpty, or a flag bound to one of them."""
    seen = set()
    while term not in seen:
        if term in BACKGROUND_TASK_TERMS:
            return True
        seen.add(term)
        if term not in bindings:
            return False
        term = normalize_term(bindings[term])
    return False


def conjunction_problem(condition, bindings):
    """Why `condition` is not `stop`, a background-task term and `persistenceEnabled` joined with
    nothing but `&&`; None when it is. A `||` anywhere would publish on a weaker ground."""
    kinds = []
    for operand in split_conjuncts(condition):
        term = normalize_term(operand)
        if not term:
            return f'an && has nothing on one side of it in {condition.strip()!r}'
        if '||' in term:
            return f'{term!r} offers an alternative with || in {condition.strip()!r}'
        kinds.append(term_kind(term, bindings))
    missing = [name for name, kind in REQUIRED_CONJUNCTS if kind not in kinds]
    if missing:
        return 'missing ' + ' and '.join(missing) + f' in {condition.strip()!r}'
    return None


def publish_guard_condition(head):
    """The condition of the `if` whose body directly holds the code at the end of `head`, the
    function text before that code; None when no such if does (a guard, an else, a nested block)."""
    opening = head.rfind('{')
    if opening < 0 or '}' in head[opening:]:
        return None
    keywords = list(re.finditer(r'\bif\b', head[:opening]))
    if not keywords:
        return None
    condition = head[keywords[-1].end():opening]
    if re.search(r'[{};]', condition):
        return None
    return condition.strip()


def check_stopped_tasks_fail(release_body, clear_pos, failures):
    """Stopping a session kills its background tasks: that is a failure, never an info line."""
    notice = re.search(
        r'appendNotice\(\s*\.(\w+)\s*,\s*String\(\s*format:\s*Chrome\.localized\(\s*"Stopped background tasks with the session: %@\."',
        release_body,
    )
    if notice is None:
        failures.append('could not locate the "Stopped background tasks with the session" notice in releaseSession(stop:); update the marker')
    elif notice.group(1) != 'error':
        failures.append(f'releaseSession(stop:) must report background tasks stopped with the session at .error, not .{notice.group(1)}')

    publish = re.search(r'publishDeferredResult\(\s*threadID\s*,\s*status:\s*\.failed\s*\)', release_body)
    if publish is None or clear_pos < 0 or publish.start() < clear_pos:
        failures.append(
            'releaseSession(stop:) must call app?.publishDeferredResult(threadID, status: .failed) after backgroundTasks = [], '
            'so a result waiting on the stopped tasks is published as failed'
        )
        return
    # Only for a stop that killed tasks while persisting, as the notice: the condition may name a flag.
    head = release_body[:publish.start()]
    condition = publish_guard_condition(head)
    bindings = let_bindings(head)
    if condition is None:
        failures.append(
            'could not find the if whose body directly publishes the failed result in releaseSession(stop:); '
            'update the marker'
        )
        return
    if re.fullmatch(r'[A-Za-z_]\w*', condition):
        if condition not in bindings:
            failures.append(
                f'releaseSession(stop:) publishes the failed result under {condition!r}, which no let before the '
                'publish binds; update the marker'
            )
            return
        condition = bindings[condition]
    problem = conjunction_problem(condition, bindings)
    if problem:
        failures.append(
            'releaseSession(stop:) must publish the failed result only when stop is true, background tasks were '
            f'running and persistence is enabled, joined with && alone: {problem}'
        )


def self_test_publish_guard(failures):
    """The condition parser on the forms it must accept and refuse, and the statement reader beside it."""
    bound = {'hadTasks': '!backgroundTasks.isEmpty', 'otherwise': 'opensTurnAfterFinish'}
    cases = (
        ('the condition in the code', 'stop && hadBackgroundTasks && persistenceEnabled', {}, True),
        ('stop || persistenceEnabled && hadBackgroundTasks', 'stop || persistenceEnabled && hadBackgroundTasks', {}, False),
        ('stop && persistenceEnabled', 'stop && persistenceEnabled', {}, False),
        ('persistenceEnabled && hadBackgroundTasks', 'persistenceEnabled && hadBackgroundTasks', {}, False),
        ('a flag bound to !backgroundTasks.isEmpty', 'stop && hadTasks && persistenceEnabled', bound, True),
        ('a flag bound to something else', 'stop && otherwise && persistenceEnabled', bound, False),
        ('spread over lines in parentheses', '(stop) &&  self.hadBackgroundTasks &&\n    ( persistenceEnabled )', {}, True),
        ('an alternative inside parentheses', 'stop && hadBackgroundTasks && (persistenceEnabled || true)', {}, False),
    )
    for label, condition, bindings, accepted in cases:
        problem = conjunction_problem(condition, bindings)
        if accepted and problem is not None:
            failures.append(f'self-test: the condition parser refuses {label}: {problem}')
        elif not accepted and problem is None:
            failures.append(f'self-test: the condition parser accepts {label}, which must be refused')

    body = (
        '        let hadBackgroundTasks = !backgroundTasks.isEmpty\n'
        '        let stoppedTasks = stop && hadBackgroundTasks &&\n'
        '            persistenceEnabled // both must hold\n'
        '        if stoppedTasks {\n'
        '            app?.publishDeferredResult(threadID, status: .failed)\n'
    )
    expected = {'hadBackgroundTasks': '!backgroundTasks.isEmpty',
                'stoppedTasks': 'stop && hadBackgroundTasks && persistenceEnabled'}
    bindings = let_bindings(body)
    if bindings != expected:
        failures.append(f'self-test: let statements read as {bindings!r}, expected {expected!r}')
    guards = (
        ('        if stoppedTasks {\n            app?.', 'stoppedTasks'),
        ('        if stop && hadBackgroundTasks\n            && persistenceEnabled {\n            app?.',
         'stop && hadBackgroundTasks\n            && persistenceEnabled'),
        ('        if stoppedTasks { backgroundTasks = [] }\n        app?.', None),
        ('        if x {\n        } else {\n            app?.', None),
    )
    for head, expected_condition in guards:
        condition = publish_guard_condition(head)
        if condition != expected_condition:
            failures.append(
                f'self-test: the if before the publish read as {condition!r}, expected {expected_condition!r}'
            )


def main():
    failures = []
    self_test_publish_guard(failures)
    app_model = APP_MODEL.read_text(encoding='utf-8')
    runtime = THREAD_RUNTIME.read_text(encoding='utf-8')

    idle_stop = function_body(app_model, 'private func scheduleIdleSessionStop(leaving id: UUID?)')
    if idle_stop is None:
        failures.append('could not extract scheduleIdleSessionStop(leaving:); update the extraction marker')
    elif 'backgroundTasks.isEmpty' not in idle_stop:
        failures.append('scheduleIdleSessionStop(leaving:) must guard on backgroundTasks.isEmpty')

    handle_body = function_body(runtime, 'private func handle(_ event: ProviderEvent)')
    if handle_body is None:
        failures.append('could not extract handle(_:); update the extraction marker')
    else:
        exited_marker = 'case .exited(let error):'
        exited_start = handle_body.find(exited_marker)
        if exited_start < 0:
            failures.append('could not locate case .exited(let error): in handle(_:)')
        else:
            next_case = handle_body.find('\n        case .', exited_start + len(exited_marker))
            exited_body = handle_body[exited_start:next_case] if next_case >= 0 else handle_body[exited_start:]
            if 'wakeAfterLostBackgroundTasks' not in exited_body:
                failures.append('case .exited(let error) must call wakeAfterLostBackgroundTasks')

    wake_body = function_body(runtime, 'private func wakeAfterLostBackgroundTasks(_ lost: [String])')
    if wake_body is None:
        failures.append('could not extract wakeAfterLostBackgroundTasks(_:); update the extraction marker')
    else:
        if 'lostBackgroundWakeCount < 2' not in wake_body:
            failures.append('wakeAfterLostBackgroundTasks(_:) must cap wakes with lostBackgroundWakeCount < 2')
        if 'sessionEpoch == epoch' not in wake_body:
            failures.append('wakeAfterLostBackgroundTasks(_:) must drop the wake when the session was stopped while it waited')
        if '.claude' not in wake_body:
            failures.append('wakeAfterLostBackgroundTasks(_:) must restrict auto-wake to .claude')

    release_body = function_body(runtime, 'private func releaseSession(stop: Bool)')
    if release_body is None:
        failures.append('could not extract releaseSession(stop:); update the extraction marker')
    else:
        clear_pos = release_body.find('backgroundTasks = []')
        notice_pos = release_body.find('appendNotice')
        tasks_pos = release_body.find('backgroundTasks')
        if clear_pos < 0:
            failures.append('releaseSession(stop:) is missing backgroundTasks = []')
        elif notice_pos < 0 or tasks_pos < 0 or notice_pos > clear_pos or tasks_pos > clear_pos:
            failures.append('releaseSession(stop:) must reference backgroundTasks with appendNotice before backgroundTasks = []')
        check_stopped_tasks_fail(release_body, clear_pos, failures)

    close_body = function_body(CLAUDE_SESSION.read_text(encoding='utf-8'), 'private func didClose()')
    if close_body is None:
        failures.append('could not extract ClaudeSession.didClose(); update the extraction marker')
    elif 'if !isStopping, isStarted { backgroundTasks.removeAll() }' not in close_body:
        failures.append('ClaudeSession.didClose() must keep reported exits from emptying the runtime\'s background tasks before .exited')

    try:
        catalog = json.loads(CATALOG.read_text(encoding='utf-8'))
    except ValueError as error:
        failures.append(f'Localizable.xcstrings is not valid JSON: {error}')
        catalog = {}
    strings = catalog.get('strings', {})
    required_keys = (
        '%@ exited while background tasks were still running: %@. They were stopped.',
        'Stopped background tasks with the session: %@.',
        '%@ picked the work back up on its own.',
    )
    languages = ('zh-Hans', 'zh-Hant', 'ja', 'ko', 'fr')
    for key in required_keys:
        entry = strings.get(key)
        localizations = entry.get('localizations', {}) if isinstance(entry, dict) else {}
        for language in languages:
            value = (
                localizations
                .get(language, {})
                .get('stringUnit', {})
                .get('value')
                if isinstance(localizations, dict) else None
            )
            if not isinstance(value, str) or not value.strip():
                failures.append(f'Localizable.xcstrings is missing a {language} value for {key!r}')

    if failures:
        for failure in failures:
            print(f'FAIL: {failure}', file=sys.stderr)
        return 1
    print('OK: background task retention, lost-task wake, notices and localizations are intact')
    return 0


if __name__ == '__main__':
    sys.exit(main())
