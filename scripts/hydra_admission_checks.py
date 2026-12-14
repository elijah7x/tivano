#!/usr/bin/env python3
"""Offline guard for global Hydra sub-agent admission budget, open-file limit lifting, and StreamLoad delay caching."""
from __future__ import annotations

from pathlib import Path
import re
import shutil
import subprocess
import sys
import tempfile

sys.dont_write_bytecode = True

ROOT = Path(__file__).resolve().parents[1]
PROCESS_LIMITS = ROOT / 'Tivano/Core/Support/ProcessLimits.swift'
ADMISSION = ROOT / 'Tivano/App/Runtime/HydraAdmission.swift'
RUNTIME = ROOT / 'Tivano/App/Runtime/ThreadRuntime.swift'
RUNTIME_HYDRA = ROOT / 'Tivano/App/Runtime/ThreadRuntime+Hydra.swift'
RUNTIME_STREAM_LOAD = ROOT / 'Tivano/App/Runtime/ThreadRuntime+StreamLoad.swift'
HYDRA_MODELS = ROOT / 'Tivano/Core/Models/Hydra.swift'
HYDRA_PANEL = ROOT / 'Tivano/App/Views/Chat/HydraPanel.swift'
THREAD_TIMELINE = ROOT / 'Tivano/App/Views/Chat/ThreadTimeline.swift'
HARNESS = ROOT / 'scripts/fixtures/hydra_admission/AdmissionHarness.swift'


def find_matching_brace(text: str, open_index: int) -> int:
    if open_index < 0 or open_index >= len(text) or text[open_index] != '{':
        return -1
    depth = 0
    in_string = False
    in_line_comment = False
    in_block_comment = False
    escaped = False
    i = open_index
    length = len(text)
    while i < length:
        ch = text[i]
        nxt = text[i + 1] if i + 1 < length else ''
        if in_line_comment:
            if ch == '\n':
                in_line_comment = False
            i += 1
            continue
        if in_block_comment:
            if ch == '*' and nxt == '/':
                in_block_comment = False
                i += 2
                continue
            i += 1
            continue
        if in_string:
            if escaped:
                escaped = False
            elif ch == '\\':
                escaped = True
            elif ch == '"':
                in_string = False
            i += 1
            continue
        if ch == '/' and nxt == '/':
            in_line_comment = True
            i += 2
            continue
        if ch == '/' and nxt == '*':
            in_block_comment = True
            i += 2
            continue
        if ch == '"':
            in_string = True
            i += 1
            continue
        if ch == '{':
            depth += 1
        elif ch == '}':
            depth -= 1
            if depth == 0:
                return i
        i += 1
    return -1


def declaration_body(text: str, marker: str):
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


def require_markers(body: str, markers: dict, scope: str, failures: list) -> None:
    for name, marker in markers.items():
        if marker not in body:
            failures.append(f'{scope} is missing {name}: {marker}')


def resolve_swiftc():
    try:
        probe = subprocess.run(
            ['xcrun', '--find', 'swiftc'],
            capture_output=True,
            text=True,
            timeout=30,
        )
    except FileNotFoundError:
        probe = None
    except subprocess.TimeoutExpired:
        return None, 'timed out locating swiftc via xcrun'
    if probe is not None and probe.returncode == 0 and probe.stdout.strip():
        return ['xcrun', 'swiftc'], None
    fallback = shutil.which('swiftc')
    if fallback:
        return [fallback], None
    detail = f' ({probe.stderr.strip()})' if probe is not None and probe.stderr.strip() else ''
    return None, f'swiftc is required for Hydra admission behavioural checks but was not found{detail}'


def check_process_limits(text: str, failures: list) -> None:
    imports = re.findall(r'(?m)^import\s+(\S+)\s*$', text)
    if set(imports) != {'Darwin', 'Foundation'}:
        failures.append(f'ProcessLimits.swift must import only Darwin and Foundation (found {imports})')
    require_markers(text, {
        'ProcessLimits enum': 'enum ProcessLimits',
        'discardableResult attribute': '@discardableResult',
        'raiseOpenFileLimit signature': 'nonisolated static func raiseOpenFileLimit() -> (before: rlim_t, after: rlim_t)',
        'getrlimit(RLIMIT_NOFILE)': 'getrlimit(RLIMIT_NOFILE',
        'setrlimit(RLIMIT_NOFILE)': 'setrlimit(RLIMIT_NOFILE',
        'OPEN_MAX cap': 'OPEN_MAX',
        'kern.maxfilesperproc sysctl': 'kern.maxfilesperproc',
    }, 'ProcessLimits.swift', failures)


