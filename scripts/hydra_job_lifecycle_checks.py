#!/usr/bin/env python3
"""Offline guard for the Hydra job lifecycle: background tasks, closed-job refusals, the block a
finished turn settles, the stamp each turn takes, settles carried past a release or a revert, one
review at a time, and the background commands a stop killed with a head's turn."""
from pathlib import Path
import re
import sys

ROOT = Path(__file__).resolve().parents[1]
RUNTIME = ROOT / 'Tivano/App/Runtime/ThreadRuntime.swift'
RUNTIME_HYDRA = ROOT / 'Tivano/App/Runtime/ThreadRuntime+Hydra.swift'
RUNTIME_CLAIMS = ROOT / 'Tivano/App/Runtime/ThreadRuntime+HydraClaims.swift'
RUNTIME_TURNS = ROOT / 'Tivano/App/Runtime/ThreadRuntime+HydraTurns.swift'
HYDRA2 = ROOT / 'Tivano/App/AppModel+Hydra2.swift'
APP_HYDRA = ROOT / 'Tivano/App/AppModel+Hydra.swift'
REVIEW = ROOT / 'Tivano/App/AppModel+HydraReview.swift'
PROMPTS = ROOT / 'Tivano/Core/Models/HydraPrompts+V2.swift'


def find_matching_brace(text, open_index):
    if open_index < 0 or open_index >= len(text) or text[open_index] != '{':
        return -1
    depth = 0
    for index in range(open_index, len(text)):
        ch = text[index]
        if ch == '{':
            depth += 1
        elif ch == '}':
            depth -= 1
            if depth == 0:
                return index
    return -1


def function_body(text, marker):
    start = text.find(marker)
    if start < 0:
        return None
    opening = text.find('{', start + len(marker))
    if opening < 0:
        return None
    closing = find_matching_brace(text, opening)
    if closing < 0:
        return None
    return text[start:closing + 1]


def extract_switch_case(body, case_prefix):
    match = re.search(r'(?m)^([ \t]*)' + re.escape(case_prefix), body)
    if not match:
        return None
    indent = match.group(1)
    start = match.start()
    next_case = re.search(
        r'(?m)^' + re.escape(indent) + r'(?:case\b|default:)',
        body[match.end():],
    )
    end = match.end() + next_case.start() if next_case else len(body)
    return body[start:end]


def enclosing_if_conditions(body, target_pos):
    open_func = body.find('{')
    if open_func < 0 or target_pos <= open_func:
        return []
    stack = []
    for index in range(open_func, target_pos):
        ch = body[index]
        if ch == '{':
            stack.append(index)
        elif ch == '}' and stack:
            stack.pop()
    conditions = []
    for i in range(1, len(stack)):
        parent_brace = stack[i - 1]
        brace_pos = stack[i]
        depth = 0
        last_if = -1
        j = parent_brace + 1
        while j < brace_pos:
            ch = body[j]
            if ch == '{':
                depth += 1
            elif ch == '}':
                depth -= 1
                if depth == 0 and re.match(r'[ \t]*(?:\n|;|else\b)', body[j + 1:brace_pos]):
                    last_if = -1
            elif depth == 0 and last_if < 0 and body[j:j + 2] == 'if':
                before_ok = j == 0 or not (body[j - 1].isalnum() or body[j - 1] == '_')
                after_ok = j + 2 < brace_pos and not (body[j + 2].isalnum() or body[j + 2] == '_')
                if before_ok and after_ok:
                    last_if = j
            j += 1
        if last_if >= 0:
            conditions.append(body[last_if:brace_pos])
    return conditions


def parse_if_else_blocks(segment):
    results = []
    pos = 0
    length = len(segment)
    while pos < length:
        match = re.search(r'\bif\b', segment[pos:])
        if not match:
            break
        cond_start = pos + match.end()
        open_brace = segment.find('{', cond_start)
        if open_brace < 0:
            break
        close_brace = find_matching_brace(segment, open_brace)
        if close_brace < 0:
            break
        cond = segment[cond_start:open_brace].strip()
        then_body = segment[open_brace + 1:close_brace]
        else_body = ''
        next_pos = close_brace + 1
        else_match = re.match(r'\s*else\b', segment[next_pos:])
        if else_match:
            after_else = next_pos + else_match.end()
            open_else = re.match(r'\s*\{', segment[after_else:])
            if open_else:
                else_open = after_else + open_else.end() - 1
                else_close = find_matching_brace(segment, else_open)
                if else_close >= 0:
                    else_body = segment[else_open + 1:else_close]
                    next_pos = else_close + 1
        results.append((cond, then_body, else_body))
        pos = next_pos
    return results


def guard_conditions(segment):
    conditions = []
    pos = 0
    length = len(segment)
    while pos < length:
        match = re.search(r'\bguard\b', segment[pos:])
        if not match:
            break
        start = pos + match.end()
        depth = 0
        j = start
        found = False
        while j < length:
            ch = segment[j]
            if ch in '({[':
                depth += 1
            elif ch in ')}]':
                if depth > 0:
                    depth -= 1
            elif depth == 0 and segment[j:j + 4] == 'else':
                before_ok = j == start or not (segment[j - 1].isalnum() or segment[j - 1] == '_')
                after_ok = j + 4 == length or not (segment[j + 4].isalnum() or segment[j + 4] == '_')
                if before_ok and after_ok:
                    conditions.append(segment[start:j])
                    pos = j + 4
                    found = True
                    break
            j += 1
        if not found:
            break
    return conditions


def extract_swift_string_constant(text, name):
    pattern = re.compile(r'static\s+let\s+' + re.escape(name) + r'(?:\s*:\s*String)?\s*=\s*')
    match = pattern.search(text)
    if not match:
        return None
    i = match.end()
    if text[i:i + 4] == '#"""':
        nl = text.find('\n', i + 4)
        if nl < 0:
            return None
        end = text.find('"""#', nl + 1)
        if end < 0:
            return None
        line_start = text.rfind('\n', nl, end)
        indent = text[line_start + 1:end] if line_start >= 0 else ''
        raw = text[nl + 1:line_start] if line_start > nl else ''
        return '\n'.join(line[len(indent):] if indent and line.startswith(indent) else line for line in raw.split('\n'))
    if text[i:i + 3] == '"""':
        nl = text.find('\n', i + 3)
        if nl < 0:
            return None
        end = text.find('"""', nl + 1)
        if end < 0:
            return None
        line_start = text.rfind('\n', nl, end)
        indent = text[line_start + 1:end] if line_start >= 0 else ''
        raw = text[nl + 1:line_start] if line_start > nl else ''
        return '\n'.join(line[len(indent):] if indent and line.startswith(indent) else line for line in raw.split('\n'))
    if i < len(text) and text[i] == '"':
        i += 1
        out = []
        escapes = {'n': '\n', 't': '\t', 'r': '\r', '"': '"', '\\': '\\'}
        while i < len(text):
            ch = text[i]
            if ch == '\\' and i + 1 < len(text):
                out.append(escapes.get(text[i + 1], text[i + 1]))
                i += 2
                continue
            if ch == '"':
                return ''.join(out)
            out.append(ch)
            i += 1
    return None


# Structural matching for the lifecycle fixes. Comments are dropped and string literals emptied,
# so a doc comment naming a call never stands in for the call and no brace in text unbalances a
# body; whitespace is normalized the same way on both sides of every comparison (squash()).
SWIFT_TOKEN = re.compile(r'"|#+"|//|/\*')
RAW_STRING_OPENING = re.compile(r'#+"')


def read_source(path, failures):
    """The file's text, or None after an explicit failure when it cannot be read."""
    try:
        return path.read_text(encoding='utf-8')
    except OSError as error:
        failures.append(f'could not read {path.relative_to(ROOT)} ({error.strerror or error}); update the checked paths')
        return None


def skip_swift_string(text, index):
    """Index just past the string literal opening at index: its quote, or the first # of a raw one."""
    hashes = 0
    while text.startswith('#', index + hashes):
        hashes += 1
    start = index + hashes
    multi_line = text.startswith('"""', start)
    quote = '"""' if multi_line else '"'
    closing = quote + '#' * hashes
    escape = '\\' + '#' * hashes
    position = start + len(quote)
    while position < len(text):
        if text.startswith(closing, position):
            return position + len(closing)
        if text.startswith(escape, position):
            position += len(escape)
            if text.startswith('(', position):
                position = skip_swift_interpolation(text, position + 1)
            else:
                position += 1
            continue
        if text[position] == '\n' and not multi_line:
            return position
        position += 1
    return len(text)


def skip_swift_interpolation(text, index):
    """Index just past the `)` closing an interpolation whose contents start at index."""
    depth = 1
    position = index
    while position < len(text):
        if text[position] == '"' or RAW_STRING_OPENING.match(text, position):
            position = skip_swift_string(text, position)
            continue
        if text[position] == '(':
            depth += 1
        elif text[position] == ')':
            depth -= 1
            if depth == 0:
                return position + 1
        position += 1
    return len(text)


def skip_block_comment(text, index):
    """Index just past the (possibly nested) block comment opening at index."""
    depth = 0
    position = index
    while position < len(text):
        if text.startswith('/*', position):
            depth += 1
            position += 2
        elif text.startswith('*/', position):
            depth -= 1
            position += 2
            if depth == 0:
                return position
        else:
            position += 1
    return len(text)


def swift_code(text):
    """Swift source with its comments dropped and every string literal emptied to "" (None stays None)."""
    if text is None:
        return None
    out = []
    position = 0
    while True:
        match = SWIFT_TOKEN.search(text, position)
        if match is None:
            out.append(text[position:])
            return ''.join(out)
        out.append(text[position:match.start()])
        if match.group() == '//':
            end = text.find('\n', match.start())
            position = len(text) if end < 0 else end
            out.append(' ')
        elif match.group() == '/*':
            position = skip_block_comment(text, match.start())
            out.append(' ')
        else:
            position = skip_swift_string(text, match.start())
            out.append('""')


def squash(text):
    """Whitespace-insensitive form: each whitespace run becomes one space, dropped next to punctuation."""
    return re.sub(r' ?([^\w ]) ?', r'\1', re.sub(r'\s+', ' ', text)).strip()


def find_code(body, text, start=0):
    """Where squash(text) first appears in a squashed body from start, never inside a longer name; -1 if absent."""
    squashed = squash(text)
    pattern = re.escape(squashed)
    if re.match(r'\w', squashed):
        pattern = r'(?<!\w)' + pattern
    if re.search(r'\w$', squashed):
        pattern += r'(?!\w)'
    match = re.compile(pattern).search(body, start)
    return match.start() if match else -1


def marker_pattern(marker):
    """A regex for a declaration marker that allows any whitespace between its tokens."""
    tokens = re.findall(r'\w+|[^\w\s]', marker)
    pattern = r'(?<![\w.])'
    for index, token in enumerate(tokens):
        if index:
            between_words = re.match(r'\w', tokens[index - 1][-1]) and re.match(r'\w', token[0])
            pattern += r'\s+' if between_words else r'\s*'
        pattern += re.escape(token)
    return re.compile(pattern)


def declaration(code, marker, owner, failures):
    """The squashed declaration at marker, through its closing brace, in swift_code() output.

    A missing marker or brace fails explicitly; a missing file already failed in read_source()."""
    if code is None:
        return None
    match = marker_pattern(marker).search(code)
    closing = find_matching_brace(code, code.find('{', match.end())) if match else -1
    if closing < 0:
        failures.append(f'could not extract {owner} ({marker!r}); update the extraction marker')
        return None
    return squash(code[match.start():closing + 1])


def block_from(body, position):
    """The {...} block opening at the first brace at or after position, or None."""
    opening = body.find('{', position)
    closing = find_matching_brace(body, opening)
    return body[opening:closing + 1] if closing >= 0 else None


def call_arguments(body, name):
    """The argument text of the first call to name in a squashed body, or None."""
    match = re.search(r'(?<!\w)' + re.escape(name) + r'\(', body)
    if match is None:
        return None
    depth = 0
    for index in range(match.end() - 1, len(body)):
        if body[index] == '(':
            depth += 1
        elif body[index] == ')':
            depth -= 1
            if depth == 0:
                return body[match.end():index]
    return None


