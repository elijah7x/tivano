#!/usr/bin/env python3
"""Run the hostless TivanoLogicTests Swift Testing target via xcodebuild.

Compiles Tivano/Core, Tivano/Services, and Tests/TivanoLogicTests into a single
Developer-ID-signed hostless unit-test bundle without building or launching Tivano.app.
Uses a lock-guarded incremental DerivedData cache separate from the app build cache.
"""
from __future__ import annotations

import argparse
import fcntl
import os
from pathlib import Path
import shutil
import signal
import subprocess
import sys
import uuid

sys.dont_write_bytecode = True

ROOT = Path(__file__).resolve().parents[1]
PROJECT = ROOT / 'Tivano.xcodeproj'
SCHEME = 'TivanoLogicTests'
SCHEME_FILE = PROJECT / 'xcshareddata/xcschemes/TivanoLogicTests.xcscheme'
TESTS_DIR = ROOT / 'Tests/TivanoLogicTests'


def truthy(value: object) -> bool:
    return str(value or '').strip().lower() in ('1', 'true', 'yes', 'on')


def clean_git_env() -> dict[str, str]:
    env = dict(os.environ, GIT_TERMINAL_PROMPT='0')
    for name in ('GIT_DIR', 'GIT_WORK_TREE', 'GIT_COMMON_DIR', 'GIT_INDEX_FILE'):
        env.pop(name, None)
    return env


def git_output(*args: str) -> str:
    return subprocess.check_output(
        ['git', '-C', str(ROOT), *args],
        env=clean_git_env(),
        stderr=subprocess.PIPE,
        text=True,
        timeout=30,
    ).strip()


def is_ci_owned() -> bool:
    try:
        res = subprocess.run(
            ['git', '-C', str(ROOT), 'config', '--get', 'tivano.ci.owned'],
            env=clean_git_env(),
            capture_output=True,
            text=True,
            timeout=10,
        )
        return res.returncode == 0 and truthy(res.stdout)
    except (OSError, subprocess.SubprocessError):
        return False


def resolve_artifact_root() -> Path | None:
    override = os.environ.get('TIVANO_ARTIFACTS_ROOT')
    if override:
        candidate = Path(override)
        return candidate.resolve() if candidate.is_absolute() else None
    try:
        common = Path(git_output('rev-parse', '--git-common-dir'))
        common = (ROOT / common).resolve()
        return common.parent.parent.resolve()
    except (OSError, subprocess.SubprocessError):
        return None


def try_lock_derived_dir(directory: Path) -> int | None:
    try:
        directory.mkdir(parents=True, mode=0o700, exist_ok=True)
        lock_file = directory.parent / ('.' + directory.name + '.lock')
        fd = os.open(lock_file, os.O_CREAT | os.O_RDWR, 0o600)
        try:
            fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
            return fd
        except OSError:
            os.close(fd)
            return None
    except OSError:
        return None


def acquire_test_derived_data(isolated: bool) -> tuple[str, int | None, str, bool]:
    """Return (derived_path, lock_fd, mode_label, should_cleanup_dir)."""
    use_shared = not (isolated or truthy(os.environ.get('TIVANO_VERIFY_ISOLATED_DERIVED')) or is_ci_owned())
    if use_shared:
        art_root = resolve_artifact_root()
        if art_root is not None:
            shared_dir = art_root / 'private-artifacts/verify-logic-tests-derived.noindex'
            fd = try_lock_derived_dir(shared_dir)
            if fd is not None:
                return (str(shared_dir), fd, 'shared', False)

    local_dir = ROOT / 'build.noindex/verify-logic-tests-derived'
    local_fd = try_lock_derived_dir(local_dir)
    if local_fd is not None:
        label = 'worktree-local' if not use_shared else 'worktree-local (shared busy)'
        return (str(local_dir), local_fd, label, False)

    ephemeral_dir = ROOT / 'build.noindex' / f'verify-logic-tests-ephemeral-{os.getpid()}-{uuid.uuid4().hex[:6]}'
    ephemeral_dir.mkdir(parents=True, mode=0o700, exist_ok=True)
    return (str(ephemeral_dir), None, 'ephemeral (all caches busy)', True)


def stop_process_group(process: subprocess.Popen) -> None:
    descendants = {process.pid}
    try:
        rows = subprocess.check_output(['ps', '-axo', 'pid=,ppid='], timeout=5, text=True)
        pairs = [tuple(map(int, line.split())) for line in rows.splitlines()]
        while True:
            children = {pid for pid, parent in pairs if parent in descendants}
            if children <= descendants:
                break
            descendants |= children
    except (OSError, ValueError, subprocess.SubprocessError):
        pass
    for pid in descendants:
        try:
            os.killpg(pid, signal.SIGKILL)
        except ProcessLookupError:
            pass
    for pid in descendants:
        try:
            os.kill(pid, signal.SIGKILL)
        except ProcessLookupError:
            pass
    process.wait()