def check_admission_source(text: str, failures: list):
    policy_slice = declaration_body(text, 'struct HydraAdmissionPolicy: Sendable')
    if policy_slice is None:
        failures.append('could not extract struct HydraAdmissionPolicy: Sendable from HydraAdmission.swift')

    coordinator = declaration_body(text, 'final class HydraAdmission')
    if coordinator is None:
        failures.append('could not extract final class HydraAdmission from HydraAdmission.swift')
    else:
        require_markers(text, {
            'MainActor isolation on HydraAdmission': '@MainActor\nfinal class HydraAdmission',
        }, 'HydraAdmission.swift', failures)
        require_markers(coordinator, {
            'shared singleton': 'static let shared = HydraAdmission()',
            'open-file limit call in init': 'ProcessLimits.raiseOpenFileLimit()',
            'reserve API': 'func reserve(lead: UUID, provider: ProviderKind) -> Reservation?',
            'Reservation.bind API': 'func bind(headID: UUID)',
            'Reservation.cancel API': 'func cancel()',
            'release API': 'func release(head: UUID)',
            'enqueue API': 'func enqueue(_ runtime: ThreadRuntime)',
            'noteHeadIdle API': 'func noteHeadIdle(_ head: UUID)',
            'snapshot API': 'func snapshot() -> Snapshot',
            'pump API': 'func pump()',
            'memory pressure DispatchSource': 'DispatchSource.makeMemoryPressureSource(',
            'host_statistics64 memory read': 'host_statistics64(',
            'selectedThreadID prioritization': 'app.selectedThreadID',
            'O(1) app.thread lookup': 'app.thread(',
            '5s reconcile interval': 'reconcileInterval: Duration = .seconds(5)',
            'weak waiter storage': 'weak var runtime: ThreadRuntime?',
            'system pressure sysctl': 'kern.memorystatus_vm_pressure_level',
            'wait reason API': 'func waitReason(for lead: UUID) -> HydraAdmissionPolicy.WaitReason?',
            'per-lead active count API': 'func activeCount(forLead lead: UUID) -> Int',
        }, 'HydraAdmission', failures)
        for forbidden in ('app.threads', 'threadsUnobserved', 'app.runtimes'):
            if forbidden in coordinator:
                failures.append(f'HydraAdmission must never scan all threads/runtimes (found {forbidden})')

    return policy_slice


