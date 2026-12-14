#!/usr/bin/env python3
"""Offline static checks for composer warm-up deferral and cached accent NSColor.

Enforces three invariants across ThreadRuntime, AppModel, and Chrome:
1. `ThreadRuntime.warmSession()` asks `app.warmupWaitsForWorkspace(...)`
   (`AppModel+WarmupDeferral.swift`) before starting `warmup`. That guards
   `shouldDeferWarmupForWorkspace(...)` behind one remembered "wait"
   (`lastWarmupDeferral`) keyed by the thread, live task state and workspace inputs and
   bounded by a 1-second re-check window, recording it when deferred and clearing it
   before answering "go".
2. `AppModel.isLocalCheckoutBusy(projectPath:excluding:)` iterates live `runtimes`
   gated on `isUsingWorkspace` instead of scanning all `threads`, and deduplicates
   canonical path resolution within a single call via a local `resolvedPaths` cache.
3. `Chrome.accentNSColor` reads through `AccentNSColorCache.shared.color` instead of
   constructing a new `NSColor` from a SwiftUI `Color` on every call; the cache
   invalidates on `ThemeManager.didChange` (synchronously, `queue: nil`) and
   `NSApp` `\\.effectiveAppearance` KVO, checks `(theme, style, appearanceName)` on read,
   and removes its observers in `deinit`.
"""
from __future__ import annotations

from pathlib import Path
import re
import sys

sys.dont_write_bytecode = True

ROOT = Path(__file__).resolve().parents[1]

THREAD_RUNTIME = 'Tivano/App/Runtime/ThreadRuntime.swift'
WARMUP_DEFERRAL = 'Tivano/App/AppModel+WarmupDeferral.swift'
APP_MODEL = 'Tivano/App/AppModel.swift'
CHROME = 'Tivano/UI/Chrome/Chrome.swift'


def strip_comments_and_mask_strings(source: str) -> tuple[str, str]:
    """Return `(code, masked)` of identical length to `source`.

    `code` replaces `//` and `/* ... */` comments with spaces while preserving newlines
    and string literals. `masked` also replaces string literal interiors with spaces so
    brace/paren matching never trips on literal contents.
    """
    code_chars: list[str] = []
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
                    code_chars.append(' ')
                    mask_chars.append(' ')
                    i += 1
                continue
            if two == '/*':
                depth = 1
                code_chars.extend((' ', ' '))
                mask_chars.extend((' ', ' '))
                i += 2
                while i < n and depth > 0:
                    pair = source[i:i + 2]
                    if pair == '/*':
                        depth += 1
                        code_chars.extend((' ', ' '))
                        mask_chars.extend((' ', ' '))
                        i += 2
                    elif pair == '*/':
                        depth -= 1
                        code_chars.extend((' ', ' '))
                        mask_chars.extend((' ', ' '))
                        i += 2
                    else:
                        ch = '\n' if source[i] == '\n' else ' '
                        code_chars.append(ch)
                        mask_chars.append(ch)
                        i += 1
                continue
            if source[i:i + 4] == '#"""':
                code_chars.extend(source[i:i + 4])
                mask_chars.extend((' ', ' ', ' ', ' '))
                i += 4
                while i < n:
                    if source[i:i + 4] == '"""#':
                        code_chars.extend(source[i:i + 4])
                        mask_chars.extend((' ', ' ', ' ', ' '))
                        i += 4
                        break
                    ch = source[i]
                    code_chars.append(ch)
                    mask_chars.append('\n' if ch == '\n' else ' ')
                    i += 1
                continue
            if two == '#"':
                code_chars.extend(('#', '"'))
                mask_chars.extend((' ', ' '))
                i += 2
                while i < n:
                    if source[i:i + 2] == '"#':
                        code_chars.extend(('"', '#'))
                        mask_chars.extend((' ', ' '))
                        i += 2
                        break
                    ch = source[i]
                    code_chars.append(ch)
                    mask_chars.append('\n' if ch == '\n' else ' ')
                    i += 1
                continue
            if source[i:i + 3] == '"""':
                code_chars.extend(('"', '"', '"'))
                mask_chars.extend((' ', ' ', ' '))
                i += 3
                in_string = 'multi'
                continue
            if source[i] == '"':
                code_chars.append('"')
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
                        code_chars.append(')')
                        mask_chars.append(' ')
                        i += 1
                        continue
            code_chars.append(ch)
            mask_chars.append(ch)
            i += 1
        else:
            if in_string == 'multi' and source[i:i + 3] == '"""':
                code_chars.extend(('"', '"', '"'))
                mask_chars.extend((' ', ' ', ' '))
                i += 3
                in_string = None
                continue
            if in_string == 'single' and source[i] == '"':
                code_chars.append('"')
                mask_chars.append(' ')
                i += 1
                in_string = None
                continue
            if source[i] == '\\' and i + 1 < n:
                nxt = source[i + 1]
                if nxt == '(':
                    code_chars.extend(('\\', '('))
                    mask_chars.extend((' ', ' '))
                    i += 2
                    interp_stack.append([in_string, 1])
                    in_string = None
                    continue
                code_chars.extend(('\\', nxt))
                mask_chars.extend((' ', '\n' if nxt == '\n' else ' '))
                i += 2
                continue
            ch = source[i]
            if in_string == 'single' and ch == '\n':
                in_string = None
                code_chars.append(ch)
                mask_chars.append(ch)
            else:
                code_chars.append(ch)
                mask_chars.append('\n' if ch == '\n' else ' ')
            i += 1

    return ''.join(code_chars), ''.join(mask_chars)


