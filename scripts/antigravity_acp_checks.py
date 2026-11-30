#!/usr/bin/env python3
"""Offline guard for Antigravity's `agy acp` integration boundaries.

Verifies the structural invariants that keep Antigravity interactive chats routed
through `ACPSession`:
- `ThreadRuntime` constructs `ACPSession` for `.antigravity` and no longer
  instantiates `AntigravitySession(configuration:)`.
- `SessionSignature` relaunches Antigravity on runtime mode changes, not on
  model, effort, fast, or interaction mode changes.
- `ProviderKind.supportsImages` includes `.antigravity`.
- `ACPSession` resumes Antigravity sessions with `session/resume`.
- `ACPSession` enables elicitation for `.antigravity` in both
  `clientCapabilities` and the `elicitation/create` handler gate.
- `applyModels` and `applyConfigOptions` do not overwrite Antigravity's
  `agy models` catalog.
- The old-`agy` upgrade message is wired in `ACPSession.swift` and localized in
  `Localizable.xcstrings` (including `zh-Hans`).
- `AntigravitySession` is a helper `enum` without `ProviderSession` conformance.
"""
import json
import os
from pathlib import Path
import re
import sys

ROOT = Path(os.environ.get('TIVANO_CHECK_ROOT') or Path(__file__).resolve().parents[1]).resolve()
ACP = ROOT / 'Tivano/Services/Providers/ACPSession.swift'
ACP_AGY = ROOT / 'Tivano/Services/Providers/ACPSession+Antigravity.swift'
ACP_CAP = ROOT / 'Tivano/Services/Providers/ACPCapabilities.swift'
SESSION = ROOT / 'Tivano/Services/Providers/AntigravitySession.swift'
RUNTIME = ROOT / 'Tivano/App/Runtime/ThreadRuntime.swift'
PROVIDER = ROOT / 'Tivano/Core/Models/Provider.swift'
CATALOG = ROOT / 'Tivano/Resources/Localizable.xcstrings'
RUNNER = ROOT / 'Tivano/App/Control/EphemeralAgentRunner.swift'

OLD_AGY_KEY = 'Antigravity needs agy 1.5.0 or later for Tivano chats. Update the Antigravity CLI and try again.'
OLD_AGY_ZH = 'Tivano 对话需要 agy 1.5.0 或更高版本。请更新 Antigravity CLI 后重试。'
EXPECTED_LANGUAGES = {'fr', 'ja', 'ko', 'zh-Hans', 'zh-Hant'}


def fail(message):
    print(f'FAIL: {message}', file=sys.stderr)
    raise SystemExit(1)


def source(path):
    if not path.is_file():
        fail(f'{path.relative_to(ROOT)} is missing')
    return path.read_text(encoding='utf-8')


def label_for(path):
    return str(path.relative_to(ROOT)) if isinstance(path, Path) else str(path)


def load_acp_sources():
    acp = source(ACP)
    acp_agy = source(ACP_AGY) if ACP_AGY.is_file() else ''
    acp_all = acp + ('\n' + acp_agy if acp_agy else '')
    return acp, acp_agy, acp_all


def extract_delimited_at(text, start, search_from, marker, open_ch, close_ch, path):
    opening = text.find(open_ch, search_from)
    if opening < 0:
        fail(f'{label_for(path)}: no opening {open_ch!r} for {marker!r}')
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
        if ch == open_ch:
            depth += 1
        elif ch == close_ch:
            depth -= 1
            if depth == 0:
                return text[start:index + 1]
        index += 1
    fail(f'{label_for(path)}: no closing {close_ch!r} for {marker!r}')


def extract_delimited(text, marker, open_ch, close_ch, path):
    count = text.count(marker)
    if count != 1:
        fail(f'{label_for(path)}: marker {marker!r} found {count} times, expected 1')
    start = text.index(marker)
    search_from = start + len(marker) - (1 if marker.endswith(open_ch) else 0)
    return extract_delimited_at(text, start, search_from, marker, open_ch, close_ch, path)


def extract_block(text, marker, path):
    return extract_delimited(text, marker, '{', '}', path)


