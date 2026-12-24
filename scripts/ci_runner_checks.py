#!/usr/bin/env python3
"""Offline checks for build-host CI runner, gate status contract and verify selection."""
import argparse
import fcntl
import importlib.util
import json
import os
from pathlib import Path
import shlex
import shutil
import socket
import subprocess
import sys
import tempfile
import threading
import time

sys.dont_write_bytecode = True

REPO_ROOT = Path(__file__).resolve().parent.parent

FAKE_VERIFY_SOURCE = r"""#!/usr/bin/env python3
import argparse
from dataclasses import dataclass
import json
import os
from pathlib import Path
import sys
import tempfile


@dataclass(frozen=True)
class Check:
    name: str
    triggers: tuple


CHECKS = (
    Check('src_check', ('src/',)),
)


def matches(path, trigger):
    return path == trigger.rstrip('/') or path.startswith(trigger.rstrip('/') + '/')


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument('--all', action='store_true')
    parser.add_argument('--only')
    parser.add_argument('--skip-build', action='store_true')
    parser.add_argument('--gui', action='store_true')
    args = parser.parse_args()

    artifacts_root = Path(os.environ['TIVANO_ARTIFACTS_ROOT']).resolve()
    invocations_log = artifacts_root / 'verify-invocations.log'
    with invocations_log.open('a', encoding='utf-8') as handle:
        handle.write(json.dumps(sys.argv[1:]) + '\n')

    control_path = artifacts_root / 'fake-verify-control.json'
    control = {}
    if control_path.is_file():
        control = json.loads(control_path.read_text(encoding='utf-8'))

    runs_dir = artifacts_root / 'fake-verify-runs'
    runs_dir.mkdir(parents=True, exist_ok=True)
    run_dir = Path(tempfile.mkdtemp(prefix='run-', dir=str(runs_dir))).resolve()

    only = set(args.only.split(',')) if args.only else None
    build_status = 'not selected' if args.skip_build else control.get('build', 'PASS')
    checks = {}
    for item in CHECKS:
        if only is not None and item.name not in only:
            checks[item.name] = {'status': 'not selected'}
        else:
            checks[item.name] = {'status': control.get(item.name, 'PASS')}

    summary = {
        'build': {'status': build_status},
        'checks': checks,
    }
    (run_dir / 'summary.json').write_text(json.dumps(summary) + '\n', encoding='utf-8')
    print('Artifacts: ' + str(run_dir))
    failed = [
        row['status']
        for row in [summary['build'], *checks.values()]
        if row['status'] not in ('PASS', 'not selected')
    ]
    return 1 if failed else 0


if __name__ == '__main__':
    sys.exit(main())
"""


class CheckFailure(RuntimeError):
    pass


def expect(condition, message):
    if not condition:
        raise CheckFailure(message)


def load_module(name, path):
    if not path.is_file():
        raise CheckFailure(f'missing expected file: {path}')
    spec = importlib.util.spec_from_file_location(name, path)
    if spec is None or spec.loader is None:
        raise CheckFailure(f'cannot load module spec from {path}')
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


def require_symbols(module, label, names):
    missing = [name for name in names if not hasattr(module, name)]
    if missing:
        raise CheckFailure(f'{label} is missing expected symbol(s): {", ".join(missing)}')


def git(repo, *args):
    env = dict(os.environ, GIT_TERMINAL_PROMPT='0')
    for key in ('GIT_DIR', 'GIT_WORK_TREE', 'GIT_COMMON_DIR', 'GIT_INDEX_FILE'):
        env.pop(key, None)
    result = subprocess.run(
        ['git', '-C', str(repo), *args],
        env=env,
        capture_output=True,
        text=True,
        timeout=30,
    )
    if result.returncode != 0:
        detail = result.stderr.strip() or result.stdout.strip() or f'exit {result.returncode}'
        raise CheckFailure(f'git {" ".join(args)} failed in {repo}: {detail}')
    return result.stdout.strip()


def commit_and_push(seed_repo, ci_checkout, message, updates, fetch=True):
    for rel_path, content in updates.items():
        target = seed_repo / rel_path
        target.parent.mkdir(parents=True, exist_ok=True)
        target.write_text(content, encoding='utf-8')
    git(seed_repo, 'add', *updates.keys())
    git(seed_repo, 'commit', '-q', '-m', message)
    sha = git(seed_repo, 'rev-parse', 'HEAD')
    git(seed_repo, 'push', '-q', 'owner', 'main')
    if fetch:
        git(ci_checkout, 'fetch', '-q', 'owner', '--prune')
    return sha


def invocation_count(log_path):
    if not log_path.is_file():
        return 0
    return len(log_path.read_text(encoding='utf-8').splitlines())


def set_verify_control(artifacts_root, **overrides):
    control_path = artifacts_root / 'fake-verify-control.json'
    control_path.write_text(json.dumps(overrides) + '\n', encoding='utf-8')


def run_namespace(**kwargs):
    defaults = {'command': 'run', 'sha': None, 'only': None, 'force': False}
    defaults.update(kwargs)
    return argparse.Namespace(**defaults)


def verify_namespace(**kwargs):
    defaults = {
        'only': None,
        'gui': False,
        'all': False,
        'slow': False,
        'skip_build': False,
        'build': False,
        'full_speed': False,
        'jobs': None,
        'check_workers': None,
        'isolated_derived_data': False,
    }
    defaults.update(kwargs)
    return argparse.Namespace(**defaults)


def setup_repos(temp_root):
    owner_repo = temp_root / 'owner.git'
    seed_repo = temp_root / 'seed'
    ci_checkout = temp_root / 'ci-checkout'

    owner_repo.mkdir()
    git(owner_repo, 'init', '--bare', '-q')
    git(owner_repo, 'symbolic-ref', 'HEAD', 'refs/heads/main')

    seed_repo.mkdir()
    git(seed_repo, 'init', '-q', '-b', 'main')
    git(seed_repo, 'config', 'user.name', 'CI Runner Check')
    git(seed_repo, 'config', 'user.email', 'ci-runner-check@example.invalid')
    git(seed_repo, 'config', 'commit.gpgsign', 'false')

    initial_files = {
        'scripts/verify.py': FAKE_VERIFY_SOURCE,
        'CHANGELOG.md': '## [Unreleased]\n',
        'config/dev.xcconfig': 'MARKETING_VERSION = 1.0.0\nCURRENT_PROJECT_VERSION = 1\nOTHER_KEY = alpha\n',
        'src/app.txt': 'v1\n',
    }
    for rel_path, content in initial_files.items():
        target = seed_repo / rel_path
        target.parent.mkdir(parents=True, exist_ok=True)
        target.write_text(content, encoding='utf-8')
    git(seed_repo, 'add', '.')
    git(seed_repo, 'commit', '-q', '-m', 'Initial commit')
    git(seed_repo, 'remote', 'add', 'owner', str(owner_repo))
    git(seed_repo, 'push', '-q', 'owner', 'main')

    env = dict(os.environ, GIT_TERMINAL_PROMPT='0')
    for key in ('GIT_DIR', 'GIT_WORK_TREE', 'GIT_COMMON_DIR', 'GIT_INDEX_FILE'):
        env.pop(key, None)
    clone = subprocess.run(
        ['git', 'clone', '-q', '--no-hardlinks', '--origin', 'owner', '--branch', 'main',
         str(owner_repo), str(ci_checkout)],
        env=env,
        capture_output=True,
        text=True,
        timeout=30,
    )
    if clone.returncode != 0:
        raise CheckFailure(f'git clone failed: {clone.stderr.strip() or clone.stdout.strip()}')

    git(ci_checkout, 'config', 'tivano.ci.owned', 'true')
    commit_a = git(seed_repo, 'rev-parse', 'HEAD')
    return seed_repo, ci_checkout, commit_a


