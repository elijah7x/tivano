#!/usr/bin/env python3
"""Offline guard for live agy retry status visibility across AntigravitySession and ACPSession.

agy writes silent model-request retries only to its glog file, not stdout/stderr.
`AntigravitySession` provides the log path (`makeLogFileURL`), retry log parser
(`parseRetryDetails` / `retryLabelKey`), `.info` notice formatter (`retryNotice`),
and `AntigravityLogTailer`. `ACPSession` passes `--log-file` in `agy acp` launch
arguments, starts `AntigravityLogTailer` after the process starts, toggles
`setTurnActive(true)` at prompt start and `setTurnActive(false)` in `finishPrompt`,
deduplicates retry notices per attempt, and shuts the tailer down on `stop`,
`handleClose`, failed startup, and `deinit` so HydraWatchdog and isTransientFailure
stay untouched, while ThreadRuntime records Antigravity .info notices in
providerLastWarning for Hydra's stalled-head report.
"""
import json
import os
from pathlib import Path
import re
import sys

sys.dont_write_bytecode = True

ROOT = Path(os.environ.get('TIVANO_CHECK_ROOT') or Path(__file__).resolve().parents[1]).resolve()
SESSION = ROOT / 'Tivano/Services/Providers/AntigravitySession.swift'
ACP = ROOT / 'Tivano/Services/Providers/ACPSession.swift'
ACP_AGY = ROOT / 'Tivano/Services/Providers/ACPSession+Antigravity.swift'
ACP_CAP = ROOT / 'Tivano/Services/Providers/ACPCapabilities.swift'
RUNTIME = ROOT / 'Tivano/App/Runtime/ThreadRuntime.swift'
CATALOG = ROOT / 'Tivano/Resources/Localizable.xcstrings'

RETRY_REGEX_TEXT = r'run\.go:\d+\] Run: attempt (\d+) failed \((?:request failed: )?(.+)\), retrying in ([0-9.]+)(ms|s|m)'
RETRY_REGEX = re.compile(RETRY_REGEX_TEXT)

EXPECTED_ZH_HANS = {
    'Antigravity: the model request failed (%@); agy is retrying, attempt %lld.':
        'Antigravity：模型请求失败（%@），agy 正在重试，第 %lld 次。',
    'no response for 5 minutes': '5 分钟没有回应',
    'connection dropped': '连接中断',
    'network/DNS error': '网络或 DNS 错误',
    'rate limited': '被限流',
    'server busy': '服务器繁忙',
    'request failed': '请求失败',
}
EXPECTED_LANGUAGES = {'fr', 'ja', 'ko', 'zh-Hans', 'zh-Hant'}


def fail(message):
    print(f'FAIL: {message}', file=sys.stderr)
    raise SystemExit(1)


def between(text, start, end, label):
    for marker in (start, end):
        count = text.count(marker)
        if count != 1:
            fail(f'{label}: marker {marker!r} found {count} times, expected 1')
    start_idx = text.index(start)
    end_idx = text.index(end)
    if start_idx >= end_idx:
        fail(f'{label}: marker {start!r} does not precede {end!r}')
    return text[start_idx:end_idx]


def require(region, markers, label):
    for marker in markers:
        if marker not in region:
            fail(f'{label} is missing required marker: {marker!r}')


def require_any(region, alternatives, label):
    if not any(alt in region for alt in alternatives):
        fail(f'{label} is missing any of: {alternatives!r}')


def extract_block_at(text, start, search_from, marker, label):
    opening = text.find('{', search_from)
    if opening < 0:
        fail(f'{label}: no opening brace for {marker!r}')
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
                return text[start:index + 1]
        index += 1
    fail(f'{label}: no closing brace for {marker!r}')


def extract_block(text, marker, label):
    count = text.count(marker)
    if count != 1:
        fail(f'{label}: marker {marker!r} found {count} times, expected 1')
    start = text.index(marker)
    search_from = start + len(marker) - (1 if marker.endswith('{') else 0)
    return extract_block_at(text, start, search_from, marker, label)


def extract_func(text, signature, label, static=False):
    prefix = r'(?:(?:private|fileprivate|internal)\s+)?(?:mutating\s+)?' + (r'static\s+' if static else '') + r'func\s+'
    pattern = re.compile(r'(?m)^[ \t]*' + prefix + re.escape(signature))
    matches = list(pattern.finditer(text))
    if len(matches) != 1:
        fail(f'{label}: function {signature!r} found {len(matches)} times, expected 1')
    match = matches[0]
    search_from = match.end() - (1 if signature.endswith('{') else 0)
    return extract_block_at(text, match.start(), search_from, signature, label)