def extract_call(text, marker, path):
    return extract_delimited(text, marker, '(', ')', path)


def extract_func(text, signature, path, static=False):
    prefix = r'(?:(?:private|fileprivate|internal)\s+)?' + (r'static\s+' if static else '') + r'func\s+'
    pattern = re.compile(r'(?m)^[ \t]*' + prefix + re.escape(signature))
    matches = list(pattern.finditer(text))
    if len(matches) != 1:
        fail(f'{label_for(path)}: function {signature!r} found {len(matches)} times, expected 1')
    match = matches[0]
    search_from = match.end() - (1 if signature.endswith('{') else 0)
    return extract_delimited_at(text, match.start(), search_from, signature, '{', '}', path)


def extract_var(text, signature, path):
    prefix = r'(?:(?:private|fileprivate|internal)\s+)?var\s+'
    pattern = re.compile(r'(?m)^[ \t]*' + prefix + re.escape(signature))
    matches = list(pattern.finditer(text))
    if len(matches) != 1:
        fail(f'{label_for(path)}: property {signature!r} found {len(matches)} times, expected 1')
    match = matches[0]
    return extract_delimited_at(text, match.start(), match.end(), signature, '{', '}', path)


def check_antigravity_capability(flag):
    cap = source(ACP_CAP)
    if 'struct ACPCapabilities' not in cap:
        fail(f'{ACP_CAP.relative_to(ROOT)}: missing struct ACPCapabilities')
    cap_prop = extract_var(cap, 'acpCapabilities: ACPCapabilities', ACP_CAP)
    switch_match = re.search(r'(?m)^[ \t]*switch\s+self\b', cap_prop)
    if switch_match:
        switch_block = extract_delimited_at(cap_prop, switch_match.start(), switch_match.end(), 'switch self', '{', '}', ACP_CAP)
        cases = list(re.finditer(r'(?m)^[ \t]*(?:case\b[^:]*:|default\s*:)', switch_block))
        agy_body = None
        for idx, case_match in enumerate(cases):
            if re.search(r'\.antigravity\b', case_match.group(0)):
                end = cases[idx + 1].start() if idx + 1 < len(cases) else len(switch_block) - 1
                agy_body = switch_block[case_match.end():end]
                break
        if agy_body is None:
            fail(f'{ACP_CAP.relative_to(ROOT)}: acpCapabilities switch is missing .antigravity case')
        if not re.search(rf'\b{re.escape(flag)}\s*:\s*true\b', agy_body):
            fail(f'{ACP_CAP.relative_to(ROOT)}: .antigravity case must set {flag}: true')
    else:
        line_match = re.search(rf'(?m)^[^\n]*\b{re.escape(flag)}\s*:[^\n]*\.antigravity\b[^\n]*$', cap_prop)
        if not line_match or '!= .antigravity' in line_match.group(0):
            fail(f'{ACP_CAP.relative_to(ROOT)}: acpCapabilities must enable {flag} for .antigravity')


