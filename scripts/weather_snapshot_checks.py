#!/usr/bin/env python3
"""Offline static checks for coalesced global weather snapshots.

Enforces six invariants across AppModel+Weather.swift, GlobalWeatherLayer.swift,
and SidebarPorthole.swift:
1. GlobalWeatherCenter is a @MainActor @Observable final class owning a stored
   `snapshot: HeroWeatherSnapshot` (with @ObservationIgnored internal state), while
   keeping AppModel.globalWeatherSnapshot and AppModel.globalWeather working.
2. Recomputations run AppModel.computeGlobalWeatherSnapshot() inside
   `withObservationTracking` outside any SwiftUI view body; `onChange` marks dirty
   and schedules work on a later @MainActor turn rather than computing in place.
3. Coalescing limits scheduled recomputes to at most once per 100 ms using a single
   pending Task and ContinuousClock deadline.
4. Publishing writes `snapshot = next` only when `snapshot != next`.
5. Consumers register and release interest outside body evaluation on
   `canAnimate || holdsSteady` (GlobalWeatherLayer) and `isActive` (SidebarPorthole);
   with no interest a change only marks dirty, and returning interest recomputes
   immediately before the view reads the cached snapshot.
6. The DEBUG WeatherPreview forced weather path reads `WeatherPreview.shared.weather`
   directly and bypasses the cached snapshot.
"""
from __future__ import annotations

import os
from pathlib import Path
import re
import sys

sys.dont_write_bytecode = True

ROOT = Path(os.environ.get('TIVANO_CHECK_ROOT') or Path(__file__).resolve().parents[1]).resolve()

APP_MODEL_WEATHER = 'Tivano/App/AppModel+Weather.swift'
GLOBAL_WEATHER_LAYER = 'Tivano/App/Views/Layout/GlobalWeatherLayer.swift'
SIDEBAR_PORTHOLE = 'Tivano/App/Views/Sidebar/SidebarPorthole.swift'


def strip_comments_and_mask_strings(source: str) -> tuple[str, str]:
    """Return `(code, masked)` of identical length to `source`.

    `code` replaces `//` and `/* ... */` comments with spaces (preserving newlines)
    while keeping string literals intact. `masked` also replaces string and regex
    literal interiors with spaces so brace/paren matching ignores literal contents.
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
            if two == '#/':
                code_chars.extend(('#', '/'))
                mask_chars.extend((' ', ' '))
                i += 2
                while i < n:
                    if source[i:i + 2] == '/#':
                        code_chars.extend(('/', '#'))
                        mask_chars.extend((' ', ' '))
                        i += 2
                        break
                    ch = source[i]
                    code_chars.append(ch)
                    mask_chars.append('\n' if ch == '\n' else ' ')
                    i += 1
                continue
            if source[i] == '#':
                hashes = 0
                while i + hashes < n and source[i + hashes] == '#':
                    hashes += 1
                if i + hashes < n and source[i + hashes] == '"':
                    quote_len = 3 if source[i + hashes:i + hashes + 3] == '"""' else 1
                    open_len = hashes + quote_len
                    closer = ('"' * quote_len) + ('#' * hashes)
                    esc = '\\' + ('#' * hashes)
                    code_chars.extend(source[i:i + open_len])
                    mask_chars.extend(' ' * open_len)
                    i += open_len
                    while i < n:
                        if source.startswith(esc, i) and i + len(esc) < n:
                            nxt = source[i + len(esc)]
                            code_chars.extend(source[i:i + len(esc) + 1])
                            mask_chars.extend(' ' * len(esc))
                            mask_chars.append('\n' if nxt == '\n' else ' ')
                            i += len(esc) + 1
                            continue
                        if source.startswith(closer, i):
                            code_chars.extend(closer)
                            mask_chars.extend(' ' * len(closer))
                            i += len(closer)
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
                top = interp_stack[-1]
                depth_val = int(top[1])  # type: ignore[arg-type]
                if ch == '(':
                    top[1] = depth_val + 1
                elif ch == ')':
                    depth_val -= 1
                    top[1] = depth_val
                    if depth_val == 0:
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

    code = ''.join(code_chars)
    masked = ''.join(mask_chars)
    if len(code) != n or len(masked) != n:
        raise RuntimeError(
            f'scanner length mismatch: source={n}, code={len(code)}, masked={len(masked)}'
        )
    return code, masked


