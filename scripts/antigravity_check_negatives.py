#!/usr/bin/env python3
"""Negative-control referee for the 6 Antigravity/ACP source-guard scripts.

First verifies all 6 scripts pass against the real repository root, then injects
real historical bug regressions into temporary `TIVANO_CHECK_ROOT` trees (with
unchanged paths symlinked and only the mutated Swift file copied) and proves
each check script exits non-zero. Works both before and after Antigravity logic
splits into `ACPSession+Antigravity.swift` and `ACPCapabilities.swift`.
"""
import os
from pathlib import Path
import re
import subprocess
import sys
import tempfile

sys.dont_write_bytecode = True

ROOT = Path(__file__).resolve().parents[1]
REL_ACP = Path('Tivano/Services/Providers/ACPSession.swift')
REL_ACP_AGY = Path('Tivano/Services/Providers/ACPSession+Antigravity.swift')
REL_ACP_CAP = Path('Tivano/Services/Providers/ACPCapabilities.swift')

SCRIPTS = (
    'antigravity_acp_checks.py',
    'antigravity_effort_checks.py',
    'antigravity_mode_checks.py',
    'antigravity_result_checks.py',
    'antigravity_retry_status_checks.py',
    'hydra_idle_checks.py',
)


def fail(message):
    print(f'FAIL: {message}', file=sys.stderr)
    raise SystemExit(1)


def find_block_span(text, start, search_from):
    opening = text.find('{', search_from)
    if opening < 0:
        return None
    depth = 0
    in_string = False
    in_line_comment = False
    block_comment_depth = 0
    index = opening
    length = len(text)
    while index < length:
        ch = text[index]
        nxt = text[index + 1] if index + 1 < length else ''
        if in_line_comment:
            if ch == '\n':
                in_line_comment = False
            index += 1
            continue
        if block_comment_depth > 0:
            if ch == '/' and nxt == '*':
                block_comment_depth += 1
                index += 2
                continue
            if ch == '*' and nxt == '/':
                block_comment_depth -= 1
                index += 2
                continue
            index += 1
            continue
        if in_string:
            if ch == '\\':
                index += 2
                continue
            if ch == '"':
                in_string = False
            index += 1
            continue
        if ch == '/' and nxt == '/':
            in_line_comment = True
            index += 2
            continue
        if ch == '/' and nxt == '*':
            block_comment_depth = 1
            index += 2
            continue
        if ch == '"':
            in_string = True
            index += 1
            continue
        if ch == '{':
            depth += 1
        elif ch == '}':
            depth -= 1
            if depth == 0:
                return start, index + 1
        index += 1
    return None


def find_func_span(text, signature, static=False):
    prefix = r'(?:(?:private|fileprivate|internal)\s+)?(?:mutating\s+)?' + (r'static\s+' if static else '') + r'func\s+'
    pattern = re.compile(r'(?m)^[ \t]*' + prefix + re.escape(signature))
    matches = list(pattern.finditer(text))
    if len(matches) != 1:
        return None
    match = matches[0]
    search_from = match.end() - (1 if signature.endswith('{') else 0)
    return find_block_span(text, match.start(), search_from)


def find_var_span(text, signature):
    prefix = r'(?:(?:private|fileprivate|internal)\s+)?var\s+'
    pattern = re.compile(r'(?m)^[ \t]*' + prefix + re.escape(signature))
    matches = list(pattern.finditer(text))
    if len(matches) != 1:
        return None
    match = matches[0]
    return find_block_span(text, match.start(), match.end())


def read_rel(rel_path):
    full = ROOT / rel_path
    if not full.is_file():
        fail(f'expected source file is missing: {rel_path}')
    return full.read_text(encoding='utf-8')


def owner_rel_for_func(signature, static=False):
    agy_full = ROOT / REL_ACP_AGY
    if agy_full.is_file():
        agy_text = agy_full.read_text(encoding='utf-8')
        if find_func_span(agy_text, signature, static=static) is not None:
            return REL_ACP_AGY
    acp_text = read_rel(REL_ACP)
    if find_func_span(acp_text, signature, static=static) is not None:
        return REL_ACP
    fail(f'could not locate function {signature!r} in ACPSession.swift or ACPSession+Antigravity.swift')