def check_thread_runtime():
    runtime = source(RUNTIME)

    # 1. Session factory routes .antigravity to ACPSession and never constructs AntigravitySession.
    make_session = extract_block(runtime, 'func makeSession(resumeID: String?) -> any ProviderSession', RUNTIME)
    if not re.search(r'case\s+[^\n]*\.antigravity[^\n]*:\s*ACPSession\(configuration:\s*configuration\)', make_session):
        fail(f'{RUNTIME.relative_to(ROOT)}: makeSession() must list .antigravity in the ACPSession case')
    if 'AntigravitySession(configuration:' in runtime:
        fail(f'{RUNTIME.relative_to(ROOT)}: must no longer call AntigravitySession(configuration:)')
    runner = source(RUNNER)
    if 'AntigravitySession(configuration:' in runner or not re.search(r'case [^\n]*\.antigravity[^\n]*: ACPSession\(configuration: configuration\)', runner):
        fail(f'{RUNNER.relative_to(ROOT)}: the agent bridge must run Antigravity through ACPSession')

    # 2. SessionSignature relaunches Antigravity on runtimeMode, not model/effort/fast/interaction.
    sig_struct = extract_block(runtime, 'private struct SessionSignature: Equatable', RUNTIME)
    if re.search(r'\bvar\s+(launchModel|model)\b', sig_struct):
        fail(f'{RUNTIME.relative_to(ROOT)}: SessionSignature must not relaunch sessions on model changes')

    sig_call = extract_call(runtime, 'let signature = SessionSignature(', RUNTIME)
    field_lines = {}
    for line in sig_call.splitlines():
        stripped = line.strip()
        match = re.match(r'^([A-Za-z_][A-Za-z0-9_]*)\s*:', stripped)
        if match:
            field_lines[match.group(1)] = stripped

    for required_field in ('launchRuntimeMode', 'launchEffort', 'launchFast', 'launchInteraction'):
        if required_field not in field_lines:
            fail(f'{RUNTIME.relative_to(ROOT)}: SessionSignature(...) is missing field {required_field!r}')
    if '.antigravity' not in field_lines['launchRuntimeMode']:
        fail(f'{RUNTIME.relative_to(ROOT)}: SessionSignature.launchRuntimeMode must include .antigravity')
    for no_relaunch_field in ('launchEffort', 'launchFast', 'launchInteraction'):
        if '.antigravity' in field_lines[no_relaunch_field]:
            fail(f'{RUNTIME.relative_to(ROOT)}: SessionSignature.{no_relaunch_field} must not relaunch .antigravity')
    for model_field in ('model', 'launchModel'):
        if model_field in field_lines:
            fail(f'{RUNTIME.relative_to(ROOT)}: SessionSignature(...) must not carry {model_field!r}')


def check_provider():
    provider = source(PROVIDER)
    supports_images = extract_block(provider, 'var supportsImages: Bool', PROVIDER)
    if 'self !=' not in supports_images:
        fail(f'{PROVIDER.relative_to(ROOT)}: supportsImages shape changed unexpectedly; verify .antigravity stays included')
    if '.antigravity' in supports_images:
        fail(f'{PROVIDER.relative_to(ROOT)}: supportsImages must not exclude .antigravity')