def read_swift(rel: str, failures: list[str]) -> tuple[str, str, str] | None:
    path = ROOT / rel
    if not path.is_file():
        failures.append(f'{rel}: file not found')
        return None
    raw = path.read_text(encoding='utf-8')
    code, masked = strip_comments_and_mask_strings(raw)
    return raw, code, masked


def find_matching_delim(masked: str, open_index: int, open_ch: str, close_ch: str, label: str) -> int:
    if open_index < 0 or open_index >= len(masked) or masked[open_index] != open_ch:
        raise ValueError(f'expected {open_ch!r} for {label}')
    depth = 0
    for pos in range(open_index, len(masked)):
        ch = masked[pos]
        if ch == open_ch:
            depth += 1
        elif ch == close_ch:
            depth -= 1
            if depth == 0:
                return pos
    raise ValueError(f'unbalanced {open_ch}{close_ch} in {label}')


def find_block(code: str, masked: str, pattern: str, label: str) -> tuple[int, int, str, str]:
    matches = list(re.finditer(pattern, masked))
    if len(matches) != 1:
        raise ValueError(f'expected 1 {label}, found {len(matches)}')
    start = matches[0].start()
    open_idx = matches[0].end() - 1
    close_idx = find_matching_delim(masked, open_idx, '{', '}', label)
    return start, close_idx, code[start:close_idx + 1], masked[start:close_idx + 1]