def mutate_func(rel_path, signature, transform, label, static=False):
    text = read_rel(rel_path)
    span = find_func_span(text, signature, static=static)
    if span is None:
        fail(f'{label}: could not extract {signature!r} from {rel_path}')
    start, end = span
    body = text[start:end]
    mutated_body = transform(body)
    if mutated_body == body:
        fail(f'{label}: mutation produced no change in {rel_path} ({signature!r})')
    return {rel_path: text[:start] + mutated_body + text[end:]}


def mutate_cap_flag(flag, label):
    text = read_rel(REL_ACP_CAP)
    span = find_var_span(text, 'acpCapabilities: ACPCapabilities')
    if span is None:
        fail(f'{label}: could not locate var acpCapabilities: ACPCapabilities in {REL_ACP_CAP}')
    prop_start, prop_end = span
    prop = text[prop_start:prop_end]
    switch_match = re.search(r'(?m)^[ \t]*switch\s+self\b', prop)
    if switch_match:
        sw_span = find_block_span(prop, switch_match.start(), switch_match.end())
        if sw_span is None:
            fail(f'{label}: could not locate switch self block in {REL_ACP_CAP}')
        sw_start, sw_end = sw_span
        sw = prop[sw_start:sw_end]
        cases = list(re.finditer(r'(?m)^[ \t]*(?:case\b[^:]*:|default\s*:)', sw))
        for idx, case_match in enumerate(cases):
            if re.search(r'\.antigravity\b', case_match.group(0)):
                c_start = case_match.end()
                c_end = cases[idx + 1].start() if idx + 1 < len(cases) else len(sw) - 1
                case_body = sw[c_start:c_end]
                new_case = re.sub(rf'(\b{re.escape(flag)}\s*:\s*)true\b', r'\1false', case_body, count=1)
                if new_case == case_body:
                    fail(f'{label}: could not flip {flag}: true in .antigravity case of {REL_ACP_CAP}')
                new_sw = sw[:c_start] + new_case + sw[c_end:]
                new_prop = prop[:sw_start] + new_sw + prop[sw_end:]
                return {REL_ACP_CAP: text[:prop_start] + new_prop + text[prop_end:]}
        fail(f'{label}: missing .antigravity case in {REL_ACP_CAP}')
    new_prop = re.sub(
        rf'(?m)(^[^\n]*\b{re.escape(flag)}\s*:[^\n]*)\.antigravity\b',
        r'\1.cursor',
        prop,
        count=1,
    )
    if new_prop == prop:
        fail(f'{label}: could not mutate {flag} for .antigravity in {REL_ACP_CAP}')
    return {REL_ACP_CAP: text[:prop_start] + new_prop + text[prop_end:]}


def stage_tree(src_dir, dst_dir, mutations):
    dst_dir.mkdir(parents=True, exist_ok=True)
    expand_dirs = set()
    replace_files = {}
    for rel, content in mutations.items():
        parts = rel.parts
        if len(parts) == 1:
            replace_files[parts[0]] = content
        else:
            expand_dirs.add(parts[0])
    for entry in src_dir.iterdir():
        name = entry.name
        dst = dst_dir / name
        if name in replace_files:
            dst.write_text(replace_files[name], encoding='utf-8')
        elif name in expand_dirs:
            sub = {
                Path(*rel.parts[1:]): content
                for rel, content in mutations.items()
                if len(rel.parts) > 1 and rel.parts[0] == name
            }
            stage_tree(entry, dst, sub)
        else:
            os.symlink(entry, dst)


def run_check(script_name, check_root):
    env = dict(os.environ, PYTHONDONTWRITEBYTECODE='1', TIVANO_CHECK_ROOT=str(check_root))
    return subprocess.run(
        [sys.executable, '-B', str(ROOT / 'scripts' / script_name)],
        cwd=str(ROOT),
        env=env,
        capture_output=True,
        text=True,
        timeout=90,
    )