def check_thread_runtime(runtime, failures):
    outstanding = function_body(runtime, 'var hydraHasOutstandingWork: Bool')
    if outstanding is None:
        failures.append('could not extract ThreadRuntime.hydraHasOutstandingWork; update the extraction marker')
    else:
        if '!backgroundTasks.isEmpty' not in outstanding:
            failures.append('hydraHasOutstandingWork must include !backgroundTasks.isEmpty')
        if 'opensTurnAfterFinish' not in outstanding:
            failures.append('hydraHasOutstandingWork must include opensTurnAfterFinish')
        if 'hydraBackgroundSettleTask != nil' not in outstanding:
            failures.append('hydraHasOutstandingWork must include hydraBackgroundSettleTask != nil')

    finalize = function_body(runtime, 'func finalizeTurn(')
    if finalize is None:
        failures.append('could not extract ThreadRuntime.finalizeTurn(); update the extraction marker')
    else:
        stamp_match = re.search(r'await\s+(?:self\.)?awaitPendingHydraBackgroundStamp\s*\(\s*\)', finalize)
        parsed_diff_pos = finalize.find('parsedDiff(')
        if stamp_match is None:
            failures.append('finalizeTurn() must call await awaitPendingHydraBackgroundStamp()')
        if parsed_diff_pos < 0:
            failures.append('could not locate parsedDiff( in finalizeTurn()')
        elif stamp_match is not None and stamp_match.start() >= parsed_diff_pos:
            failures.append('finalizeTurn() must call await awaitPendingHydraBackgroundStamp() before parsedDiff(')

        ledger_pos = finalize.find('recordHydraLedger(')
        replay_pos = finalize.find('replayBackgroundTurn()')
        if ledger_pos < 0 or replay_pos < 0 or ledger_pos >= replay_pos:
            failures.append('finalizeTurn() must recordHydraLedger before replayBackgroundTurn() can overwrite hydraLedgerTurn')

        settle_pos = finalize.find('app.settleHydraJob(')
        if settle_pos < 0:
            failures.append('could not locate app.settleHydraJob( in finalizeTurn()')
        else:
            if_conds = enclosing_if_conditions(finalize, settle_pos)
            if not any('!hydraHasOutstandingWork' in cond or 'backgroundTasks.isEmpty' in cond for cond in if_conds):
                failures.append(
                    'finalizeTurn() must guard !hydraHasOutstandingWork or backgroundTasks.isEmpty '
                    'in the condition calling app.settleHydraJob'
                )

    open_bg = function_body(runtime, 'func openBackgroundTurn()')
    if open_bg is None:
        failures.append('could not extract ThreadRuntime.openBackgroundTurn(); update the extraction marker')
    else:
        voice_match = re.search(r'\bif\s+isVoiceOrchestrator\b[^{]*\{', open_bg)
        if voice_match is None:
            failures.append('could not locate the isVoiceOrchestrator branch in openBackgroundTurn()')
        else:
            voice_open = open_bg.find('{', voice_match.start())
            voice_close = find_matching_brace(open_bg, voice_open)
            if voice_close < 0:
                failures.append('could not close the isVoiceOrchestrator branch in openBackgroundTurn()')
            else:
                voice_block = open_bg[voice_open:voice_close + 1]
                outside_voice = open_bg[:voice_open] + open_bg[voice_close + 1:]
                stamp_call = re.compile(
                    r'stampBackgroundHydraTurn\(\s*app:\s*app,\s*thread:\s*thread,\s*turnID:\s*turnID\s*\)'
                )
                if not stamp_call.search(outside_voice):
                    failures.append(
                        'openBackgroundTurn() must call stampBackgroundHydraTurn(app: app, thread: thread, turnID: turnID) '
                        'outside the isVoiceOrchestrator branch'
                    )
                if stamp_call.search(voice_block):
                    failures.append(
                        'openBackgroundTurn() must not place stampBackgroundHydraTurn inside the isVoiceOrchestrator branch'
                    )

    handle_body = function_body(runtime, 'func handle(_ event: ProviderEvent)')
    if handle_body is None:
        failures.append('could not extract ThreadRuntime.handle(_:); update the extraction marker')
    else:
        bg_case = extract_switch_case(handle_body, 'case .backgroundTasks(')
        if bg_case is None:
            failures.append('could not locate case .backgroundTasks in handle(_:)')
        else:
            empty_bodies = []
            non_empty_bodies = []
            for cond, then_body, else_body in parse_if_else_blocks(bg_case):
                if re.search(r'!(?:descriptions|backgroundTasks)\.isEmpty\b', cond):
                    non_empty_bodies.append(then_body)
                    if else_body:
                        empty_bodies.append(else_body)
                elif re.search(r'(?<!!)\b(?:descriptions|backgroundTasks)\.isEmpty\b', cond):
                    empty_bodies.append(then_body)
                    if else_body:
                        non_empty_bodies.append(else_body)
            if 'scheduleHydraSettleAfterBackgroundTasks()' not in '\n'.join(empty_bodies):
                failures.append(
                    'handle(_:) case .backgroundTasks must call scheduleHydraSettleAfterBackgroundTasks() when cleared'
                )
            if 'cancelHydraBackgroundSettle()' not in '\n'.join(non_empty_bodies):
                failures.append(
                    'handle(_:) case .backgroundTasks must call cancelHydraBackgroundSettle() when non-empty'
                )

    interrupted_settle = re.compile(
        r'scheduleHydraSettleAfterBackgroundTasks\(\s*delay:\s*\.zero,\s*ending:\s*\.interrupted\s*\)'
    )

    release_body = function_body(runtime, 'func releaseSession(stop: Bool)')
    if release_body is None:
        failures.append('could not extract ThreadRuntime.releaseSession(stop:); update the extraction marker')
    elif not interrupted_settle.search(release_body):
        failures.append(
            'releaseSession(stop:) must call scheduleHydraSettleAfterBackgroundTasks(delay: .zero, ending: .interrupted)'
        )

    wake_body = function_body(runtime, 'func wakeAfterLostBackgroundTasks(_ lost: [String])')
    if wake_body is None:
        failures.append('could not extract ThreadRuntime.wakeAfterLostBackgroundTasks(_:); update the extraction marker')
    else:
        start_turn_pos = wake_body.find('await startTurn(')
        settle_match = interrupted_settle.search(wake_body)
        if start_turn_pos < 0:
            failures.append('could not locate await startTurn( in wakeAfterLostBackgroundTasks(_:)')
        elif settle_match is None or settle_match.start() >= start_turn_pos:
            failures.append(
                'wakeAfterLostBackgroundTasks(_:) must call '
                'scheduleHydraSettleAfterBackgroundTasks(delay: .zero, ending: .interrupted) when not waking a turn'
            )

    spawn_v2 = function_body(runtime, 'func spawnV2DelegatedHeads(')
    if spawn_v2 is None:
        failures.append('could not extract ThreadRuntime.spawnV2DelegatedHeads(); update the extraction marker')
    else:
        open_guard = spawn_v2.find('guard let job = app.openHydraJob(of: threadID)')
        if open_guard < 0:
            failures.append('could not locate guard let job = app.openHydraJob(of: threadID) in spawnV2DelegatedHeads()')
        else:
            else_pos = spawn_v2.find('else', open_guard)
            else_open = spawn_v2.find('{', else_pos) if else_pos >= 0 else -1
            else_close = find_matching_brace(spawn_v2, else_open)
            if else_close < 0:
                failures.append('could not extract openHydraJob guard else branch in spawnV2DelegatedHeads()')
            else:
                closed_branch = spawn_v2[else_open:else_close + 1]
                if 'startRefusalTurn' in closed_branch:
                    failures.append('spawnV2DelegatedHeads() closed-job branch must not call startRefusalTurn directly')

                first_part = None
                repeat_part = None
                guard_neg = re.search(r'\bguard\s+!hydraClosedJobRefused\b[^{]*\belse\s*\{', closed_branch)
                if_pos = re.search(r'\bif\s+hydraClosedJobRefused\b[^{]*\{', closed_branch)
                if_neg = re.search(r'\bif\s+!hydraClosedJobRefused\b[^{]*\{', closed_branch)
                if guard_neg is not None:
                    open_b = guard_neg.end() - 1
                    close_b = find_matching_brace(closed_branch, open_b)
                    if close_b >= 0:
                        repeat_part = closed_branch[open_b:close_b + 1]
                        first_part = closed_branch[close_b + 1:]
                elif if_pos is not None:
                    open_b = if_pos.end() - 1
                    close_b = find_matching_brace(closed_branch, open_b)
                    if close_b >= 0:
                        repeat_part = closed_branch[open_b:close_b + 1]
                        first_part = closed_branch[close_b + 1:]
                elif if_neg is not None:
                    open_b = if_neg.end() - 1
                    close_b = find_matching_brace(closed_branch, open_b)
                    if close_b >= 0:
                        first_part = closed_branch[open_b:close_b + 1]
                        repeat_part = closed_branch[close_b + 1:]

                if first_part is None or repeat_part is None:
                    failures.append(
                        'spawnV2DelegatedHeads() openHydraJob guard failure branch must check hydraClosedJobRefused'
                    )
                else:
                    if 'hydraClosedJobRefused = true' not in first_part:
                        failures.append(
                            'spawnV2DelegatedHeads() closed-job first hit must set hydraClosedJobRefused = true'
                        )
                    if 'refuse(HydraPrompts.v2ClosedJobRefusal)' not in first_part:
                        failures.append(
                            'spawnV2DelegatedHeads() closed-job first hit must call refuse(HydraPrompts.v2ClosedJobRefusal)'
                        )
                    if 'hydraBudget.noteDropped(' not in repeat_part:
                        failures.append(
                            'spawnV2DelegatedHeads() closed-job repeat hit must call hydraBudget.noteDropped'
                        )
                    if 'appendHydraNote(' not in repeat_part:
                        failures.append(
                            'spawnV2DelegatedHeads() closed-job repeat hit must call appendHydraNote'
                        )
                    if 'return .none' not in repeat_part:
                        failures.append(
                            'spawnV2DelegatedHeads() closed-job repeat hit must return .none'
                        )
                    if 'refuse(' in repeat_part or 'refuseBlock(' in repeat_part or 'startRefusalTurn' in repeat_part:
                        failures.append(
                            'spawnV2DelegatedHeads() closed-job repeat hit must not start another refusal turn'
                        )

    stamp_user = function_body(runtime, 'func stampHydraUserTurn(')
    if stamp_user is None:
        failures.append('could not extract ThreadRuntime.stampHydraUserTurn(); update the extraction marker')
    elif 'hydraClosedJobRefused = false' not in stamp_user:
        failures.append('stampHydraUserTurn() must reset hydraClosedJobRefused = false')


def check_thread_runtime_hydra(runtime_hydra, failures):
    for name in (
        'cancelHydraBackgroundSettle',
        'scheduleHydraSettleAfterBackgroundTasks',
        'prepareBackgroundHydraStamp',
        'stampBackgroundHydraTurn',
        'awaitPendingHydraBackgroundStamp',
    ):
        if function_body(runtime_hydra, f'func {name}(') is None:
            failures.append(f'ThreadRuntime+Hydra.swift is missing func {name}(')

    # Item 3: synchronous preparation split out of stampBackgroundHydraTurn for non-user turns.
    prepare_bg = function_body(runtime_hydra, 'func prepareBackgroundHydraStamp(')
    if prepare_bg is not None:
        for token in (
            'cancelHydraBackgroundSettle()',
            'hydraBackgroundStampTask?.cancel()',
            'hydraBackgroundStampTask = nil',
            'openHydraJob',
            'app.hydraIsOn(thread)',
            'hydraClosedJobRefused = false',
            'hydraLedgerTurn = .request',
        ):
            if token not in prepare_bg:
                failures.append(f'prepareBackgroundHydraStamp() must include {token}')
        if 'userAuthored: true' in prepare_bg:
            failures.append('prepareBackgroundHydraStamp() must never pass userAuthored: true')
        begin_calls = re.findall(r'hydraBudget\.beginTurn\([^)]*\)', prepare_bg)
        if not begin_calls:
            failures.append('prepareBackgroundHydraStamp() must call hydraBudget.beginTurn(userAuthored: false)')
        elif any(not re.search(r'userAuthored:\s*false', call) for call in begin_calls):
            failures.append('prepareBackgroundHydraStamp() must only call hydraBudget.beginTurn(userAuthored: false)')

    stamp_bg = function_body(runtime_hydra, 'func stampBackgroundHydraTurn(')
    if stamp_bg is not None:
        if 'prepareBackgroundHydraStamp(' not in stamp_bg:
            failures.append('stampBackgroundHydraTurn() must delegate preparation to prepareBackgroundHydraStamp(')
        if 'app.beginHydraJob(' not in stamp_bg:
            failures.append('stampBackgroundHydraTurn() must call app.beginHydraJob when a new job is needed')
        if 'userAuthored: true' in stamp_bg:
            failures.append('stampBackgroundHydraTurn() must never pass userAuthored: true')