def check_acp_session():
    acp, _acp_agy, acp_all = load_acp_sources()

    # 4. ACPSession resumes Antigravity with session/resume.
    open_session = extract_func(
        acp,
        'openSession(_ connection: JSONRPCConnection, servers: JSONValue) async throws -> JSONValue',
        ACP,
    )
    resume_cap_match = re.search(r'if\b[^\n]*\bacpCapabilities\.resumesViaSessionResume\b[^\n]*\{', open_session)
    if resume_cap_match and re.search(r'!\s*(?:configuration\.provider\.)?acpCapabilities\.resumesViaSessionResume\b', resume_cap_match.group(0)):
        resume_cap_match = None
    resume_direct_match = re.search(r'if\b[^\n]*\.antigravity\b[^\n]*\{', open_session)
    if resume_direct_match and '!= .antigravity' in resume_direct_match.group(0):
        resume_direct_match = None
    if resume_cap_match:
        check_antigravity_capability('resumesViaSessionResume')
        resume_match = resume_cap_match
    elif resume_direct_match:
        resume_match = resume_direct_match
    else:
        fail(f'{ACP.relative_to(ROOT)}: openSession() has no .antigravity or resumesViaSessionResume branch for session/resume')
    resume_branch = extract_delimited_at(open_session, resume_match.start(), resume_match.end() - 1, resume_match.group(0), '{', '}', ACP)
    for token in ('canResumeSessions', '"session/resume"'):
        if token not in resume_branch:
            fail(f'{ACP.relative_to(ROOT)}: openSession() .antigravity resume branch is missing {token!r}')
    if '"session/load"' in resume_branch:
        fail(f'{ACP.relative_to(ROOT)}: Antigravity must resume via session/resume, not session/load')

    # 5. Elicitation enabled for .antigravity in both clientCapabilities and elicitation/create gate.
    capabilities = extract_var(acp, 'clientCapabilities: JSONValue', ACP)
    elicitation_cap_match = re.search(r'if\b[^\n]*\bacpCapabilities\.supportsFormElicitation\b[^\n]*\{', capabilities)
    if elicitation_cap_match and re.search(r'!\s*(?:configuration\.provider\.)?acpCapabilities\.supportsFormElicitation\b', elicitation_cap_match.group(0)):
        elicitation_cap_match = None
    elicitation_direct_match = re.search(r'if\b[^\n]*\.antigravity\b[^\n]*\{', capabilities)
    if elicitation_direct_match and '!= .antigravity' in elicitation_direct_match.group(0):
        elicitation_direct_match = None
    if elicitation_cap_match:
        check_antigravity_capability('supportsFormElicitation')
        elicitation_match = elicitation_cap_match
    elif elicitation_direct_match:
        elicitation_match = elicitation_direct_match
    else:
        fail(f'{ACP.relative_to(ROOT)}: clientCapabilities does not enable elicitation for .antigravity')
    elicitation_cap_block = extract_delimited_at(capabilities, elicitation_match.start(), elicitation_match.end() - 1, elicitation_match.group(0), '{', '}', ACP)
    if 'capabilities["elicitation"]' not in elicitation_cap_block:
        fail(f'{ACP.relative_to(ROOT)}: clientCapabilities .antigravity branch must set capabilities["elicitation"]')

    handle_request = extract_func(acp, 'handleRequest(', ACP)
    gate_match = re.search(r'if\s+method\s*==\s*"elicitation/create"[^\{]+\{', handle_request, re.DOTALL)
    if not gate_match:
        fail(f'{ACP.relative_to(ROOT)}: handleRequest() is missing the elicitation/create gate')
    gate_header = gate_match.group(0)
    uses_cap_elicitation = (
        re.search(r'\bacpCapabilities\.supportsFormElicitation\b', gate_header) is not None
        and re.search(r'!\s*(?:configuration\.provider\.)?acpCapabilities\.supportsFormElicitation\b', gate_header) is None
    )
    if uses_cap_elicitation:
        check_antigravity_capability('supportsFormElicitation')
    elif 'configuration.provider == .antigravity' not in gate_header:
        fail(f'{ACP.relative_to(ROOT)}: handleRequest() elicitation/create gate must include configuration.provider == .antigravity or acpCapabilities.supportsFormElicitation')

    # 6. applyModels and applyConfigOptions guard-return for .antigravity without replacing catalog.
    apply_models = extract_func(acp, 'applyModels(_ state: JSONValue)', ACP)
    # Antigravity only records the advertised variant ids for session/set_model, then returns.
    delegated_models = re.search(r'if\s+applyAntigravityModels\(\s*state\s*\)\s*\{\s*return\s*\}', apply_models)
    inline_models = re.search(r'if\s+configuration\.provider\s*==\s*\.antigravity\s*\{', apply_models)
    if delegated_models:
        guard_pos = delegated_models.start()
        agy_models_fn = extract_func(acp_all, 'applyAntigravityModels(', 'ACPSession(+Antigravity)')
        if 'configuration.provider == .antigravity' not in agy_models_fn:
            fail('applyAntigravityModels() must check configuration.provider == .antigravity')
        if not re.search(r'\b(?:antigravityModelIDs|antigravityState\.modelIDs)\s*=\s*Set\(', agy_models_fn):
            fail('applyAntigravityModels() must record advertised modelIDs')
        if 'return true' not in agy_models_fn:
            fail('applyAntigravityModels() must return true for .antigravity')
    elif inline_models:
        guard_pos = inline_models.start()
        inline_block = extract_delimited_at(apply_models, inline_models.start(), inline_models.end() - 1, inline_models.group(0), '{', '}', ACP)
        if not re.search(r'\b(?:antigravityModelIDs|antigravityState\.modelIDs)\s*=\s*Set\(', inline_block):
            fail(f'{ACP.relative_to(ROOT)}: applyModels() is missing the .antigravity modelIDs recording')
        if not re.search(r'\breturn\s*\}$', inline_block.strip()):
            fail(f'{ACP.relative_to(ROOT)}: applyModels() .antigravity block must return before touching the catalog')
    else:
        fail(f'{ACP.relative_to(ROOT)}: applyModels() is missing the .antigravity early-return block')
    for catalog_write in ('models =', 'onEvent?(.models('):
        if catalog_write not in apply_models:
            fail(f'{ACP.relative_to(ROOT)}: applyModels() missing expected {catalog_write!r} marker')
        if guard_pos > apply_models.index(catalog_write):
            fail(f'{ACP.relative_to(ROOT)}: applyModels() must guard-return for .antigravity before {catalog_write!r}')

    apply_config = extract_func(acp, 'applyConfigOptions(_ options: [JSONValue])', ACP)
    if 'case "model":' not in apply_config or 'case "mode":' not in apply_config:
        fail(f'{ACP.relative_to(ROOT)}: applyConfigOptions() missing case "model": / case "mode": markers')
    model_case = apply_config[apply_config.index('case "model":'):apply_config.index('case "mode":')]
    delegated_model_opt = re.search(r'if\s+applyAntigravityModelOption\(\s*values\s*\)\s*\{\s*break\s*\}', model_case)
    inline_model_opt = re.search(r'if\s+configuration\.provider\s*==\s*\.antigravity\s*\{', model_case)
    if delegated_model_opt:
        model_guard_pos = delegated_model_opt.start()
        agy_opt_fn = extract_func(acp_all, 'applyAntigravityModelOption(', 'ACPSession(+Antigravity)')
        if 'configuration.provider == .antigravity' not in agy_opt_fn:
            fail('applyAntigravityModelOption() must check configuration.provider == .antigravity')
        if not re.search(r'\b(?:antigravityModelValues|antigravityState\.modelValues)\s*=\s*Set\(', agy_opt_fn):
            fail('applyAntigravityModelOption() must record advertised modelValues')
        if 'return true' not in agy_opt_fn:
            fail('applyAntigravityModelOption() must return true for .antigravity')
    elif inline_model_opt:
        model_guard_pos = inline_model_opt.start()
        opt_block = extract_delimited_at(model_case, inline_model_opt.start(), inline_model_opt.end() - 1, inline_model_opt.group(0), '{', '}', ACP)
        if not re.search(r'\b(?:antigravityModelValues|antigravityState\.modelValues)\s*=\s*Set\(', opt_block) or 'break' not in opt_block:
            fail(f'{ACP.relative_to(ROOT)}: applyConfigOptions() case "model": must short-circuit .antigravity before rewriting models')
    else:
        fail(f'{ACP.relative_to(ROOT)}: applyConfigOptions() case "model": must short-circuit .antigravity before rewriting models')
    if 'models =' not in model_case or model_guard_pos > model_case.index('models ='):
        fail(f'{ACP.relative_to(ROOT)}: applyConfigOptions() case "model": must guard .antigravity before models =')
    guard_token = 'guard configuration.provider != .antigravity else { return }'
    if guard_token not in apply_config:
        fail(f'{ACP.relative_to(ROOT)}: applyConfigOptions() is missing {guard_token!r}')
    for catalog_write in ('models = models.map', 'onEvent?(.models('):
        if catalog_write not in apply_config:
            fail(f'{ACP.relative_to(ROOT)}: applyConfigOptions() missing expected {catalog_write!r} marker')
        if apply_config.index(guard_token) > apply_config.index(catalog_write):
            fail(f'{ACP.relative_to(ROOT)}: applyConfigOptions() must guard-return for .antigravity before {catalog_write!r}')

    # 7a. Old-agy upgrade message exists in ACPSession / ACPSession+Antigravity.
    localized_old_agy = f'AppText.localized("{OLD_AGY_KEY}")'
    start_error = extract_func(acp_all, 'antigravityStartError(', 'ACPSession(+Antigravity)', static=True)
    handle_close = extract_func(acp, 'handleClose(', ACP)
    if 'isUnsupportedOldAgy(' not in start_error or localized_old_agy not in start_error:
        fail(f'antigravityStartError() must report {OLD_AGY_KEY!r} for unsupported old agy')
    if 'handleAntigravityClose(' in handle_close:
        if not re.search(r'if\s+handleAntigravityClose\(\s*tail\s*\)\s*\{\s*return\s*\}', handle_close):
            fail(f'{ACP.relative_to(ROOT)}: handleClose() must return when handleAntigravityClose(tail) handles close')
        agy_close = extract_func(acp_all, 'handleAntigravityClose(', 'ACPSession(+Antigravity)')
        if 'configuration.provider == .antigravity' not in agy_close:
            fail('handleAntigravityClose() must guard configuration.provider == .antigravity')
        if 'isUnsupportedOldAgy(' not in agy_close or localized_old_agy not in agy_close:
            fail(f'handleAntigravityClose() must report {OLD_AGY_KEY!r} for unsupported old agy')
    else:
        if 'Self.isUnsupportedOldAgy(' not in handle_close or localized_old_agy not in handle_close:
            fail(f'{ACP.relative_to(ROOT)}: handleClose() must report {OLD_AGY_KEY!r} for unsupported old agy')