def map_retry_label(reason):
    lowered = reason.lower()
    if 'stream idle timeout' in lowered:
        return 'no response for 5 minutes'
    if lowered.endswith(': eof') or 'unexpected eof' in lowered:
        return 'connection dropped'
    if 'no such host' in lowered or 'i/o timeout' in lowered:
        return 'network/DNS error'
    if '429' in lowered or 'resource_exhausted' in lowered:
        return 'rate limited'
    if '503' in lowered or 'capacity' in lowered:
        return 'server busy'
    return 'request failed'


def parse_retry_line(line):
    match = RETRY_REGEX.search(line)
    if not match:
        return None
    attempt = int(match.group(1))
    reason = match.group(2)
    return attempt, map_retry_label(reason)


def check_sources():
    for path in (SESSION, ACP):
        if not path.is_file():
            fail(f'{path.relative_to(ROOT)} is missing')
    session = SESSION.read_text(encoding='utf-8')
    acp = ACP.read_text(encoding='utf-8')
    acp_agy = ACP_AGY.read_text(encoding='utf-8') if ACP_AGY.is_file() else ''
    acp_all = acp + ('\n' + acp_agy if acp_agy else '')

    # Helpers and tailer in AntigravitySession.swift.
    retry_section = between(session, '// MARK: - Retry log tailing', '// MARK: - Turn outcome', 'AntigravitySession retry section')
    require(
        retry_section,
        [
            'FileManager.default.homeDirectoryForCurrentUser',
            '.gemini/antigravity-cli/log',
            RETRY_REGEX_TEXT,
            'AppText.localized("Antigravity: the model request failed (%@); agy is retrying, attempt %lld.")',
            'Notice(level: .info,',
        ],
        'AntigravitySession retry section',
    )
    if '/Users/' in retry_section:
        fail('AntigravitySession retry section must not hardcode a /Users/ path')

    notice_fn = between(retry_section, 'static func retryNotice(', 'static func loginHint(', 'retryNotice()')
    for forbidden in ('.error', '.warning'):
        if forbidden in notice_fn:
            fail(f'retryNotice() must emit .info only, found forbidden level {forbidden!r}')

    require(session, ['final class AntigravityLogTailer'], 'AntigravitySession.swift')
    activate_fn = between(session, 'func setTurnActive(_ active: Bool)', 'func shutDown()', 'setTurnActive()')
    require(activate_fn, ['skipBacklog()'], 'setTurnActive() skips the previous turn backlog')
    if 'poll()\n                let timer' in activate_fn:
        fail('setTurnActive() must not replay the previous turn backlog')

    # Lifecycle and deduping in ACPSession.swift (+ ACPSession+Antigravity.swift).
    deinit_fn = extract_block(acp, 'isolated deinit {', 'ACPSession deinit')
    if 'antigravityLogTailer?.shutDown()' in deinit_fn or 'antigravityState.logTailer?.shutDown()' in deinit_fn:
        pass
    elif 'antigravityState.shutDownForDeinit()' in deinit_fn:
        state_block = extract_block(acp_all, 'struct AntigravityACPState', 'AntigravityACPState')
        shut_down_fn = extract_func(state_block, 'shutDownForDeinit()', 'AntigravityACPState.shutDownForDeinit()')
        require(shut_down_fn, ['logTailer?.shutDown()'], 'AntigravityACPState.shutDownForDeinit()')
    else:
        fail('ACPSession deinit is missing antigravityLogTailer?.shutDown()')

    launch_fn = extract_func(acp, 'launchArguments(logFileURL: URL?) -> [String]', 'ACPSession.launchArguments()')
    case_matches = list(re.finditer(r'(?m)^[ \t]*(?:case\b[^:]*:|default\s*:)', launch_fn))
    agy_branch = None
    for idx, match in enumerate(case_matches):
        if match.group(0).strip() == 'case .antigravity:':
            end = case_matches[idx + 1].start() if idx + 1 < len(case_matches) else launch_fn.rfind('}')
            agy_branch = launch_fn[match.start():end]
            break
    if agy_branch is None:
        fail('ACPSession.launchArguments() is missing case .antigravity:')
    require(agy_branch, ['antigravityLaunchArguments(logFileURL: logFileURL)'], 'ACPSession.launchArguments() .antigravity')
    agy_launch = extract_func(acp_all, 'antigravityLaunchArguments(logFileURL: URL?) -> [String]', 'ACPSession.antigravityLaunchArguments()')
    require(agy_launch, ['"--log-file"', 'logFileURL.path'], 'ACPSession.antigravityLaunchArguments()')

    start_fn = extract_func(acp, 'start(applyingSelection: Bool) async throws -> String', 'ACPSession.start()')
    require(
        start_fn,
        [
            'AntigravitySession.makeLogFileURL()',
            'launchArguments(logFileURL: logFileURL)',
            'try connection.start()',
        ],
        'ACPSession.start()',
    )
    require_any(
        start_fn,
        ('antigravityLogTailer?.shutDown()', 'antigravityState.logTailer?.shutDown()'),
        'ACPSession.start()',
    )
    if 'startAntigravityLogTailer(' in start_fn:
        if start_fn.index('startAntigravityLogTailer(') < start_fn.index('try connection.start()'):
            fail('ACPSession.start() must call startAntigravityLogTailer after connection.start() launches the process')
        tailer_fn = extract_func(acp_all, 'startAntigravityLogTailer(', 'startAntigravityLogTailer()')
        require(
            tailer_fn,
            [
                'AntigravityLogTailer(',
                'AntigravitySession.parseRetryDetails(line)',
                'emitAntigravityRetryNotice(',
            ],
            'startAntigravityLogTailer()',
        )
        require_any(
            tailer_fn,
            ('antigravityLogTailer?.shutDown()', 'antigravityState.logTailer?.shutDown()'),
            'startAntigravityLogTailer()',
        )
    else:
        require(
            start_fn,
            [
                'AntigravityLogTailer(',
                'AntigravitySession.parseRetryDetails(line)',
                'emitAntigravityRetryNotice(',
            ],
            'ACPSession.start()',
        )
        if start_fn.index('AntigravityLogTailer(') < start_fn.index('try connection.start()'):
            fail('ACPSession.start() must create AntigravityLogTailer after connection.start() launches the process')

    emit_fn = extract_func(acp_all, 'emitAntigravityRetryNotice(', 'emitAntigravityRetryNotice()')
    require(
        emit_fn,
        [
            'guard promptActive, !isStopping else { return }',
            'AntigravitySession.retryNotice(',
        ],
        'emitAntigravityRetryNotice()',
    )
    require_any(
        emit_fn,
        (
            'antigravityEmittedRetryAttempts.insert(attempt).inserted',
            'antigravityState.emittedRetryAttempts.insert(attempt).inserted',
        ),
        'emitAntigravityRetryNotice()',
    )
    for forbidden in ('.error', '.warning'):
        if forbidden in emit_fn:
            fail(f'emitAntigravityRetryNotice() must emit .info only, found forbidden level {forbidden!r}')

    send_fn = extract_func(acp, 'send(_ input: TurnInput) async throws', 'ACPSession.send()')
    require_any(
        send_fn,
        ('antigravityEmittedRetryAttempts.removeAll()', 'antigravityState.emittedRetryAttempts.removeAll()'),
        'ACPSession.send()',
    )
    require_any(
        send_fn,
        ('antigravityLogTailer?.setTurnActive(true)', 'antigravityState.logTailer?.setTurnActive(true)'),
        'ACPSession.send()',
    )

    interrupt_fn = extract_func(acp, 'interrupt() async', 'ACPSession.interrupt()')
    require(interrupt_fn, ['stop()', 'connection.notify("session/cancel"', 'self.connection?.close()'], 'ACPSession.interrupt()')

    stop_fn = extract_func(acp, 'stop()', 'ACPSession.stop()')
    require_any(
        stop_fn,
        ('antigravityLogTailer?.shutDown()', 'antigravityState.logTailer?.shutDown()'),
        'ACPSession.stop()',
    )
    require_any(
        stop_fn,
        ('antigravityEmittedRetryAttempts.removeAll()', 'antigravityState.emittedRetryAttempts.removeAll()'),
        'ACPSession.stop()',
    )

    finish_fn = extract_func(acp, 'finishPrompt(', 'ACPSession.finishPrompt()')
    require_any(
        finish_fn,
        ('antigravityLogTailer?.setTurnActive(false)', 'antigravityState.logTailer?.setTurnActive(false)'),
        'ACPSession.finishPrompt()',
    )
    require_any(
        finish_fn,
        ('antigravityEmittedRetryAttempts.removeAll()', 'antigravityState.emittedRetryAttempts.removeAll()'),
        'ACPSession.finishPrompt()',
    )

    close_fn = extract_func(acp, 'handleClose(', 'ACPSession.handleClose()')
    if 'handleAntigravityClose(' in close_fn:
        agy_close_fn = extract_func(acp_all, 'handleAntigravityClose(', 'handleAntigravityClose()')
        require_any(
            close_fn + '\n' + agy_close_fn,
            ('antigravityLogTailer?.shutDown()', 'antigravityState.logTailer?.shutDown()'),
            'ACPSession.handleClose() / handleAntigravityClose()',
        )
    else:
        require_any(
            close_fn,
            ('antigravityLogTailer?.shutDown()', 'antigravityState.logTailer?.shutDown()'),
            'ACPSession.handleClose()',
        )

    if not RUNTIME.is_file():
        fail(f'{RUNTIME.relative_to(ROOT)} is missing')
    runtime = RUNTIME.read_text(encoding='utf-8')
    notice_branch = between(
        runtime,
        'case .notice(let notice):',
        'case .usageLimit(let resetsAt):',
        'ThreadRuntime.swift .notice branch',
    )
    require(
        notice_branch,
        ['notice.level != .info || sessionSignature?.provider == .antigravity', 'providerLastWarning = notice.message'],
        'ThreadRuntime.swift .notice branch',
    )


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

    for key, expected_zh in EXPECTED_ZH_HANS.items():
        entry = strings.get(key)
        if not isinstance(entry, dict):
            fail(f'{CATALOG.relative_to(ROOT)} is missing key {key!r}')
        localizations = entry.get('localizations')
        if not isinstance(localizations, dict):
            fail(f'{CATALOG.relative_to(ROOT)} key {key!r} is missing localizations')
        missing_langs = sorted(EXPECTED_LANGUAGES - set(localizations.keys()))
        if missing_langs:
            fail(f'{CATALOG.relative_to(ROOT)} key {key!r} is missing languages: {missing_langs}')
        zh_val = localizations.get('zh-Hans', {}).get('stringUnit', {}).get('value')
        if zh_val != expected_zh:
            fail(f'{CATALOG.relative_to(ROOT)} key {key!r} zh-Hans={zh_val!r}, expected {expected_zh!r}')


