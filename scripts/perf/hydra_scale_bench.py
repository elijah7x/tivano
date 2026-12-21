#!/usr/bin/env python3
"""Offline Hydra scale benchmark referee (12 leads x 10 sub-agents).

Builds (or uses --app for) an optimized, Developer-ID-signed, isolated Tivano Dev
instance, drives L leads x M sub-agents via local control against deterministic
offline fake providers, measures main-thread dispatch latency, memory footprint,
open descriptors, external process-tree metrics, and per-sub-agent lifecycle
outcomes, and evaluates the owner-commission acceptance thresholds.

All outputs are written strictly under build.noindex/hydra-scale/<run-id>/.
Python 3.9 stdlib only; wraps scripts/blackbox_replay without modifying it.
"""
from __future__ import annotations

import argparse
from datetime import datetime, timezone
import json
import os
from pathlib import Path
import re
import shutil
import sys
import tempfile
import time
from typing import Any, Dict, List, Optional, Sequence, Tuple


_THIS_DIR = Path(__file__).resolve().parent
_SCRIPTS_DIR = _THIS_DIR.parent
_REPO_ROOT = _SCRIPTS_DIR.parent
for _path in (str(_THIS_DIR), str(_SCRIPTS_DIR)):
    if _path not in sys.path:
        sys.path.insert(0, _path)

from blackbox_replay.canary import evaluate_post_run_canary, snapshot_host_canaries
from blackbox_replay.common import REAL_USER_HOME, _now_iso
from blackbox_replay.hydra_scenarios import _list_cli_heads
from blackbox_replay.runner import _wait_app_ready, _wait_providers_ready

from hydra_scale_support import (
    HEAD_PROVIDER_BINARY_NAMES,
    HEAD_PROVIDER_CHOICES,
    HEAD_PROVIDER_PROTOCOLS,
    TIVANO_CODE_SCALE_MODEL_ID,
    TIVANO_CODE_SCALE_MODEL_REF,
    ExternalMonitor,
    ScaleAppRunner,
    ScaleControlCLI,
    analyze_external_monitor,
    analyze_scale_probe,
    analyze_subagents,
    assert_comparable_modes,
    create_fixture_git_repo,
    evaluate_thresholds,
    format_mib,
    format_ms,
    format_sec,
    load_all_library_threads,
    render_comparison_markdown,
    render_summary_markdown,
    resolve_scale_app,
    seed_library_project,
    summary_mode,
    write_replay_seed,
    write_scale_wrapper,
)


SCALE_FIXTURES_DIR = _SCRIPTS_DIR / "fixtures" / "hydra_scale"
SCALE_LEAD_SCRIPT = SCALE_FIXTURES_DIR / "scale_lead.py"
SCALE_HEAD_SCRIPT = SCALE_FIXTURES_DIR / "scale_head.py"
SCALE_OPENAI_ENDPOINT_SCRIPT = SCALE_FIXTURES_DIR / "scale_openai_endpoint.py"
SCALE_OUTPUT_ROOT = _REPO_ROOT / "build.noindex" / "hydra-scale"


def _sanitize_slug(raw: str, fallback: str = "run") -> str:
    cleaned = re.sub(r"[^a-zA-Z0-9._-]+", "-", raw.strip()).strip(".-")
    return cleaned[:48] if cleaned else fallback


def _utc_compact_stamp() -> str:
    return datetime.now(timezone.utc).strftime("%Y%m%dT%H%M%SZ")


def _sleep_watching_app(
    runner: ScaleAppRunner,
    seconds: float,
    phase_name: str,
    monitor: Optional[ExternalMonitor] = None,
) -> bool:
    """Sleeps for `seconds` while watching whether the app crashed. Returns True if still alive."""
    deadline = time.monotonic() + max(0.0, seconds)
    last_log = time.monotonic()
    while True:
        if runner.proc is not None and runner.proc.poll() is not None:
            print(
                f"!! Tivano Dev exited prematurely during {phase_name} (rc={runner.proc.returncode})",
                flush=True,
            )
            return False
        remaining = deadline - time.monotonic()
        if remaining <= 0:
            return True
        now = time.monotonic()
        if now - last_log >= 15.0:
            last_log = now
            sample = monitor.latest_sample() if monitor is not None else None
            extra = ""
            if sample:
                extra = (
                    f" tree={sample.get('tree_process_count')} "
                    f"app_rss={format_mib(sample.get('app_rss_bytes'))} "
                    f"fds={sample.get('app_open_fds')}"
                )
            print(f"   [{phase_name}] {remaining:.0f}s remaining{extra}", flush=True)
        time.sleep(min(1.0, remaining))