def check_localizations():
    if not CATALOG.is_file():
        fail(f'{CATALOG.relative_to(ROOT)} is missing')
    try:
        catalog = json.loads(CATALOG.read_text(encoding='utf-8'))
    except ValueError as error:
        fail(f'{CATALOG.relative_to(ROOT)} is not valid JSON: {error}')
    strings = catalog.get('strings')
    if not isinstance(strings, dict):
        fail(f'{CATALOG.relative_to(ROOT)} has no strings dictionary')

    entry = strings.get(OLD_AGY_KEY)
    if not isinstance(entry, dict):
        fail(f'{CATALOG.relative_to(ROOT)} is missing key {OLD_AGY_KEY!r}')
    localizations = entry.get('localizations')
    if not isinstance(localizations, dict):
        fail(f'{CATALOG.relative_to(ROOT)} key {OLD_AGY_KEY!r} has no localizations')
    missing_langs = sorted(EXPECTED_LANGUAGES - set(localizations.keys()))
    if missing_langs:
        fail(f'{CATALOG.relative_to(ROOT)} key {OLD_AGY_KEY!r} is missing languages: {missing_langs}')
    zh_val = localizations.get('zh-Hans', {}).get('stringUnit', {}).get('value')
    if not isinstance(zh_val, str) or not zh_val.strip():
        fail(f'{CATALOG.relative_to(ROOT)} key {OLD_AGY_KEY!r} has an empty zh-Hans translation')
    if zh_val != OLD_AGY_ZH:
        fail(f'{CATALOG.relative_to(ROOT)} key {OLD_AGY_KEY!r} zh-Hans={zh_val!r}, expected {OLD_AGY_ZH!r}')