def check_app_model_hydra2(hydra2, failures):
    settle = function_body(hydra2, 'func settleHydraJob(')
    if settle is None:
        failures.append('could not extract AppModel.settleHydraJob(); update the extraction marker')
        return
    review_pos = settle.find('reviewHydraJob(')
    if review_pos < 0:
        failures.append('could not locate reviewHydraJob( in settleHydraJob()')
        return
    close_pos = settle.find('$0.finishedAt = .now', review_pos)
    if close_pos < 0:
        failures.append('could not locate $0.finishedAt = .now after reviewHydraJob( in settleHydraJob()')
        return

    before_review = settle[:review_pos]
    if not any('!runtime.hydraHasOutstandingWork' in cond for cond in guard_conditions(before_review)):
        failures.append('settleHydraJob() must guard !runtime.hydraHasOutstandingWork before reviewHydraJob')

    between_review_and_close = settle[review_pos:close_pos]
    if not any('!runtime.hydraHasOutstandingWork' in cond for cond in guard_conditions(between_review_and_close)):
        failures.append('settleHydraJob() must guard !runtime.hydraHasOutstandingWork after reviewHydraJob and before closing the job')


HOLD_NOTE = 'This Hydra job wrapped up while background tasks are still running: %@.'


def stored_var_line(text, name):
    """The declaration line of a stored `var name`, or None (a computed one has a brace)."""
    pattern = re.compile(r'(?:@\w+\s+)*(?:private(?:\(set\))?\s+)?var\s+' + re.escape(name) + r'\b')
    for line in text.splitlines():
        stripped = line.strip()
        if pattern.match(stripped):
            return None if '{' in stripped else stripped
    return None


def last_if_condition(text, pos):
    """The condition of the nearest `if` opened before pos, up to its brace."""
    starts = [match.start() for match in re.finditer(r'\bif\b', text[:pos])]
    if not starts:
        return ''
    brace = text.find('{', starts[-1])
    return text[starts[-1]:brace] if 0 <= brace <= pos else text[starts[-1]:pos]


def check_background_hold(runtime, runtime_hydra, failures):
    """A never-ending background task (a dev server, tail -f) must not hold a job open for good."""
    if not re.search(
        r'static\s+let\s+hydraBackgroundHoldLimit\s*:\s*Duration\s*=\s*\.seconds\(\s*(?:30\s*\*\s*60|1800)\s*\)',
        runtime_hydra,
    ):
        failures.append('ThreadRuntime+Hydra.swift must declare static let hydraBackgroundHoldLimit: Duration = .seconds(30 * 60)')

    hold_task = stored_var_line(runtime, 'hydraBackgroundHoldTask')
    settle_cancel = function_body(runtime_hydra, 'func cancelHydraBackgroundSettle()')
    if hold_task is None or 'Task<' not in hold_task:
        failures.append(
            'ThreadRuntime must keep the background hold timer in a stored hydraBackgroundHoldTask: Task, '
            'apart from hydraBackgroundSettleTask'
        )
    elif settle_cancel is None or 'hydraBackgroundHold' in settle_cancel:
        failures.append(
            'cancelHydraBackgroundSettle() must leave hydraBackgroundHoldTask alone: '
            'every .backgroundTasks change cancels the settle task'
        )
    expired_job = stored_var_line(runtime, 'hydraBackgroundHoldExpiredJob')
    if expired_job is None or 'UUID?' not in expired_job:
        failures.append('ThreadRuntime must store which job\'s hold ran out in hydraBackgroundHoldExpiredJob: UUID?')
    expired = function_body(runtime_hydra, 'var hydraBackgroundHoldExpired: Bool')
    if expired is None or not re.search(
        r'hydraBackgroundHoldExpiredJob\s*==\s*hydraJobID|hydraJobID\s*==\s*hydraBackgroundHoldExpiredJob', expired
    ):
        failures.append(
            'ThreadRuntime+Hydra.swift must derive var hydraBackgroundHoldExpired: Bool from the current job '
            '(hydraBackgroundHoldExpiredJob == hydraJobID): a hold runs out for one job, not for the lead'
        )

    outstanding = function_body(runtime, 'var hydraHasOutstandingWork: Bool')
    if outstanding is not None and not re.search(
        r'!backgroundTasks\.isEmpty\s*&&\s*!hydraBackgroundHoldExpired|!hydraBackgroundHoldExpired\s*&&\s*!backgroundTasks\.isEmpty',
        outstanding,
    ):
        failures.append(
            'hydraHasOutstandingWork must stop counting background tasks once their hold ran out '
            '(!backgroundTasks.isEmpty && !hydraBackgroundHoldExpired)'
        )

    only_background = function_body(runtime_hydra, 'var hydraHeldOnlyByBackgroundTasks: Bool')
    if only_background is None:
        failures.append('ThreadRuntime+Hydra.swift is missing var hydraHeldOnlyByBackgroundTasks: Bool')
    else:
        covered = only_background
        if '!hydraHasHeadWork' in only_background:
            covered += function_body(runtime, 'var hydraHasHeadWork: Bool') or ''
        for token in ('!backgroundTasks.isEmpty', '!opensTurnAfterFinish', 'hydraPendingReports.isEmpty',
                      'hydraBatches.isEmpty', 'hydraWaiting.isEmpty'):
            if token not in covered:
                failures.append(f'hydraHeldOnlyByBackgroundTasks must check {token}: background tasks must be the only outstanding work')

    hold = function_body(runtime_hydra, 'func holdHydraJobForBackgroundTasks(')
    if hold is None:
        failures.append('ThreadRuntime+Hydra.swift is missing func holdHydraJobForBackgroundTasks(')
    else:
        task_pos = hold.find('hydraBackgroundHoldTask = Task')
        if task_pos < 0:
            failures.append('holdHydraJobForBackgroundTasks() must keep its timer in hydraBackgroundHoldTask')
        else:
            start_guards = guard_conditions(hold[:task_pos])
            for token in ('thread.hydra == nil', 'openHydraJob(of: threadID)?.id == jobID',
                          'runningHydraHeads(of: threadID) == 0', 'hydraHeldOnlyByBackgroundTasks',
                          'hydraBackgroundHoldExpiredJob != jobID'):
                if not any(token in cond for cond in start_guards):
                    failures.append(f'holdHydraJobForBackgroundTasks() must guard {token} before starting the hold')
            timer = hold[task_pos:]
            sleep = re.search(r'Task\.sleep\(\s*for:\s*(?:ThreadRuntime|Self)\.hydraBackgroundHoldLimit\s*\)', timer)
            expired_pos = timer.find('hydraBackgroundHoldExpiredJob = jobID')
            note = re.search(
                r'appendHydraNote\(\s*String\(\s*format:\s*Chrome\.localized\(\s*"' + re.escape(HOLD_NOTE)
                + r'"\s*\)\s*,\s*backgroundTasks\.joined\(separator:\s*", "\)\s*\)\s*\)',
                timer,
            )
            settle = re.search(r'await\s+app\.settleHydraJob\(\s*of:\s*threadID\s*,\s*ending:', timer)
            if sleep is None:
                failures.append('holdHydraJobForBackgroundTasks() must wait Task.sleep(for: ThreadRuntime.hydraBackgroundHoldLimit)')
            elif expired_pos > sleep.end():
                fire_guards = guard_conditions(timer[sleep.end():expired_pos])
                for token in ('phase == .idle', 'openHydraJob(of: threadID)?.id == jobID',
                              'runningHydraHeads(of: threadID) == 0', 'hydraHeldOnlyByBackgroundTasks'):
                    if not any(token in cond for cond in fire_guards):
                        failures.append(f'holdHydraJobForBackgroundTasks() must re-check {token} when the hold runs out')
            if expired_pos < 0 or note is None or settle is None or not (expired_pos < note.start() < settle.start()):
                failures.append(
                    'when the hold runs out, holdHydraJobForBackgroundTasks() must set hydraBackgroundHoldExpiredJob = jobID, '
                    f'appendHydraNote(String(format: Chrome.localized("{HOLD_NOTE}"), backgroundTasks.joined(separator: ", "))), '
                    'then await app.settleHydraJob(of: threadID, ending: ...), in that order'
                )

    cancel_hold = function_body(runtime_hydra, 'func cancelHydraBackgroundHold()')
    if cancel_hold is None:
        failures.append('ThreadRuntime+Hydra.swift is missing func cancelHydraBackgroundHold()')
    else:
        for token in ('hydraBackgroundHoldTask?.cancel()', 'hydraBackgroundHoldTask = nil'):
            if token not in cancel_hold:
                failures.append(f'cancelHydraBackgroundHold() must clear the timer ({token})')
        if 'hydraBackgroundHoldExpired' in cancel_hold:
            failures.append(
                'cancelHydraBackgroundHold() must leave hydraBackgroundHoldExpiredJob alone: the review a run-out '
                'hold starts is a new turn of the same job and must not hold it for another 30 minutes'
            )

    turn_id = function_body(runtime, 'var currentTurnID: UUID?')
    if turn_id is None:
        failures.append('could not extract ThreadRuntime.currentTurnID; update the extraction marker')
    elif 'cancelHydraBackgroundHold()' not in turn_id:
        failures.append('a new turn must clear the hold: currentTurnID didSet must call cancelHydraBackgroundHold()')
    tasks_property = function_body(runtime, 'var backgroundTasks: [String] = []')
    if tasks_property is None:
        failures.append('could not extract ThreadRuntime.backgroundTasks; update the extraction marker')
    elif not re.search(r'if\s+backgroundTasks\.isEmpty\s*\{\s*cancelHydraBackgroundHold\(\)\s*\}', tasks_property):
        failures.append('backgroundTasks didSet must call cancelHydraBackgroundHold() once the list is empty')
    release = function_body(runtime, 'func releaseSession(stop: Bool)')
    if release is not None and 'cancelHydraBackgroundHold()' not in release:
        failures.append('releaseSession(stop:) must call cancelHydraBackgroundHold()')

    finalize = function_body(runtime, 'func finalizeTurn(')
    if finalize is not None:
        settle_pos = finalize.find('app.settleHydraJob(')
        if settle_pos < 0 or not re.search(
            r'\}\s*else\s+if\s+!continues\s*\{\s*holdHydraJobForBackgroundTasks\(', finalize[settle_pos:]
        ):
            failures.append(
                'finalizeTurn() must hold the job for its background tasks when it cannot settle it '
                '(} else if !continues { holdHydraJobForBackgroundTasks(...) })'
            )


def check_finalize_block_resolution(runtime_code, failures):
    """The finished turn's delegation block is settled once before the chain when Claude opened a turn
    meanwhile or Return sent a message as it finished, by how the provider ended the turn: a completed
    reply's heads go out and any other reply's block goes, then the chain replays or drains as usual.
    A refusal that the spawn leads to waits out the turn Return sent instead of taking the lead first."""
    finalize = declaration(runtime_code, 'func finalizeTurn(', 'ThreadRuntime.finalizeTurn()', failures)
    if finalize is not None:
        check_finalize_head(finalize, failures)
    # Item 7: refuseBlock must defer refusals when pendingSend != nil or opensTurnAfterFinish.
    refuse = declaration(runtime_code, 'func refuseBlock(', 'ThreadRuntime.refuseBlock()', failures)
    if refuse is not None:
        deferral = re.search(
            r'(?:if (?:pendingSend!=nil\|\|opensTurnAfterFinish|opensTurnAfterFinish\|\|pendingSend!=nil)\{|'
            r'guard pendingSend==nil,!opensTurnAfterFinish else\{)deferredRefusals\.append\(message\);?return\.none\}',
            refuse,
        )
        start = find_code(refuse, 'startRefusalTurn(message)')
        if deferral is None or start < 0 or deferral.start() > start:
            failures.append(
                'refuseBlock() must hold a refusal back while a message Return sent or a background turn '
                'is waiting (if pendingSend != nil || opensTurnAfterFinish { deferredRefusals.append(message); '
                'return .none }) before startRefusalTurn(message)'
            )