def build_negative_cases():
    cases = []
    acp_text = read_rel(REL_ACP)
    agy_full = ROOT / REL_ACP_AGY
    agy_text = agy_full.read_text(encoding='utf-8') if agy_full.is_file() else ''
    cap_exists = (ROOT / REL_ACP_CAP).is_file()

    # 1a. antigravity_acp_checks: Antigravity resumes via session/load or drops resumesViaSessionResume.
    open_span = find_func_span(
        acp_text,
        'openSession(_ connection: JSONRPCConnection, servers: JSONValue) async throws -> JSONValue',
    )
    if open_span is None:
        fail('could not extract openSession from ACPSession.swift')
    open_body = acp_text[open_span[0]:open_span[1]]
    if 'acpCapabilities.resumesViaSessionResume' in open_body and cap_exists:
        resume_mutations = mutate_cap_flag('resumesViaSessionResume', 'acp:resume-via-load')
    else:
        resume_mutations = mutate_func(
            REL_ACP,
            'openSession(_ connection: JSONRPCConnection, servers: JSONValue) async throws -> JSONValue',
            lambda body: body.replace('"session/resume"', '"session/load"', 1),
            'acp:resume-via-load',
        )
    cases.append(('acp:resume-via-load', 'antigravity_acp_checks.py', resume_mutations))

    # 1b. antigravity_acp_checks: applyModels overwrites Antigravity catalog (drops early return).
    if agy_text and find_func_span(agy_text, 'applyAntigravityModels(') is not None:
        models_mutations = mutate_func(
            REL_ACP_AGY,
            'applyAntigravityModels(',
            lambda body: body.replace('return true', 'return false', 1),
            'acp:apply-models-catalog-overwrite',
        )
    else:
        def drop_inline_return(body):
            m = re.search(r'if\s+configuration\.provider\s*==\s*\.antigravity\s*\{', body)
            if not m:
                return body
            span = find_block_span(body, m.start(), m.end() - 1)
            if span is None:
                return body
            sub = body[span[0]:span[1]]
            new_sub = re.sub(r'\breturn\b', '', sub, count=1)
            return body[:span[0]] + new_sub + body[span[1]:]

        models_mutations = mutate_func(
            REL_ACP,
            'applyModels(_ state: JSONValue)',
            drop_inline_return,
            'acp:apply-models-catalog-overwrite',
        )
    cases.append(('acp:apply-models-catalog-overwrite', 'antigravity_acp_checks.py', models_mutations))

    # 1c. antigravity_acp_checks: form elicitation disabled for Antigravity.
    req_span = find_func_span(acp_text, 'handleRequest(')
    if req_span is None:
        fail('could not extract handleRequest from ACPSession.swift')
    req_body = acp_text[req_span[0]:req_span[1]]
    if 'acpCapabilities.supportsFormElicitation' in req_body and cap_exists:
        elicit_mutations = mutate_cap_flag('supportsFormElicitation', 'acp:elicitation-disabled')
    else:
        elicit_mutations = mutate_func(
            REL_ACP,
            'handleRequest(',
            lambda body: body.replace(' || configuration.provider == .antigravity', '', 1),
            'acp:elicitation-disabled',
        )
    cases.append(('acp:elicitation-disabled', 'antigravity_acp_checks.py', elicit_mutations))

    # 2. antigravity_effort_checks: updateAntigravitySelection drops antigravitySeed merge.
    sel_owner = owner_rel_for_func('updateAntigravitySelection(')
    cases.append((
        'effort:missing-seed-merge',
        'antigravity_effort_checks.py',
        mutate_func(
            sel_owner,
            'updateAntigravitySelection(',
            lambda body: body.replace(
                'AntigravitySession.addingSeedRows(configuration.modelCatalog, seed: ProviderRegistry.antigravitySeed)',
                'configuration.modelCatalog',
                1,
            ),
            'effort:missing-seed-merge',
        ),
    ))

    # 3. antigravity_mode_checks: antigravityLaunchArguments reintroduces forbidden --mode flag.
    launch_owner = owner_rel_for_func('antigravityLaunchArguments(logFileURL: URL?) -> [String]')
    cases.append((
        'mode:forbidden-stream-json-flag',
        'antigravity_mode_checks.py',
        mutate_func(
            launch_owner,
            'antigravityLaunchArguments(logFileURL: URL?) -> [String]',
            lambda body: body.replace('return arguments', 'arguments += ["--mode", "default"]\n        return arguments', 1),
            'mode:forbidden-stream-json-flag',
        ),
    ))

    # 4. antigravity_result_checks: close handler emits .exited while isStopping is true.
    if agy_text and find_func_span(agy_text, 'handleAntigravityClose(') is not None:
        close_mutations = mutate_func(
            REL_ACP_AGY,
            'handleAntigravityClose(',
            lambda body: re.sub(r'guard\s+!isStopping\s+else\s*\{\s*return(?:\s+true)?\s*\}', '', body, count=1),
            'result:close-emits-exited-while-stopping',
        )
    else:
        def drop_agy_stopping_guard(body):
            idx = body.rfind('if configuration.provider == .antigravity')
            if idx < 0:
                return body
            tail = body[idx:]
            new_tail = tail.replace('guard !isStopping else { return }', '', 1)
            return body[:idx] + new_tail

        close_mutations = mutate_func(
            REL_ACP,
            'handleClose(',
            drop_agy_stopping_guard,
            'result:close-emits-exited-while-stopping',
        )
    cases.append(('result:close-emits-exited-while-stopping', 'antigravity_result_checks.py', close_mutations))

    # 5. antigravity_retry_status_checks: emitAntigravityRetryNotice drops attempt deduplication.
    emit_owner = owner_rel_for_func('emitAntigravityRetryNotice(')
    cases.append((
        'retry:missing-attempt-dedup',
        'antigravity_retry_status_checks.py',
        mutate_func(
            emit_owner,
            'emitAntigravityRetryNotice(',
            lambda body: re.sub(
                r'(?:antigravityEmittedRetryAttempts|antigravityState\.emittedRetryAttempts)\.insert\(attempt\)\.inserted',
                'true',
                body,
                count=1,
            ),
            'retry:missing-attempt-dedup',
        ),
    ))

    # 6. hydra_idle_checks: antigravityLaunchArguments reintroduces --print-timeout cap.
    cases.append((
        'hydra_idle:print-timeout-reintroduced',
        'hydra_idle_checks.py',
        mutate_func(
            launch_owner,
            'antigravityLaunchArguments(logFileURL: URL?) -> [String]',
            lambda body: body.replace('return arguments', 'arguments += ["--print-timeout", "300"]\n        return arguments', 1),
            'hydra_idle:print-timeout-reintroduced',
        ),
    ))

    return cases