def check_parser_mirror():
    cases = [
        (
            'I1118 10:09:39.657907     771 run.go:317] Run: attempt 1 failed '
            '(request failed: Post "https://daily-cloudcode-pa.googleapis.com/v1internal:streamGenerateContent?alt=sse": EOF), '
            'retrying in 4s',
            (1, 'connection dropped'),
        ),
        (
            'I1122 10:52:03.471245   60994 run.go:308] Run: attempt 1 failed '
            '(stream reading error: unexpected EOF), retrying in 4s',
            (1, 'connection dropped'),
        ),
        (
            'I1115 22:55:01.000000     123 run.go:317] Run: attempt 2 failed '
            '(request failed: stream idle timeout (5m0s): context deadline exceeded), '
            'retrying in 6.505268531s',
            (2, 'no response for 5 minutes'),
        ),
        (
            'I1118 10:09:39.657907     771 run.go:317] Run: attempt 1 failed '
            '(request failed: dial tcp: lookup oauth2.googleapis.com: no such host), '
            'retrying in 4s',
            (1, 'network/DNS error'),
        ),
        (
            'I1118 10:10:00.000000     771 run.go:317] Run: attempt 3 failed '
            '(request failed: HTTP 429 RESOURCE_EXHAUSTED), retrying in 500ms',
            (3, 'rate limited'),
        ),
        (
            'I1118 10:10:10.000000     771 run.go:317] Run: attempt 4 failed '
            '(request failed: 503 high capacity), retrying in 1.5m',
            (4, 'server busy'),
        ),
        (
            'I1118 10:10:20.000000     771 run.go:317] Run: attempt 5 failed '
            '(request failed: some other error), retrying in 8s',
            (5, 'request failed'),
        ),
        (
            'I1118 10:09:39.657907     771 run.go:100] Run: started turn',
            None,
        ),
    ]
    for line, expected in cases:
        actual = parse_retry_line(line)
        if actual != expected:
            fail(f'parse_retry_line({line!r}) = {actual!r}, expected {expected!r}')


def main():
    check_sources()
    check_localizations()
    check_parser_mirror()
    print('OK: agy ACP retry status log tailing, .info notice guards, localizations, and parser mirror passed')
    return 0


if __name__ == '__main__':
    sys.exit(main())