def _load_summary_json(path: Path) -> Dict[str, Any]:
    resolved = path.expanduser().resolve()
    if not resolved.is_file():
        raise SystemExit(f"Summary file not found: {resolved}")
    try:
        data = json.loads(resolved.read_text(encoding="utf-8"))
    except (OSError, json.JSONDecodeError) as exc:
        raise SystemExit(f"Failed reading summary JSON {resolved}: {exc}")
    if not isinstance(data, dict):
        raise SystemExit(f"Expected JSON object in {resolved}")
    return data


def _build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(
        description="Offline Hydra scale benchmark referee for Tivano (12 leads x 10 sub-agents)."
    )
    parser.add_argument(
        "--source",
        type=Path,
        default=_REPO_ROOT,
        help="Source tree directory to build optimized Dev app from (default: current repo root).",
    )
    parser.add_argument(
        "--label",
        type=str,
        default=None,
        help="Build label under build.noindex/hydra-scale/<label>/ (default: source dir name).",
    )
    parser.add_argument(
        "--app",
        type=Path,
        default=None,
        help="Prebuilt Developer-ID-signed Debug Tivano Dev.app (skips xcodebuild).",
    )
    parser.add_argument(
        "--run-id",
        type=str,
        default=None,
        help="Explicit run directory name under build.noindex/hydra-scale/<run-id>/.",
    )
    mode_group = parser.add_mutually_exclusive_group()
    mode_group.add_argument(
        "--window",
        dest="windowed",
        action="store_true",
        default=True,
        help="Open the normal 1600x1000 main window with sidebar expanded and lead rotation (default).",
    )
    mode_group.add_argument(
        "--headless",
        dest="windowed",
        action="store_false",
        help="Run .accessory without a main window (headless replay mode).",
    )
    parser.add_argument(
        "--rotate-seconds",
        type=float,
        default=5.0,
        help="Seconds between lead-thread selection rotations in --window mode (0 disables; default: 5).",
    )
    parser.add_argument("--leads", type=int, default=12, help="Number of Hydra lead threads (default: 12).")
    parser.add_argument("--heads", type=int, default=10, help="Sub-agents delegated per lead (default: 10).")
    parser.add_argument(
        "--head-provider",
        type=str,
        default="codex",
        choices=list(HEAD_PROVIDER_CHOICES),
        help="Provider running sub-agents (default: codex; use tivanoCode for BYOK HTTP A/B).",
    )
    parser.add_argument(
        "--tivano-code-scripts",
        action="store_true",
        help="With --head-provider tivanoCode: sub-agents run their shell steps inside codemode scripts.",
    )
    parser.add_argument("--rate", type=float, default=40.0, help="Agent message deltas per second per head (default: 40).")
    parser.add_argument("--duration", type=float, default=45.0, help="Streaming duration in seconds per head (default: 45).")
    parser.add_argument("--tool-every", type=float, default=5.0, help="Seconds between tool calls per head (default: 5).")
    parser.add_argument("--tool-lines", type=int, default=20, help="Output lines per tool call (default: 20).")
    parser.add_argument("--writers", type=float, default=0.3, help="Fraction of heads owning a file to write (default: 0.3).")
    parser.add_argument("--stagger-ms", type=int, default=250, help="Milliseconds between lead prompts (default: 250).")
    parser.add_argument("--timeout", type=float, default=900.0, help="Timeout in seconds waiting for all leads to complete (default: 900).")
    parser.add_argument("--idle-seconds", type=float, default=30.0, help="Pre-run idle baseline seconds (default: 30).")
    parser.add_argument("--settle-seconds", type=float, default=60.0, help="Post-run settle seconds (default: 60).")
    parser.add_argument("--nofile", type=int, default=256, help="RLIMIT_NOFILE soft limit set before exec (default: 256).")
    parser.add_argument("--seed", type=int, default=42, help="Deterministic RNG seed for fixtures and fakes (default: 42).")
    parser.add_argument("--repo-files", type=int, default=200, help="Small fixture files in temp git repo (default: 200).")
    parser.add_argument(
        "--compare",
        type=Path,
        default=None,
        help="Path to baseline summary.json for A/B comparison table.",
    )
    parser.add_argument(
        "--candidate",
        type=Path,
        default=None,
        help="Optional candidate summary.json for offline --compare without running a new benchmark.",
    )
    parser.add_argument(
        "--enforce",
        action="store_true",
        help="Exit non-zero when any owner-commission threshold fails.",
    )
    parser.add_argument(
        "--allow-missing-probe",
        action="store_true",
        help="Allow running against a bundle lacking the TIVANO_SCALE_PROBE_OUTPUT marker.",
    )
    return parser