def check_runtime_wiring(
    runtime: str,
    runtime_hydra: str,
    hydra_models: str,
    hydra_panel: str,
    thread_timeline: str,
    failures: list,
) -> None:
    spawn_waiting = declaration_body(runtime, 'private func spawnWaitingHeads(')
    if spawn_waiting is None:
        failures.append('could not extract private func spawnWaitingHeads( from ThreadRuntime.swift')
    else:
        require_markers(spawn_waiting, {
            'global admission reserve call': 'HydraAdmission.shared.reserve(',
            'waiter enqueue call': 'HydraAdmission.shared.enqueue(self)',
            'once-per-job capacity wait note call': 'noteHydraCapacityWaitIfNeeded(',
            'reservation bind call': 'reservation.bind(headID:',
            'reservation cancel call': 'reservation.cancel()',
        }, 'spawnWaitingHeads()', failures)

        while_pos = spawn_waiting.find('while ')
        if while_pos < 0:
            failures.append('spawnWaitingHeads() is missing its waiting loop')
        else:
            before_while = spawn_waiting[:while_pos]
            while_open = spawn_waiting.find('{', while_pos)
            while_close = find_matching_brace(spawn_waiting, while_open) if while_open >= 0 else -1
            if while_close < 0:
                failures.append('could not find matching brace for while loop in spawnWaitingHeads()')
            else:
                while_body = spawn_waiting[while_pos:while_close + 1]
                if 'hydraTeam(' in while_body:
                    failures.append('spawnWaitingHeads() must no longer call hydraTeam( inside the while loop')
                if 'hydraTeam(' not in before_while:
                    failures.append('spawnWaitingHeads() must count running heads via hydraTeam( once before the while loop')

                reserve_pos = while_body.find('HydraAdmission.shared.reserve(')
                continue_pos = while_body.find('app.continueHydraHead(')
                spawn_pos = while_body.find('app.spawnTivanoHead(')
                if reserve_pos < 0:
                    failures.append('spawnWaitingHeads() while loop must call HydraAdmission.shared.reserve(')
                else:
                    if continue_pos < 0 or reserve_pos > continue_pos:
                        failures.append('spawnWaitingHeads() must take a reservation before app.continueHydraHead(')
                    if spawn_pos < 0 or reserve_pos > spawn_pos:
                        failures.append('spawnWaitingHeads() must take a reservation before app.spawnTivanoHead(')
                if while_body.count('reservation.bind(headID:') < 2:
                    failures.append('spawnWaitingHeads() must bind reservations on both continue and new-head spawn paths')
                if while_body.count('reservation.cancel()') < 2:
                    failures.append('spawnWaitingHeads() must cancel reservations on both continue refusal and failed spawn paths')

    resume_fn = declaration_body(runtime, 'func resumeWaitingHeadsAfterAdmission()')
    if resume_fn is None:
        failures.append('ThreadRuntime.swift is missing func resumeWaitingHeadsAfterAdmission()')

    phase_prop = declaration_body(runtime, 'private(set) var phase: RuntimePhase = .idle')
    if phase_prop is None:
        failures.append('could not extract phase property from ThreadRuntime.swift')
    else:
        require_markers(phase_prop, {
            'leaving .running guard': 'oldValue == .running, phase != .running',
            'Hydra head check': 'thread?.isHydraHead == true',
            'noteHeadIdle call': 'HydraAdmission.shared.noteHeadIdle(threadID)',
        }, 'ThreadRuntime.phase didSet', failures)

    head_finished = declaration_body(runtime, 'func hydraHeadFinished(')
    if head_finished is None:
        failures.append('could not extract hydraHeadFinished() from ThreadRuntime.swift')
    elif 'HydraAdmission.shared.release(head: headID)' not in head_finished:
        failures.append('hydraHeadFinished() must release headID from HydraAdmission.shared')

    stream_load = declaration_body(RUNTIME_STREAM_LOAD.read_text(encoding='utf-8'), 'final class StreamLoad')
    if stream_load is None:
        failures.append('could not extract final class StreamLoad from ThreadRuntime+StreamLoad.swift')
    else:
        require_markers(stream_load, {
            '100 ms delay cache interval': 'Duration = .milliseconds(100)',
            'cached delay storage': 'cachedHeadFlushDelay',
            'cache expiry check': 'now < cached.expiresAt',
        }, 'ThreadRuntime.StreamLoad', failures)

    require_markers(runtime_hydra, {
        'admission provider helper': 'func hydraAdmissionProvider(',
        'capacity wait note helper': 'func noteHydraCapacityWaitIfNeeded(',
        'capacity wait formatter': 'func hydraCapacityWaitMessage(',
        'live capacity wait sync': 'func syncHydraCapacityWaitNotice()',
        'wait reason guard on sync': 'let reason = HydraAdmission.shared.waitReason(for: threadID) else',
        'memory wait template': 'Sub-agents: pausing 1 task while memory is tight (%d running; starts automatically when memory frees up)',
        'global cap wait template': 'Sub-agents: 1 task queued at the global concurrency limit (%d running across all chats; starts automatically as one finishes)',
    }, 'ThreadRuntime+Hydra.swift', failures)

    require_markers(runtime, {
        'casting didSet sync': 'private(set) var chimeraCasting: ChimeraCasting? { didSet { syncHydraCapacityWaitNotice() } }',
    }, 'ThreadRuntime.swift', failures)

    require_markers(hydra_panel, {
        'queued count capsule badge': r'"+\(waiting)"',
    }, 'HydraPanel.swift', failures)

    require_markers(thread_timeline, {
        'live capacity wait row': 'HydraCapacityWaitRow(notice: waitNotice)',
    }, 'ThreadTimeline.swift', failures)

    tier_enum = declaration_body(hydra_models, 'enum HydraConcurrencyTier')
    if tier_enum is None:
        failures.append('could not extract HydraConcurrencyTier from Hydra.swift')
    else:
        require_markers(tier_enum, {
            'conservative tier unchanged': 'case .conservative: 4',
            'relaxed tier unchanged': 'case .relaxed: 8',
            'unlimited tier unchanged': 'case .unlimited: nil',
        }, 'HydraConcurrencyTier', failures)