def read_swift(rel: str, failures: list[str]) -> tuple[str, str, str] | None:
    path = ROOT / rel
    if not path.is_file():
        failures.append(f'{rel}: file not found')
        return None
    raw = path.read_text(encoding='utf-8')
    code, masked = strip_comments_and_mask_strings(raw)
    return raw, code, masked


def find_matching_delim(
    masked: str, open_index: int, open_ch: str, close_ch: str, label: str
) -> int:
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


def find_block(
    code: str, masked: str, pattern: str, label: str
) -> tuple[int, int, str, str]:
    matches = list(re.finditer(pattern, masked))
    if len(matches) != 1:
        raise ValueError(f'expected 1 {label}, found {len(matches)}')
    start = matches[0].start()
    open_idx = matches[0].end() - 1
    close_idx = find_matching_delim(masked, open_idx, '{', '}', label)
    return start, close_idx, code[start:close_idx + 1], masked[start:close_idx + 1]


def find_modifier_closure_spans(masked: str, label: str) -> list[tuple[int, int]]:
    """Return `(brace_open, brace_close)` spans for `.onAppear`, `.onDisappear`, and `.onChange`."""
    spans: list[tuple[int, int]] = []
    for match in re.finditer(r'\.\s*(?:onAppear|onDisappear|onChange)\b', masked):
        pos = match.end()
        while pos < len(masked) and masked[pos].isspace():
            pos += 1
        if pos < len(masked) and masked[pos] == '(':
            close_paren = find_matching_delim(masked, pos, '(', ')', f'{label} modifier args')
            pos = close_paren + 1
            while pos < len(masked) and masked[pos].isspace():
                pos += 1
        if pos < len(masked) and masked[pos] == '{':
            close_brace = find_matching_delim(masked, pos, '{', '}', f'{label} modifier closure')
            spans.append((pos, close_brace))
    return spans


def find_onchange_calls(
    code: str, masked: str, label: str
) -> list[tuple[str, str]]:
    """Return `(args_text, closure_text)` pairs for every `.onChange(...) { ... }` in `masked`."""
    results: list[tuple[str, str]] = []
    for match in re.finditer(r'\.\s*onChange\s*\(', masked):
        open_paren = match.end() - 1
        close_paren = find_matching_delim(masked, open_paren, '(', ')', f'{label} .onChange(...)')
        args_text = code[open_paren + 1:close_paren]
        pos = close_paren + 1
        while pos < len(masked) and masked[pos].isspace():
            pos += 1
        if pos >= len(masked) or masked[pos] != '{':
            raise ValueError(f'{label}: .onChange(...) missing trailing closure')
        close_brace = find_matching_delim(masked, pos, '{', '}', f'{label} .onChange closure')
        results.append((args_text, masked[pos:close_brace + 1]))
    return results