def test_reuse(thor_ci, ci_gate, seed_repo, ci_checkout, artifacts_root, results, commit_a):
    invocations_log = artifacts_root / 'verify-invocations.log'
    set_verify_control(artifacts_root)

    before = invocation_count(invocations_log)
    expect(thor_ci.run(run_namespace(sha=commit_a)) == 0, 'commit A run must pass')
    expect(invocation_count(invocations_log) == before + 1, 'commit A must run verify')
    rec_a = thor_ci.read_record(results / (commit_a + '.json'))
    expect(rec_a is not None and rec_a.get('state') == 'pass', 'commit A record must be pass')
    expect(rec_a.get('artifacts') is not None, 'commit A must record artifacts')

    # Positive reuse: CHANGELOG.md + MARKETING_VERSION line only.
    commit_b = commit_and_push(
        seed_repo, ci_checkout, 'Bump version and changelog',
        {
            'CHANGELOG.md': '## [Unreleased]\n- Release prep\n',
            'config/dev.xcconfig': 'MARKETING_VERSION = 1.0.1\nCURRENT_PROJECT_VERSION = 1\nOTHER_KEY = alpha\n',
        },
    )
    before = invocation_count(invocations_log)
    expect(thor_ci.run(run_namespace(sha=commit_b)) == 0, 'commit B reuse must pass')
    expect(invocation_count(invocations_log) == before, 'commit B must reuse pass without running verify')
    rec_b = thor_ci.read_record(results / (commit_b + '.json'))
    expect(rec_b is not None and rec_b.get('state') == 'pass', 'commit B record must be pass')
    expect(rec_b.get('reused_from') == commit_a, f'commit B reused_from must be {commit_a}, got {rec_b.get("reused_from")}')
    parsed_b = ci_gate.parse_status(json.dumps(thor_ci.status(commit_b)), commit_b)
    expect(parsed_b.get('reused_from') == commit_a, 'ci_gate.parse_status must preserve reused_from')

    # Negative case: the nearest pass covered no GUI checks, so it cannot stand in for a GUI run.
    path_b = results / (commit_b + '.json')
    rec_b_nogui = dict(rec_b, gui=False)
    path_b.write_text(json.dumps(rec_b_nogui) + '\n', encoding='utf-8')
    commit_b2 = commit_and_push(
        seed_repo, ci_checkout, 'Changelog only after a non-GUI pass',
        {'CHANGELOG.md': '## [Unreleased]\n- Release prep 2\n'},
    )
    before = invocation_count(invocations_log)
    expect(thor_ci.run(run_namespace(sha=commit_b2)) == 0, 'commit B2 must pass by running verify')
    expect(invocation_count(invocations_log) == before + 1, 'pass without GUI coverage must not be reused')

    # Negative case 1: non-version xcconfig line.
    commit_c = commit_and_push(
        seed_repo, ci_checkout, 'Change non-version xcconfig line',
        {'config/dev.xcconfig': 'MARKETING_VERSION = 1.0.1\nCURRENT_PROJECT_VERSION = 1\nOTHER_KEY = beta\n'},
    )
    before = invocation_count(invocations_log)
    expect(thor_ci.run(run_namespace(sha=commit_c)) == 0, 'commit C must pass')
    expect(invocation_count(invocations_log) == before + 1, 'non-version xcconfig edit must run verify')
    rec_c = thor_ci.read_record(results / (commit_c + '.json'))
    expect('reused_from' not in rec_c, 'non-version xcconfig edit must not set reused_from')

    # Negative case 2: file under src/.
    commit_d = commit_and_push(
        seed_repo, ci_checkout, 'Change src file',
        {'src/app.txt': 'v2\n'},
    )
    before = invocation_count(invocations_log)
    expect(thor_ci.run(run_namespace(sha=commit_d)) == 0, 'commit D must pass')
    expect(invocation_count(invocations_log) == before + 1, 'src/ edit must run verify')
    rec_d = thor_ci.read_record(results / (commit_d + '.json'))
    expect('reused_from' not in rec_d, 'src/ edit must not set reused_from')

    # Negative case 3: differing environment.
    commit_e = commit_and_push(
        seed_repo, ci_checkout, 'Changelog only with changed env',
        {'CHANGELOG.md': '## [Unreleased]\n- Release prep\n- Second entry\n'},
    )
    orig_env_fn = thor_ci.environment
    thor_ci.environment = lambda: {'sw_vers': 'different', 'swift': 'different', 'git': 'different'}
    try:
        before = invocation_count(invocations_log)
        expect(thor_ci.run(run_namespace(sha=commit_e)) == 0, 'commit E must pass')
        expect(invocation_count(invocations_log) == before + 1, 'environment mismatch must run verify')
        rec_e = thor_ci.read_record(results / (commit_e + '.json'))
        expect('reused_from' not in rec_e, 'environment mismatch must not set reused_from')
    finally:
        thor_ci.environment = orig_env_fn


def test_rerun(thor_ci, ci_gate, seed_repo, ci_checkout, artifacts_root, results):
    commit_f = commit_and_push(
        seed_repo, ci_checkout, 'Commit for rerun check',
        {'src/app.txt': 'v3-fail-then-pass\n'},
    )
    set_verify_control(artifacts_root, build='PASS', src_check='FAIL')
    expect(thor_ci.run(run_namespace(sha=commit_f)) == 1, 'initial failing run must return 1')
    rec_fail = thor_ci.read_record(results / (commit_f + '.json'))
    expect(rec_fail is not None and rec_fail.get('state') == 'fail', 'initial record must be fail')
    expect(rec_fail.get('failed') == ['src_check'], f'expected failed=["src_check"], got {rec_fail.get("failed")}')
    expect(rec_fail.get('gui') is True, 'run record must store its GUI coverage')
    orig_artifacts = Path(rec_fail['artifacts'])

    with (results / '.lock').open('a') as lock:
        fcntl.flock(lock.fileno(), fcntl.LOCK_EX)

        # Rerun when still failing stays fail.
        code_fail = thor_ci.rerun_checks(results, commit_f, ['src_check'], True, 60, lock.fileno())
        expect(code_fail == 1, 'rerun with src_check still failing must return 1')
        rec_still_fail = thor_ci.read_record(results / (commit_f + '.json'))
        expect(rec_still_fail.get('state') == 'fail', 'record must stay fail when rerun still fails')
        reruns_1 = rec_still_fail.get('reruns') or []
        expect(
            len(reruns_1) == 1
            and reruns_1[0].get('check') == 'src_check'
            and reruns_1[0].get('old_status') == 'FAIL'
            and reruns_1[0].get('new_status') == 'FAIL',
            f'unexpected reruns after failing rerun: {reruns_1}',
        )

        # A rerun that skips the requested check keeps its failure.
        set_verify_control(artifacts_root, build='PASS', src_check='not selected')
        expect(thor_ci.rerun_checks(results, commit_f, ['src_check'], True, 60, lock.fileno()) == 1,
               'rerun that did not run the check must return 1')
        rec_skip = thor_ci.read_record(results / (commit_f + '.json'))
        expect(rec_skip.get('state') == 'fail' and rec_skip.get('failed') == ['src_check'],
               f'skipped rerun must keep the failure, got {rec_skip}')
        skip_summary = json.loads((orig_artifacts / 'summary.json').read_text(encoding='utf-8'))
        expect(skip_summary['checks']['src_check']['status'] == 'FAIL', 'skipped rerun must not overwrite FAIL')
        expect(len(rec_skip.get('reruns') or []) == 1, 'skipped rerun must not add history')

        # A rerun with different GUI coverage or toolchain is refused.
        set_verify_control(artifacts_root, build='PASS', src_check='PASS')
        def refused(gui, needle):
            try:
                thor_ci.rerun_checks(results, commit_f, ['src_check'], gui, 60, lock.fileno())
            except ValueError as error:
                return needle in str(error)
            return False
        expect(refused(False, 'GUI coverage'), 'rerun with different GUI coverage must be refused')
        real_environment = thor_ci.environment
        thor_ci.environment = lambda: {'sw_vers': 'changed', 'swift': 'changed', 'git': 'changed'}
        try:
            expect(refused(True, 'toolchain changed'), 'rerun on a changed toolchain must be refused')
        finally:
            thor_ci.environment = real_environment
        expect(thor_ci.read_record(results / (commit_f + '.json')).get('state') == 'fail',
               'refused reruns must leave the fail record untouched')

        # Rerun when now passing turns record pass and merges summary.json.
        set_verify_control(artifacts_root, build='PASS', src_check='PASS')
        code_pass = thor_ci.rerun_checks(results, commit_f, ['src_check'], True, 60, lock.fileno())
        expect(code_pass == 0, 'rerun with src_check passing must return 0')
        rec_pass = thor_ci.read_record(results / (commit_f + '.json'))
        expect(rec_pass.get('state') == 'pass', 'record must turn pass after passing rerun')
        expect(rec_pass.get('failed') == [], f'passed rerun must clear failed list, got {rec_pass.get("failed")}')
        reruns_2 = rec_pass.get('reruns') or []
        expect(
            len(reruns_2) == 2
            and reruns_2[1].get('check') == 'src_check'
            and reruns_2[1].get('old_status') == 'FAIL'
            and reruns_2[1].get('new_status') == 'PASS',
            f'unexpected reruns after passing rerun: {reruns_2}',
        )
        merged_summary = json.loads((orig_artifacts / 'summary.json').read_text(encoding='utf-8'))
        expect(merged_summary['build']['status'] == 'PASS', 'merged summary build status must stay PASS')
        expect(merged_summary['checks']['src_check']['status'] == 'PASS', 'merged summary check status must be PASS')
        parsed_rerun = ci_gate.parse_status(json.dumps(thor_ci.status(commit_f)), commit_f)
        expect(len(parsed_rerun.get('reruns') or []) == 2, 'status must expose reruns history')

    # Rerun on a record with build not PASS raises ValueError (run outside the .lock holder).
    commit_g = commit_and_push(
        seed_repo, ci_checkout, 'Commit with build failure',
        {'src/app.txt': 'v4-build-fail\n'},
    )
    set_verify_control(artifacts_root, build='FAIL', src_check='PASS')
    expect(thor_ci.run(run_namespace(sha=commit_g)) == 1, 'build failure run must return 1')
    with (results / '.lock').open('a') as lock:
        fcntl.flock(lock.fileno(), fcntl.LOCK_EX)
        raised = False
        try:
            thor_ci.rerun_checks(results, commit_g, ['src_check'], True, 60, lock.fileno())
        except ValueError:
            raised = True
        expect(raised, 'rerun_checks on a record with build not PASS must raise ValueError')