def _run_offline_compare(base_path: Path, candidate_path: Path, enforce: bool) -> int:
    base = _load_summary_json(base_path)
    candidate = _load_summary_json(candidate_path)
    assert_comparable_modes(
        base,
        summary_mode(candidate),
        base_label=str(base_path),
        candidate_label=str(candidate_path),
        candidate_config=candidate.get("config") if isinstance(candidate.get("config"), dict) else None,
    )
    if "thresholds" not in candidate:
        candidate["thresholds"] = evaluate_thresholds(candidate)
    if "thresholds" not in base:
        base["thresholds"] = evaluate_thresholds(base)
    print(render_comparison_markdown(base, candidate), flush=True)
    if enforce and not (candidate.get("thresholds") or {}).get("all_passed"):
        failed = ", ".join((candidate.get("thresholds") or {}).get("failed") or [])
        print(f"ENFORCE FAILED: {failed}", file=sys.stderr, flush=True)
        return 1
    return 0


def _drive_leads_and_wait(
    *,
    cli: ScaleControlCLI,
    runner: ScaleAppRunner,
    storage_dir: Path,
    project_id: str,
    args: argparse.Namespace,
    monitor: ExternalMonitor,
) -> Tuple[List[Dict[str, Any]], bool, bool]:
    """Creates leads, prompts them staggered, and waits for all hydraJobs[0] to settle."""
    lead_records: List[Dict[str, Any]] = []

    print(f"==> Creating {args.leads} Hydra lead threads in project {project_id}", flush=True)
    for idx in range(1, args.leads + 1):
        lead_tag = f"L{idx:02d}"
        thread_id, create_ticket = cli.create_thread(
            "claude",
            extra_args=("--project", project_id, "--hydra", "on"),
        )
        lead_records.append(
            {
                "lead_tag": lead_tag,
                "thread_id": thread_id,
                "create_ticket": create_ticket,
                "prompt_sent_unix": None,
                "send_ticket": None,
                "lead_turn_id": None,
                "delegation_turn_ended_unix": None,
                "delegation_turn_status": None,
                "delegation_error": None,
            }
        )

    print(
        f"==> Prompting {args.leads} leads (stagger={args.stagger_ms} ms, "
        f"{args.heads} heads/lead, writers={args.writers})",
        flush=True,
    )
    pending_sends: List[Tuple[Dict[str, Any], str]] = []

    def _drain_oldest_send() -> None:
        rec, ticket = pending_sends.pop(0)
        outcome = cli.wait_operation(
            ticket,
            terminal_states=("ended",),
            allow_failed=True,
            timeout=90.0,
        )
        rec["delegation_turn_ended_unix"] = time.time()
        rec["delegation_turn_status"] = outcome.get("turnStatus") or outcome.get("state")
        if outcome.get("state") in ("failed", "unknown") or outcome.get("error"):
            rec["delegation_error"] = str(outcome.get("error") or outcome)

    for idx, rec in enumerate(lead_records):
        # Keep in-flight write operations safely below LocalControl.maxPendingOperations (16).
        while len(pending_sends) >= 12:
            _drain_oldest_send()

        prompt = (
            f"SCALE_LEAD lead={rec['lead_tag']} heads={args.heads} writers={args.writers} "
            f"seed={args.seed} rate={args.rate} duration={args.duration} "
            f"tool_every={args.tool_every} tool_lines={args.tool_lines}"
        )
        rec["prompt_sent_unix"] = time.time()
        try:
            send_ticket, turn_id = cli.send_text(rec["thread_id"], prompt)
            rec["send_ticket"] = send_ticket
            rec["lead_turn_id"] = turn_id
            pending_sends.append((rec, send_ticket))
        except Exception as exc:
            rec["delegation_error"] = str(exc)

        if idx + 1 < len(lead_records) and args.stagger_ms > 0:
            time.sleep(args.stagger_ms / 1000.0)

    while pending_sends:
        _drain_oldest_send()

    delegated_ok = sum(1 for r in lead_records if r.get("delegation_turn_status") == "completed")
    print(
        f"==> Lead delegation turns settled ({delegated_ok}/{len(lead_records)} completed); "
        f"waiting up to {args.timeout:.0f}s for all Hydra jobs to complete",
        flush=True,
    )

    settled_leads: Dict[str, str] = {}
    lead_ids_lower = {str(r["thread_id"]).lower() for r in lead_records}
    deadline = time.monotonic() + max(1.0, float(args.timeout))
    last_progress = time.monotonic()
    crashed = False

    while time.monotonic() < deadline:
        if runner.proc is not None and runner.proc.poll() is not None:
            print(
                f"!! Tivano Dev crashed during active phase (rc={runner.proc.returncode})",
                flush=True,
            )
            crashed = True
            break

        threads_map = load_all_library_threads(storage_dir)
        for rec in lead_records:
            lid = str(rec["thread_id"])
            lid_lower = lid.lower()
            if lid_lower in settled_leads:
                continue
            row = threads_map.get(lid_lower)
            if not isinstance(row, dict):
                continue
            jobs = row.get("hydraJobs") or []
            if not isinstance(jobs, list) or not jobs or not isinstance(jobs[0], dict):
                continue
            ending = jobs[0].get("ending")
            if ending in ("completed", "interrupted", "hydraOff", "recovered"):
                try:
                    cli_thread = cli.thread(lid)
                except Exception:
                    continue
                if cli_thread.get("activeTurnID") is None:
                    settled_leads[lid_lower] = str(ending)

        if len(settled_leads) == len(lead_records):
            print(
                f"==> All {len(lead_records)} leads settled "
                f"(completed={sum(1 for e in settled_leads.values() if e == 'completed')})",
                flush=True,
            )
            break

        now = time.monotonic()
        if now - last_progress >= 10.0:
            last_progress = now
            head_running = 0
            head_done = 0
            head_failed = 0
            for tid, row in threads_map.items():
                if tid in lead_ids_lower:
                    continue
                hydra = row.get("hydra")
                if not isinstance(hydra, dict):
                    continue
                st = str(hydra.get("status") or "")
                if st == "running":
                    head_running += 1
                elif st == "completed":
                    head_done += 1
                elif st in ("failed", "stopped"):
                    head_failed += 1
            sample = monitor.latest_sample()
            ext_str = ""
            if sample:
                ext_str = (
                    f" tree={sample.get('tree_process_count')} "
                    f"app_rss={format_mib(sample.get('app_rss_bytes'))} "
                    f"fds={sample.get('app_open_fds')}"
                )
            remaining = max(0.0, deadline - now)
            print(
                f"   [active] leads={len(settled_leads)}/{len(lead_records)} "
                f"heads(run={head_running} done={head_done} fail={head_failed}) "
                f"rem={remaining:.0f}s{ext_str}",
                flush=True,
            )

        time.sleep(1.0)

    timed_out = (not crashed) and (len(settled_leads) < len(lead_records))
    if timed_out:
        print(
            f"!! Timed out after {args.timeout:.0f}s with "
            f"{len(settled_leads)}/{len(lead_records)} leads settled",
            flush=True,
        )
    return lead_records, timed_out, crashed