def main() -> int:
    if sys.flags.optimize:
        print('FAIL: run without -O or PYTHONOPTIMIZE; assertions must remain enabled', file=sys.stderr)
        return 1

    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--only-testing', action='append', default=[],
                        help='Restrict execution to a specific test identifier (repeatable)')
    parser.add_argument('--jobs', type=int, default=None,
                        help='Override xcodebuild parallel build jobs (0 lets Xcode decide)')
    parser.add_argument('--isolated-derived-data', action='store_true',
                        help='Use worktree-local DerivedData instead of the shared cache')
    args = parser.parse_args()

    if sys.platform != 'darwin':
        print('FAIL: macOS with Xcode is required to run TivanoLogicTests', file=sys.stderr)
        return 1
    xcodebuild = shutil.which('xcodebuild')
    if not xcodebuild:
        print('FAIL: xcodebuild not found on PATH', file=sys.stderr)
        return 1
    if not PROJECT.is_dir():
        print(f'FAIL: missing Xcode project at {PROJECT}', file=sys.stderr)
        return 1
    if not SCHEME_FILE.is_file():
        print(f'FAIL: missing shared scheme at {SCHEME_FILE}', file=sys.stderr)
        return 1
    if not TESTS_DIR.is_dir() or not any(TESTS_DIR.rglob('*.swift')):
        print(f'FAIL: no Swift tests found under {TESTS_DIR}', file=sys.stderr)
        return 1

    jobs = args.jobs
    if jobs is None:
        env_jobs = os.environ.get('TIVANO_VERIFY_JOBS', '').strip()
        if env_jobs:
            try:
                jobs = int(env_jobs)
            except ValueError:
                print(f'FAIL: invalid TIVANO_VERIFY_JOBS={env_jobs!r}', file=sys.stderr)
                return 1
    if jobs is not None and jobs < 0:
        print(f'FAIL: jobs must be >= 0, got {jobs}', file=sys.stderr)
        return 1

    def handle_sigterm(_signum: int, _frame: object) -> None:
        raise KeyboardInterrupt('SIGTERM')

    previous_sigterm = signal.signal(signal.SIGTERM, handle_sigterm)
    derived_path, lock_fd, mode, cleanup_dir = acquire_test_derived_data(args.isolated_derived_data)
    process: subprocess.Popen | None = None
    try:
        cmd = [
            xcodebuild,
            'test',
            '-project', str(PROJECT),
            '-scheme', SCHEME,
            '-configuration', 'Debug',
            '-derivedDataPath', derived_path,
            '-skipPackagePluginValidation',
            '-skipMacroValidation',
            'ONLY_ACTIVE_ARCH=YES',
        ]
        if jobs is not None and jobs > 0:
            cmd.extend(['-jobs', str(jobs)])
        for target_filter in args.only_testing:
            cmd.append(f'-only-testing:{target_filter}')

        env = dict(os.environ)
        # Keep real HOME for Developer ID Keychain signing while stripping repo-routing
        # Git variables so tests cannot accidentally target a real checkout.
        for key in (
            'GIT_DIR',
            'GIT_WORK_TREE',
            'GIT_COMMON_DIR',
            'GIT_INDEX_FILE',
            'GIT_OBJECT_DIRECTORY',
            'GIT_ALTERNATE_OBJECT_DIRECTORIES',
            'GIT_PREFIX',
        ):
            env.pop(key, None)
            env.pop('TEST_RUNNER_' + key, None)
        env['TEST_RUNNER_GIT_CONFIG_GLOBAL'] = '/dev/null'
        env['TEST_RUNNER_GIT_CONFIG_NOSYSTEM'] = '1'
        env['TEST_RUNNER_GIT_ATTR_NOSYSTEM'] = '1'
        env['TEST_RUNNER_GIT_TERMINAL_PROMPT'] = '0'

        print(f'Running {SCHEME} (derivedData: {mode})', flush=True)
        process = subprocess.Popen(cmd, cwd=ROOT, env=env, start_new_session=True)
        return process.wait()
    except KeyboardInterrupt:
        if process is not None and process.poll() is None:
            stop_process_group(process)
        return 130
    finally:
        signal.signal(signal.SIGTERM, previous_sigterm)
        if process is not None and process.poll() is None:
            stop_process_group(process)
        if cleanup_dir:
            shutil.rmtree(derived_path, ignore_errors=True)
        if lock_fd is not None:
            os.close(lock_fd)


if __name__ == '__main__':
    raise SystemExit(main())