def check_finalize_head(finalize, failures):
    """finalizeTurn() from the archived guard to the chain: see check_finalize_block_resolution()."""
    archived = find_code(finalize, 'guard thread?.isArchived != true else {')
    chain = find_code(finalize, 'if replayBackgroundTurn() {')
    drain = find_code(finalize, 'continues = drainPendingSend()')
    if archived < 0 or chain < 0 or drain < 0 or chain > drain:
        failures.append(
            'could not locate the archived guard, if replayBackgroundTurn() { and continues = drainPendingSend() '
            'in finalizeTurn(); update the markers'
        )
        return
    archived_end = find_matching_brace(finalize, finalize.find('{', archived))
    if archived_end < 0 or archived_end > chain:
        failures.append('could not close the archived guard before the finalize chain in finalizeTurn(); update the markers')
        return
    head = finalize[archived_end + 1:chain]
    flag = re.search(
        r'let (\w+)=(?:pendingSend!=nil\|\|opensTurnAfterFinish|opensTurnAfterFinish\|\|pendingSend!=nil)(?!\w)', head
    )

    def settled(condition):
        """Whether an if-condition covers both ways the block is settled before the chain."""
        if flag is not None and re.search(r'(?<![\w!])' + re.escape(flag.group(1)) + r'(?!\w)', condition):
            return True
        return 'pendingSend!=nil' in condition and 'opensTurnAfterFinish' in condition

    if re.search(r'\.completed\?\.interrupted:', head):
        failures.append(
            'finalizeTurn() must settle the finished turn\'s block by how the provider ended the turn: no '
            'status == .completed ? .interrupted before the chain (Return must not discard a completed delegation)'
        )
    spawns = list(re.finditer(r'spawnDelegatedHeads\(for:turnID,ledgerTurn:finishedLedgerTurn\)', head))
    spawn_condition = last_if_condition(head, spawns[0].start()) if len(spawns) == 1 else ''
    if not settled(spawn_condition) or 'status==.completed' not in spawn_condition:
        failures.append(
            'finalizeTurn() must send a completed reply\'s heads out once before the chain whenever the block is '
            'settled there, a message Return sent included '
            '(if <settled>, status == .completed { _ = spawnDelegatedHeads(for: turnID, ledgerTurn: finishedLedgerTurn) })'
        )
    drops = list(re.finditer(r'dropDelegationBlock\(for:turnID,status:([^()]*)\)', head))
    for drop in drops:
        condition = last_if_condition(head, drop.start())
        if (drop.group(1) != 'status' or not settled(condition) or 'status==.completed' in condition
                or (spawns and drop.start() < spawns[0].start())):
            failures.append(
                'finalizeTurn() must drop a settled block only after its completed branch, with the turn\'s own '
                'status (} else if <settled> { dropDelegationBlock(for: turnID, status: status) })'
            )
            break
    if not drops:
        failures.append(
            'finalizeTurn() must drop a settled block that did not complete before the chain '
            '(} else if <settled> { dropDelegationBlock(for: turnID, status: status) })'
        )

    chain_part = finalize[chain:]
    chain_spawns = list(re.finditer(r'spawnDelegatedHeads\(', chain_part))
    if flag is None:
        failures.append(
            'finalizeTurn() must record before the chain whether the block was already settled '
            '(let <flag> = pendingSend != nil || opensTurnAfterFinish)'
        )
    elif len(chain_spawns) != 1 or ('!' + flag.group(1)) not in last_if_condition(chain_part, chain_spawns[0].start()):
        failures.append(
            f'the chain\'s spawnDelegatedHeads(...) must be skipped once the block was settled (!{flag.group(1)}), '
            'so no turn sends its heads out twice'
        )

    # Item 7: settledDelegation from the settled block must set continues = true after the chain.
    settled_decl = re.search(r'var (\w+)=DelegationOutcome\.none', head)
    settled_name = settled_decl.group(1) if settled_decl else None
    settled_assigned = settled_name is not None and bool(
        re.search(
            r'(?<!\w)' + re.escape(settled_name) + r'=spawnDelegatedHeads\(for:turnID,ledgerTurn:finishedLedgerTurn\)',
            head,
        )
    )
    drain_in_chain = find_code(chain_part, 'continues = drainPendingSend()')
    turn_finished = find_code(chain_part, 'app?.turnFinished(')
    if settled_name is None or not settled_assigned:
        failures.append(
            'finalizeTurn() must capture the settled block outcome in a local '
            '(var settledDelegation = DelegationOutcome.none; settledDelegation = spawnDelegatedHeads(...))'
        )
    elif drain_in_chain < 0 or turn_finished < 0 or drain_in_chain >= turn_finished:
        failures.append('could not locate drainPendingSend() and app?.turnFinished( in finalizeTurn(); update the markers')
    elif not re.search(
        r'if ' + re.escape(settled_name) + r'!=\.none\{continues=true\}',
        chain_part[drain_in_chain:turn_finished],
    ):
        failures.append(
            'finalizeTurn() must set continues = true after the chain when the settled block went out '
            '(if settledDelegation != .none { continues = true }) so a local slash command does not sound finished'
        )


def check_begin_hydra_job(hydra2, failures):
    """A cancelled or raced background stamp must not append a second open job."""
    begin = function_body(hydra2, 'func beginHydraJob(')
    if begin is None:
        failures.append('could not extract AppModel.beginHydraJob(); update the extraction marker')
        return
    append = re.search(r'hydraJobs\.append\(\s*job\s*\)', begin)
    awaits = [match.start() for match in re.finditer(r'\bawait\b', begin)]
    if append is None or not awaits or awaits[-1] > append.start():
        failures.append('could not locate the git awaits before hydraJobs.append(job) in beginHydraJob(); update the markers')
        return
    after_reads = begin[awaits[-1]:append.start()]
    if not re.search(
        r'guard\s+!Task\.isCancelled\s+else\s*\{\s*return\s+nil\s*\}|if\s+Task\.isCancelled\s*\{\s*return\s+nil\s*\}',
        after_reads,
    ):
        failures.append('beginHydraJob() must return nil when cancelled during its git reads, before appending the job')
    if not re.search(r'if\s+let\s+(\w+)\s*=\s*openHydraJob\(of:\s*leadID\)\s*\{\s*return\s+\1\.id\s*\}', after_reads):
        failures.append(
            'beginHydraJob() must re-check openHydraJob(of: leadID) after its git reads and return its id '
            'instead of appending a second open job'
        )


def check_internal_turn_stamps(runtime_code, turns_code, failures):
    """Only the user's own words join the open job as a follow-up or open one as its request. A turn
    Tivano started (an auto-continuation, a scheduled limit resume, a queued automatic prompt, a lost
    background task's wake) takes the background stamp and waits for it, all behind one helper."""
    start = declaration(runtime_code, 'func startTurn(', 'ThreadRuntime.startTurn()', failures)
    if start is not None:
        if (len(re.findall(r'(?<!\w)stampHydraTurn\(', start)) != 1
                or not re.search(r'await stampHydraTurn\([^()]*userAuthored:userInitiated\)', start)):
            failures.append('startTurn() must stamp its turn through one await stampHydraTurn(..., userAuthored: userInitiated)')
        if re.search(r'(?<!\w)(?:stampHydraUserTurn|stampBackgroundHydraTurn)\(', start):
            failures.append(
                'startTurn() must leave the choice of stamp to stampHydraTurn(): a direct stampHydraUserTurn( '
                'makes an internal turn\'s prompt a follow-up from the user'
            )
    helper = declaration(turns_code, 'func stampHydraTurn(', 'ThreadRuntime.stampHydraTurn()', failures)
    if helper is None:
        return
    guards = guard_conditions(helper)
    if not guards or not all(token in guards[0] for token in ('hydraHeads==nil', '!hydraBrief', 'thread.hydra==nil')):
        failures.append(
            'stampHydraTurn() must first leave head reports, reviews, refusals, briefs and heads\' own turns unstamped '
            '(guard hydraHeads == nil, !hydraBrief, thread.hydra == nil else { return })'
        )
    user_branch = background_branch = None
    for condition, then_body, else_body in parse_if_else_blocks(helper):
        if condition == 'userAuthored':
            user_branch, background_branch = then_body, else_body
        elif condition == '!userAuthored':
            user_branch, background_branch = else_body, then_body
    # Item 3: internal turns must prepare synchronously and await beginHydraJob directly,
    # never through hydraBackgroundStampTask (which releaseSession cancels).
    bg = background_branch or ''
    prepared = re.search(r'(?<!\w)prepareBackgroundHydraStamp\(app:app,thread:thread,turnID:turnID\)', bg)
    direct_begin = re.search(r'let (\w+)=await app\.beginHydraJob\(', bg)
    begin_args = call_arguments(bg, 'beginHydraJob') or ''
    assigned_if_owned = direct_begin is not None and bool(
        re.search(r'if currentTurnID==turnID\{hydraJobID=' + re.escape(direct_begin.group(1)) + r'\}', bg[direct_begin.end():])
    )
    if (not user_branch or 'stampHydraUserTurn(' not in user_branch or 'stampBackgroundHydraTurn(' in user_branch
            or prepared is None or direct_begin is None or direct_begin.start() < prepared.end()
            or 'ownedByTurn:{self.currentTurnID==turnID}' not in begin_args
            or not assigned_if_owned
            or 'stampHydraUserTurn(' in bg
            or 'stampBackgroundHydraTurn(' in bg
            or 'awaitPendingHydraBackgroundStamp(' in bg
            or 'hydraBackgroundStampTask' in bg):
        failures.append(
            'stampHydraTurn() must give a user-authored turn stampHydraUserTurn(...) and any other turn '
            'prepareBackgroundHydraStamp(...) then await app.beginHydraJob(..., ownedByTurn: { self.currentTurnID == turnID }) '
            'directly (never via cancellable hydraBackgroundStampTask), assigning hydraJobID only if currentTurnID == turnID'
        )


def check_settle_carried(runtime_code, runtime_hydra_code, turns_code, failures):
    """Letting the session go or a revert must not cancel the only settle left: the settle is recorded
    while it waits, carried across releaseSession(stop:), kept through a revert and run once it is done."""
    cancel = declaration(runtime_hydra_code, 'func cancelHydraBackgroundSettle()',
                         'ThreadRuntime.cancelHydraBackgroundSettle()', failures)
    if cancel is not None and find_code(cancel, 'hydraLifecycle.pendingSettle = nil') < 0:
        failures.append('cancelHydraBackgroundSettle() must drop the settle\'s record with it (hydraLifecycle.pendingSettle = nil)')

    schedule = declaration(runtime_hydra_code, 'func scheduleHydraSettleAfterBackgroundTasks(',
                           'ThreadRuntime.scheduleHydraSettleAfterBackgroundTasks()', failures)
    if schedule is not None:
        record = re.search(r'(?<!\w)hydraLifecycle\.pendingSettle=[\w.]*PendingSettle\(ending:ending\)', schedule)
        task_start = find_code(schedule, 'hydraBackgroundSettleTask = Task')
        task = block_from(schedule, task_start) if task_start >= 0 else None
        if record is None or task is None or record.start() > task_start:
            failures.append(
                'scheduleHydraSettleAfterBackgroundTasks() must record the settle and its ending before starting it '
                '(hydraLifecycle.pendingSettle = HydraLifecycleState.PendingSettle(ending: ending) before '
                'hydraBackgroundSettleTask = Task)'
            )
        if task is not None:
            cleared = find_code(task, 'hydraBackgroundSettleTask = nil')
            reverting = find_code(task, 'guard !isReverting else { return }')
            dropped = find_code(task, 'hydraLifecycle.pendingSettle = nil')
            settle = find_code(task, 'await app.settleHydraJob(')
            if not 0 <= cleared < reverting < dropped < settle:
                failures.append(
                    'the settle task must clear hydraBackgroundSettleTask, keep its record while a revert runs '
                    '(guard !isReverting else { return }) and drop the record only then, before await app.settleHydraJob(...)'
                )
            if '[weak self]' in task or find_code(task, 'existingRuntime(for: threadID)') < 0:
                failures.append(
                    'the settle task must hold its runtime strongly and settle unless another runtime took the thread '
                    '(no [weak self]; app.existingRuntime(for: threadID)): an idle runtime let go after its session '
                    'still closes its job'
                )

    release = declaration(runtime_code, 'func releaseSession(stop: Bool)', 'ThreadRuntime.releaseSession(stop:)', failures)
    if release is not None:
        carried = re.search(r'let (\w+)=hydraLifecycle\.pendingSettle(?![\w.])', release)
        cancel_call = find_code(release, 'cancelHydraBackgroundSettle()')
        rescheduled = carried is not None and cancel_call >= 0 and re.search(
            r'scheduleHydraSettleAfterBackgroundTasks\(delay:\.zero,ending:' + re.escape(carried.group(1)) + r'\.ending\)',
            release[cancel_call:],
        )
        if carried is None or cancel_call < 0 or carried.start() > cancel_call or not rescheduled:
            failures.append(
                'releaseSession(stop:) must carry a waiting settle across the release: read hydraLifecycle.pendingSettle '
                'before cancelHydraBackgroundSettle(), then scheduleHydraSettleAfterBackgroundTasks(delay: .zero, '
                'ending: <carried>.ending)'
            )

    revert = declaration(runtime_code, 'func revert(to turnID: UUID, restoreFiles: Bool)',
                         'ThreadRuntime.revert(to:restoreFiles:)', failures)
    if revert is not None:
        resumes = False
        for match in re.finditer(r'(?<!\w)defer\{', revert):
            block = block_from(revert, match.start()) or ''
            if 0 <= find_code(block, 'isReverting = false') < find_code(block, 'resumeHydraSettleAfterRevert()'):
                resumes = True
        if not resumes:
            failures.append(
                'revert(to:restoreFiles:) must run the settle it held back once it is done '
                '(defer { isReverting = false; resumeHydraSettleAfterRevert() })'
            )

    resume = declaration(turns_code, 'func resumeHydraSettleAfterRevert()',
                         'ThreadRuntime.resumeHydraSettleAfterRevert()', failures)
    if resume is not None:
        pending = re.search(r'let (\w+)=hydraLifecycle\.pendingSettle(?![\w.])', resume)
        if (pending is None
                or not any('hydraBackgroundSettleTask==nil' in condition for condition in guard_conditions(resume))
                or not re.search(r'scheduleHydraSettleAfterBackgroundTasks\(delay:\.zero,ending:'
                                 + re.escape(pending.group(1)) + r'\.ending\)', resume)):
            failures.append(
                'resumeHydraSettleAfterRevert() must schedule the recorded settle when none is scheduled '
                '(guard let pending = hydraLifecycle.pendingSettle, hydraBackgroundSettleTask == nil; '
                'scheduleHydraSettleAfterBackgroundTasks(delay: .zero, ending: pending.ending))'
            )


