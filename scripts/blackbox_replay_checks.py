#!/usr/bin/env python3
"""Pure blackbox persistence replay harness for Tivano Dev against fake Kimi/Codex peers.

Launches a Debug `Tivano Dev` process with `--control-replay`, drives it strictly through
`tivano-control`, and asserts persisted truth across CLI thread/history JSON and on-disk
`library.json`, `threads/<tid>.json`, and `threads/<tid>.turns/<turn_id>.json`.

Isolation defenses applied by this harness and Debug replay mode:
- `--control-replay <dir>` redirects storage (`<dir>/storage`) and the UserDefaults suite
  into `<dir>` and enables Debug Keychain and background network guards.
- `HOME` and `CFFIXED_USER_HOME` (alongside `TIVANO_REPLAY_HOME`) are redirected to
  `<dir>/home` for both `Tivano Dev` and `tivano-control`.
- `TIVANO_CONTROL_SOCKET_DIR` overrides the local control Unix socket location under the
  run's artifact directory.
- A startup `info` replay handshake verifies `controlReplay is True` and that `storageRoot`
  resolves to `<dir>/storage` inside `<dir>` before any write command is sent.
- Pre/post host Dev canary checks verify that four real-home Dev paths (`Application
  Support/Tivano Dev`, `.tivano-dev`, `dev.tivano.Tivano.dev.plist`, and `.local/bin/tivano`)
  remain unchanged across the run.

Pass a fresh external short-path artifact directory (e.g. /tmp/tvlc-xxx/lc).
"""
from __future__ import annotations

from pathlib import Path
import sys

_SCRIPTS_DIR = str(Path(__file__).resolve().parent)
if _SCRIPTS_DIR not in sys.path:
    sys.path.insert(0, _SCRIPTS_DIR)

from blackbox_replay import (
    ExpectedTurn,
    HandshakeError,
    PersistenceAssertionError,
    _validate_dev_app_reason,
    assert_host_canaries_unchanged,
    assert_persisted_thread,
    evaluate_post_run_canary,
    main,
    resolve_dev_app,
    snapshot_host_canaries,
    verify_replay_handshake,
)

__all__ = [
    "ExpectedTurn",
    "HandshakeError",
    "PersistenceAssertionError",
    "_validate_dev_app_reason",
    "assert_host_canaries_unchanged",
    "assert_persisted_thread",
    "evaluate_post_run_canary",
    "main",
    "resolve_dev_app",
    "snapshot_host_canaries",
    "verify_replay_handshake",
]

if __name__ == "__main__":
    raise SystemExit(main())