def main(argv: Optional[Sequence[str]] = None) -> int:
    parser = _build_parser()
    args = parser.parse_args(list(argv) if argv is not None else None)

    if args.candidate is not None:
        if args.compare is None:
            parser.error("--candidate requires --compare BASE_SUMMARY")
        return _run_offline_compare(args.compare, args.candidate, args.enforce)

    if args.leads < 1:
        parser.error("--leads must be >= 1")
    if args.heads < 1:
        parser.error("--heads must be >= 1")
    if not (0.0 <= args.writers <= 1.0):
        parser.error("--writers must be between 0.0 and 1.0")
    if args.nofile < 64:
        parser.error("--nofile must be >= 64")
    if args.timeout <= 0:
        parser.error("--timeout must be > 0")
    if args.rotate_seconds < 0:
        parser.error("--rotate-seconds must be >= 0")

    required_scripts: List[Path] = [SCALE_LEAD_SCRIPT]
    if args.head_provider == "tivanoCode":
        required_scripts.extend([SCALE_HEAD_SCRIPT, SCALE_OPENAI_ENDPOINT_SCRIPT])
    else:
        required_scripts.append(SCALE_HEAD_SCRIPT)
    for script in required_scripts:
        if not script.is_file():
            raise SystemExit(f"Missing scale fixture script: {script}")

    mode = "window" if args.windowed else "headless"
    is_tivano_code = args.head_provider == "tivanoCode"
    if args.tivano_code_scripts and not is_tivano_code:
        raise SystemExit("--tivano-code-scripts needs --head-provider tivanoCode")
    candidate_shape_cfg: Dict[str, Any] = {
        "head_provider": args.head_provider,
        "leads": args.leads,
        "heads": args.heads,
        "rate": args.rate,
        "duration": args.duration,
        "tool_every": args.tool_every,
        "tool_lines": args.tool_lines,
        "writers": args.writers,
    }
    base_summary: Optional[Dict[str, Any]] = None
    if args.compare is not None:
        base_summary = _load_summary_json(args.compare)
        assert_comparable_modes(
            base_summary,
            mode,
            base_label=str(args.compare),
            candidate_label=f"this run (--{mode})",
            candidate_config=candidate_shape_cfg,
        )

    source_dir = args.source.expanduser().resolve()
    label = _sanitize_slug(args.label or source_dir.name, fallback="scale")
    run_id = _sanitize_slug(args.run_id or f"{label}-{_utc_compact_stamp()}-{os.getpid()}", fallback="run")

    SCALE_OUTPUT_ROOT.mkdir(parents=True, exist_ok=True)
    build_root = SCALE_OUTPUT_ROOT / label
    run_dir = SCALE_OUTPUT_ROOT / run_id
    if args.app is None and build_root.resolve() == run_dir.resolve():
        raise SystemExit(
            f"--run-id ({run_id!r}) must differ from --label ({label!r}) when building from --source"
        )
    if run_dir.exists() or run_dir.is_symlink():
        raise SystemExit(f"Run directory already exists (use a fresh --run-id): {run_dir}")

    pre_canary = snapshot_host_canaries(REAL_USER_HOME)
    app_bundle, app_exec, cli_exec, build_meta = resolve_scale_app(
        source_dir=source_dir,
        explicit_app=args.app,
        build_root=build_root,
        require_probe=not args.allow_missing_probe,
        require_window=args.windowed,
        require_tivano_code_runtime=is_tivano_code,
    )

    run_dir.mkdir(parents=True, mode=0o700, exist_ok=False)
    os.chmod(run_dir, 0o700)

    bin_dir = run_dir / "bin"
    workspace_dir = run_dir / "workspace"
    replay_dir = run_dir / "replay"
    replay_home = replay_dir / "home"
    storage_dir = replay_dir / "storage"
    log_dir = run_dir / "logs"
    probe_output = run_dir / "scale-probe.ndjson"
    ext_output = run_dir / "external-monitor.ndjson"

    for directory in (bin_dir, replay_dir, replay_home, storage_dir, log_dir):
        directory.mkdir(parents=True, mode=0o700, exist_ok=True)
        os.chmod(directory, 0o700)

    # Keep the Unix domain socket path well below macOS's 104-byte sockaddr_un limit.
    socket_parent = Path(tempfile.mkdtemp(prefix="tvsc-", dir="/tmp"))
    os.chmod(socket_parent, 0o700)
    socket_dir = socket_parent / "s"
    socket_dir.mkdir(parents=True, mode=0o700, exist_ok=True)
    os.chmod(socket_dir, 0o700)
    if len(os.fsencode(socket_dir / "control.sock")) >= 104:
        shutil.rmtree(socket_parent, ignore_errors=True)
        raise SystemExit(f"Control socket path unexpectedly >= 104 bytes: {socket_dir / 'control.sock'}")

    repo_meta = create_fixture_git_repo(workspace_dir, file_count=args.repo_files, seed=args.seed)
    project_id = seed_library_project(storage_dir, workspace_dir)

    common_scale_env: Dict[str, str] = {
        "TIVANO_SCALE_HEADS": str(args.heads),
        "TIVANO_SCALE_WRITERS": str(args.writers),
        "TIVANO_SCALE_SEED": str(args.seed),
        "TIVANO_SCALE_RATE": str(args.rate),
        "TIVANO_SCALE_DURATION": str(args.duration),
        "TIVANO_SCALE_TOOL_EVERY": str(args.tool_every),
        "TIVANO_SCALE_TOOL_LINES": str(args.tool_lines),
    }
    provider_bins: Dict[str, Path] = {}
    lead_bin = bin_dir / "claude"
    write_scale_wrapper(lead_bin, SCALE_LEAD_SCRIPT, common_scale_env)
    provider_bins["claude"] = lead_bin

    required_providers: List[str] = ["claude"]
    if is_tivano_code:
        required_providers.append("tivanoCode")
    elif args.head_provider != "claude":
        head_bin = bin_dir / HEAD_PROVIDER_BINARY_NAMES[args.head_provider]
        head_env = dict(common_scale_env)
        head_env["TIVANO_SCALE_PROTOCOL"] = HEAD_PROVIDER_PROTOCOLS[args.head_provider]
        write_scale_wrapper(head_bin, SCALE_HEAD_SCRIPT, head_env)
        provider_bins[args.head_provider] = head_bin
        required_providers.append(args.head_provider)

    fake_openai_server: Optional[Any] = None
    fake_openai_stats: Optional[Dict[str, int]] = None
    pair_id = ""
    runner: Optional[ScaleAppRunner] = None

    phases: Dict[str, Any] = {"started_at": _now_iso()}
    handshake: Dict[str, Any] = {}
    providers_ready: Dict[str, Any] = {}
    settings_snapshot: List[Dict[str, Any]] = []
    lead_records: List[Dict[str, Any]] = []
    cli_heads: List[Dict[str, Any]] = []
    cli_history_fallbacks: Dict[str, List[Dict[str, Any]]] = {}
    timed_out = False
    crashed = False
    quit_info: Dict[str, Any] = {}
    run_error: Optional[str] = None
    monitor: Optional[ExternalMonitor] = None

    try:
        tivano_code_base_url: Optional[str] = None
        if is_tivano_code:
            if str(SCALE_FIXTURES_DIR) not in sys.path:
                sys.path.insert(0, str(SCALE_FIXTURES_DIR))
            from scale_head import HeadConfig
            from scale_openai_endpoint import ScaleOpenAIServer

            fake_openai_server = ScaleOpenAIServer(
                host="127.0.0.1",
                port=0,
                model_id=TIVANO_CODE_SCALE_MODEL_ID,
                config=HeadConfig(
                    seed=args.seed,
                    rate=args.rate,
                    duration=args.duration,
                    tool_every=args.tool_every,
                    tool_lines=args.tool_lines,
                    protocol="openai",
                ),
                scripts=args.tivano_code_scripts,
            )
            bound_port = fake_openai_server.start()
            tivano_code_base_url = fake_openai_server.base_url
            print(
                f"==> Started fake OpenAI endpoint on {tivano_code_base_url} (port={bound_port})",
                flush=True,
            )

        pair_id = write_replay_seed(
            replay_dir,
            head_provider=args.head_provider,
            provider_bins=provider_bins,
            windowed=args.windowed,
            tivano_code_base_url=tivano_code_base_url,
        )

        runner = ScaleAppRunner(
            app_exec=app_exec,
            replay_dir=replay_dir,
            replay_home=replay_home,
            socket_dir=socket_dir,
            workspace=workspace_dir,
            log_dir=log_dir,
            probe_output=probe_output,
            nofile=args.nofile,
            windowed=args.windowed,
            rotate_seconds=args.rotate_seconds,
        )
        cli = ScaleControlCLI(cli_exec=cli_exec, socket_dir=socket_dir, replay_home=replay_home)

        phases["boot_started_unix"] = time.time()
        print(
            f"==> Launching isolated Tivano Dev (mode={mode}, RLIMIT_NOFILE={args.nofile}, "
            f"probe={probe_output})",
            flush=True,
        )
        runner.start()
        assert runner.proc is not None
        monitor = ExternalMonitor(app_pid=runner.proc.pid, output_path=ext_output, interval_sec=1.0)
        monitor.start()

        instance_id, handshake = _wait_app_ready(cli, runner, replay_dir, storage_dir)
        providers_ready = _wait_providers_ready(cli, required=required_providers)
        visible_projects = cli.projects()
        if not any(str(p.get("id", "")).lower() == project_id.lower() for p in visible_projects):
            raise RuntimeError(
                f"Seeded scale project {project_id} not visible in tivano-control projects: {visible_projects!r}"
            )
        phases["ready_unix"] = time.time()
        print(
            f"==> Ready (instance={instance_id}, providers={required_providers}, project={project_id})",
            flush=True,
        )

        # Phase 1: Idle baseline.
        phases["idle_started_unix"] = time.time()
        print(f"==> Phase 1: idle baseline ({args.idle_seconds:.0f}s)", flush=True)
        alive = _sleep_watching_app(runner, args.idle_seconds, "idle", monitor)
        phases["idle_ended_unix"] = time.time()
        phases["idle_duration_sec"] = round(phases["idle_ended_unix"] - phases["idle_started_unix"], 3)
        if not alive:
            crashed = True

        # Phase 2 & 3: Create leads, prompt, wait until all leads settle.
        if not crashed:
            phases["active_started_unix"] = time.time()
            lead_records, timed_out, crashed = _drive_leads_and_wait(
                cli=cli,
                runner=runner,
                storage_dir=storage_dir,
                project_id=project_id,
                args=args,
                monitor=monitor,
            )
            phases["active_ended_unix"] = time.time()
            phases["active_duration_sec"] = round(
                phases["active_ended_unix"] - phases["active_started_unix"], 3
            )

        # Phase 4: Settle (zero control RPCs while settling).
        if not crashed:
            phases["settle_started_unix"] = time.time()
            print(f"==> Phase 4: settle ({args.settle_seconds:.0f}s)", flush=True)
            alive = _sleep_watching_app(runner, args.settle_seconds, "settle", monitor)
            phases["settle_ended_unix"] = time.time()
            phases["settle_duration_sec"] = round(
                phases["settle_ended_unix"] - phases["settle_started_unix"], 3
            )
            if not alive:
                crashed = True

        # Pre-quit control snapshot for head verification & failure history fallback.
        if not crashed and runner.proc is not None and runner.proc.poll() is None:
            try:
                cli_heads = _list_cli_heads(cli)
            except Exception as exc:
                print(f"   [warn] failed listing CLI heads before quit: {exc}", flush=True)
            try:
                settings_snapshot = cli.settings()
            except Exception:
                pass
            failed_cli_ids = [
                str(row["id"]).lower()
                for row in cli_heads
                if isinstance(row, dict)
                and row.get("id")
                and str(row.get("lastStatus") or "").lower() != "completed"
            ]
            for hid in failed_cli_ids[:50]:
                try:
                    cli_history_fallbacks[hid] = cli.history_all(hid)
                except Exception:
                    continue

        # Phase 5: Clean quit.
        phases["quit_started_unix"] = time.time()
        print("==> Phase 5: clean quit", flush=True)
        quit_info = runner.clean_quit(
            timeout=30.0,
            observed_runtime_pids=monitor.observed_runtime_pids() if monitor is not None else (),
        )
        phases["quit_ended_unix"] = time.time()
        phases["finished_at"] = _now_iso()
    except Exception as exc:
        run_error = f"{type(exc).__name__}: {exc}"
        print(f"!! Benchmark aborted with error: {run_error}", file=sys.stderr, flush=True)
        if runner is not None:
            try:
                quit_info = runner.clean_quit(
                    timeout=15.0,
                    observed_runtime_pids=monitor.observed_runtime_pids() if monitor is not None else (),
                )
            except Exception:
                runner.stop()
    finally:
        if monitor is not None:
            monitor.stop()
        if fake_openai_server is not None:
            try:
                fake_openai_stats = fake_openai_server.stats()
            except Exception:
                pass
            fake_openai_server.stop()
        shutil.rmtree(socket_parent, ignore_errors=True)

    time.sleep(0.2)
    # The replay's canary helper takes the post-run snapshot as a callable plus a step
    # recorder; it returns (result, error) and never raises for a changed canary.
    canary_result, canary_error = evaluate_post_run_canary(
        pre_canary,
        lambda: snapshot_host_canaries(REAL_USER_HOME),
        lambda _name, step: step(),
        None,
    )
    host_canary = dict(canary_result or {})
    host_canary["status"] = "pass" if canary_error is None else "fail"
    if canary_error is not None:
        host_canary["error"] = canary_error

    probe_summary = analyze_scale_probe(probe_output, phases)
    ext_summary = analyze_external_monitor(ext_output, phases, quit_info=quit_info)
    runner_log_paths = runner.log_paths if runner is not None else []
    subagents_full = analyze_subagents(
        storage_dir=storage_dir,
        lead_records=lead_records,
        cli_heads=cli_heads,
        cli_history_fallbacks=cli_history_fallbacks,
        expected_heads_per_lead=args.heads,
        log_paths=runner_log_paths,
        workspace_dir=workspace_dir,
    )
    per_subagent = subagents_full.pop("subagents")
    leads_detail = subagents_full.pop("leads")

    summary: Dict[str, Any] = {
        "schema_version": 2,
        "mode": mode,
        "run_id": run_id,
        "run_dir": str(run_dir),
        "config": {
            "mode": mode,
            "windowed": args.windowed,
            "rotate_seconds": args.rotate_seconds if args.windowed else None,
            "label": label,
            "source_dir": str(source_dir),
            "app_bundle": str(app_bundle),
            "leads": args.leads,
            "heads": args.heads,
            "head_provider": args.head_provider,
            "tivano_code_scripts": is_tivano_code and args.tivano_code_scripts,
            "tivano_code_model": TIVANO_CODE_SCALE_MODEL_REF if is_tivano_code else None,
            "rate": args.rate,
            "duration": args.duration,
            "tool_every": args.tool_every,
            "tool_lines": args.tool_lines,
            "writers": args.writers,
            "stagger_ms": args.stagger_ms,
            "timeout": args.timeout,
            "idle_seconds": args.idle_seconds,
            "settle_seconds": args.settle_seconds,
            "nofile": args.nofile,
            "seed": args.seed,
            "repo_files": args.repo_files,
            "hydra_pair_id": pair_id,
            "project_id": project_id,
        },
        "build": build_meta,
        "fixture_repo": repo_meta,
        "handshake": handshake,
        "providers_ready": providers_ready,
        "settings_snapshot": settings_snapshot,
        "phases": phases,
        "run": {
            "timed_out": timed_out,
            "crashed": crashed,
            "error": run_error,
            "quit": quit_info,
            "log_paths": runner_log_paths,
            "fake_openai_endpoint": fake_openai_stats,
        },
        "host_canary": host_canary,
        "scale_probe": probe_summary,
        "external_monitor": ext_summary,
        "subagents_summary": subagents_full,
        "leads": leads_detail,
        "subagents": per_subagent,
    }
    summary["thresholds"] = evaluate_thresholds(summary)

    comparison_md: Optional[str] = None
    if base_summary is not None:
        if "thresholds" not in base_summary:
            base_summary["thresholds"] = evaluate_thresholds(base_summary)
        comparison_md = render_comparison_markdown(base_summary, summary)

    summary_json_path = run_dir / "summary.json"
    summary_md_path = run_dir / "summary.md"
    summary_json_path.write_text(json.dumps(summary, indent=2, sort_keys=True) + "\n", encoding="utf-8")
    summary_md_path.write_text(render_summary_markdown(summary, comparison_md=comparison_md), encoding="utf-8")

    lat = probe_summary.get("latency") or {}
    mem = probe_summary.get("memory") or {}
    res = probe_summary.get("resources") or {}
    rt = ext_summary.get("tivano_code_runtime") or {}
    thr = summary["thresholds"]
    runtime_line = ""
    if is_tivano_code:
        runtime_line = (
            f"    Tivano Code  : "
            f"helper_procs(peak={rt.get('peak_process_count')}, settle={rt.get('final_settle_process_count')}) "
            f"helper_rss(peak={format_mib(rt.get('peak_rss_bytes'))}, settled={format_mib(rt.get('settled_rss_bytes'))}) "
            f"helper_footprint(peak={format_mib(rt.get('peak_phys_footprint_bytes'))}, "
            f"settled={format_mib(rt.get('settled_phys_footprint_bytes'))}) "
            f"left_after_quit={rt.get('left_after_clean_quit')}\n"
        )
    print(
        f"\n==> Run complete: {run_id} (mode={mode})\n"
        f"    Summary JSON : {summary_json_path}\n"
        f"    Summary MD   : {summary_md_path}\n"
        f"    RLIMIT_NOFILE: soft={res.get('rlimit_nofile_soft')} hard={res.get('rlimit_nofile_hard')} "
        f"(peak_fds={res.get('peak_open_fds')})\n"
        f"    Latency      : p99={format_ms(lat.get('p99_ms'))} max={format_ms(lat.get('max_ms'))} "
        f"stalls>=100ms={lat.get('ge_100_ms')}\n"
        f"    Footprint    : idle={format_mib(mem.get('idle_phys_footprint_bytes'))} "
        f"peak={format_mib(mem.get('peak_phys_footprint_bytes'))} "
        f"settled-idle={format_mib(mem.get('settled_minus_idle_bytes'))}\n"
        f"{runtime_line}"
        f"    Sub-agents   : {subagents_full.get('completed_count')}/{subagents_full.get('expected_total')} completed, "
        f"infra_fail={subagents_full.get('infra_failed_heads')}, "
        f"admitted_start_p95={format_sec((subagents_full.get('admitted_start_latency') or {}).get('p95_s'))}\n"
        f"    Thresholds   : {'PASS' if thr.get('all_passed') else 'FAIL (' + ', '.join(thr.get('failed') or []) + ')'}",
        flush=True,
    )

    if comparison_md:
        print("\n" + comparison_md, flush=True)

    if host_canary.get("status") != "pass":
        print(f"HOST CANARY VIOLATION: {host_canary}", file=sys.stderr, flush=True)
        return 2
    if run_error is not None:
        return 2
    if args.enforce and not thr.get("all_passed"):
        print(f"ENFORCE FAILED: {', '.join(thr.get('failed') or [])}", file=sys.stderr, flush=True)
        return 1
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