def check_job_ownership(runtime_code, runtime_hydra_code, hydra2_code, failures):
    """A turn stopped while its job was being created appends none, and the background stamp stays
    cancellable while the finalizer waits for it."""
    begin = declaration(hydra2_code, 'func beginHydraJob(', 'AppModel.beginHydraJob()', failures)
    if begin is not None:
        append = re.search(r'hydraJobs\.append\(job\)', begin)
        owned = re.search(r'guard ownedByTurn\?\(\)\?\?true else\{return nil\}', begin)
        waits = [match.end() for match in re.finditer(r'(?<!\w)await(?!\w)', begin)]
        rechecks = [match.end() for match in re.finditer(r'if let (\w+)=openHydraJob\(of:leadID\)\{return \1\.id\}', begin)]
        if ('ownedByTurn:(()->Bool)?' not in begin or append is None or owned is None
                or owned.start() < max(waits + rechecks + [0]) or owned.end() > append.start()):
            failures.append(
                'beginHydraJob() must take ownedByTurn: (() -> Bool)? and check it after its git reads and the '
                'open-job re-check, right before appending (guard ownedByTurn?() ?? true else { return nil })'
            )
    owners = (
        (runtime_code, 'func stampHydraUserTurn(', 'stampHydraUserTurn()', ('currentTurnID==turnID',),
         'ownedByTurn: { self.currentTurnID == turnID }'),
        (runtime_hydra_code, 'func stampBackgroundHydraTurn(', 'stampBackgroundHydraTurn()',
         ('currentTurnID==turnID', 'finishingTurnID==turnID'),
         'ownedByTurn: { self?.currentTurnID == turnID || self?.finishingTurnID == turnID }'),
    )
    for code, marker, owner, tokens, example in owners:
        body = declaration(code, marker, 'ThreadRuntime.' + owner, failures)
        if body is None:
            continue
        closure = re.search(r'ownedByTurn:\{([^{}]*)\}', call_arguments(body, 'beginHydraJob') or '')
        if closure is None or not all(token in closure.group(1) for token in tokens):
            failures.append(f'{owner} must let beginHydraJob() check the turn still owns the lead ({example})')

    wait = declaration(runtime_hydra_code, 'func awaitPendingHydraBackgroundStamp()',
                       'ThreadRuntime.awaitPendingHydraBackgroundStamp()', failures)
    if wait is not None:
        bound = re.search(r'let (\w+)=hydraBackgroundStampTask(?![\w.?])', wait)
        name = re.escape(bound.group(1)) if bound else r'\w+'
        awaited = re.search(r'await ' + name + r'\.value', wait)
        cleared = find_code(wait, 'hydraBackgroundStampTask = nil')
        own_clear = re.search(
            r'if (?:hydraBackgroundStampTask==' + name + r'|' + name + r'==hydraBackgroundStampTask)'
            r'\{hydraBackgroundStampTask=nil\}',
            wait,
        )
        if (bound is None or awaited is None or 0 <= cleared < awaited.start()
                or own_clear is None or own_clear.start() < awaited.end()):
            failures.append(
                'awaitPendingHydraBackgroundStamp() must leave the stamp in hydraBackgroundStampTask while it waits, '
                'so letting the session go still cancels it, and clear only that same task afterwards '
                '(await task.value, then if hydraBackgroundStampTask == task { hydraBackgroundStampTask = nil })'
            )


def check_single_review(review_code, hydra2_code, turns_code, failures):
    """A hold running out and a second settle must not start two reviews: the review is claimed before
    its first wait and given back on every way out, and the job is re-checked after the checkout reads."""
    review = declaration(review_code, 'func reviewHydraJob(', 'AppModel.reviewHydraJob()', failures)
    if review is not None:
        claim_guard = re.search(r'guard runtime\.claimHydraReview\(\)else\{return\.pending\}', review)
        give_back = re.search(r'defer\{runtime\.releaseHydraReviewClaim\(\)\}', review)
        first_wait = re.search(r'(?<!\w)await(?!\w)', review)
        if (claim_guard is None or give_back is None or first_wait is None
                or not claim_guard.end() <= give_back.start() < first_wait.start()
                or re.search(r'(?<!\w)return(?!\w)', review[claim_guard.end():give_back.start()])):
            failures.append(
                'reviewHydraJob() must claim the review before its first wait and give it back on every way out '
                '(guard runtime.claimHydraReview() else { return .pending } then defer { runtime.releaseHydraReviewClaim() })'
            )
        running = re.search(r'runtime\.hydraReviewRunning=(?!=)', review)
        reads = [match.end() for match in re.finditer(r'isRepository\(\)', review[:running.start()])] if running else []
        if not reads or not any(
            'openHydraJob(of:leadID)' in condition and '.id==jobID' in condition and '.ending==nil' in condition
            for condition in guard_conditions(review[reads[-1]:running.start()])
        ):
            failures.append(
                'reviewHydraJob() must re-check the job is still open between its checkout reads and '
                'runtime.hydraReviewRunning = ... (guard let job = openHydraJob(of: leadID), job.id == jobID, '
                'job.ending == nil, ... else { return .skipped })'
            )

    settle = declaration(hydra2_code, 'func settleHydraJob(', 'AppModel.settleHydraJob()', failures)
    if settle is not None:
        review_call = settle.find('reviewHydraJob(')
        if review_call < 0 or not any('!runtime.hydraReviewClaimed' in condition
                                      for condition in guard_conditions(settle[:review_call])):
            failures.append(
                'settleHydraJob() must leave a review another settle claimed to that settle '
                '(guard ..., !runtime.hydraReviewClaimed else { return } before reviewHydraJob)'
            )

    claim = declaration(turns_code, 'func claimHydraReview()', 'ThreadRuntime.claimHydraReview()', failures)
    if claim is not None:
        taken = re.search(r'guard!hydraLifecycle\.reviewClaimed else\{return false\}', claim)
        if taken is None or find_code(claim, 'hydraLifecycle.reviewClaimed = true') < taken.end():
            failures.append(
                'claimHydraReview() must refuse a claimed review and claim a free one '
                '(guard !hydraLifecycle.reviewClaimed else { return false }; hydraLifecycle.reviewClaimed = true)'
            )
    give = declaration(turns_code, 'func releaseHydraReviewClaim()', 'ThreadRuntime.releaseHydraReviewClaim()', failures)
    if give is not None and find_code(give, 'hydraLifecycle.reviewClaimed = false') < 0:
        failures.append('releaseHydraReviewClaim() must give the claim back (hydraLifecycle.reviewClaimed = false)')
    claimed = declaration(turns_code, 'var hydraReviewClaimed: Bool', 'ThreadRuntime.hydraReviewClaimed', failures)
    if claimed is not None and find_code(claimed, 'hydraLifecycle.reviewClaimed') < 0:
        failures.append('hydraReviewClaimed must read the claim (hydraLifecycle.reviewClaimed)')


def check_stopped_tasks_reported(runtime_code, turns_code, app_hydra_code, failures):
    """Background commands a stop killed with a head's turn reach its lead in the head's report, even when
    the interrupt watchdog let the session go, emptying backgroundTasks, before the turn was finalized."""
    release = declaration(runtime_code, 'func releaseSession(stop: Bool)', 'ThreadRuntime.releaseSession(stop:)', failures)
    if release is not None:
        stopped = re.search(r'(?<!\w)if stoppedTasks\{', release)
        block = block_from(release, stopped.start()) if stopped else None
        emptied = find_code(release, 'backgroundTasks = []')
        if block is None or 'noteBackgroundTasksStopped(backgroundTasks)' not in block or emptied < stopped.end():
            failures.append(
                'releaseSession(stop:) must note the commands a stop killed before emptying the list '
                '(if stoppedTasks { ... noteBackgroundTasksStopped(backgroundTasks) } before backgroundTasks = [])'
            )
    note = declaration(turns_code, 'func noteBackgroundTasksStopped(', 'ThreadRuntime.noteBackgroundTasksStopped()', failures)
    if note is not None:
        keyed = any(re.search(r'let \w+=currentTurnID\?\?finishingTurnID', condition) for condition in guard_conditions(note))
        if not keyed or find_code(note, 'hydraLifecycle.stoppedTasks.append(') < 0:
            failures.append(
                'noteBackgroundTasksStopped() must keep the names with the turn running or being finalized '
                '(let turnID = currentTurnID ?? finishingTurnID; hydraLifecycle.stoppedTasks.append(...))'
            )
    take = declaration(turns_code, 'func takeBackgroundTasksStopped()', 'ThreadRuntime.takeBackgroundTasksStopped()', failures)
    if take is not None and find_code(take, 'hydraLifecycle.stoppedTasks.removeAll()') < 0:
        failures.append('takeBackgroundTasksStopped() must hand the names over once (hydraLifecycle.stoppedTasks.removeAll())')
    finished = declaration(app_hydra_code, 'func hydraHeadTurnFinished(', 'AppModel.hydraHeadTurnFinished()', failures)
    if finished is not None:
        taken = re.search(r'let (\w+)=headRuntime\??\.takeBackgroundTasksStopped\(\)', finished)
        stop = finished.find('stopHeadSessionAfterProviderHistory()')
        assignments = list(re.finditer(r'(?<!\w)stoppedBackgroundTasks=(?!=)', finished))
        reported = taken is not None and all(
            re.compile(re.escape(taken.group(1)) + r'(?!\w)').match(finished, match.end()) for match in assignments
        )
        if taken is None or stop < taken.start() or not assignments or not reported:
            failures.append(
                'hydraHeadTurnFinished() must take the commands a stop already killed with the turn before stopping '
                'the session and report them in both branches (let stopped = headRuntime?.takeBackgroundTasksStopped() '
                '?? []; stoppedBackgroundTasks = stopped + ...)'
            )