def check_antigravity_session_enum():
    session = source(SESSION)
    if not re.search(r'(?m)^enum\s+AntigravitySession\s*\{', session):
        fail(f'{SESSION.relative_to(ROOT)}: AntigravitySession must be declared as a bare enum with no ProviderSession conformance')
    if re.search(r'\bclass\s+AntigravitySession\b', session):
        fail(f'{SESSION.relative_to(ROOT)}: AntigravitySession must not be a class')
    if re.search(r'\b(enum|struct|class|extension)\s+AntigravitySession\b[^\n{]*ProviderSession', session):
        fail(f'{SESSION.relative_to(ROOT)}: AntigravitySession must not conform to ProviderSession')


def check_selection_and_limits():
    """Review guards: a missing mode or model is never silently replaced, and a
    limit-truncated turn is not reported as completed."""
    acp, _acp_agy, acp_all = load_acp_sources()
    selection = extract_func(acp_all, 'updateAntigravitySelection(', 'ACPSession(+Antigravity)')
    for token in ('guard availableModeIDs.contains(wantedMode) else {',
                  'throw ProviderError.failed(AppText.localized("Antigravity did not offer the requested permission or plan mode.',
                  '"session/set_model"',
                  'Antigravity does not offer %@ right now, so this turn uses %@.'):
        if token not in selection:
            fail(f'updateAntigravitySelection() is missing {token!r}')
    if not any(token in selection for token in ('antigravityModelIDs.contains', 'antigravityState.modelIDs.contains')):
        fail('updateAntigravitySelection() is missing antigravityModelIDs.contains / antigravityState.modelIDs.contains')
    if not any(token in selection for token in ('antigravityReportedModels', 'antigravityState.reportedModels')):
        fail('updateAntigravitySelection() is missing antigravityReportedModels / antigravityState.reportedModels')
    finish = extract_func(acp, 'finishPrompt(', ACP)
    marker = 'configuration.provider == .antigravity, stopReason == "max_tokens" || stopReason == "max_turn_requests"'
    if marker not in finish or 'Antigravity stopped at a limit before completing the turn.' not in finish:
        fail(f'{ACP.relative_to(ROOT)}: finishPrompt() must fail Antigravity turns that stop at max_tokens/max_turn_requests')
    catalog = json.loads(source(CATALOG))['strings']
    for key in ('Antigravity does not offer %@ right now, so this turn uses %@. Refresh Antigravity\'s models in Settings and choose one again.',
                'its default model',
                'Antigravity did not offer the requested permission or plan mode. Update the Antigravity CLI and try again.',
                'Antigravity stopped at a limit before completing the turn.'):
        zh = catalog.get(key, {}).get('localizations', {}).get('zh-Hans', {}).get('stringUnit', {}).get('value')
        if not zh:
            fail(f'{CATALOG.relative_to(ROOT)}: key {key!r} needs a zh-Hans translation')