def check_app_model_weather(failures: list[str]) -> None:
    loaded = read_swift(APP_MODEL_WEATHER, failures)
    if loaded is None:
        return
    _, code, masked = loaded

    if not re.search(r'(?m)^\s*import\s+Observation\b', masked):
        failures.append(f'{APP_MODEL_WEATHER}: missing `import Observation`')

    try:
        center_start, _, center_code, center_masked = find_block(
            code,
            masked,
            r'\bfinal\s+class\s+GlobalWeatherCenter\b[^{]*\{',
            'final class GlobalWeatherCenter',
        )
    except ValueError as exc:
        failures.append(f'{APP_MODEL_WEATHER}: {exc}')
        return

    prefix = code[max(0, center_start - 40):center_start]
    if '@MainActor' not in prefix:
        failures.append(f'{APP_MODEL_WEATHER}: GlobalWeatherCenter must be annotated @MainActor')
    if '@Observable' not in prefix:
        failures.append(f'{APP_MODEL_WEATHER}: GlobalWeatherCenter must be annotated @Observable')

    # Stored snapshot property + @ObservationIgnored bookkeeping
    if not re.search(
        r'\bprivate\s*\(\s*set\s*\)\s+var\s+snapshot\s*:\s*HeroWeatherSnapshot\s*=\s*\.idle\b',
        center_masked,
    ):
        failures.append(
            f'{APP_MODEL_WEATHER}: GlobalWeatherCenter must own a stored '
            '`private(set) var snapshot: HeroWeatherSnapshot = .idle`'
        )
    for field in (
        'model',
        'interestedConsumers',
        'isDirty',
        'isObserving',
        'lastRecompute',
        'recomputeTask',
        'observationGeneration',
    ):
        if not re.search(rf'@ObservationIgnored\s+private\s+var\s+{field}\b', center_masked):
            failures.append(
                f'{APP_MODEL_WEATHER}: GlobalWeatherCenter.{field} must be marked @ObservationIgnored'
            )

    # 100 ms coalescing interval
    if not re.search(
        r'\bstatic\s+let\s+coalesceInterval\s*:\s*Duration\s*=\s*\.milliseconds\s*\(\s*100\s*\)',
        center_masked,
    ):
        failures.append(
            f'{APP_MODEL_WEATHER}: GlobalWeatherCenter must define '
            '`static let coalesceInterval: Duration = .milliseconds(100)`'
        )

    # Forced preview bypass (DEBUG)
    try:
        _, _, forced_code, forced_masked = find_block(
            center_code,
            center_masked,
            r'\bstatic\s+var\s+forcedPreviewSnapshot\s*:\s*HeroWeatherSnapshot\?\s*\{',
            'GlobalWeatherCenter.forcedPreviewSnapshot',
        )
    except ValueError as exc:
        failures.append(f'{APP_MODEL_WEATHER}: {exc}')
    else:
        if '#if DEBUG' not in forced_code:
            failures.append(
                f'{APP_MODEL_WEATHER}: forcedPreviewSnapshot must be gated under #if DEBUG'
            )
        if not re.search(r'\bWeatherPreview\s*\.\s*shared\s*\.\s*weather\b', forced_masked):
            failures.append(
                f'{APP_MODEL_WEATHER}: forcedPreviewSnapshot must read WeatherPreview.shared.weather directly'
            )
        if re.search(r'\b(?:self\s*\.\s*)?snapshot\b', forced_masked):
            failures.append(
                f'{APP_MODEL_WEATHER}: forcedPreviewSnapshot must bypass the cached snapshot'
            )

    try:
        _, _, display_code, display_masked = find_block(
            center_code,
            center_masked,
            r'\bvar\s+displaySnapshot\s*:\s*HeroWeatherSnapshot\s*\{',
            'GlobalWeatherCenter.displaySnapshot',
        )
    except ValueError as exc:
        failures.append(f'{APP_MODEL_WEATHER}: {exc}')
    else:
        forced_ref = re.search(r'\bSelf\s*\.\s*forcedPreviewSnapshot\b', display_masked)
        snap_ref = re.search(r'\breturn\s+snapshot\b', display_masked)
        if '#if DEBUG' not in display_code or forced_ref is None or snap_ref is None:
            failures.append(
                f'{APP_MODEL_WEATHER}: displaySnapshot must check Self.forcedPreviewSnapshot '
                'under #if DEBUG before returning stored snapshot'
            )
        elif forced_ref.start() >= snap_ref.start():
            failures.append(
                f'{APP_MODEL_WEATHER}: displaySnapshot must check Self.forcedPreviewSnapshot '
                'before falling back to snapshot'
            )

    # Interest registration & immediate recompute on returning interest
    try:
        _, _, _, interest_masked = find_block(
            center_code,
            center_masked,
            r'\bfunc\s+setInterest\s*\([^{]*\{',
            'GlobalWeatherCenter.setInterest',
        )
    except ValueError as exc:
        failures.append(f'{APP_MODEL_WEATHER}: {exc}')
    else:
        for desc, pattern in (
            ('insert consumer token', r'\binterestedConsumers\s*\.\s*insert\s*\('),
            ('remove consumer token', r'\binterestedConsumers\s*\.\s*remove\s*\('),
            ('recompute immediately when returning from zero interest', r'\brecomputeNow\s*\(\s*\)'),
            ('cancel scheduled recompute when empty', r'\bcancelScheduledRecompute\s*\(\s*\)'),
        ):
            if not re.search(pattern, interest_masked):
                failures.append(f'{APP_MODEL_WEATHER}: setInterest missing {desc}')

    # onChange handler marks dirty only when no interest, schedules when interested
    try:
        _, _, _, handle_masked = find_block(
            center_code,
            center_masked,
            r'\bprivate\s+func\s+handleObservedChange\s*\([^{]*\{',
            'GlobalWeatherCenter.handleObservedChange',
        )
    except ValueError as exc:
        failures.append(f'{APP_MODEL_WEATHER}: {exc}')
    else:
        dirty_m = re.search(r'\bisDirty\s*=\s*true\b', handle_masked)
        guard_m = re.search(r'\bguard\s+!\s*interestedConsumers\s*\.\s*isEmpty\s+else\s*\{\s*return\s*\}', handle_masked)
        sched_m = re.search(r'\bscheduleRecompute\s*\(\s*\)', handle_masked)
        if dirty_m is None or guard_m is None or sched_m is None:
            failures.append(
                f'{APP_MODEL_WEATHER}: handleObservedChange must set isDirty = true, '
                'return early when interestedConsumers.isEmpty, and otherwise call scheduleRecompute()'
            )
        elif not (dirty_m.start() < guard_m.start() < sched_m.start()):
            failures.append(
                f'{APP_MODEL_WEATHER}: handleObservedChange must mark dirty before checking '
                'interestedConsumers and scheduling recompute'
            )
        if re.search(r'\brecomputeNow\s*\(\s*\)', handle_masked):
            failures.append(
                f'{APP_MODEL_WEATHER}: handleObservedChange must coalesce via scheduleRecompute(), '
                'not call recomputeNow() directly'
            )

    # 100 ms coalesced Task scheduler
    try:
        _, _, _, sched_masked = find_block(
            center_code,
            center_masked,
            r'\bprivate\s+func\s+scheduleRecompute\s*\(\s*\)\s*\{',
            'GlobalWeatherCenter.scheduleRecompute',
        )
    except ValueError as exc:
        failures.append(f'{APP_MODEL_WEATHER}: {exc}')
    else:
        for desc, pattern in (
            ('single-task guard', r'\bguard\s+recomputeTask\s*==\s*nil\s+else\s*\{\s*return\s*\}'),
            ('coalesce deadline', r'\blastRecompute\s*\?\.\s*advanced\s*\(\s*by\s*:\s*Self\s*\.\s*coalesceInterval\s*\)'),
            ('main-actor Task', r'\brecomputeTask\s*=\s*Task\s*\{\s*@MainActor\b'),
            ('continuous sleep to deadline', r'\bTask\s*\.\s*sleep\s*\(\s*until\s*:\s*deadline\s*,\s*clock\s*:\s*\.continuous\s*\)'),
            ('cancellation guard', r'!\s*Task\s*\.\s*isCancelled\b'),
            ('interest guard before recompute', r'!\s*self\s*\.\s*interestedConsumers\s*\.\s*isEmpty\b'),
            ('scheduled recomputeNow call', r'\bself\s*\.\s*recomputeNow\s*\(\s*\)'),
        ):
            if not re.search(pattern, sched_masked):
                failures.append(f'{APP_MODEL_WEATHER}: scheduleRecompute missing {desc}')

    # recomputeNow: withObservationTracking + deferred onChange + publish only on Equatable change
    try:
        _, _, _, recompute_masked = find_block(
            center_code,
            center_masked,
            r'\bprivate\s+func\s+recomputeNow\s*\(\s*\)\s*\{',
            'GlobalWeatherCenter.recomputeNow',
        )
    except ValueError as exc:
        failures.append(f'{APP_MODEL_WEATHER}: {exc}')
    else:
        track_match = re.search(r'\bwithObservationTracking\s*\{', recompute_masked)
        if track_match is None:
            failures.append(f'{APP_MODEL_WEATHER}: recomputeNow must run inside withObservationTracking')
        else:
            apply_open = track_match.end() - 1
            try:
                apply_close = find_matching_delim(
                    recompute_masked, apply_open, '{', '}', 'recomputeNow withObservationTracking apply'
                )
            except ValueError as exc:
                failures.append(f'{APP_MODEL_WEATHER}: {exc}')
            else:
                apply_body = recompute_masked[apply_open:apply_close + 1]
                if not re.search(r'\bmodel\s*\.\s*computeGlobalWeatherSnapshot\s*\(\s*\)', apply_body):
                    failures.append(
                        f'{APP_MODEL_WEATHER}: withObservationTracking apply closure must call '
                        'model.computeGlobalWeatherSnapshot()'
                    )
                after_apply = recompute_masked[apply_close + 1:]
                onchange_match = re.search(r'\bonChange\s*:\s*\{', after_apply)
                if onchange_match is None:
                    failures.append(f'{APP_MODEL_WEATHER}: withObservationTracking missing onChange closure')
                else:
                    oc_open = onchange_match.end() - 1
                    try:
                        oc_close = find_matching_delim(
                            after_apply, oc_open, '{', '}', 'recomputeNow onChange'
                        )
                    except ValueError as exc:
                        failures.append(f'{APP_MODEL_WEATHER}: {exc}')
                    else:
                        oc_body = after_apply[oc_open:oc_close + 1]
                        if not re.search(r'\bTask\s*\{\s*@MainActor\b', oc_body):
                            failures.append(
                                f'{APP_MODEL_WEATHER}: withObservationTracking onChange must hop to a '
                                'later @MainActor turn via Task { @MainActor ... }'
                            )
                        if not re.search(r'\bhandleObservedChange\s*\(', oc_body):
                            failures.append(
                                f'{APP_MODEL_WEATHER}: withObservationTracking onChange must call '
                                'handleObservedChange(...)'
                            )
                        if re.search(r'\b(?:recomputeNow|computeGlobalWeatherSnapshot)\s*\(', oc_body):
                            failures.append(
                                f'{APP_MODEL_WEATHER}: withObservationTracking onChange must not '
                                'recompute synchronously before the mutation lands'
                            )

        # Publish only on change
        diff_match = re.search(r'\bif\s+snapshot\s*!=\s*next\s*\{', recompute_masked)
        if diff_match is None:
            failures.append(
                f'{APP_MODEL_WEATHER}: recomputeNow must guard publishing with `if snapshot != next`'
            )
        else:
            diff_open = diff_match.end() - 1
            try:
                diff_close = find_matching_delim(
                    recompute_masked, diff_open, '{', '}', 'recomputeNow snapshot publish guard'
                )
            except ValueError as exc:
                failures.append(f'{APP_MODEL_WEATHER}: {exc}')
            else:
                diff_body = recompute_masked[diff_open:diff_close + 1]
                if not re.search(r'\bsnapshot\s*=\s*next\b', diff_body):
                    failures.append(
                        f'{APP_MODEL_WEATHER}: `if snapshot != next` block must assign `snapshot = next`'
                    )
                for write in re.finditer(r'(?<!=)\bsnapshot\s*=(?!=)', recompute_masked):
                    if not (diff_open < write.start() < diff_close):
                        failures.append(
                            f'{APP_MODEL_WEATHER}: recomputeNow must only assign `snapshot` inside '
                            '`if snapshot != next`'
                        )

    # AppModel extension keeps globalWeather, globalWeatherSnapshot, computeGlobalWeatherSnapshot
    try:
        _, _, ext_code, ext_masked = find_block(
            code, masked, r'\bextension\s+AppModel\b[^{]*\{', 'extension AppModel'
        )
    except ValueError as exc:
        failures.append(f'{APP_MODEL_WEATHER}: {exc}')
        return

    if not re.search(r'\bvar\s+globalWeather\s*:\s*HeroWeather\s*\{', ext_masked):
        failures.append(f'{APP_MODEL_WEATHER}: extension AppModel must keep `var globalWeather: HeroWeather`')
    if not re.search(r'\bvar\s+globalWeatherSnapshot\s*:\s*HeroWeatherSnapshot\s*\{', ext_masked):
        failures.append(
            f'{APP_MODEL_WEATHER}: extension AppModel must keep `var globalWeatherSnapshot: HeroWeatherSnapshot`'
        )
    try:
        _, _, _, compute_masked = find_block(
            ext_code,
            ext_masked,
            r'\bfunc\s+computeGlobalWeatherSnapshot\s*\(\s*\)\s*->\s*HeroWeatherSnapshot\s*\{',
            'AppModel.computeGlobalWeatherSnapshot()',
        )
    except ValueError as exc:
        failures.append(f'{APP_MODEL_WEATHER}: {exc}')
    else:
        if not re.search(r'\bHeroWeather\s*\.\s*resolveSnapshot\s*\(', compute_masked):
            failures.append(
                f'{APP_MODEL_WEATHER}: computeGlobalWeatherSnapshot() must resolve via HeroWeather.resolveSnapshot'
            )


