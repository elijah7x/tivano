#!/usr/bin/env python3
"""Run the hostless TivanoLogicTests Swift Testing target via xcodebuild.

Compiles Tivano/Core, Tivano/Services, and Tests/TivanoLogicTests into a single
Developer-ID-signed hostless unit-test bundle without building or launching Tivano.app.
Uses an incremental DerivedData cache separate from the app build cache.
"""
from __future__ import annotations

import argparse
import fcntl
import os
from pathlib import Path
import shutil
import subprocess
import sys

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


def acquire_test_derived_data(isolated: bool) -> tuple[str, int | None, str]:
    local_dir = str(ROOT / 'build.noindex/verify-logic-tests-derived')
    if isolated or truthy(os.environ.get('TIVANO_VERIFY_ISOLATED_DERIVED')) or is_ci_owned():
        return (local_dir, None, 'worktree-local')
    art_root = resolve_artifact_root()
    if art_root is None:
        return (local_dir, None, 'worktree-local (artifact root unavailable)')
    shared_dir = art_root / 'private-artifacts/verify-logic-tests-derived.noindex'
    try:
        shared_dir.mkdir(parents=True, mode=0o700, exist_ok=True)
        fd = os.open(shared_dir / '.verify-logic-tests.lock', os.O_CREAT | os.O_RDWR, 0o600)
        try:
            fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except OSError:
            os.close(fd)
            return (local_dir, None, 'worktree-local (shared busy)')
        return (str(shared_dir), fd, 'shared')
    except OSError:
        return (local_dir, None, 'worktree-local (shared unavailable)')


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

    derived_path, lock_fd, mode = acquire_test_derived_data(args.isolated_derived_data)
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

        print(f'Running {SCHEME} (derivedData: {mode})', flush=True)
        result = subprocess.run(cmd, cwd=ROOT)
        return result.returncode
    finally:
        if lock_fd is not None:
            os.close(lock_fd)


if __name__ == '__main__':
    raise SystemExit(main())