def run_harness(swiftc_cmd: list, policy_slice: str, failures: list) -> None:
    with tempfile.TemporaryDirectory(prefix='tivano-hydra-admission-') as folder:
        out = Path(folder)
        policy_file = out / 'HydraAdmissionPolicySlice.swift'
        policy_file.write_text('import Foundation\n\n' + policy_slice + '\n', encoding='utf-8')
        binary = out / 'admission-harness'

        compile_proc = subprocess.run(
            [
                *swiftc_cmd,
                '-swift-version', '6',
                '-parse-as-library',
                '-O',
                str(PROCESS_LIMITS),
                str(policy_file),
                str(HARNESS),
                '-o', str(binary),
            ],
            capture_output=True,
            text=True,
            timeout=180,
        )
        if compile_proc.returncode != 0:
            failures.append(
                'failed to compile Hydra admission harness:\n'
                + (compile_proc.stderr or compile_proc.stdout)
            )
            return

        for label, extra_args in (
            ('policy checks', []),
            ('child RLIMIT_NOFILE=256 lift', ['--child-rlimit-256']),
            ('child RLIMIT_NOFILE never-lowers & concurrency', ['--child-rlimit-never-lowers']),
        ):
            run_proc = subprocess.run(
                [str(binary), *extra_args],
                capture_output=True,
                text=True,
                timeout=60,
            )
            if run_proc.returncode != 0:
                detail = (run_proc.stderr or run_proc.stdout).strip()
                failures.append(f'harness failed ({label}): {detail}')


def main() -> int:
    failures: list[str] = []
    for path in (
        PROCESS_LIMITS,
        ADMISSION,
        RUNTIME,
        RUNTIME_HYDRA,
        RUNTIME_STREAM_LOAD,
        HYDRA_MODELS,
        HYDRA_PANEL,
        THREAD_TIMELINE,
        HARNESS,
    ):
        if not path.is_file():
            failures.append(f'missing required file: {path.relative_to(ROOT)}')
    if failures:
        for failure in failures:
            print(f'FAIL: {failure}', file=sys.stderr)
        return 1

    process_limits_src = PROCESS_LIMITS.read_text(encoding='utf-8')
    admission_src = ADMISSION.read_text(encoding='utf-8')
    runtime_src = RUNTIME.read_text(encoding='utf-8')
    runtime_hydra_src = RUNTIME_HYDRA.read_text(encoding='utf-8')
    hydra_models_src = HYDRA_MODELS.read_text(encoding='utf-8')
    hydra_panel_src = HYDRA_PANEL.read_text(encoding='utf-8')
    thread_timeline_src = THREAD_TIMELINE.read_text(encoding='utf-8')

    check_process_limits(process_limits_src, failures)
    policy_slice = check_admission_source(admission_src, failures)
    check_runtime_wiring(
        runtime_src,
        runtime_hydra_src,
        hydra_models_src,
        hydra_panel_src,
        thread_timeline_src,
        failures,
    )

    swiftc_cmd, swiftc_err = resolve_swiftc()
    if swiftc_cmd is None:
        failures.append(swiftc_err)
    elif policy_slice is not None:
        run_harness(swiftc_cmd, policy_slice, failures)

    if failures:
        for failure in failures:
            print(f'FAIL: {failure}', file=sys.stderr)
        return 1

    print(
        'OK: Hydra global admission budget, open-file limit lifting, round-robin fairness, '
        'reconcile, StreamLoad cache, and ThreadRuntime call-site wiring passed'
    )
    return 0


if __name__ == '__main__':
    sys.exit(main())