def check_global_weather_layer(failures: list[str]) -> None:
    loaded = read_swift(GLOBAL_WEATHER_LAYER, failures)
    if loaded is None:
        return
    _, code, masked = loaded

    try:
        _, _, layer_code, layer_masked = find_block(
            code, masked, r'\bstruct\s+GlobalWeatherLayer\s*:\s*View\s*\{', 'struct GlobalWeatherLayer'
        )
    except ValueError as exc:
        failures.append(f'{GLOBAL_WEATHER_LAYER}: {exc}')
        return

    # Must never run full computation or withObservationTracking in the view
    for forbidden, pattern in (
        ('model.globalWeatherSnapshot', r'\bmodel\s*\.\s*globalWeatherSnapshot\b'),
        ('model.globalWeather', r'\bmodel\s*\.\s*globalWeather\b'),
        ('computeGlobalWeatherSnapshot', r'\bcomputeGlobalWeatherSnapshot\b'),
        ('withObservationTracking', r'\bwithObservationTracking\b'),
    ):
        if re.search(pattern, layer_masked):
            failures.append(
                f'{GLOBAL_WEATHER_LAYER}: GlobalWeatherLayer must not reference {forbidden} '
                '(read GlobalWeatherCenter.shared stored snapshot instead)'
            )

    # Reads forcedPreviewSnapshot directly and falls back to stored snapshot gated on weatherReady
    try:
        _, _, _, snap_masked = find_block(
            layer_code,
            layer_masked,
            r'\bprivate\s+func\s+currentSnapshot\s*\([^{]*\{',
            'GlobalWeatherLayer.currentSnapshot',
        )
    except ValueError as exc:
        failures.append(f'{GLOBAL_WEATHER_LAYER}: {exc}')
    else:
        forced_m = re.search(r'\bGlobalWeatherCenter\s*\.\s*forcedPreviewSnapshot\b', snap_masked)
        stored_m = re.search(
            r'\bweatherReady\s*\?\s*GlobalWeatherCenter\s*\.\s*shared\s*\.\s*snapshot\s*:\s*\.idle\b',
            snap_masked,
        )
        if forced_m is None:
            failures.append(
                f'{GLOBAL_WEATHER_LAYER}: currentSnapshot must read GlobalWeatherCenter.forcedPreviewSnapshot directly'
            )
        if stored_m is None:
            failures.append(
                f'{GLOBAL_WEATHER_LAYER}: currentSnapshot must gate GlobalWeatherCenter.shared.snapshot on weatherReady'
            )
        if forced_m is not None and stored_m is not None and forced_m.start() >= stored_m.start():
            failures.append(
                f'{GLOBAL_WEATHER_LAYER}: currentSnapshot must check forcedPreviewSnapshot before cached snapshot'
            )
        if re.search(r'\bsetInterest\s*\(', snap_masked):
            failures.append(
                f'{GLOBAL_WEATHER_LAYER}: currentSnapshot must never mutate interest during body evaluation'
            )

    try:
        _, _, _, sync_masked = find_block(
            layer_code,
            layer_masked,
            r'\bprivate\s+func\s+syncWeatherInterest\s*\([^{]*\{',
            'GlobalWeatherLayer.syncWeatherInterest',
        )
    except ValueError as exc:
        failures.append(f'{GLOBAL_WEATHER_LAYER}: {exc}')
    else:
        if not re.search(
            r'\bGlobalWeatherCenter\s*\.\s*shared\s*\.\s*setInterest\s*\(', sync_masked
        ):
            failures.append(
                f'{GLOBAL_WEATHER_LAYER}: syncWeatherInterest must call GlobalWeatherCenter.shared.setInterest(...)'
            )

    try:
        _, _, body_code, body_masked = find_block(
            layer_code, layer_masked, r'\bvar\s+body\s*:\s*some\s+View\s*\{', 'GlobalWeatherLayer.body'
        )
    except ValueError as exc:
        failures.append(f'{GLOBAL_WEATHER_LAYER}: {exc}')
        return

    if not re.search(r'\blet\s+wantsWeather\s*=\s*canAnimate\s*\|\|\s*holdsSteady\b', body_masked):
        failures.append(
            f'{GLOBAL_WEATHER_LAYER}: body must compute `let wantsWeather = canAnimate || holdsSteady`'
        )
    if not re.search(r'\bcurrentSnapshot\s*\(\s*wantsWeather\s*:\s*wantsWeather\s*\)', body_masked):
        failures.append(
            f'{GLOBAL_WEATHER_LAYER}: body must obtain snapshot via currentSnapshot(wantsWeather: wantsWeather)'
        )

    try:
        modifier_spans = find_modifier_closure_spans(body_masked, 'GlobalWeatherLayer.body')
        onchanges = find_onchange_calls(body_code, body_masked, 'GlobalWeatherLayer.body')
    except ValueError as exc:
        failures.append(f'{GLOBAL_WEATHER_LAYER}: {exc}')
        return

    # Every interest registration call inside body must sit inside .onAppear/.onDisappear/.onChange
    interest_calls = list(re.finditer(r'\b(?:syncWeatherInterest|setInterest)\s*\(', body_masked))
    if not interest_calls:
        failures.append(f'{GLOBAL_WEATHER_LAYER}: body must register weather interest outside body evaluation')
    for call in interest_calls:
        if not any(start < call.start() < end for start, end in modifier_spans):
            failures.append(
                f'{GLOBAL_WEATHER_LAYER}: weather interest must only be registered inside '
                '.onAppear/.onDisappear/.onChange, never directly in body'
            )

    wants_onchange = [
        closure
        for args, closure in onchanges
        if re.search(r'^\s*of\s*:\s*wantsWeather\s*,', args)
        and re.search(r'\binitial\s*:\s*true\b', args)
    ]
    if len(wants_onchange) != 1 or not re.search(r'\bsyncWeatherInterest\s*\(', wants_onchange[0]):
        failures.append(
            f'{GLOBAL_WEATHER_LAYER}: body must attach `.onChange(of: wantsWeather, initial: true)` '
            'calling syncWeatherInterest'
        )

    try:
        _, _, _, appear_masked = find_block(
            body_code, body_masked, r'\.\s*onAppear\s*\{', 'GlobalWeatherLayer .onAppear'
        )
    except ValueError as exc:
        failures.append(f'{GLOBAL_WEATHER_LAYER}: {exc}')
    else:
        if not re.search(r'\bsyncWeatherInterest\s*\(\s*active\s*:\s*true\s*\)', appear_masked):
            failures.append(
                f'{GLOBAL_WEATHER_LAYER}: .onAppear must register interest via syncWeatherInterest(active: true)'
            )

    try:
        _, _, _, disappear_masked = find_block(
            body_code, body_masked, r'\.\s*onDisappear\s*\{', 'GlobalWeatherLayer .onDisappear'
        )
    except ValueError as exc:
        failures.append(f'{GLOBAL_WEATHER_LAYER}: {exc}')
    else:
        if not re.search(r'\bsyncWeatherInterest\s*\(\s*active\s*:\s*false\s*\)', disappear_masked):
            failures.append(
                f'{GLOBAL_WEATHER_LAYER}: .onDisappear must release interest via syncWeatherInterest(active: false)'
            )