def test_stale(thor_ci, results):
    dead_proc = subprocess.Popen([sys.executable, '-c', 'pass'])
    dead_proc.wait(timeout=10)

    sha_dead = 'a' * 40
    sha_live = 'b' * 40
    host = socket.gethostname()

    # Hold .lock from a separate process while running expire_stale so only pid_is_gone can expire sha_dead,
    # and sha_live with a live pid stays running.
    holder_code = (
        'import fcntl, sys; '
        f'f = open({str(results / ".lock")!r}, "a"); '
        'fcntl.flock(f.fileno(), fcntl.LOCK_EX); '
        'sys.stdout.write("LOCKED\\n"); sys.stdout.flush(); '
        'sys.stdin.read()'
    )
    lock_holder = subprocess.Popen(
        [sys.executable, '-c', holder_code],
        stdin=subprocess.PIPE,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        text=True,
    )
    try:
        ready = lock_holder.stdout.readline().strip()
        expect(ready == 'LOCKED', f'lock holder process failed to acquire lock: {ready!r}')

        thor_ci.save_record(results, {
            'sha': sha_dead,
            'state': 'running',
            'started_at': thor_ci.timestamp(),
            'subject': 'dead pid record',
            'pid': dead_proc.pid,
            'host': host,
        })
        thor_ci.save_record(results, {
            'sha': sha_live,
            'state': 'running',
            'started_at': thor_ci.timestamp(),
            'subject': 'live pid record',
            'pid': lock_holder.pid,
            'host': host,
        })

        thor_ci.expire_stale(results, timeout=10800)

        rec_dead = thor_ci.read_record(results / (sha_dead + '.json'))
        expect(
            rec_dead is not None and rec_dead.get('state') == 'fail' and rec_dead.get('reason') == 'stale',
            f'dead pid running record must become fail/stale, got {rec_dead}',
        )
        rec_live = thor_ci.read_record(results / (sha_live + '.json'))
        expect(
            rec_live is not None and rec_live.get('state') == 'running',
            f'live pid running record with held lock must stay running, got {rec_live}',
        )
    finally:
        if lock_holder.stdin:
            lock_holder.stdin.close()
        lock_holder.wait(timeout=10)
        for sha in (sha_dead, sha_live):
            path = results / (sha + '.json')
            if path.exists():
                path.unlink()


def test_queue_drain(thor_ci, ci_gate, seed_repo, ci_checkout, artifacts_root, results):
    set_verify_control(artifacts_root)
    req_sha_1 = commit_and_push(seed_repo, ci_checkout, 'Queued commit 1', {'src/app.txt': 'q1\n'}, fetch=False)
    req_sha_2 = commit_and_push(seed_repo, ci_checkout, 'Queued commit 2', {'src/app.txt': 'q2\n'}, fetch=False)
    tip_sha = commit_and_push(seed_repo, ci_checkout, 'Main tip commit', {'src/app.txt': 'q3\n'}, fetch=False)
    missing_sha = 'e' * 40

    requests_dir = results / 'requests'
    requests_dir.mkdir(parents=True, exist_ok=True)
    for sha in (req_sha_1, req_sha_2, missing_sha):
        (requests_dir / sha).write_text(
            json.dumps({'sha': sha, 'requested_at': thor_ci.timestamp()}) + '\n',
            encoding='utf-8',
        )

    poll_code = thor_ci.run(run_namespace(command='poll'))
    expect(poll_code == 0, f'poll must exit 0 after draining valid requests and tip, got {poll_code}')

    for label, sha in (('req1', req_sha_1), ('req2', req_sha_2), ('tip', tip_sha)):
        rec = thor_ci.read_record(results / (sha + '.json'))
        expect(rec is not None and rec.get('state') == 'pass', f'{label} ({sha}) must be processed to pass')
    expect(not (requests_dir / req_sha_1).exists(), 'processed request 1 must be removed')
    expect(not (requests_dir / req_sha_2).exists(), 'processed request 2 must be removed')

    missing_req_path = requests_dir / missing_sha
    expect(missing_req_path.is_file(), 'request for unknown sha must be kept')
    missing_req = json.loads(missing_req_path.read_text(encoding='utf-8'))
    expect(
        isinstance(missing_req.get('error'), str) and missing_sha in missing_req['error'],
        f'unknown sha request must record error field, got {missing_req}',
    )
    latest_error = thor_ci.read_record(results / 'latest-error.json')
    expect(
        latest_error is not None and missing_sha in latest_error.get('message', ''),
        f'latest-error.json must record unknown sha error, got {latest_error}',
    )
    parsed_missing = ci_gate.parse_status(json.dumps(thor_ci.status(tip_sha)), tip_sha)
    expect('latest_error' in parsed_missing, 'status must attach latest_error when present')

    missing_req_path.unlink()
    (results / 'latest-error.json').unlink()


def test_notify(thor_ci, seed_repo, ci_checkout, artifacts_root, results):
    notify_log = artifacts_root / 'notify.log'
    notify_cmd = (
        f'printf "%s|%s|%s\\n" "$TIVANO_CI_STATE" "$TIVANO_CI_SHA" "$TIVANO_CI_FAILED" >> {shlex.quote(str(notify_log))}'
    )
    git(ci_checkout, 'config', 'tivano.ci.notify', notify_cmd)

    commit_h = commit_and_push(seed_repo, ci_checkout, 'Commit for notify fail', {'src/app.txt': 'notify-1\n'})
    set_verify_control(artifacts_root, build='PASS', src_check='FAIL')
    expect(thor_ci.run(run_namespace(sha=commit_h)) == 1, 'notify fail test run must return 1')
    expect(notify_log.is_file(), 'notify command must create notify.log')
    lines = notify_log.read_text(encoding='utf-8').splitlines()
    expect(
        lines == [f'fail|{commit_h}|src_check'],
        f'unexpected notify output: {lines}',
    )

    git(ci_checkout, 'config', 'tivano.ci.notify', 'echo notify-boom >&2; exit 42')
    commit_i = commit_and_push(seed_repo, ci_checkout, 'Commit for failing notify', {'src/app.txt': 'notify-2\n'})
    set_verify_control(artifacts_root)
    code = thor_ci.run(run_namespace(sha=commit_i))
    expect(code == 0, f'failing notify command must not change pass result, got {code}')
    rec_i = thor_ci.read_record(results / (commit_i + '.json'))
    expect(rec_i is not None and rec_i.get('state') == 'pass', 'record must remain pass when notify fails')
    poll_log_text = (results / 'poll.log').read_text(encoding='utf-8')
    expect('notify failed (42): notify-boom' in poll_log_text, f'poll.log must record failing notify, got: {poll_log_text}')


