"""Pure blackbox persistence replay harness for Tivano Dev against fake peers.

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

import argparse
import json
import os
from pathlib import Path
import sys
import time
from typing import Any, Callable, Dict, Optional

from .bundle import _init_empty_git_workspace, _write_wrapper, resolve_dev_app
from .canary import evaluate_post_run_canary, snapshot_host_canaries
from .common import REAL_USER_HOME, _is_inside, _now_iso, _source_roots
from .hydra_scenarios import run_hydra_scenarios
from .kimi_wire import run_kimi_wire_scenarios
from .negative_controls import run_negative_control_a, run_negative_control_b
from .peers import PROVIDERS, assert_all_unknown_resumes_rejected
from .runner import AppRunner, ControlCLI, _wait_app_ready, _wait_providers_ready
from .scenarios import run_provider_scenarios


def main() -> int:
    if sys.flags.optimize:
        raise SystemExit("run without -O or PYTHONOPTIMIZE; assertions must remain enabled")

    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("artifacts", type=Path, help="Fresh external short-path directory for replay artifacts")
    parser.add_argument(
        "--app",
        type=Path,
        default=None,
        help="Optional explicit path to Debug Tivano Dev.app (overrides auto-discovery)",
    )
    args = parser.parse_args()

    raw_output = args.artifacts.expanduser().absolute()
    raw_output.parent.mkdir(parents=True, mode=0o700, exist_ok=True)
    output = raw_output.parent.resolve() / raw_output.name
    source_roots = _source_roots()
    for root in source_roots:
        if _is_inside(raw_output, root) or _is_inside(output, root):
            parser.error(f"artifacts must be outside the source checkout: {output}")
    if output.exists() or output.is_symlink():
        parser.error(f"use a fresh artifact directory; path already exists: {output}")

    socket_dir = output / "s"
    if len(os.fsencode(socket_dir / "control.sock")) >= 104:
        parser.error(
            f"artifact path is too long for Unix control socket (<104 bytes required): {socket_dir / 'control.sock'}"
        )

    for spec in PROVIDERS:
        if not spec.fixture_script.is_file():
            raise SystemExit(f"Missing fake peer fixture: {spec.fixture_script}")

    output.mkdir(parents=True, mode=0o700, exist_ok=False)
    os.chmod(output, 0o700)
    pre_canary = snapshot_host_canaries(REAL_USER_HOME)
    app_bundle, app_exec, cli_exec = resolve_dev_app(args.app, output)
    bin_dir = output / "bin"
    peer_state = output / "peer-state"
    workspace_dir = output / "workspace"
    replay_dir = output / "replay"
    replay_home = replay_dir / "home"
    storage_dir = replay_dir / "storage"

    for directory in (bin_dir, peer_state, replay_dir, replay_home, socket_dir):
        directory.mkdir(parents=True, mode=0o700, exist_ok=True)
        os.chmod(directory, 0o700)

    bins: Dict[str, Path] = {}
    for spec in PROVIDERS:
        bin_path = bin_dir / spec.binary_name
        _write_wrapper(bin_path, peer_state, spec.fixture_script)
        bins[spec.provider_id] = bin_path
        if spec.prepare_home is not None:
            spec.prepare_home(replay_home, peer_state)
    _init_empty_git_workspace(workspace_dir)

    replay_seed = {
        "externalControlEnabled": True,
        "controlLeftAlpha": True,
        "textGeneration": "off",
        "checksCLIUpdates": False,
        "chimeWhenFinished": False,
        "weatherWindow": False,
        "hydraEnabled": True,
        "hydraMaxHeads": 1,
        "hydraIsolateHeads": False,
        "hydraReviewEnabled": False,
        "providerBinaryPaths": {
            spec.provider_id: str(bins[spec.provider_id]) for spec in PROVIDERS
        },
    }
    (replay_dir / "replay-seed.json").write_text(
        json.dumps(replay_seed, indent=2, sort_keys=True) + "\n", encoding="utf-8"
    )

    summary_path = output / "summary.json"
    summary: Dict[str, Any] = {
        "status": "running",
        "started_at": _now_iso(),
        "artifacts": str(output),
        "app_bundle": str(app_bundle),
        "app_executable": str(app_exec),
        "cli_executable": str(cli_exec),
        "socket_dir": str(socket_dir),
        "replay_dir": str(replay_dir),
        "steps": [],
        "providers": {},
        "kimi_wire": {},
        "hydra": {},
        "negative_controls": {},
    }

    def save_summary() -> None:
        summary_path.write_text(json.dumps(summary, indent=2, sort_keys=True) + "\n", encoding="utf-8")

    def record_step(name: str, fn: Callable[[], Dict[str, Any]]) -> Dict[str, Any]:
        started = time.monotonic()
        print(f"==> {name}", flush=True)
        try:
            detail = fn()
        except Exception as exc:
            elapsed = round(time.monotonic() - started, 3)
            summary["steps"].append(
                {"name": name, "status": "FAIL", "seconds": elapsed, "error": str(exc)}
            )
            save_summary()
            print(f"FAIL {name} ({elapsed:.2f}s): {exc}", file=sys.stderr, flush=True)
            raise
        elapsed = round(time.monotonic() - started, 3)
        summary["steps"].append({"name": name, "status": "PASS", "seconds": elapsed})
        save_summary()
        print(f"PASS {name} ({elapsed:.2f}s)", flush=True)
        return detail

    save_summary()

    runner = AppRunner(
        app_exec=app_exec,
        replay_dir=replay_dir,
        replay_home=replay_home,
        socket_dir=socket_dir,
        workspace=workspace_dir,
        log_dir=output,
    )
    cli = ControlCLI(cli_exec=cli_exec, socket_dir=socket_dir, replay_home=replay_home)
    required_providers = tuple(spec.provider_id for spec in PROVIDERS)
    total_start = time.monotonic()

    primary_error: Optional[Exception] = None
    try:
        def _bootstrap() -> Dict[str, Any]:
            log_path = runner.start()
            inst, handshake = _wait_app_ready(cli, runner, replay_dir, storage_dir)
            return {
                "instance": inst,
                "handshake": handshake,
                "log": str(log_path),
                "providers": _wait_providers_ready(cli, required=required_providers),
            }

        bootstrap = record_step("bootstrap_app_and_providers", _bootstrap)
        current_instance = bootstrap["instance"]
        summary["initial_instance"] = current_instance
        summary["initial_handshake"] = bootstrap["handshake"]

        neg_a_sample: Dict[str, Any] = {}
        for spec in PROVIDERS:
            current_instance, provider_report, sample = run_provider_scenarios(
                spec=spec,
                cli=cli,
                runner=runner,
                replay_dir=replay_dir,
                storage_dir=storage_dir,
                peer_state=peer_state,
                current_instance=current_instance,
                record_step=record_step,
                required_providers=required_providers,
            )
            summary["providers"][spec.provider_id] = provider_report
            if not neg_a_sample and sample:
                neg_a_sample = sample

        summary["kimi_wire"] = run_kimi_wire_scenarios(
            cli=cli,
            storage_dir=storage_dir,
            peer_state=peer_state,
            record_step=record_step,
        )

        summary["hydra"] = run_hydra_scenarios(
            cli=cli,
            storage_dir=storage_dir,
            peer_state=peer_state,
            record_step=record_step,
        )

        summary["negative_controls"]["a_fault_injection"] = record_step(
            "negative_control_a_fault_injection",
            lambda: run_negative_control_a(
                output=output,
                live_storage=storage_dir,
                sample_thread_id=neg_a_sample["thread_id"],
                sample_turn_id=neg_a_sample["turn_id"],
                sample_cli_thread=neg_a_sample["cli_thread"],
                sample_cli_history=neg_a_sample["cli_history"],
                sample_expected_turns=neg_a_sample["expected_turns"],
                sample_last_status=neg_a_sample["last_status"],
                sample_provider_session_id=neg_a_sample["provider_session_id"],
            ),
        )

        summary["negative_controls"]["b_live_replay_error"] = record_step(
            "negative_control_b_live_replay_error",
            lambda: {
                **run_negative_control_b(cli, storage_dir, providers=PROVIDERS),
                "unknown_resume_rejected": assert_all_unknown_resumes_rejected(bins, peer_state),
            },
        )
    except Exception as exc:
        primary_error = exc
    finally:
        runner.stop()

    canary_result, failure_message = evaluate_post_run_canary(
        pre_canary,
        lambda: snapshot_host_canaries(REAL_USER_HOME),
        record_step,
        primary_error,
    )
    summary["host_canary"] = canary_result
    summary["ended_at"] = _now_iso()
    summary["total_seconds"] = round(time.monotonic() - total_start, 3)
    summary["app_logs"] = list(runner.log_paths)

    if failure_message is not None:
        summary["status"] = "FAIL"
        summary["error"] = failure_message
        save_summary()
        print(
            f"FAIL blackbox_replay_checks: {failure_message} — summary: {summary_path}",
            file=sys.stderr,
            flush=True,
        )
        return 1

    summary["status"] = "PASS"
    save_summary()
    print(
        f"PASS blackbox_replay_checks ({summary['total_seconds']:.2f}s) — summary: {summary_path}",
        flush=True,
    )
    return 0