def check_sidebar_porthole(failures: list[str]) -> None:
    loaded = read_swift(SIDEBAR_PORTHOLE, failures)
    if loaded is None:
        return
    _, code, masked = loaded

    try:
        _, _, porthole_code, porthole_masked = find_block(
            code, masked, r'\bstruct\s+SidebarPorthole\s*:\s*View\s*\{', 'struct SidebarPorthole'
        )
    except ValueError as exc:
        failures.append(f'{SIDEBAR_PORTHOLE}: {exc}')
        return

    for forbidden, pattern in (
        ('model.globalWeatherSnapshot', r'\bmodel\s*\.\s*globalWeatherSnapshot\b'),
        ('model.globalWeather', r'\bmodel\s*\.\s*globalWeather\b'),
        ('computeGlobalWeatherSnapshot', r'\bcomputeGlobalWeatherSnapshot\b'),
        ('withObservationTracking', r'\bwithObservationTracking\b'),
    ):
        if re.search(pattern, porthole_masked):
            failures.append(
                f'{SIDEBAR_PORTHOLE}: SidebarPorthole must not reference {forbidden} '
                '(read GlobalWeatherCenter.shared stored snapshot instead)'
            )

    try:
        _, _, _, sync_masked = find_block(
            porthole_code,
            porthole_masked,
            r'\bprivate\s+func\s+syncWeatherInterest\s*\([^{]*\{',
            'SidebarPorthole.syncWeatherInterest',
        )
    except ValueError as exc:
        failures.append(f'{SIDEBAR_PORTHOLE}: {exc}')
    else:
        if not re.search(
            r'\bGlobalWeatherCenter\s*\.\s*shared\s*\.\s*setInterest\s*\(', sync_masked
        ):
            failures.append(
                f'{SIDEBAR_PORTHOLE}: syncWeatherInterest must call GlobalWeatherCenter.shared.setInterest(...)'
            )

    try:
        _, _, live_code, live_masked = find_block(
            porthole_code,
            porthole_masked,
            r'\bprivate\s+var\s+liveCard\s*:\s*some\s+View\s*\{',
            'SidebarPorthole.liveCard',
        )
    except ValueError as exc:
        failures.append(f'{SIDEBAR_PORTHOLE}: {exc}')
        return

    forced_m = re.search(r'\bGlobalWeatherCenter\s*\.\s*forcedPreviewSnapshot\b', live_masked)
    stored_m = re.search(r'\bGlobalWeatherCenter\s*\.\s*shared\s*\.\s*snapshot\b', live_masked)
    ready_m = re.search(r'\bweatherReady\b', live_masked)
    if forced_m is None:
        failures.append(
            f'{SIDEBAR_PORTHOLE}: liveCard must read GlobalWeatherCenter.forcedPreviewSnapshot directly'
        )
    if stored_m is None or ready_m is None:
        failures.append(
            f'{SIDEBAR_PORTHOLE}: liveCard must read GlobalWeatherCenter.shared.snapshot gated on weatherReady'
        )
    if forced_m is not None and stored_m is not None and forced_m.start() >= stored_m.start():
        failures.append(
            f'{SIDEBAR_PORTHOLE}: liveCard must check forcedPreviewSnapshot before cached snapshot'
        )

    try:
        modifier_spans = find_modifier_closure_spans(live_masked, 'SidebarPorthole.liveCard')
        onchanges = find_onchange_calls(live_code, live_masked, 'SidebarPorthole.liveCard')
    except ValueError as exc:
        failures.append(f'{SIDEBAR_PORTHOLE}: {exc}')
        return

    interest_calls = list(re.finditer(r'\b(?:syncWeatherInterest|setInterest)\s*\(', live_masked))
    if not interest_calls:
        failures.append(f'{SIDEBAR_PORTHOLE}: liveCard must register weather interest outside body evaluation')
    for call in interest_calls:
        if not any(start < call.start() < end for start, end in modifier_spans):
            failures.append(
                f'{SIDEBAR_PORTHOLE}: weather interest must only be registered inside '
                '.onAppear/.onDisappear/.onChange, never directly in liveCard body'
            )

    active_onchange = [
        closure
        for args, closure in onchanges
        if re.search(r'^\s*of\s*:\s*isActive\s*,', args)
        and re.search(r'\binitial\s*:\s*true\b', args)
    ]
    if len(active_onchange) != 1 or not re.search(r'\bsyncWeatherInterest\s*\(', active_onchange[0]):
        failures.append(
            f'{SIDEBAR_PORTHOLE}: liveCard must attach `.onChange(of: isActive, initial: true)` '
            'calling syncWeatherInterest'
        )

    try:
        _, _, _, appear_masked = find_block(
            live_code, live_masked, r'\.\s*onAppear\s*\{', 'SidebarPorthole .onAppear'
        )
    except ValueError as exc:
        failures.append(f'{SIDEBAR_PORTHOLE}: {exc}')
    else:
        if not re.search(r'\bsyncWeatherInterest\s*\(\s*active\s*:\s*true\s*\)', appear_masked):
            failures.append(
                f'{SIDEBAR_PORTHOLE}: .onAppear must register interest via syncWeatherInterest(active: true)'
            )

    try:
        _, _, _, disappear_masked = find_block(
            live_code, live_masked, r'\.\s*onDisappear\s*\{', 'SidebarPorthole .onDisappear'
        )
    except ValueError as exc:
        failures.append(f'{SIDEBAR_PORTHOLE}: {exc}')
    else:
        if not re.search(r'\bsyncWeatherInterest\s*\(\s*active\s*:\s*false\s*\)', disappear_masked):
            failures.append(
                f'{SIDEBAR_PORTHOLE}: .onDisappear must release interest via syncWeatherInterest(active: false)'
            )


def main() -> int:
    failures: list[str] = []
    check_app_model_weather(failures)
    check_global_weather_layer(failures)
    check_sidebar_porthole(failures)

    if failures:
        for failure in failures:
            print('FAIL: ' + failure, file=sys.stderr)
        return 1

    print(
        'PASS: weather_snapshot_checks '
        '(GlobalWeatherCenter stored snapshot + withObservationTracking + 100 ms coalescing + '
        'publish-on-change + DEBUG forced preview bypass, GlobalWeatherLayer & SidebarPorthole '
        'body isolation and interest registration)'
    )
    return 0


if __name__ == '__main__':
    raise SystemExit(main())