def test_verify_selection(real_verify):
    require_symbols(real_verify, 'scripts/verify.py', ('CHECKS', 'matches', 'selection', 'build_selection'))
    require_symbols(
        real_verify,
        'scripts/verify.py',
        ('resolve_default_base', 'resolve_throttle_policy', 'acquire_derived_data', 'low_priority_prefix', 'clone_built_app'),
    )
    checks_by_name = {item.name: item for item in real_verify.CHECKS}
    for required_check in ('ci_runner_checks', 'standalone_task_checks', 'data_safety_audit_checks'):
        expect(required_check in checks_by_name, f'scripts/verify.py CHECKS is missing {required_check}')

    # Storage.swift triggers fast standalone_task_checks and slow data_safety_audit_checks.
    changed_storage = ['Tivano/Services/Store/Storage.swift']
    default_sel = real_verify.selection(verify_namespace(), changed_storage)
    expect(default_sel['standalone_task_checks']['selected'] is True, 'default mode must select matching fast check')
    expect(default_sel['data_safety_audit_checks']['selected'] is False, 'default mode must not select slow check')
    expect(
        default_sel['data_safety_audit_checks']['reason'] == 'slow: runs on build host (use --slow)',
        f'unexpected slow skip reason: {default_sel["data_safety_audit_checks"]}',
    )
    expect(
        all(not default_sel[c.name]['selected'] for c in real_verify.CHECKS if c.layer != 'fast'),
        'default mode must select only fast checks',
    )

    slow_sel = real_verify.selection(verify_namespace(slow=True), changed_storage)
    expect(slow_sel['data_safety_audit_checks']['selected'] is True, '--slow must select matching slow check')
    expect(slow_sel['standalone_task_checks']['selected'] is True, '--slow must keep matching fast check')

    all_sel = real_verify.selection(verify_namespace(all=True), changed_storage)
    expect(
        all(all_sel[c.name]['selected'] for c in real_verify.CHECKS if c.layer in ('fast', 'slow')),
        '--all must select all fast and slow checks',
    )
    expect(
        all(not all_sel[c.name]['selected'] for c in real_verify.CHECKS if c.layer == 'gui'),
        '--all without --gui must not select gui checks',
    )

    build_scripts, _ = real_verify.build_selection(verify_namespace(), ['scripts/thor_ci.py'])
    expect(build_scripts is False, 'change only under scripts/ must not select build')
    gui_sel = real_verify.selection(verify_namespace(gui=True), ['scripts/thor_ci.py'])
    build_gui_bundle, _ = real_verify.build_selection(verify_namespace(gui=True), ['scripts/thor_ci.py'], gui_sel)
    expect(build_gui_bundle is True, '--gui with built-app check must select build')
    build_tivano, _ = real_verify.build_selection(verify_namespace(), ['Tivano/App/AppModel.swift'])
    expect(build_tivano is True, 'change under Tivano/ must select build')