def main():
    # Step 1: all 6 scripts must pass cleanly against real ROOT.
    for script_name in SCRIPTS:
        result = run_check(script_name, ROOT)
        if result.returncode != 0:
            detail = (result.stderr or result.stdout).strip()
            fail(f'baseline {script_name} failed against real ROOT (exit {result.returncode}):\n{detail}')

    # Step 2: every injected regression must cause its check script to exit non-zero.
    cases = build_negative_cases()
    covered_scripts = set()
    for label, script_name, mutations in cases:
        covered_scripts.add(script_name)
        with tempfile.TemporaryDirectory(prefix='tivano-agy-neg-') as temp:
            temp_root = Path(temp).resolve()
            stage_tree(ROOT, temp_root, mutations)
            result = run_check(script_name, temp_root)
            if result.returncode == 0:
                fail(f'negative control {label!r} unexpectedly passed {script_name} (expected non-zero exit)')

    missing = sorted(set(SCRIPTS) - covered_scripts)
    if missing:
        fail(f'negative controls did not cover all 6 scripts; missing: {missing}')

    print(f'PASS: all {len(SCRIPTS)} Antigravity/ACP checks passed baseline and caught all {len(cases)} injected regressions.')
    return 0


if __name__ == '__main__':
    sys.exit(main())