def check_thread_runtime(failures: list[str]) -> None:
    loaded = read_swift(THREAD_RUNTIME, failures)
    if loaded is None:
        return
    _, code, masked = loaded
    try:
        _, _, _, warm_masked = find_block(
            code,
            masked,
            r'\bfunc\s+warmSession\s*\(\s*\)\s*\{',
            'ThreadRuntime.warmSession()',
        )
    except ValueError as exc:
        failures.append(f'{THREAD_RUNTIME}: {exc}')
        return

    if re.search(r'\bshouldDeferWarmupForWorkspace\s*\(', warm_masked):
        failures.append(
            f'{THREAD_RUNTIME}: warmSession() must ask `app.warmupWaitsForWorkspace(...)` '
            'instead of calling shouldDeferWarmupForWorkspace on every keystroke'
        )
    gate = re.search(r'!\s*app\s*\.\s*warmupWaitsForWorkspace\s*\(', warm_masked)
    task_match = re.search(r'\bwarmup\s*=\s*Task\b', warm_masked)
    if gate is None:
        failures.append(f'{THREAD_RUNTIME}: warmSession() must guard on `!app.warmupWaitsForWorkspace(...)`')
    elif task_match is None:
        failures.append(f'{THREAD_RUNTIME}: warmSession() missing `warmup = Task` launch')
    elif gate.start() >= task_match.start():
        failures.append(f'{THREAD_RUNTIME}: warmSession() must check the workspace before starting `warmup = Task`')

    loaded = read_swift(APP_MODEL, failures)
    if loaded is None:
        return
    if not re.search(r'@ObservationIgnored\s+var\s+lastWarmupDeferral\s*:\s*WarmupDeferral\?', loaded[2]):
        failures.append(f'{APP_MODEL}: missing `@ObservationIgnored var lastWarmupDeferral: WarmupDeferral?` state')

    loaded = read_swift(WARMUP_DEFERRAL, failures)
    if loaded is None:
        return
    _, code, masked = loaded
    try:
        _, _, _, matches_masked = find_block(
            code, masked, r'\bfunc\s+matches\s*\([^{]*\{', 'WarmupDeferral.matches'
        )
    except ValueError as exc:
        failures.append(f'{WARMUP_DEFERRAL}: {exc}')
    else:
        if not re.search(r'\bthreadID\s*==\s*thread\s*\.\s*id\b', matches_masked):
            failures.append(f'{WARMUP_DEFERRAL}: WarmupDeferral.matches must compare `threadID == thread.id`')
    try:
        _, _, _, wait_masked = find_block(
            code,
            masked,
            r'\bfunc\s+warmupWaitsForWorkspace\s*\([^{]*\{',
            'AppModel.warmupWaitsForWorkspace',
        )
    except ValueError as exc:
        failures.append(f'{WARMUP_DEFERRAL}: {exc}')
        return

    defer_call = re.search(r'\bshouldDeferWarmupForWorkspace\s*\(', wait_masked)
    if defer_call is None:
        failures.append(f'{WARMUP_DEFERRAL}: warmupWaitsForWorkspace no longer calls shouldDeferWarmupForWorkspace(...)')
        return

    pre_defer = wait_masked[:defer_call.start()]
    post_defer = wait_masked[defer_call.start():]

    guard_match = re.search(r'\bif\s+let\s+lastWarmupDeferral\b[^{]*\{', pre_defer)
    if guard_match is None:
        failures.append(
            f'{WARMUP_DEFERRAL}: warmupWaitsForWorkspace must guard shouldDeferWarmupForWorkspace '
            'with a remembered `if let lastWarmupDeferral` decision check'
        )
    else:
        try:
            guard_close = find_matching_delim(
                pre_defer, guard_match.end() - 1, '{', '}', 'warmupWaitsForWorkspace remembered guard'
            )
        except ValueError as exc:
            failures.append(f'{WARMUP_DEFERRAL}: {exc}')
        else:
            guard_block = pre_defer[guard_match.end() - 1:guard_close + 1]
            if not re.search(r'\breturn\s+true\b', guard_block):
                failures.append(
                    f'{WARMUP_DEFERRAL}: the remembered `if let lastWarmupDeferral` guard must answer `return true` (wait)'
                )

    for label, pattern in (
        ('activeTaskThreadIDs token read', r'\bactiveTaskThreadIDs\b'),
        ('lastWarmupDeferral.matches(...) check', r'\blastWarmupDeferral\s*\.\s*matches\s*\('),
        ('1-second duration re-check bound', r'\.\s*duration\s*\(\s*to\s*:[^)]*\)\s*<\s*\.\s*seconds\s*\(\s*1\s*\)'),
    ):
        if not re.search(pattern, pre_defer):
            failures.append(
                f'{WARMUP_DEFERRAL}: warmupWaitsForWorkspace missing {label} before calling shouldDeferWarmupForWorkspace'
            )

    if not re.search(r'\blastWarmupDeferral\s*=\s*WarmupDeferral\s*\(', post_defer):
        failures.append(
            f'{WARMUP_DEFERRAL}: must record `lastWarmupDeferral = WarmupDeferral(...)` '
            'when shouldDeferWarmupForWorkspace returns true'
        )

    clear_match = re.search(r'\blastWarmupDeferral\s*=\s*nil\b', post_defer)
    go_match = re.search(r'\breturn\s+false\b', post_defer)
    if clear_match is None:
        failures.append(f'{WARMUP_DEFERRAL}: must clear `lastWarmupDeferral = nil` when the workspace is free')
    elif go_match is None or clear_match.start() >= go_match.start():
        failures.append(f'{WARMUP_DEFERRAL}: must clear `lastWarmupDeferral` before answering `return false` (go)')