def test_verify_local_ergonomics(real_verify, temp_root):
    r = temp_root / 'base-detect'
    r.mkdir()
    git(r, 'init', '-q', '-b', 'main')
    git(r, 'config', 'user.name', 'CI Runner Check')
    git(r, 'config', 'user.email', 'ci-runner-check@example.invalid')
    git(r, 'config', 'commit.gpgsign', 'false')

    def commit_file(rel_path, content, message):
        target = r / rel_path
        target.write_text(content, encoding='utf-8')
        git(r, 'add', rel_path)
        git(r, 'commit', '-q', '-m', message)
        return git(r, 'rev-parse', 'HEAD')

    # Auto-base detection.
    commit_file('main.txt', 'main0\n', 'c_main0')
    base = real_verify.resolve_default_base(repo=r)
    expect(base == 'main', f'expected main on initial main branch, got {base!r}')

    git(r, 'checkout', '-q', '-b', 'preview')
    commit_file('pre.txt', 'pre1\n', 'c_pre1')
    base = real_verify.resolve_default_base(repo=r)
    expect(base == 'preview', f'expected preview on preview branch, got {base!r}')

    git(r, 'checkout', '-q', '-b', 'task-pre', 'preview')
    commit_file('pre.txt', 'pre2\n', 'c_pre2')
    base = real_verify.resolve_default_base(repo=r)
    expect(base == 'preview', f'expected preview on task-pre branch, got {base!r}')

    git(r, 'checkout', '-q', '-b', 'beta', 'main')
    commit_file('beta.txt', 'beta1\n', 'c_beta1')
    base = real_verify.resolve_default_base(repo=r)
    expect(base == 'beta', f'expected beta on beta branch, got {base!r}')

    git(r, 'checkout', '-q', '-b', 'task-beta', 'beta')
    commit_file('beta.txt', 'beta2\n', 'c_beta2')
    base = real_verify.resolve_default_base(repo=r)
    expect(base == 'beta', f'expected beta on task-beta branch, got {base!r}')

    git(r, 'checkout', '-q', 'main')
    commit_file('main.txt', 'main1\n', 'c_main1')
    base = real_verify.resolve_default_base(repo=r)
    expect(base == 'main~1', f'expected main~1 on clean main with parent commit, got {base!r}')
    (r / 'dirty.txt').write_text('dirty\n', encoding='utf-8')
    try:
        base = real_verify.resolve_default_base(repo=r)
        expect(base == 'main', f'expected main on dirty main checkout, got {base!r}')
    finally:
        (r / 'dirty.txt').unlink()
    git(r, 'checkout', '-q', '-b', 'task-main', 'main')
    commit_file('main.txt', 'main2\n', 'c_main2')
    base = real_verify.resolve_default_base(repo=r)
    expect(base == 'main', f'expected main on task-main branch, got {base!r}')

    git(r, 'checkout', '-q', '-b', 'squash-to-main', 'main')
    git(r, 'merge', '-q', '--squash', 'preview')
    git(r, 'commit', '-q', '-m', 'squash preview onto main')
    base = real_verify.resolve_default_base(repo=r)
    expect(base == 'main', f'expected main after squash-merging preview onto main, got {base!r}')

    git(r, 'checkout', '-q', '-b', 'squash-beta-to-main', 'main')
    git(r, 'merge', '-q', '--squash', 'beta')
    git(r, 'commit', '-q', '-m', 'squash beta onto main')
    base = real_verify.resolve_default_base(repo=r)
    expect(base == 'main', f'expected main after squash-merging beta onto main, got {base!r}')

    # Throttle policy on non-CI repo.
    default_policy = real_verify.resolve_throttle_policy(
        verify_namespace(), repo=r, environ={}, cpu_count=10, platform_name='darwin',
    )
    expect(
        default_policy == {'full_speed': False, 'low_priority': True, 'jobs': 8},
        f'unexpected default throttle policy: {default_policy}',
    )

    full_speed_flag = real_verify.resolve_throttle_policy(
        verify_namespace(full_speed=True), repo=r, environ={}, cpu_count=10, platform_name='darwin',
    )
    expect(
        full_speed_flag == {'full_speed': True, 'low_priority': False, 'jobs': 0},
        f'unexpected full_speed=True throttle policy: {full_speed_flag}',
    )

    full_speed_env = real_verify.resolve_throttle_policy(
        verify_namespace(), repo=r, environ={'TIVANO_VERIFY_FULL_SPEED': '1'},
        cpu_count=10, platform_name='darwin',
    )
    expect(
        full_speed_env == {'full_speed': True, 'low_priority': False, 'jobs': 0},
        f'unexpected TIVANO_VERIFY_FULL_SPEED throttle policy: {full_speed_env}',
    )

    git(r, 'config', 'tivano.verify.fullSpeed', 'true')
    try:
        full_speed_cfg = real_verify.resolve_throttle_policy(
            verify_namespace(), repo=r, environ={}, cpu_count=10, platform_name='darwin',
        )
        expect(
            full_speed_cfg == {'full_speed': True, 'low_priority': False, 'jobs': 0},
            f'unexpected tivano.verify.fullSpeed throttle policy: {full_speed_cfg}',
        )
    finally:
        git(r, 'config', '--unset', 'tivano.verify.fullSpeed')

    git(r, 'config', 'tivano.ci.owned', 'true')
    try:
        ci_policy = real_verify.resolve_throttle_policy(
            verify_namespace(), repo=r, environ={}, cpu_count=10, platform_name='darwin',
        )
        expect(
            ci_policy == {'full_speed': True, 'low_priority': False, 'jobs': 0},
            f'unexpected CI throttle policy: {ci_policy}',
        )
    finally:
        git(r, 'config', '--unset', 'tivano.ci.owned')

    jobs_policy = real_verify.resolve_throttle_policy(
        verify_namespace(jobs=6), repo=r, environ={}, cpu_count=10, platform_name='darwin',
    )
    expect(jobs_policy.get('jobs') == 6, f'expected jobs=6, got {jobs_policy}')

    bad_jobs_raised = False
    try:
        real_verify.resolve_throttle_policy(
            verify_namespace(jobs=-1), repo=r, environ={}, cpu_count=10, platform_name='darwin',
        )
    except ValueError:
        bad_jobs_raised = True
    expect(bad_jobs_raised, 'jobs=-1 must raise ValueError')

    expect(
        real_verify.low_priority_prefix(False, 'darwin') == [],
        'low_priority_prefix(False, "darwin") must return []',
    )
    darwin_prefix = real_verify.low_priority_prefix(True, 'darwin')
    expect('-b' not in darwin_prefix, f'low_priority_prefix must never contain -b, got {darwin_prefix}')
    if Path('/usr/sbin/taskpolicy').exists():
        expect(
            'utility' in darwin_prefix,
            f'low_priority_prefix(True, "darwin") must include utility, got {darwin_prefix}',
        )

    def close_fd(fd):
        if fd is None:
            return
        if hasattr(fd, 'close'):
            fd.close()
        else:
            os.close(fd)

    # Shared DerivedData lock and fallback.
    art = temp_root / 'ext-art'
    p1, fd1, m1 = real_verify.acquire_derived_data(art, repo=r, environ={})
    try:
        expect(m1 == 'shared', f'expected shared mode, got {m1!r}')
        expect(fd1 is not None, 'expected open fd for shared DerivedData')
        expect(
            str(p1).endswith('private-artifacts/verify-derived.noindex'),
            f'unexpected shared DerivedData path: {p1!r}',
        )

        p2, fd2, m2 = real_verify.acquire_derived_data(art, repo=r, environ={})
        try:
            expect(fd2 is None, f'expected fd is None when shared lock is busy, got {fd2!r}')
            expect('shared busy' in m2, f'expected "shared busy" in mode, got {m2!r}')
            expect(
                str(p2).endswith('build.noindex/verify-derived'),
                f'unexpected fallback DerivedData path: {p2!r}',
            )
        finally:
            close_fd(fd2)
    finally:
        close_fd(fd1)

    p3, fd3, m3 = real_verify.acquire_derived_data(art, repo=r, environ={})
    try:
        expect(m3 == 'shared', f'expected shared mode after lock release, got {m3!r}')
        expect(fd3 is not None, 'expected open fd after lock release')
    finally:
        close_fd(fd3)

    _, fd_iso, m_iso = real_verify.acquire_derived_data(art, isolated=True, repo=r, environ={})
    try:
        expect(m_iso == 'worktree-local', f'expected worktree-local for isolated=True, got {m_iso!r}')
        expect(fd_iso is None, f'expected fd is None for isolated=True, got {fd_iso!r}')
    finally:
        close_fd(fd_iso)

    git(r, 'config', 'tivano.ci.owned', 'true')
    try:
        _, fd_ci, m_ci = real_verify.acquire_derived_data(art, repo=r, environ={})
        try:
            expect(m_ci == 'worktree-local', f'expected worktree-local for CI repo, got {m_ci!r}')
            expect(fd_ci is None, f'expected fd is None for CI repo, got {fd_ci!r}')
        finally:
            close_fd(fd_ci)
    finally:
        git(r, 'config', '--unset', 'tivano.ci.owned')

    # Immutable per-run app snapshot survives concurrent DerivedData overwrite.
    fake_source_app = temp_root / 'fake-derived/Build/Products/Debug/Tivano Dev.app'
    fake_source_bin = fake_source_app / 'Contents/MacOS/Tivano Dev'
    fake_source_bin.parent.mkdir(parents=True, exist_ok=True)
    fake_source_bin.write_text('revision-1\n', encoding='utf-8')
    snapshot_app = temp_root / 'verify-run/app/Tivano Dev.app'
    real_verify.clone_built_app(fake_source_app, snapshot_app)
    fake_source_bin.write_text('revision-2-overwritten\n', encoding='utf-8')
    expect(
        (snapshot_app / 'Contents/MacOS/Tivano Dev').read_text(encoding='utf-8') == 'revision-1\n',
        'clone_built_app snapshot must remain immutable when shared DerivedData is overwritten',
    )