def check_error_mapping():
    """Startup deadlines map to the retryable localized timeout message, and
    failed turns retain RPCError.data details in `evidence`."""
    acp, _acp_agy, acp_all = load_acp_sources()
    start_error = extract_func(acp_all, 'antigravityStartError(', 'ACPSession(+Antigravity)', static=True)
    for token in (
        'if error is SessionDeadlineError',
        'ProviderError.failed(AppText.localized("Antigravity did not finish starting in time."))',
    ):
        if token not in start_error:
            fail(f'antigravityStartError() is missing {token!r}')
    if start_error.index('if error is SessionDeadlineError') > start_error.index('isUnsupportedOldAgy('):
        fail('antigravityStartError() must map SessionDeadlineError before other checks')

    start_fn = extract_func(acp, 'start(applyingSelection: Bool) async throws -> String', ACP)
    auth_marker = 'deadlineRequest(connection, "authenticate", ["methodId": .string(methodID)])'
    open_marker = 'try await openSession(connection)'
    if 'authenticateAntigravity(' in start_fn:
        if not re.search(r'session\s*=\s*try\s+await\s+authenticateAntigravity\(', start_fn):
            fail(f'{ACP.relative_to(ROOT)}: start() must assign session from authenticateAntigravity(...)')
        auth_region = extract_func(acp_all, 'authenticateAntigravity(', 'ACPSession(+Antigravity)')
        auth_label = 'authenticateAntigravity()'
    else:
        auth_region = start_fn
        auth_label = f'{ACP.relative_to(ROOT)}: start()'
    if auth_marker not in auth_region:
        fail(f'{auth_label} is missing Antigravity authenticate request')
    after_auth = auth_region[auth_region.index(auth_marker):]
    if open_marker not in after_auth:
        fail(f'{auth_label} is missing post-authenticate openSession retry')
    auth_catch = after_auth[:after_auth.index(open_marker)]
    if not re.search(r'Self\.antigravityStartError\(error,\s*tail:\s*(?:process\.errorTail|tail)\)', auth_catch):
        fail(f'{auth_label} authenticate catch must map deadlines through antigravityStartError')

    finish = extract_func(acp, 'finishPrompt(', ACP)
    agy_branch = extract_block(finish, '} else if configuration.provider == .antigravity {', ACP)
    for token in (
        'let evidence = Self.antigravityErrorText(error)',
        'AntigravitySession.loginHint(in: evidence) ?? evidence',
    ):
        if token not in agy_branch:
            fail(f'{ACP.relative_to(ROOT)}: finishPrompt() .antigravity branch is missing {token!r}')


def main():
    check_thread_runtime()
    check_provider()
    check_acp_session()
    check_localizations()
    check_antigravity_session_enum()
    check_selection_and_limits()
    check_error_mapping()
    print('OK: Antigravity ACP routing, SessionSignature, images, resume, elicitation, catalog guards, old-agy message, and helper enum passed')
    return 0


if __name__ == '__main__':
    sys.exit(main())