def check_app_model(failures: list[str]) -> None:
    loaded = read_swift(APP_MODEL, failures)
    if loaded is None:
        return
    _, code, masked = loaded

    try:
        _, _, _, busy_masked = find_block(
            code,
            masked,
            r'\bfunc\s+isLocalCheckoutBusy\s*\([^)]*\)\s*->\s*Bool\s*\{',
            'AppModel.isLocalCheckoutBusy(projectPath:excluding:)',
        )
    except ValueError as exc:
        failures.append(f'{APP_MODEL}: {exc}')
    else:
        if re.search(r'\bthreads\s*\.\s*contains\b|\bin\s+threads\b|\bthreadStorage\b', busy_masked):
            failures.append(
                f'{APP_MODEL}: isLocalCheckoutBusy must iterate live `runtimes` rather than scanning all `threads`'
            )
        if re.search(r'\bworkspacePathsOverlap\s*\(', busy_masked):
            failures.append(
                f'{APP_MODEL}: isLocalCheckoutBusy must not call `workspacePathsOverlap` '
                '(deduplicate canonical path resolution with a local cache instead)'
            )
        if not re.search(r'\bfor\s*\([^)]*\)\s*in\s+runtimes\b', busy_masked):
            failures.append(f'{APP_MODEL}: isLocalCheckoutBusy must iterate `runtimes`')
        if not re.search(r'\.\s*isUsingWorkspace\b', busy_masked):
            failures.append(f'{APP_MODEL}: isLocalCheckoutBusy must filter runtimes by `isUsingWorkspace`')
        if not re.search(r'\bvar\s+resolvedPaths\s*:\s*\[\s*String\s*:\s*String\s*\]', busy_masked):
            failures.append(
                f'{APP_MODEL}: isLocalCheckoutBusy must cache resolved paths within a single call via `resolvedPaths`'
            )
        if not re.search(r'\bPathIdentity\s*\.\s*isInside\s*\(', busy_masked):
            failures.append(f'{APP_MODEL}: isLocalCheckoutBusy must compare cached canonical paths with `PathIdentity.isInside`')

    try:
        _, _, _, defer_masked = find_block(
            code,
            masked,
            r'\bfunc\s+shouldDeferWarmupForWorkspace\s*\([^)]*\)\s*->\s*Bool\s*\{',
            'AppModel.shouldDeferWarmupForWorkspace(_:turnsEmpty:)',
        )
    except ValueError as exc:
        failures.append(f'{APP_MODEL}: {exc}')
    else:
        if not re.search(r'\bisLocalCheckoutBusy\s*\(', defer_masked):
            failures.append(
                f'{APP_MODEL}: shouldDeferWarmupForWorkspace no longer delegates to isLocalCheckoutBusy'
            )