def test_verify_parallel_and_module_cache(real_verify, temp_root):
    require_symbols(
        real_verify,
        'scripts/verify.py',
        ('Check', 'CHECKS', 'resolve_check_workers', 'slot_module_cache_dir',
         'write_summary_atomic', 'run_checks', 'execute'),
    )
    checks_by_name = {item.name: item for item in real_verify.CHECKS}
    for serial_name in (
        'tivano_logic_tests',
        'tivano_code_runtime_checks',
        'timeline_performance_checks',
        'antigravity_check_negatives',
        'layer_boundary_checks',
        'commandcode_acp_checks',
    ):
        expect(
            serial_name in checks_by_name and checks_by_name[serial_name].serial is True,
            f'{serial_name} must be marked serial=True in CHECKS',
        )
    expect(
        checks_by_name['known_regions_checks'].serial is False,
        'known_regions_checks must default to serial=False',
    )

    # (a) resolve_check_workers defaults, full_speed, precedence, and validation.
    workers_repo = temp_root / 'workers-repo'
    workers_repo.mkdir()
    git(workers_repo, 'init', '-q', '-b', 'main')

    expect(
        real_verify.resolve_check_workers(
            verify_namespace(), policy={'full_speed': False},
            repo=workers_repo, environ={}, cpu_count=10,
        ) == 2,
        'default check_workers for 10 CPUs under utility QoS must cap at 2',
    )
    expect(
        real_verify.resolve_check_workers(
            verify_namespace(), policy={'full_speed': False},
            repo=workers_repo, environ={}, cpu_count=6,
        ) == 2,
        'default check_workers for 6 CPUs under utility QoS must cap at 2',
    )
    expect(
        real_verify.resolve_check_workers(
            verify_namespace(), policy={'full_speed': False},
            repo=workers_repo, environ={}, cpu_count=1,
        ) == 1,
        'default check_workers for 1 CPU must clamp to 1',
    )
    expect(
        real_verify.resolve_check_workers(
            verify_namespace(), policy={'full_speed': True},
            repo=workers_repo, environ={}, cpu_count=16,
        ) == 4,
        'full_speed check_workers for 16 CPUs must cap at 4',
    )
    expect(
        real_verify.resolve_check_workers(
            verify_namespace(), policy={'full_speed': True},
            repo=workers_repo, environ={}, cpu_count=10,
        ) == 4,
        'full_speed check_workers for 10 CPUs must cap at 4',
    )
    expect(
        real_verify.resolve_check_workers(
            verify_namespace(), policy={'full_speed': True},
            repo=workers_repo, environ={}, cpu_count=2,
        ) == 2,
        'full_speed check_workers for 2 CPUs must floor at 2',
    )
    expect(
        real_verify.resolve_check_workers(
            verify_namespace(full_speed=True), policy=None,
            repo=workers_repo, environ={}, cpu_count=10,
        ) == 4,
        'policy=None with args.full_speed=True must use full_speed worker default',
    )

    git(workers_repo, 'config', 'tivano.verify.checkWorkers', '2')
    try:
        expect(
            real_verify.resolve_check_workers(
                verify_namespace(), policy={'full_speed': False},
                repo=workers_repo, environ={}, cpu_count=10,
            ) == 2,
            'git config tivano.verify.checkWorkers must override default',
        )
        expect(
            real_verify.resolve_check_workers(
                verify_namespace(), policy={'full_speed': False},
                repo=workers_repo, environ={'TIVANO_VERIFY_CHECK_WORKERS': '3'},
                cpu_count=10,
            ) == 3,
            'TIVANO_VERIFY_CHECK_WORKERS env must override git config',
        )
        expect(
            real_verify.resolve_check_workers(
                verify_namespace(check_workers=5), policy={'full_speed': False},
                repo=workers_repo, environ={'TIVANO_VERIFY_CHECK_WORKERS': '3'},
                cpu_count=10,
            ) == 5,
            'explicit --check-workers must override env and git config',
        )
    finally:
        git(workers_repo, 'config', '--unset', 'tivano.verify.checkWorkers')

    for bad_args, bad_env, label in (
        (verify_namespace(check_workers=0), {}, 'flag=0'),
        (verify_namespace(check_workers=-1), {}, 'flag=-1'),
        (verify_namespace(), {'TIVANO_VERIFY_CHECK_WORKERS': '0'}, 'env=0'),
        (verify_namespace(), {'TIVANO_VERIFY_CHECK_WORKERS': '-1'}, 'env=-1'),
        (verify_namespace(), {'TIVANO_VERIFY_CHECK_WORKERS': 'abc'}, 'env=abc'),
    ):
        raised = False
        try:
            real_verify.resolve_check_workers(
                bad_args, policy={'full_speed': False},
                repo=workers_repo, environ=bad_env, cpu_count=10,
            )
        except ValueError:
            raised = True
        expect(raised, f'resolve_check_workers must raise ValueError for {label}')

    # (b) write_summary_atomic creates valid JSON and leaves no temp files.
    atomic_dir = temp_root / 'atomic-summary'
    atomic_dir.mkdir()
    summary_path = atomic_dir / 'summary.json'
    payload_1 = {'build': {'status': 'PASS'}, 'checks': {'a': {'status': 'PASS'}, 'b': {'status': 'FAIL'}}}
    real_verify.write_summary_atomic(summary_path, payload_1)
    expect(summary_path.is_file(), 'write_summary_atomic must create summary.json')
    expect(
        json.loads(summary_path.read_text(encoding='utf-8')) == payload_1,
        'write_summary_atomic must write valid JSON',
    )
    leftovers_1 = [p.name for p in atomic_dir.iterdir() if p.name != 'summary.json']
    expect(not leftovers_1, f'write_summary_atomic must leave no temp files, found {leftovers_1}')

    payload_2 = {'build': {'status': 'PASS'}, 'checks': {'a': {'status': 'PASS'}, 'b': {'status': 'PASS'}}}
    real_verify.write_summary_atomic(summary_path, payload_2)
    expect(
        json.loads(summary_path.read_text(encoding='utf-8')) == payload_2,
        'write_summary_atomic must atomically replace existing summary.json',
    )
    leftovers_2 = [p.name for p in atomic_dir.iterdir() if p.name != 'summary.json']
    expect(not leftovers_2, f'write_summary_atomic overwrite must leave no temp files, found {leftovers_2}')

    def make_check(name, layer='fast', serial=False):
        return real_verify.Check(name, layer, (), 60, (), ('scripts/' + name + '.py',), serial=serial)

    def make_selected(check_items):
        return {item.name: {'selected': True, 'reason': 'synthetic'} for item in check_items}

    def make_report(check_items, selected_map):
        return {
            'build': {'status': 'not selected'},
            'checks': {
                item.name: dict(selected_map[item.name], layer=item.layer, seconds=0, log=None, status='pending')
                for item in check_items
            },
        }

    # Build failure marks all selected checks NOT-RUN without invoking runner.
    bf_checks = (make_check('bf_a'), make_check('bf_b', serial=True))
    bf_sel = make_selected(bf_checks)
    bf_report = make_report(bf_checks, bf_sel)
    bf_run = temp_root / 'bf-run'
    bf_run.mkdir()
    bf_called = []
    bf_interrupted, bf_failed_fast = real_verify.run_checks(
        bf_checks, bf_sel, bf_report, bf_run, 'git', temp_root / 'bf-art',
        {'full_speed': False, 'low_priority': False, 'jobs': 0}, 2,
        build_failed=True,
        save_callback=lambda: real_verify.write_summary_atomic(bf_run / 'summary.json', bf_report),
        runner=lambda name, *a, **kw: (bf_called.append(name), {'status': 'PASS'})[1],
    )
    expect(not bf_interrupted and not bf_failed_fast, 'build_failed run_checks must return (False, False)')
    expect(not bf_called, f'build_failed must not invoke runner, called {bf_called}')
    for item in bf_checks:
        row = bf_report['checks'][item.name]
        expect(row['status'] == 'NOT-RUN' and row['reason'] == 'build failed',
               f'build_failed must mark {item.name} NOT-RUN/build failed, got {row}')

    # (c) Parallel execution of 3 synthetic fast checks + 1 serial=True check.
    par_checks = (
        make_check('serial_first', serial=True),
        make_check('fast_a'),
        make_check('fast_b'),
        make_check('fast_c'),
    )
    par_sel = make_selected(par_checks)
    par_report = make_report(par_checks, par_sel)
    par_run = temp_root / 'par-run'
    par_run.mkdir()
    par_art = temp_root / 'par-art'
    par_barrier = threading.Barrier(3, timeout=5)
    par_lock = threading.Lock()
    par_caches = {}
    par_spans = {}
    par_active = {'count': 0, 'serial_overlap': False}

    def par_runner(name, command, timeout, prerequisites, run, git_bin, short=None,
                   low_priority=False, built_app=None, extra_env=None,
                   active_processes=None, active_lock=None):
        expect(extra_env is not None, f'{name} must receive extra_env')
        swift_cache = extra_env.get('TIVANO_SWIFT_MODULE_CACHE')
        clang_cache = extra_env.get('CLANG_MODULE_CACHE_PATH')
        swift_alt = extra_env.get('SWIFT_MODULECACHE_PATH')
        expect(
            bool(swift_cache) and swift_cache == clang_cache == swift_alt,
            f'{name} must receive consistent module cache env vars, got {extra_env}',
        )
        expect(Path(swift_cache).is_dir(), f'{name} slot module cache dir must exist: {swift_cache}')
        start_t = time.monotonic()
        with par_lock:
            par_active['count'] += 1
            if name == 'serial_first' and par_active['count'] != 1:
                par_active['serial_overlap'] = True
            par_caches[name] = swift_cache
        try:
            if name != 'serial_first':
                par_barrier.wait()
                time.sleep(0.25)
            else:
                time.sleep(0.02)
        finally:
            end_t = time.monotonic()
            with par_lock:
                par_active['count'] -= 1
                par_spans[name] = (start_t, end_t)
        return {'status': 'PASS', 'exit_code': 0, 'seconds': round(end_t - start_t, 3)}

    par_t0 = time.monotonic()
    par_interrupted, par_failed_fast = real_verify.run_checks(
        par_checks, par_sel, par_report, par_run, 'git', par_art,
        {'full_speed': False, 'low_priority': False, 'jobs': 0}, 3,
        save_callback=lambda: real_verify.write_summary_atomic(par_run / 'summary.json', par_report),
        runner=par_runner,
    )
    par_elapsed = time.monotonic() - par_t0
    expect(not par_interrupted and not par_failed_fast, 'parallel pass must return (False, False)')
    expect(par_elapsed < 0.65, f'3 parallel 0.25s checks should finish well under 0.65s, took {par_elapsed:.3f}s')
    fast_caches = [par_caches['fast_a'], par_caches['fast_b'], par_caches['fast_c']]
    expect(len(set(fast_caches)) == 3, f'concurrent fast checks must get 3 distinct slot caches, got {fast_caches}')
    expect(
        par_caches['serial_first'].endswith('/slot-0'),
        f'serial check must use slot-0 cache, got {par_caches["serial_first"]}',
    )
    expected_order = ['serial_first', 'fast_a', 'fast_b', 'fast_c']
    expect(
        list(par_report['checks'].keys()) == expected_order,
        f'report checks must keep deterministic order {expected_order}, got {list(par_report["checks"].keys())}',
    )
    saved_par = json.loads((par_run / 'summary.json').read_text(encoding='utf-8'))
    expect(
        list(saved_par['checks'].keys()) == expected_order,
        f'saved summary.json must keep deterministic order {expected_order}, got {list(saved_par["checks"].keys())}',
    )
    max_fast_end = max(par_spans[n][1] for n in ('fast_a', 'fast_b', 'fast_c'))
    expect(
        not par_active['serial_overlap'] and par_spans['serial_first'][0] >= max_fast_end,
        f'serial_first must run strictly after parallel checks without overlap: spans={par_spans}',
    )

    # (d) Negative control for FAIL in parallel pool (without fail_fast).
    fail_checks = (make_check('p_ok1'), make_check('p_fail'), make_check('p_ok2'))
    fail_sel = make_selected(fail_checks)
    fail_report = make_report(fail_checks, fail_sel)
    fail_run = temp_root / 'fail-run'
    fail_run.mkdir()

    def fail_runner(name, *args, **kwargs):
        if name == 'p_fail':
            return {'status': 'FAIL', 'exit_code': 1, 'seconds': 0.01}
        return {'status': 'PASS', 'exit_code': 0, 'seconds': 0.01}

    fail_interrupted, fail_fast_flag = real_verify.run_checks(
        fail_checks, fail_sel, fail_report, fail_run, 'git', temp_root / 'fail-art',
        {'full_speed': False, 'low_priority': False, 'jobs': 0}, 3,
        fail_fast=False,
        save_callback=lambda: real_verify.write_summary_atomic(fail_run / 'summary.json', fail_report),
        runner=fail_runner,
    )
    expect(not fail_interrupted and not fail_fast_flag, 'parallel FAIL without fail_fast must return (False, False)')
    expect(fail_report['checks']['p_fail']['status'] == 'FAIL', 'p_fail must be recorded FAIL')
    expect(fail_report['checks']['p_ok1']['status'] == 'PASS', 'p_ok1 must still PASS')
    expect(fail_report['checks']['p_ok2']['status'] == 'PASS', 'p_ok2 must still PASS')
    expect(list(fail_report['checks'].keys()) == ['p_ok1', 'p_fail', 'p_ok2'],
           'parallel FAIL must keep deterministic order')

    # (e) Negative control for --fail-fast marking queued checks NOT-RUN with reason='fail-fast'.
    ff_checks = (
        make_check('ff_fail'),
        make_check('ff_slow'),
        make_check('ff_queued1'),
        make_check('ff_queued2'),
        make_check('ff_serial', serial=True),
    )
    ff_sel = make_selected(ff_checks)
    ff_report = make_report(ff_checks, ff_sel)
    ff_run = temp_root / 'ff-run'
    ff_run.mkdir()
    slow_entered = threading.Event()
    fail_recorded = threading.Event()
    ff_started = []
    ff_started_lock = threading.Lock()

    def ff_save():
        real_verify.write_summary_atomic(ff_run / 'summary.json', ff_report)
        if ff_report['checks']['ff_fail']['status'] == 'FAIL':
            fail_recorded.set()

    def ff_runner(name, *args, **kwargs):
        with ff_started_lock:
            ff_started.append(name)
        if name == 'ff_slow':
            slow_entered.set()
            fail_recorded.wait(timeout=2.0)
            return {'status': 'PASS', 'exit_code': 0, 'seconds': 0.01}
        if name == 'ff_fail':
            slow_entered.wait(timeout=2.0)
            return {'status': 'FAIL', 'exit_code': 1, 'seconds': 0.01}
        return {'status': 'PASS', 'exit_code': 0, 'seconds': 0.01}

    ff_interrupted, ff_triggered = real_verify.run_checks(
        ff_checks, ff_sel, ff_report, ff_run, 'git', temp_root / 'ff-art',
        {'full_speed': False, 'low_priority': False, 'jobs': 0}, 2,
        fail_fast=True,
        save_callback=ff_save,
        runner=ff_runner,
    )
    expect(ff_interrupted is False and ff_triggered is True,
           f'fail_fast run must return (False, True), got ({ff_interrupted}, {ff_triggered})')
    expect(ff_report['checks']['ff_fail']['status'] == 'FAIL', 'ff_fail must be recorded FAIL')
    for queued_name in ('ff_queued1', 'ff_queued2', 'ff_serial'):
        expect(queued_name not in ff_started, f'fail-fast must not start queued check {queued_name}')
        row = ff_report['checks'][queued_name]
        expect(
            row['status'] == 'NOT-RUN' and row['reason'] == 'fail-fast',
            f'queued check {queued_name} must be NOT-RUN with reason="fail-fast", got {row}',
        )

    # (f) Negative control for TIMEOUT wiping ONLY the timed-out slot's module cache sentinel.
    to_checks = (make_check('to_timeout'), make_check('to_pass'))
    to_sel = make_selected(to_checks)
    to_report = make_report(to_checks, to_sel)
    to_run = temp_root / 'to-run'
    to_run.mkdir()
    to_art = temp_root / 'to-art'
    to_barrier = threading.Barrier(2, timeout=5)
    to_lock = threading.Lock()
    to_slot_dirs = {}

    def to_runner(name, command, timeout, prerequisites, run, git_bin, short=None,
                  low_priority=False, built_app=None, extra_env=None,
                  active_processes=None, active_lock=None):
        slot_dir = Path(extra_env['TIVANO_SWIFT_MODULE_CACHE'])
        (slot_dir / 'sentinel.txt').write_text(name, encoding='utf-8')
        with to_lock:
            to_slot_dirs[name] = slot_dir
        to_barrier.wait()
        if name == 'to_timeout':
            return {'status': 'TIMEOUT', 'seconds': 0.01}
        return {'status': 'PASS', 'exit_code': 0, 'seconds': 0.01}

    to_interrupted, to_failed_fast = real_verify.run_checks(
        to_checks, to_sel, to_report, to_run, 'git', to_art,
        {'full_speed': False, 'low_priority': False, 'jobs': 0}, 2,
        fail_fast=False,
        save_callback=lambda: real_verify.write_summary_atomic(to_run / 'summary.json', to_report),
        runner=to_runner,
    )
    expect(not to_interrupted and not to_failed_fast, 'timeout run without fail_fast must return (False, False)')
    expect(to_report['checks']['to_timeout']['status'] == 'TIMEOUT', 'to_timeout must be recorded TIMEOUT')
    expect(to_report['checks']['to_pass']['status'] == 'PASS', 'to_pass must be recorded PASS')
    timeout_dir = to_slot_dirs['to_timeout']
    pass_dir = to_slot_dirs['to_pass']
    expect(timeout_dir != pass_dir, f'timeout test must use two distinct slots: {timeout_dir} vs {pass_dir}')
    expect(not (timeout_dir / 'sentinel.txt').exists() and not timeout_dir.exists(),
           f'timed-out slot cache dir must be wiped: {timeout_dir}')
    expect(
        (pass_dir / 'sentinel.txt').is_file()
        and (pass_dir / 'sentinel.txt').read_text(encoding='utf-8') == 'to_pass',
        f'healthy slot cache sentinel must remain untouched: {pass_dir}',
    )

    # (g) Cross-worktree module-cache slot locking avoids busy slots and falls back when full.
    slot_art = temp_root / 'slot-lock-art'
    slot_run = temp_root / 'slot-lock-run'
    slot_run.mkdir()
    d0, fd0, fb0 = real_verify.acquire_slot_module_cache(slot_art, slot_run, preferred_slot=0, max_slots=2)
    try:
        expect(not fb0 and fd0 is not None and d0.name == 'slot-0', f'expected slot-0, got {(d0, fd0, fb0)}')
        d1, fd1, fb1 = real_verify.acquire_slot_module_cache(slot_art, slot_run, preferred_slot=0, max_slots=2)
        try:
            expect(not fb1 and fd1 is not None and d1.name == 'slot-1', f'expected busy slot-0 to advance to slot-1, got {(d1, fd1, fb1)}')
            d2, fd2, fb2 = real_verify.acquire_slot_module_cache(slot_art, slot_run, preferred_slot=0, max_slots=2)
            expect(fb2 and fd2 is None and d2.parent.name == '.module-cache', f'expected fallback when all slots busy, got {(d2, fd2, fb2)}')
        finally:
            if fd1 is not None:
                os.close(fd1)
    finally:
        if fd0 is not None:
            os.close(fd0)

    # (h) run_checks forwards resolved --jobs and --isolated-derived-data to tivano_logic_tests.
    lt_checks = (make_check('tivano_logic_tests', serial=True),)
    lt_sel = make_selected(lt_checks)
    lt_run = temp_root / 'lt-forward-run'
    lt_run.mkdir()
    lt_art = temp_root / 'lt-forward-art'
    captured_lt = []

    def lt_runner(name, command, timeout, prerequisites, run, git_bin, short=None,
                  low_priority=False, built_app=None, extra_env=None,
                  active_processes=None, active_lock=None):
        captured_lt.append((list(command), dict(extra_env or {})))
        return {'status': 'PASS', 'exit_code': 0, 'seconds': 0.01}

    lt_report_1 = make_report(lt_checks, lt_sel)
    real_verify.run_checks(
        lt_checks, lt_sel, lt_report_1, lt_run, 'git', lt_art,
        {'full_speed': False, 'low_priority': False, 'jobs': 1}, 1,
        runner=lt_runner, isolated_derived_data=True,
    )
    lt_report_2 = make_report(lt_checks, lt_sel)
    real_verify.run_checks(
        lt_checks, lt_sel, lt_report_2, lt_run, 'git', lt_art,
        {'full_speed': True, 'low_priority': False, 'jobs': 0}, 1,
        runner=lt_runner, isolated_derived_data=False,
    )
    expect(len(captured_lt) == 2, f'expected 2 tivano_logic_tests invocations, got {len(captured_lt)}')
    cmd1, env1 = captured_lt[0]
    expect(
        '--jobs' in cmd1 and cmd1[cmd1.index('--jobs') + 1] == '1'
        and '--isolated-derived-data' in cmd1
        and env1.get('TIVANO_VERIFY_ISOLATED_DERIVED') == '1',
        f'tivano_logic_tests must receive --jobs 1 and --isolated-derived-data, got cmd={cmd1} env={env1}',
    )
    cmd2, env2 = captured_lt[1]
    expect(
        '--jobs' in cmd2 and cmd2[cmd2.index('--jobs') + 1] == '0'
        and '--isolated-derived-data' not in cmd2
        and 'TIVANO_VERIFY_ISOLATED_DERIVED' not in env2,
        f'tivano_logic_tests must receive --jobs 0 without isolation when disabled, got cmd={cmd2} env={env2}',
    )