def check_hydra_prompts(prompts, failures):
    refusal = extract_swift_string_constant(prompts, 'v2ClosedJobRefusal')
    if refusal is None:
        failures.append('HydraPrompts+V2.swift is missing static let v2ClosedJobRefusal string literal')
        return
    lines = [line.strip() for line in refusal.splitlines() if line.strip()]
    expected_first = 'No heads went out: this Hydra job is no longer open.'
    if not lines or lines[0] != expected_first:
        failures.append(f'v2ClosedJobRefusal first line must be {expected_first!r}')
        return
    if len(lines) < 2:
        failures.append('v2ClosedJobRefusal must include a second line explaining that resending cannot open a job and will be dropped')
        return
    second = lines[1].lower()
    mentions_block = bool(re.search(r'\b(?:blocks?|hydra|delegat\w*)\b', second))
    mentions_retry = bool(re.search(r'\b(?:again|another|resend\w*|further|repeat\w*|more)\b', second))
    mentions_no_open = bool(
        re.search(r"\b(?:cannot|can't|will not|won't|does not|doesn't|never|not)\b[^.\n]{0,40}\b(?:re)?opens?\b", second)
    )
    mentions_job = 'job' in second
    mentions_dropped = bool(re.search(r'\b(?:dropped|discarded|drop)\b', second))
    if not (mentions_block and mentions_retry and mentions_no_open and mentions_job and mentions_dropped):
        failures.append(
            'v2ClosedJobRefusal second line must clearly state that sending another delegation block '
            'cannot open a job and will be dropped'
        )


def check_review_claim_and_settle_eviction(runtime_code, review_code, failures):
    # Item 1: review claim and pending settle must block runtime eviction, and reviewHydraJob
    # must reject an evicted runtime after awaits.
    for prop in ('holdsOnlyPersistedState', 'holdsOnlyPersistedStateBesidesSession'):
        body = declaration(runtime_code, f'var {prop}: Bool', f'ThreadRuntime.{prop}', failures)
        if body is None:
            continue
        for token in (
            '!hydraReviewClaimed',
            'hydraBackgroundSettleTask == nil',
            'hydraLifecycle.pendingSettle == nil',
        ):
            if find_code(body, token) < 0:
                failures.append(f'{prop} must include {token} so a claimed review or pending settle is never evicted')

    review = declaration(review_code, 'func reviewHydraJob(', 'AppModel.reviewHydraJob()', failures)
    if review is None:
        return
    ensure_pos = find_code(review, 'await runtime.ensureLoaded()')
    running = re.search(r'runtime\.hydraReviewRunning=(?!=)', review)
    reads = [match.end() for match in re.finditer(r'isRepository\(\)', review[:running.start()])] if running else []
    if ensure_pos < 0 or running is None or not reads:
        failures.append(
            'could not locate await runtime.ensureLoaded(), isRepository(), and runtime.hydraReviewRunning = '
            'in reviewHydraJob(); update the markers'
        )
        return
    evicted = re.compile(r'guard existingRuntime\(for:leadID\)===runtime else\{return\.pending\}')
    if evicted.search(review[ensure_pos:reads[0]]) is None:
        failures.append(
            'reviewHydraJob() must guard existingRuntime(for: leadID) === runtime else { return .pending } '
            'right after await runtime.ensureLoaded()'
        )
    if evicted.search(review[reads[-1]:running.start()]) is None:
        failures.append(
            'reviewHydraJob() must guard existingRuntime(for: leadID) === runtime else { return .pending } '
            'after the Git isRepository() reads and before runtime.hydraReviewRunning = ...'
        )


def check_settle_ensures_loaded(hydra2_code, failures):
    # Item 2: settleHydraJob must finish loading a fresh runtime and re-check the open job
    # before inspecting runtime state or running review/auto-merge.
    settle = declaration(hydra2_code, 'func settleHydraJob(', 'AppModel.settleHydraJob()', failures)
    if settle is None:
        return
    rt_pos = find_code(settle, 'let runtime = runtime(for: leadID)')
    idle_pos = find_code(settle, 'runtime.phase == .idle', rt_pos) if rt_pos >= 0 else -1
    if rt_pos < 0 or idle_pos < 0:
        failures.append('could not locate let runtime = runtime(for: leadID) and runtime.phase == .idle in settleHydraJob()')
        return
    loaded_pos = find_code(settle, 'await runtime.ensureLoaded()', rt_pos)
    if loaded_pos < 0 or loaded_pos >= idle_pos:
        failures.append('settleHydraJob() must await runtime.ensureLoaded() right after runtime(for: leadID)')
        return
    if re.search(r'guard openHydraJob\(of:leadID\)\?\.id==job\.id else\{return\}', settle[loaded_pos:idle_pos]) is None:
        failures.append(
            'settleHydraJob() must guard openHydraJob(of: leadID)?.id == job.id else { return } '
            'after await runtime.ensureLoaded() and before checking runtime.phase'
        )


def check_stamp_ownership_after_await(runtime_code, failures):
    # Item 4: stampHydraUserTurn must guard hydraJobID assignment on currentTurnID == turnID,
    # and startTurn must re-check currentTurnID == turn.id directly after await stampHydraTurn.
    stamp_user = declaration(runtime_code, 'func stampHydraUserTurn(', 'ThreadRuntime.stampHydraUserTurn()', failures)
    if stamp_user is not None:
        local = re.search(r'let (\w+)=await app\.beginHydraJob\(', stamp_user)
        guarded = local is not None and bool(
            re.search(
                r'if currentTurnID==turnID\{hydraJobID=' + re.escape(local.group(1)) + r'\}',
                stamp_user[local.end():],
            )
        )
        if 'hydraJobID=await app.beginHydraJob(' in stamp_user or not guarded:
            failures.append(
                'stampHydraUserTurn() must await app.beginHydraJob(...) into a local and assign hydraJobID '
                'only if currentTurnID == turnID'
            )

    start = declaration(runtime_code, 'func startTurn(', 'ThreadRuntime.startTurn()', failures)
    if start is None:
        return
    stamp_pos = find_code(start, 'await stampHydraTurn(')
    touched_pos = find_code(start, 'hydraCurrentTurnTouchedPaths = []', stamp_pos) if stamp_pos >= 0 else -1
    if stamp_pos < 0 or touched_pos < 0:
        failures.append('could not locate await stampHydraTurn( and hydraCurrentTurnTouchedPaths = [] in startTurn()')
        return
    ownership_guard = re.search(
        r'guard currentTurnID==turn\.id else\{if externalTurnID!=nil\{'
        r'failExternalBeforeTurn\(turn\.id,error:ControlFailure\(code:\.conflict\)\)\}return\}',
        start[stamp_pos:touched_pos],
    )
    if ownership_guard is None:
        failures.append(
            'startTurn() must re-check guard currentTurnID == turn.id (failing externalTurnID with .conflict) '
            'directly after await stampHydraTurn(...)'
        )


def check_internal_turn_ledger_kind(runtime_code, turns_code, failures):
    # Item 5: startTurn must not overwrite .report to .request for an internal turn continuing
    # a job whose heads have already worked.
    start = declaration(runtime_code, 'func startTurn(', 'ThreadRuntime.startTurn()', failures)
    if start is not None:
        if find_code(start, 'hydraLedgerTurn = hydraLedgerTurnKind(') < 0 or 'hydraHeads==nil?.request:' in start:
            failures.append(
                'startTurn() must compute hydraLedgerTurn via hydraLedgerTurnKind(...) instead of unconditionally '
                'mapping hydraHeads == nil to .request'
            )

    kind = declaration(turns_code, 'func hydraLedgerTurnKind(', 'ThreadRuntime.hydraLedgerTurnKind()', failures)
    if kind is None:
        return
    for token in ('hydraJobID != nil', '!hydraBrief', 'thread.hydra == nil', 'hydraHeads.isEmpty ? .review : .report'):
        if find_code(kind, token) < 0:
            failures.append(f'hydraLedgerTurnKind() must preserve {token}')
    internal_if = find_code(kind, 'if !userInitiated')
    internal_brace = kind.find('{', internal_if) if internal_if >= 0 else -1
    internal_block = block_from(kind, internal_if) if internal_if >= 0 else None
    internal_cond = kind[internal_if:internal_brace] if internal_if >= 0 and internal_brace > internal_if else ''
    if (internal_block is None
            or 'openHydraJob(of:threadID)' not in internal_cond
            or '==hydraJobID' not in internal_cond
            or re.search(r'!\w+\.heads\.isEmpty', internal_cond) is None
            or 'return.report' not in internal_block
            or find_code(kind, 'return .request') < 0):
        failures.append(
            'hydraLedgerTurnKind() must return .report when !userInitiated and the open job matching hydraJobID '
            'has non-empty heads, else .request'
        )


def check_exited_lost_background_tasks(runtime, failures):
    # Item 6: handle(_:) case .exited must record lost background tasks before releaseSession(stop: false)
    # and append the stopped-tasks error notice whether or not a turn is running.
    handle_body = function_body(runtime, 'func handle(_ event: ProviderEvent)')
    if handle_body is None:
        failures.append('could not extract ThreadRuntime.handle(_:); update the extraction marker')
        return
    exited_raw = extract_switch_case(handle_body, 'case .exited(let error):')
    if exited_raw is None:
        failures.append('could not locate case .exited(let error): in handle(_:)')
        return
    exited = squash(swift_code(exited_raw))
    starting = find_code(exited, 'if isStartingSession { break }')
    noted = find_code(exited, 'noteBackgroundTasksStopped(lost)')
    released = find_code(exited, 'releaseSession(stop: false)')
    turn_if = find_code(exited, 'if currentTurnID != nil {')
    if starting < 0 or released < 0 or turn_if < 0:
        failures.append(
            'could not locate isStartingSession, releaseSession(stop: false) and if currentTurnID != nil '
            'in handle(_:) case .exited; update the markers'
        )
        return
    if not 0 <= starting < noted < released:
        failures.append(
            'handle(_:) case .exited must call noteBackgroundTasksStopped(lost) after if isStartingSession { break } '
            'and before releaseSession(stop: false)'
        )
    lost_if = find_code(exited, 'if !lost.isEmpty {', released)
    lost_block = block_from(exited, lost_if) if 0 <= lost_if < turn_if else None
    notice_fmt = exited_raw.find('"%@ exited while background tasks were still running: %@. They were stopped."')
    turn_raw = exited_raw.find('if currentTurnID != nil')
    if (lost_block is None or 'appendNotice(.error,' not in lost_block or 'lost.joined(separator:' not in lost_block
            or notice_fmt < 0 or turn_raw < 0 or notice_fmt >= turn_raw):
        failures.append(
            'handle(_:) case .exited must append the lost-background-tasks error notice before if currentTurnID != nil '
            'so both running-turn and idle exits report stopped background tasks'
        )
    turn_block = block_from(exited, turn_if)
    if (turn_block is None
            or 'wakeAfterLostBackgroundTasks' in turn_block
            or find_code(exited, 'wakeAfterLostBackgroundTasks(lost)', turn_if + len(turn_block)) < 0):
        failures.append(
            'handle(_:) case .exited must keep wakeAfterLostBackgroundTasks(lost) only in the no-turn branch'
        )


def check_settle_quit_and_revert(runtime_code, turns_code, failures):
    # Item 8: releaseSession must only schedule settles while persistenceEnabled is true, and
    # revert must mark a pending settle .interrupted when it removes the open job's turn.
    release_nl = function_body(runtime_code, 'func releaseSession(stop: Bool)')
    if release_nl is None:
        failures.append('could not extract ThreadRuntime.releaseSession(stop:); update the extraction marker')
    else:
        settle_calls = list(re.finditer(r'\bscheduleHydraSettleAfterBackgroundTasks\s*\(', release_nl))
        if len(settle_calls) < 2:
            failures.append(
                'could not locate both scheduleHydraSettleAfterBackgroundTasks calls in releaseSession(stop:); '
                'update the markers'
            )
        else:
            for match in settle_calls:
                if not any('persistenceEnabled' in cond for cond in enclosing_if_conditions(release_nl, match.start())):
                    failures.append(
                        'releaseSession(stop:) must gate every scheduleHydraSettleAfterBackgroundTasks call on '
                        'persistenceEnabled so quit and runtime teardown never schedule settles'
                    )
                    break

    revert = declaration(runtime_code, 'func revert(to turnID: UUID, restoreFiles: Bool)',
                         'ThreadRuntime.revert(to:restoreFiles:)', failures)
    if revert is not None:
        cleanup = find_code(revert, 'cleanupRemovedTurns(removedIDs)')
        interrupt = find_code(revert, 'interruptPendingHydraSettleIfReverted(removedIDs, app: app)')
        if cleanup < 0:
            failures.append('could not locate cleanupRemovedTurns(removedIDs) in revert(to:restoreFiles:); update the marker')
        elif interrupt < cleanup:
            failures.append(
                'revert(to:restoreFiles:) must call interruptPendingHydraSettleIfReverted(removedIDs, app: app) '
                'after removing turns so a reverted job is never reviewed or merged'
            )

    helper = declaration(turns_code, 'func interruptPendingHydraSettleIfReverted(',
                         'ThreadRuntime.interruptPendingHydraSettleIfReverted()', failures)
    if helper is not None:
        for token in (
            'hydraLifecycle.pendingSettle != nil',
            'app.openHydraJob(of: threadID)?.turnID',
            'removedIDs.contains(',
            'hydraBackgroundSettleTask?.cancel()',
            'hydraBackgroundSettleTask = nil',
            'hydraLifecycle.pendingSettle?.ending = .interrupted',
        ):
            if find_code(helper, token) < 0:
                failures.append(f'interruptPendingHydraSettleIfReverted() must include {token}')