def check_chrome_accent_cache(failures: list[str]) -> None:
    loaded = read_swift(CHROME, failures)
    if loaded is None:
        return
    _, code, masked = loaded

    try:
        _, _, chrome_code, chrome_masked = find_block(
            code,
            masked,
            r'\benum\s+Chrome\s*\{',
            'enum Chrome',
        )
        _, _, _, accent_masked = find_block(
            chrome_code,
            chrome_masked,
            r'\bstatic\s+var\s+accentNSColor\s*:\s*NSColor\s*\{',
            'Chrome.accentNSColor',
        )
    except ValueError as exc:
        failures.append(f'{CHROME}: {exc}')
        return

    if re.search(r'\bNSColor\s*\(', accent_masked):
        failures.append(
            f'{CHROME}: accentNSColor getter must read from AccentNSColorCache instead of constructing `NSColor(...)` directly'
        )
    if not re.search(r'\bAccentNSColorCache\s*\.\s*shared\s*\.\s*color\b', accent_masked):
        failures.append(f'{CHROME}: accentNSColor must delegate to `AccentNSColorCache.shared.color`')

    try:
        _, _, cache_code, cache_masked = find_block(
            chrome_code,
            chrome_masked,
            r'\bprivate\s+final\s+class\s+AccentNSColorCache\s*\{',
            'Chrome.AccentNSColorCache',
        )
    except ValueError as exc:
        failures.append(f'{CHROME}: {exc}')
        return

    # ThemeManager.didChange observer invalidates synchronously (queue: nil)
    theme_observers: list[tuple[int, str]] = []
    for match in re.finditer(r'\bNotificationCenter\s*\.\s*default\s*\.\s*addObserver\s*\(', cache_masked):
        open_paren = match.end() - 1
        try:
            close_paren = find_matching_delim(
                cache_masked, open_paren, '(', ')', 'AccentNSColorCache addObserver(...)'
            )
        except ValueError as exc:
            failures.append(f'{CHROME}: {exc}')
            return
        args = cache_masked[open_paren + 1:close_paren]
        if re.search(r'\bThemeManager\s*\.\s*didChange\b', args):
            theme_observers.append((close_paren, args))

    if len(theme_observers) != 1:
        failures.append(
            f'{CHROME}: AccentNSColorCache must register exactly 1 observer for `ThemeManager.didChange` '
            f'(found {len(theme_observers)})'
        )
    else:
        close_paren, args = theme_observers[0]
        if not re.search(r'\bqueue\s*:\s*nil\b', args):
            failures.append(
                f'{CHROME}: AccentNSColorCache ThemeManager.didChange observer must use `queue: nil` '
                'for synchronous invalidation'
            )
        pos = close_paren + 1
        while pos < len(cache_masked) and cache_masked[pos].isspace():
            pos += 1
        if pos >= len(cache_masked) or cache_masked[pos] != '{':
            failures.append(f'{CHROME}: AccentNSColorCache ThemeManager.didChange observer missing trailing closure')
        else:
            try:
                closure_end = find_matching_delim(
                    cache_masked, pos, '{', '}', 'ThemeManager.didChange observer closure'
                )
            except ValueError as exc:
                failures.append(f'{CHROME}: {exc}')
            else:
                closure_body = cache_masked[pos:closure_end + 1]
                if not re.search(r'\binvalidate\s*\(\s*\)', closure_body):
                    failures.append(
                        f'{CHROME}: AccentNSColorCache ThemeManager.didChange observer must call `invalidate()`'
                    )

    # Effective appearance KVO invalidates the cache on Light/Dark or app appearance changes
    appearance_match = re.search(r'\.\s*observe\s*\(\s*\\\.\s*effectiveAppearance\b', cache_masked)
    if appearance_match is None:
        failures.append(
            f'{CHROME}: AccentNSColorCache must observe `\\.effectiveAppearance` to invalidate on appearance changes'
        )
    else:
        open_paren = cache_masked.find('(', appearance_match.start())
        try:
            close_paren = find_matching_delim(
                cache_masked, open_paren, '(', ')', 'AccentNSColorCache effectiveAppearance observe(...)'
            )
        except ValueError as exc:
            failures.append(f'{CHROME}: {exc}')
        else:
            pos = close_paren + 1
            while pos < len(cache_masked) and cache_masked[pos].isspace():
                pos += 1
            if pos >= len(cache_masked) or cache_masked[pos] != '{':
                failures.append(f'{CHROME}: AccentNSColorCache effectiveAppearance observer missing trailing closure')
            else:
                try:
                    closure_end = find_matching_delim(
                        cache_masked, pos, '{', '}', 'effectiveAppearance observer closure'
                    )
                except ValueError as exc:
                    failures.append(f'{CHROME}: {exc}')
                else:
                    closure_body = cache_masked[pos:closure_end + 1]
                    if not re.search(r'\binvalidate\s*\(\s*\)', closure_body):
                        failures.append(
                            f'{CHROME}: AccentNSColorCache effectiveAppearance observer must call `invalidate()`'
                        )

    # invalidate() clears cached = nil
    try:
        _, _, _, inv_masked = find_block(
            cache_code,
            cache_masked,
            r'\bprivate\s+func\s+invalidate\s*\(\s*\)\s*\{',
            'AccentNSColorCache.invalidate()',
        )
    except ValueError as exc:
        failures.append(f'{CHROME}: {exc}')
    else:
        if not re.search(r'\bcached\s*=\s*nil\b', inv_masked):
            failures.append(f'{CHROME}: AccentNSColorCache.invalidate() must clear `cached = nil`')

    # color getter checks cache before constructing NSColor and populates on miss
    try:
        _, _, _, color_masked = find_block(
            cache_code,
            cache_masked,
            r'\bvar\s+color\s*:\s*NSColor\s*\{',
            'AccentNSColorCache.color',
        )
    except ValueError as exc:
        failures.append(f'{CHROME}: {exc}')
    else:
        build_match = re.search(r'\bNSColor\s*\(', color_masked)
        if build_match is None:
            failures.append(f'{CHROME}: AccentNSColorCache.color missing `NSColor(...)` fallback on cache miss')
        else:
            pre_build = color_masked[:build_match.start()]
            post_build = color_masked[build_match.start():]
            for label, pattern in (
                ('if let cached', r'\bif\s+let\s+cached\b'),
                ('cached.theme check', r'\bcached\s*\.\s*theme\s*=='),
                ('cached.style check', r'\bcached\s*\.\s*style\s*=='),
                ('cached.appearanceName check', r'\bcached\s*\.\s*appearanceName\s*=='),
                ('early return cached.color', r'\breturn\s+cached\s*\.\s*color\b'),
            ):
                if not re.search(pattern, pre_build):
                    failures.append(
                        f'{CHROME}: AccentNSColorCache.color missing {label} before building `NSColor(...)`'
                    )
            if not re.search(r'\.\s*controlAccentColor\b', post_build):
                failures.append(
                    f'{CHROME}: AccentNSColorCache.color must preserve `.controlAccentColor` fallback'
                )
            if not re.search(r'\bcached\s*=\s*Entry\s*\(', post_build):
                failures.append(
                    f'{CHROME}: AccentNSColorCache.color must populate `cached = Entry(...)` on cache miss'
                )

    # deinit cleans up observers
    try:
        _, _, _, deinit_masked = find_block(
            cache_code,
            cache_masked,
            r'\b(?:isolated\s+)?deinit\s*\{',
            'AccentNSColorCache.deinit',
        )
    except ValueError as exc:
        failures.append(f'{CHROME}: {exc}')
    else:
        if not re.search(r'\bNotificationCenter\s*\.\s*default\s*\.\s*removeObserver\s*\(', deinit_masked):
            failures.append(f'{CHROME}: AccentNSColorCache.deinit must remove `themeObserver`')
        if not re.search(r'\bappearanceObservation\?\s*\.\s*invalidate\s*\(\s*\)', deinit_masked):
            failures.append(f'{CHROME}: AccentNSColorCache.deinit must invalidate `appearanceObservation`')


def main() -> int:
    failures: list[str] = []
    check_thread_runtime(failures)
    check_app_model(failures)
    check_chrome_accent_cache(failures)

    if failures:
        for failure in failures:
            print('FAIL: ' + failure, file=sys.stderr)
        return 1

    print(
        'PASS: composer_warm_checks '
        '(warmSession deferred-decision guard before workspace busy check, '
        'isLocalCheckoutBusy runtime iteration & per-call path cache, '
        'Chrome.accentNSColor cache invalidated on ThemeManager.didChange & effectiveAppearance)'
    )
    return 0


if __name__ == '__main__':
    raise SystemExit(main())