def test_pending_wait(thor_ci, ci_gate, results):
    failed = None
    for path in sorted(results.glob('*.json')):
        record = thor_ci.read_record(path) if thor_ci.HASH.fullmatch(path.stem) else None
        if record and record.get('state') == 'fail':
            failed = path.stem
            break
    expect(failed is not None, 'pending-wait test needs a fail record from earlier tests')
    request = results / 'requests' / failed
    request.parent.mkdir(parents=True, exist_ok=True)
    request.write_text(json.dumps({'sha': failed, 'only': ['src_check']}) + '\n', encoding='utf-8')
    try:
        pending_status = thor_ci.status(failed)
    finally:
        request.unlink()
    expect((pending_status.get('pending') or {}).get('only') == ['src_check'],
           f'status must expose a queued rerun, got {pending_status}')
    expect('pending' not in thor_ci.status(failed), 'status must drop pending once the request is gone')

    replies = [dict(pending_status), dict(pending_status),
               {'sha': failed, 'state': 'pass', 'finished_at': 'now'}]
    real_remote, real_interval = ci_gate.remote_status, ci_gate.POLL_INTERVAL
    ci_gate.remote_status = lambda config, sha, timeout=None: json.dumps(replies.pop(0))
    ci_gate.POLL_INTERVAL = 0
    try:
        code = ci_gate.check(('host', '/r', '/e', 'label'), failed, True, 60)
        expect(code == 0 and not replies, 'check --wait must wait past a failure with a queued rerun')
        replies[:] = [{'sha': failed, 'state': 'fail', 'failed': ['src_check']}]
        expect(ci_gate.check(('host', '/r', '/e', 'label'), failed, True, 60) == 1,
               'check --wait must stop on a failure with nothing queued')
    finally:
        ci_gate.remote_status, ci_gate.POLL_INTERVAL = real_remote, real_interval