def check_subfolder_route_files_base(app_hydra_code, failures):
    # Guards against a head routed to a subfolder of a Git repository losing the base of its
    # file list (editing repo-root paths and escaping cross-batch claims against the subfolder).
    route = declaration(app_hydra_code, 'func routeHydraHead(', 'AppModel.routeHydraHead()', failures)
    if route is None:
        return
    identity_pos = find_code(route, 'HydraGitIdentityReader.read(at: canonical)')
    apply_pos = (
        find_code(route, 'applyHydraRoute(id, project: chosen, checkout: identity.checkout, lead: lead)', identity_pos)
        if identity_pos >= 0 else -1
    )
    if identity_pos < 0 or apply_pos < 0:
        failures.append(
            'could not locate HydraGitIdentityReader.read(at: canonical) and the Git applyHydraRoute(...) '
            'call in routeHydraHead(); update the markers'
        )
        return
    git_branch = route[identity_pos:apply_pos]
    diff_pos = find_code(git_branch, '!HydraPaths.same(canonical, identity.checkout)')
    nil_pos = find_code(git_branch, 'filesBase == nil', diff_pos) if diff_pos >= 0 else -1
    set_pos = find_code(git_branch, 'updateHydraHead(id) { $0.filesBase = canonical }', nil_pos) if nil_pos >= 0 else -1
    if not (0 <= diff_pos < nil_pos < set_pos):
        failures.append(
            'routeHydraHead() must preserve a Git subfolder as filesBase before applyHydraRoute when '
            '!HydraPaths.same(canonical, identity.checkout) and filesBase == nil '
            '(updateHydraHead(id) { $0.filesBase = canonical })'
        )


def check_absolute_claim_rewrite_and_checkout_same(claims_raw, claims_code, runtime_hydra_code, failures):
    # Guards against admission accepting absolute paths inside a checkout that downstream
    # hydraOwnedPathIsSafe refuses, and against /tmp vs /private/tmp mismatches when inheriting
    # an earlier head's checkout.
    validate = declaration(
        claims_code,
        'func v2ValidateAndInheritClaims(',
        'ThreadRuntime.v2ValidateAndInheritClaims()',
        failures,
    )
    if validate is not None:
        eval_pos = find_code(validate, 'HydraFileClaims.evaluate(')
        assign_pos = (
            find_code(validate, 'admitted[index].delegation.files = admitted[index].delegation.files.map', eval_pos)
            if eval_pos >= 0 else -1
        )
        rewrite_pos = find_code(validate, 'v2CheckoutRelativePath(', assign_pos) if assign_pos >= 0 else -1
        if eval_pos < 0:
            failures.append('could not locate HydraFileClaims.evaluate( in v2ValidateAndInheritClaims(); update the marker')
        elif not (eval_pos < assign_pos < rewrite_pos):
            failures.append(
                'v2ValidateAndInheritClaims() must rewrite admitted absolute paths to checkout-relative form '
                'via v2CheckoutRelativePath after HydraFileClaims.evaluate(...)'
            )

    rel_helper = declaration(
        claims_code,
        'static func v2CheckoutRelativePath(',
        'ThreadRuntime.v2CheckoutRelativePath()',
        failures,
    )
    if rel_helper is not None:
        for token in (
            '.isAbsolutePath',
            'HydraFileClaims.resolvePath("", checkout: checkout)',
            'HydraFileClaims.resolvePath(trimmed, checkout: checkout)',
            'if resolved == root { return "" }',
        ):
            if find_code(rel_helper, token) < 0:
                failures.append(f'v2CheckoutRelativePath() must include {token}')
    if claims_raw is not None:
        rel_raw = function_body(claims_raw, 'static func v2CheckoutRelativePath(')
        if rel_raw is None:
            failures.append('could not extract raw v2CheckoutRelativePath() from ThreadRuntime+HydraClaims.swift; update the marker')
        else:
            if 'HydraFileClaims.resolvePath(".", checkout: checkout)' not in rel_raw:
                failures.append('v2CheckoutRelativePath() must resolve the checkout root with HydraFileClaims.resolvePath(".", checkout: checkout)')
            if 'if resolved == root { return "." }' not in rel_raw:
                failures.append('v2CheckoutRelativePath() must rewrite an absolute path equal to the checkout root to "."')

    convert = declaration(
        runtime_hydra_code,
        'func v2ConvertingEarlierHeads(',
        'ThreadRuntime.v2ConvertingEarlierHeads()',
        failures,
    )
    if convert is not None:
        target_pos = find_code(convert, 'earlier.hydra?.targetCheckout')
        if target_pos < 0:
            failures.append('could not locate earlier.hydra?.targetCheckout in v2ConvertingEarlierHeads(); update the marker')
        else:
            if find_code(convert, 'HydraPaths.same(', target_pos) < 0:
                failures.append(
                    'v2ConvertingEarlierHeads() must compare earlier.hydra?.targetCheckout against '
                    'app.hydraCheckout(of: thread) through HydraPaths.same'
                )
            if find_code(convert, 'target != app.hydraCheckout(of: thread)') >= 0:
                failures.append(
                    'v2ConvertingEarlierHeads() must not compare target != app.hydraCheckout(of: thread) '
                    'with raw string inequality'
                )


def check_continue_failed_head_claims(hydra2_raw, hydra2_code, runtime_code, failures):
    # Guards against continuing a failed or stopped head from the team panel while another
    # active or queued head in the open job now owns overlapping files.
    cont_failed = declaration(
        hydra2_code,
        'func continueFailedHydraHead(',
        'AppModel.continueFailedHydraHead()',
        failures,
    )
    if cont_failed is not None:
        continue_call = find_code(cont_failed, 'continueHydraHead(')
        if continue_call < 0:
            failures.append('could not locate continueHydraHead( in continueFailedHydraHead(); update the marker')
        else:
            before_continue = cont_failed[:continue_call]
            existing_pos = find_code(before_continue, 'v2ExistingClaims(')
            queued_pos = (
                find_code(before_continue, 'queued: leadRuntime.v2QueuedClaims(of: job.id)', existing_pos)
                if existing_pos >= 0 else -1
            )
            candidate_pos = (
                find_code(before_continue, 'HydraFileClaims.CandidateClaim(', existing_pos)
                if existing_pos >= 0 else -1
            )
            self_exclude = find_code(before_continue, 'continueHeadID: id', candidate_pos) if candidate_pos >= 0 else -1
            eval_pos = find_code(before_continue, 'HydraFileClaims.evaluate(', candidate_pos) if candidate_pos >= 0 else -1
            conflict_pos = find_code(before_continue, 'evaluation.conflicts.first', eval_pos) if eval_pos >= 0 else -1
            note_pos = find_code(before_continue, 'appendHydraNote(', conflict_pos) if conflict_pos >= 0 else -1
            loc_pos = find_code(before_continue, 'Chrome.localized(', note_pos) if note_pos >= 0 else -1
            return_pos = find_code(before_continue, 'return false', note_pos) if note_pos >= 0 else -1
            if not (0 <= existing_pos < candidate_pos < self_exclude < eval_pos < conflict_pos < note_pos < loc_pos < return_pos):
                failures.append(
                    'continueFailedHydraHead() must evaluate owned files via v2ExistingClaims + HydraFileClaims.evaluate '
                    '(with continueHeadID: id), note the conflict with appendHydraNote(String(format: Chrome.localized(...))), '
                    'and return false before calling continueHydraHead('
                )
            # The refusal must live in the conflict branch itself: a branch that can't be taken,
            # or one that notes the conflict and continues anyway, keeps every marker above.
            branch_pos = find_code(before_continue, 'if let conflict = evaluation.conflicts.first {')
            branch = None
            if branch_pos >= 0:
                opening = before_continue.find('{', branch_pos)
                depth = 0
                for index in range(opening, len(before_continue)):
                    if before_continue[index] == '{':
                        depth += 1
                    elif before_continue[index] == '}':
                        depth -= 1
                        if depth == 0:
                            branch = before_continue[opening + 1:index]
                            break
            if branch is None or find_code(branch, 'appendHydraNote(') < 0 or find_code(branch, 'return false') < 0:
                failures.append(
                    'continueFailedHydraHead() must refuse inside `if let conflict = evaluation.conflicts.first { ... }`: '
                    'note the conflict with appendHydraNote( and return false in that branch'
                )
            if find_code(cont_failed, 'queued: []') >= 0:
                failures.append(
                    'continueFailedHydraHead() must not pass queued: [] to v2ExistingClaims; '
                    'pass queued: leadRuntime.v2QueuedClaims(of: job.id)'
                )
            if not (0 <= existing_pos < queued_pos < candidate_pos):
                failures.append(
                    'continueFailedHydraHead() must pass queued: leadRuntime.v2QueuedClaims(of: job.id) '
                    'to v2ExistingClaims before evaluating conflicts'
                )
        cont_raw = function_body(hydra2_raw, 'func continueFailedHydraHead(')
        if cont_raw is None:
            failures.append('could not extract raw continueFailedHydraHead() from AppModel+Hydra2.swift; update the marker')
        elif 'Chrome.localized("Could not continue %@: %@ is already working on %@.")' not in cont_raw:
            failures.append(
                'continueFailedHydraHead() must use Chrome.localized("Could not continue %@: %@ is already working on %@.") '
                'when refusing a conflicting continuation'
            )

    queued_helper = declaration(
        runtime_code,
        'func v2QueuedClaims(of jobID: UUID)',
        'ThreadRuntime.v2QueuedClaims(of:)',
        failures,
    )
    if queued_helper is not None:
        if find_code(queued_helper, 'hydraWaiting') < 0 or find_code(queued_helper, 'hydraBatches') < 0:
            failures.append('v2QueuedClaims(of:) must collect queued claims from hydraWaiting and hydraBatches')

    spawn_v2 = declaration(
        runtime_code,
        'func spawnV2DelegatedHeads(',
        'ThreadRuntime.spawnV2DelegatedHeads()',
        failures,
    )
    if spawn_v2 is not None:
        validate_pos = find_code(spawn_v2, 'v2ValidateAndInheritClaims(admitted: &admitted, queued: queued')
        if validate_pos < 0:
            failures.append(
                'could not locate v2ValidateAndInheritClaims(admitted: &admitted, queued: queued '
                'in spawnV2DelegatedHeads(); update the marker'
            )
        else:
            queued_pos = find_code(spawn_v2, 'let queued = v2QueuedClaims(of: job.id)')
            if queued_pos < 0 or queued_pos >= validate_pos:
                failures.append(
                    'spawnV2DelegatedHeads() must compute let queued = v2QueuedClaims(of: job.id) '
                    'before v2ValidateAndInheritClaims(admitted: &admitted, queued: queued'
                )


def check_earlier_head_files_base(runtime_hydra_code, failures):
    # Guards against converting an earlier head from a Git subfolder or home-narrowed
    # checkout using only targetCheckout instead of the filesBase its files were given in.
    convert = declaration(
        runtime_hydra_code,
        'func v2ConvertingEarlierHeads(',
        'ThreadRuntime.v2ConvertingEarlierHeads()',
        failures,
    )
    if convert is None:
        return
    if find_code(convert, 'earlier.hydra?.filesBase ?? earlier.hydra?.targetCheckout') < 0:
        failures.append(
            'v2ConvertingEarlierHeads() must resolve the earlier head base with '
            'earlier.hydra?.filesBase ?? earlier.hydra?.targetCheckout'
        )


