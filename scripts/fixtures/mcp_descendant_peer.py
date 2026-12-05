#!/usr/bin/env python3
"""Offline fake MCP root process for quit-cleanup checks.

Default mode (`detached-exit`):
  Spawns a child process in a new session (`setsid` via `start_new_session=True`)
  that ignores `SIGTERM`, waits for the child to record its PID, waits at least
  2 seconds (default 2.5s) so the 1 Hz `DescendantTracker` observes the child,
  and then exits while the detached child stays alive.

Clean-term mode (`clean-term`):
  Records its own PID and waits for `SIGTERM` (exiting immediately on `SIGTERM`),
  used to verify `terminateAndWait()` finishes promptly once `isFinished` is true
  instead of sleeping blindly for the full 3-second grace.
"""
from __future__ import annotations

import argparse
import os
from pathlib import Path
import signal
import subprocess
import sys
import time


def _write_pid(path: Path, pid: int) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    tmp = path.parent / f'{path.name}.{os.getpid()}.tmp'
    tmp.write_text(f'{pid}\n', encoding='utf-8')
    os.replace(tmp, path)


def _run_child(pid_file: Path) -> int:
    signal.signal(signal.SIGTERM, signal.SIG_IGN)
    _write_pid(pid_file, os.getpid())
    deadline = time.monotonic() + 60.0
    while time.monotonic() < deadline:
        time.sleep(0.1)
    return 0


def _run_detached_exit(root: Path) -> int:
    child_pid_file = root / 'child.pid'
    root_pid_file = root / 'root.pid'
    child = subprocess.Popen(
        [sys.executable, '-B', str(Path(__file__).resolve()), '--child', str(child_pid_file)],
        start_new_session=True,
        stdin=subprocess.DEVNULL,
        stdout=subprocess.DEVNULL,
        stderr=subprocess.DEVNULL,
        close_fds=True,
    )
    ready_deadline = time.monotonic() + 10.0
    while not child_pid_file.is_file() and time.monotonic() < ready_deadline:
        if child.poll() is not None:
            return 2
        time.sleep(0.02)
    if not child_pid_file.is_file():
        return 3

    _write_pid(root_pid_file, os.getpid())

    raw_wait = os.environ.get('MCP_QUIT_CHECK_WAIT', '2.5')
    try:
        wait_seconds = max(2.0, float(raw_wait))
    except ValueError:
        wait_seconds = 2.5
    time.sleep(wait_seconds)
    return 0


def _run_clean_term(root: Path) -> int:
    signal.signal(signal.SIGTERM, signal.SIG_DFL)
    _write_pid(root / 'root.pid', os.getpid())
    deadline = time.monotonic() + 60.0
    while time.monotonic() < deadline:
        time.sleep(0.1)
    return 0


def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument('--child', default=None)
    parser.add_argument('--mode', choices=('detached-exit', 'clean-term'), default='detached-exit')
    parser.add_argument('--root', default=None)
    args = parser.parse_args()

    if args.child is not None:
        return _run_child(Path(args.child))

    raw_root = args.root or os.environ.get('MCP_QUIT_CHECK_ROOT')
    if not raw_root:
        print('FAIL: --root or MCP_QUIT_CHECK_ROOT must be set', file=sys.stderr)
        return 1
    root = Path(raw_root)
    if args.mode == 'clean-term':
        return _run_clean_term(root)
    return _run_detached_exit(root)


if __name__ == '__main__':
    raise SystemExit(main())