def main():
    temp_root = Path(tempfile.mkdtemp(prefix='tivano-ci-runner-')).resolve()
    artifacts_root = Path(tempfile.mkdtemp(prefix='tivano-ci-artifacts-')).resolve()
    orig_ci_repo = os.environ.get('TIVANO_CI_REPO')
    orig_artifacts = os.environ.get('TIVANO_ARTIFACTS_ROOT')
    try:
        seed_repo, ci_checkout, commit_a = setup_repos(temp_root)
        os.environ['TIVANO_CI_REPO'] = str(ci_checkout)
        os.environ['TIVANO_ARTIFACTS_ROOT'] = str(artifacts_root)

        thor_ci = load_module('thor_ci', REPO_ROOT / 'scripts/thor_ci.py')
        require_symbols(
            thor_ci, 'scripts/thor_ci.py',
            ('ROOT', 'results_directory', 'run', 'rerun_checks', 'expire_stale',
             'environment', 'read_record', 'save_record', 'status', 'timestamp'),
        )
        expect(thor_ci.ROOT == ci_checkout, f'thor_ci.ROOT ({thor_ci.ROOT}) must equal temp checkout ({ci_checkout})')
        results = thor_ci.results_directory()
        expect(
            results == (artifacts_root / 'ci-results').resolve(),
            f'results_directory ({results}) must stay inside temp artifacts root ({artifacts_root})',
        )

        ci_gate = load_module('ci_gate', REPO_ROOT / 'scripts/ci_gate.py')
        require_symbols(ci_gate, 'scripts/ci_gate.py', ('parse_status', 'normalize_only', 'executor_command'))

        real_verify = load_module('real_verify', REPO_ROOT / 'scripts/verify.py')

        test_reuse(thor_ci, ci_gate, seed_repo, ci_checkout, artifacts_root, results, commit_a)
        test_rerun(thor_ci, ci_gate, seed_repo, ci_checkout, artifacts_root, results)
        test_stale(thor_ci, results)
        test_queue_drain(thor_ci, ci_gate, seed_repo, ci_checkout, artifacts_root, results)
        test_notify(thor_ci, seed_repo, ci_checkout, artifacts_root, results)
        test_pending_wait(thor_ci, ci_gate, results)
        test_verify_selection(real_verify)
        test_verify_local_ergonomics(real_verify, temp_root)
        test_verify_parallel_and_module_cache(real_verify, temp_root)
    except CheckFailure as error:
        print(f'FAIL: {error}', file=sys.stderr)
        return 1
    finally:
        if orig_ci_repo is None:
            os.environ.pop('TIVANO_CI_REPO', None)
        else:
            os.environ['TIVANO_CI_REPO'] = orig_ci_repo
        if orig_artifacts is None:
            os.environ.pop('TIVANO_ARTIFACTS_ROOT', None)
        else:
            os.environ['TIVANO_ARTIFACTS_ROOT'] = orig_artifacts
        shutil.rmtree(temp_root, ignore_errors=True)
        shutil.rmtree(artifacts_root, ignore_errors=True)

    print('OK: CI runner reuse, rerun, stale, queue drain, notify and verify selection checks passed')
    return 0


if __name__ == '__main__':
    sys.exit(main())