def check_hydra_disabled_delegation_handling(runtime_code, turns_code, prompts_raw, failures):
    # Guards the Hydra-off notice constants, per-session notice state helpers, and nil-launch
    # delegation block refusal when sub-agents are turned off mid-chat.
    if prompts_raw is None:
        failures.append('could not inspect HydraPrompts+V2.swift for disabled notice and refusal')
    else:
        notice = extract_swift_string_constant(prompts_raw, 'v2DisabledNotice')
        if not notice or not notice.strip():
            failures.append('HydraPrompts+V2.swift is missing non-empty static let v2DisabledNotice string literal')
        else:
            if not notice.startswith('[Hydra]'):
                failures.append('v2DisabledNotice must start with "[Hydra]"')
            if 'Sub-agents are turned off' not in notice:
                failures.append('v2DisabledNotice must contain "Sub-agents are turned off"')
            notice_body = (notice[len('[Hydra]'):] if notice.startswith('[Hydra]') else notice).lower()
            has_hydra = '```hydra' in notice_body or ('hydra' in notice_body and ('block' in notice_body or 'fence' in notice_body))
            has_chimera = '```chimera' in notice_body or ('chimera' in notice_body and ('block' in notice_body or 'fence' in notice_body))
            if not (has_hydra and has_chimera):
                failures.append('v2DisabledNotice must mention both hydra and chimera blocks/fences')
            if not notice.endswith('\n\n---\n\n'):
                failures.append(r'v2DisabledNotice must end with "\n\n---\n\n"')

        refusal = extract_swift_string_constant(prompts_raw, 'v2DisabledRefusal')
        if not refusal or not refusal.strip():
            failures.append('HydraPrompts+V2.swift is missing non-empty static let v2DisabledRefusal string literal')
        else:
            lines = [line.strip() for line in refusal.splitlines() if line.strip()]
            expected_first = '[Hydra] No heads went out: sub-agents are turned off for this chat.'
            if not lines or lines[0] != expected_first:
                failures.append(f'v2DisabledRefusal first line must be {expected_first!r}')
            elif len(lines) < 2:
                failures.append('v2DisabledRefusal must include a second line telling the model not to output a delegation block')
            else:
                second = lines[1].lower()
                mentions_blocks = (
                    ('hydra' in second and 'chimera' in second and ('block' in second or 'fence' in second))
                    or 'delegation block' in second
                )
                mentions_negation = any(tok in second for tok in ('do not', "don't", 'never', 'without', 'no '))
                mentions_self = any(tok in second for tok in ('yourself', 'itself', 'directly'))
                if not (mentions_blocks and mentions_negation and mentions_self):
                    failures.append(
                        'v2DisabledRefusal second line must tell the model not to output a hydra or chimera block '
                        'and to complete the work itself'
                    )

    lifecycle = declaration(turns_code, 'struct HydraLifecycleState',
                            'ThreadRuntime.HydraLifecycleState', failures)
    if lifecycle is not None and find_code(lifecycle, 'disabledNotice = HydraDisabledNoticeState()') < 0:
        failures.append(
            'HydraLifecycleState in ThreadRuntime+HydraTurns.swift must declare '
            'var disabledNotice = HydraDisabledNoticeState()'
        )

    declaration(turns_code, 'func threadHasPriorHydraHistory(',
                'ThreadRuntime.threadHasPriorHydraHistory()', failures)

    install = declaration(turns_code, 'func installHydraDisabledNoticeState(',
                          'ThreadRuntime.installHydraDisabledNoticeState()', failures)
    if install is not None and find_code(install, 'sessionInstalled(') < 0:
        failures.append('installHydraDisabledNoticeState() must call sessionInstalled(')

    prepend = declaration(turns_code, 'func prependHydraDisabledNoticeIfNeeded(',
                          'ThreadRuntime.prependHydraDisabledNoticeIfNeeded()', failures)
    if prepend is not None:
        if find_code(prepend, 'shouldPrependNotice(') < 0:
            failures.append('prependHydraDisabledNoticeIfNeeded() must check shouldPrependNotice(')
        if find_code(prepend, 'HydraPrompts.v2DisabledNotice') < 0:
            failures.append('prependHydraDisabledNoticeIfNeeded() must reference HydraPrompts.v2DisabledNotice')

    commit = declaration(turns_code, 'func commitHydraDisabledNoticeState(',
                         'ThreadRuntime.commitHydraDisabledNoticeState()', failures)
    if commit is not None:
        if find_code(commit, 'hydraLifecycle.disabledNotice') < 0:
            failures.append('commitHydraDisabledNoticeState() must update hydraLifecycle.disabledNotice')
        if find_code(commit, 'hydraLifecycle.failedTurnID != turnID') < 0:
            failures.append('commitHydraDisabledNoticeState() must skip committing when hydraLifecycle.failedTurnID == turnID')
        clears_refusal = (
            find_code(commit, 'deferredRefusals') >= 0
            and find_code(commit, 'HydraPrompts.v2DisabledRefusal') >= 0
            and any(find_code(commit, op) >= 0 for op in ('removeAll', 'filter', 'remove('))
            and find_code(commit, 'deferredRefusals.append(') < 0
        )
        if not clears_refusal:
            failures.append(
                'commitHydraDisabledNoticeState() must clear HydraPrompts.v2DisabledRefusal from deferredRefusals'
            )
    note_failed = declaration(turns_code, 'func noteHydraTurnFailed(', 'ThreadRuntime.noteHydraTurnFailed()', failures)
    if note_failed is not None and find_code(note_failed, 'revertFailedDisabledNotice()') < 0:
        failures.append('noteHydraTurnFailed() must roll back disabledNotice via revertFailedDisabledNotice()')
    reconcile_revert = declaration(
        turns_code,
        'func reconcileHydraDisabledNoticeAfterRevert(',
        'ThreadRuntime.reconcileHydraDisabledNoticeAfterRevert()',
        failures,
    )
    if reconcile_revert is not None and find_code(reconcile_revert, 'resetForRevert()') < 0:
        failures.append('reconcileHydraDisabledNoticeAfterRevert() must call resetForRevert()')

    start = declaration(runtime_code, 'func startTurn(', 'ThreadRuntime.startTurn()', failures)
    if start is not None:
        launch_if = find_code(start, 'if let launch = app.hydraLaunch(for: thread) {')
        if launch_if < 0:
            failures.append('could not locate if let launch = app.hydraLaunch(for: thread) { in startTurn()')
        else:
            launch_open = start.find('{', launch_if)
            launch_block = block_from(start, launch_open)
            if launch_block is None:
                failures.append('could not close if let launch = app.hydraLaunch(for: thread) { in startTurn()')
            else:
                after_launch = launch_open + len(launch_block)
                else_match = re.match(r'else\{', start[after_launch:])
                else_block = block_from(start, after_launch + else_match.end() - 1) if else_match else None
                if else_block is None or find_code(else_block, 'prependHydraDisabledNoticeIfNeeded(') < 0:
                    failures.append(
                        'startTurn() must call prependHydraDisabledNoticeIfNeeded( in the else branch of '
                        'if let launch = app.hydraLaunch(for: thread)'
                    )
        send_pos = find_code(start, 'try await session.send(TurnInput(')
        commit_pos = find_code(start, 'commitHydraDisabledNoticeState(')
        if commit_pos < 0:
            failures.append('startTurn() must call commitHydraDisabledNoticeState( after send succeeds')
        elif send_pos < 0:
            failures.append('could not locate try await session.send(TurnInput( in startTurn()')
        elif commit_pos <= send_pos:
            failures.append('startTurn() must call commitHydraDisabledNoticeState( after try await session.send(TurnInput(')

    ensure = declaration(runtime_code, 'func ensureSession(', 'ThreadRuntime.ensureSession()', failures)
    if ensure is not None and find_code(ensure, 'installHydraDisabledNoticeState(') < 0:
        failures.append('ensureSession() must call installHydraDisabledNoticeState(')

    revert_fn = declaration(runtime_code, 'func revert(', 'ThreadRuntime.revert()', failures)
    if revert_fn is not None and find_code(revert_fn, 'reconcileHydraDisabledNoticeAfterRevert(') < 0:
        failures.append('revert() must call reconcileHydraDisabledNoticeAfterRevert(')

    handle_fn = declaration(runtime_code, 'func handle(', 'ThreadRuntime.handle()', failures)
    if handle_fn is not None and find_code(handle_fn, 'noteHydraTurnFailed(') < 0:
        failures.append('handle() must call noteHydraTurnFailed( on failed turnCompleted events')

    spawn = declaration(runtime_code, 'func spawnDelegatedHeads(', 'ThreadRuntime.spawnDelegatedHeads()', failures)
    if spawn is not None:
        nil_branch = None
        guard_launch = re.search(r'guard let \w+=app\.hydraLaunch\(for:thread\)else\{', spawn)
        if guard_launch is not None:
            nil_branch = block_from(spawn, guard_launch.end() - 1)
        else:
            if_launch = re.search(r'if let \w+=app\.hydraLaunch\(for:thread\)\{', spawn)
            if if_launch is not None:
                then_open = if_launch.end() - 1
                then_block = block_from(spawn, then_open)
                if then_block is not None:
                    after_then = then_open + len(then_block)
                    else_match = re.match(r'else\{', spawn[after_then:])
                    if else_match is not None:
                        nil_branch = block_from(spawn, after_then + else_match.end() - 1)
        if nil_branch is None:
            failures.append(
                'spawnDelegatedHeads() must handle app.hydraLaunch(for: thread) == nil in its own guard/if else branch'
            )
        else:
            for token in (
                'threadHasPriorHydraHistory(',
                'HydraPrompts.hasDelegationBlock(',
                'HydraPrompts.withoutDelegationBlock(',
                'refuseBlock(HydraPrompts.v2DisabledRefusal',
            ):
                if find_code(nil_branch, token) < 0:
                    failures.append(f'spawnDelegatedHeads() nil-launch branch must call {token}')


def main():
    failures = []
    runtime = RUNTIME.read_text(encoding='utf-8')
    runtime_hydra = RUNTIME_HYDRA.read_text(encoding='utf-8')
    hydra2 = HYDRA2.read_text(encoding='utf-8')
    prompts_raw = PROMPTS.read_text(encoding='utf-8')
    check_thread_runtime(runtime, failures)
    check_thread_runtime_hydra(runtime_hydra, failures)
    check_app_model_hydra2(hydra2, failures)
    check_hydra_prompts(prompts_raw, failures)
    check_background_hold(runtime, runtime_hydra, failures)
    check_begin_hydra_job(hydra2, failures)

    runtime_code = swift_code(runtime)
    runtime_hydra_code = swift_code(runtime_hydra)
    hydra2_code = swift_code(hydra2)
    claims_raw = read_source(RUNTIME_CLAIMS, failures)
    claims_code = swift_code(claims_raw)
    turns_code = swift_code(read_source(RUNTIME_TURNS, failures))
    app_hydra_code = swift_code(read_source(APP_HYDRA, failures))
    review_code = swift_code(read_source(REVIEW, failures))
    check_finalize_block_resolution(runtime_code, failures)
    check_internal_turn_stamps(runtime_code, turns_code, failures)
    check_settle_carried(runtime_code, runtime_hydra_code, turns_code, failures)
    check_job_ownership(runtime_code, runtime_hydra_code, hydra2_code, failures)
    check_single_review(review_code, hydra2_code, turns_code, failures)
    check_stopped_tasks_reported(runtime_code, turns_code, app_hydra_code, failures)
    check_review_claim_and_settle_eviction(runtime_code, review_code, failures)
    check_settle_ensures_loaded(hydra2_code, failures)
    check_stamp_ownership_after_await(runtime_code, failures)
    check_internal_turn_ledger_kind(runtime_code, turns_code, failures)
    check_exited_lost_background_tasks(runtime, failures)
    check_settle_quit_and_revert(runtime_code, turns_code, failures)
    check_subfolder_route_files_base(app_hydra_code, failures)
    check_absolute_claim_rewrite_and_checkout_same(claims_raw, claims_code, runtime_hydra_code, failures)
    check_continue_failed_head_claims(hydra2, hydra2_code, runtime_code, failures)
    check_earlier_head_files_base(runtime_hydra_code, failures)
    check_hydra_disabled_delegation_handling(runtime_code, turns_code, prompts_raw, failures)

    if failures:
        for failure in failures:
            print(f'FAIL: {failure}', file=sys.stderr)
        return 1
    print('OK: Hydra job lifecycle (background tasks, closed-job refusals, settled blocks, turn stamps, '
          'carried settles, one review at a time, stopped commands) is intact')
    return 0


if __name__ == '__main__':
    sys.exit(main())
