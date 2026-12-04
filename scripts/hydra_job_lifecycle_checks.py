#!/usr/bin/env python3
"""Offline guard for Hydra job lifecycle across background tasks and closed-job refusals."""
from pathlib import Path
import re
import sys

ROOT = Path(__file__).resolve().parents[1]
RUNTIME = ROOT / 'Tivano/App/Runtime/ThreadRuntime.swift'
RUNTIME_HYDRA = ROOT / 'Tivano/App/Runtime/ThreadRuntime+Hydra.swift'
HYDRA2 = ROOT / 'Tivano/App/AppModel+Hydra2.swift'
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

    ready_merge = function_body(runtime, 'var isReadyForHydraMerge: Bool')
    if ready_merge is None:
        failures.append('could not extract ThreadRuntime.isReadyForHydraMerge; update the extraction marker')
    elif not (
        '!hydraHasOutstandingWork' in ready_merge
        or ('backgroundTasks.isEmpty' in ready_merge and '!opensTurnAfterFinish' in ready_merge)
    ):
        failures.append(
            'isReadyForHydraMerge must guard !hydraHasOutstandingWork '
            '(or both backgroundTasks.isEmpty and !opensTurnAfterFinish)'
        )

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
        'stampBackgroundHydraTurn',
        'awaitPendingHydraBackgroundStamp',
    ):
        if function_body(runtime_hydra, f'func {name}(') is None:
            failures.append(f'ThreadRuntime+Hydra.swift is missing func {name}(')

    stamp_bg = function_body(runtime_hydra, 'func stampBackgroundHydraTurn(')
    if stamp_bg is not None:
        if 'openHydraJob' not in stamp_bg:
            failures.append('stampBackgroundHydraTurn() must bind an existing openHydraJob')
        if 'app.hydraIsOn(thread)' not in stamp_bg or 'app.beginHydraJob(' not in stamp_bg:
            failures.append('stampBackgroundHydraTurn() must call app.beginHydraJob when app.hydraIsOn(thread)')
        if 'hydraClosedJobRefused = false' not in stamp_bg:
            failures.append('stampBackgroundHydraTurn() must reset hydraClosedJobRefused = false')
        if 'userAuthored: true' in stamp_bg:
            failures.append('stampBackgroundHydraTurn() must never pass userAuthored: true')
        begin_calls = re.findall(r'hydraBudget\.beginTurn\([^)]*\)', stamp_bg)
        if not begin_calls:
            failures.append('stampBackgroundHydraTurn() must call hydraBudget.beginTurn(userAuthored: false)')
        elif any(not re.search(r'userAuthored:\s*false', call) for call in begin_calls):
            failures.append('stampBackgroundHydraTurn() must only call hydraBudget.beginTurn(userAuthored: false)')


def check_app_model_hydra2(hydra2, failures):
    settle = function_body(hydra2, 'func settleHydraJob(')
    if settle is None:
        failures.append('could not extract AppModel.settleHydraJob(); update the extraction marker')
        return
    review_pos = settle.find('reviewHydraJob(')
    merge_pos = settle.find('autoMergeHydraWork(')
    if review_pos < 0:
        failures.append('could not locate reviewHydraJob( in settleHydraJob()')
        return
    if merge_pos < 0 or merge_pos <= review_pos:
        failures.append('could not locate autoMergeHydraWork( after reviewHydraJob( in settleHydraJob()')
        return

    before_review = settle[:review_pos]
    if not any('!runtime.hydraHasOutstandingWork' in cond for cond in guard_conditions(before_review)):
        failures.append('settleHydraJob() must guard !runtime.hydraHasOutstandingWork before reviewHydraJob')

    between = settle[review_pos:merge_pos]
    if not any('!runtime.hydraHasOutstandingWork' in cond for cond in guard_conditions(between)):
        failures.append('settleHydraJob() must guard !runtime.hydraHasOutstandingWork before autoMergeHydraWork')

    after_merge = settle[merge_pos:]
    if not any('!runtime.hydraHasOutstandingWork' in cond for cond in guard_conditions(after_merge)):
        failures.append('settleHydraJob() must keep guarding !runtime.hydraHasOutstandingWork before closing the job')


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


def main():
    failures = []
    check_thread_runtime(RUNTIME.read_text(encoding='utf-8'), failures)
    check_thread_runtime_hydra(RUNTIME_HYDRA.read_text(encoding='utf-8'), failures)
    check_app_model_hydra2(HYDRA2.read_text(encoding='utf-8'), failures)
    check_hydra_prompts(PROMPTS.read_text(encoding='utf-8'), failures)

    if failures:
        for failure in failures:
            print(f'FAIL: {failure}', file=sys.stderr)
        return 1
    print('OK: Hydra job lifecycle across background tasks and closed-job refusals is intact')
    return 0


if __name__ == '__main__':
    sys.exit(main())
