#!/usr/bin/env python3
"""Run or compare Tivano's repeatable interaction benchmark (`--interaction-bench`).

Launches a built, Developer ID signed `Tivano Dev.app` executable directly against an
isolated capture folder under `build.noindex/interaction-bench/<run-id>` and a synthetic
library (generated on demand under `build.noindex/interaction-bench/library`). Never
touches any process it did not start.

Python 3.9, stdlib only.
"""
from __future__ import annotations

import argparse
from datetime import datetime, timezone
import json
import os
from pathlib import Path
import subprocess
import sys
import time
from typing import Any, Dict, List, Optional, Sequence, Tuple


PERF_DIR = Path(__file__).resolve().parent
SCRIPTS_DIR = PERF_DIR.parent
REPO_ROOT = SCRIPTS_DIR.parent
for entry in (str(PERF_DIR), str(SCRIPTS_DIR)):
    if entry not in sys.path:
        sys.path.insert(0, entry)

from blackbox_replay.bundle import _executable_payload_bytes
from hydra_scale_support import (
    format_mib,
    median,
    resolve_team_id,
    verify_dev_bundle,
)
import interaction_library


DEFAULT_BENCH_ROOT = REPO_ROOT / "build.noindex" / "interaction-bench"
DEFAULT_LIB_DIR = DEFAULT_BENCH_ROOT / "library"
DEFAULT_TIMEOUT_SECONDS = 900.0
POLL_INTERVAL_SECONDS = 0.5

KNOWN_SCENARIOS: Tuple[str, ...] = (
    "switch_cached",
    "switch_cold_medium",
    "switch_cold_long",
    "switch_rapid",
    "focus_on",
    "focus_off",
    "archive_selected",
    "archive_unselected",
    "unarchive",
    "project_collapse",
    "project_expand",
    "helpers_expand",
    "helpers_fold",
    "sidebar_hide",
    "sidebar_show",
    "settings_open",
    "settings_close",
    "settings_page",
    "palette_open",
    "palette_type",
    "palette_close",
    "terminal_open",
    "terminal_close",
    "composer_type",
    "send",
    "theme_toggle",
    "open_many",
)


def default_run_id() -> str:
    return datetime.now(timezone.utc).strftime("%Y%m%dT%H%M%SZ")


def validate_app_bundle(app_bundle: Path) -> Tuple[Path, Path]:
    resolved = app_bundle.expanduser().resolve()
    team_id = resolve_team_id(REPO_ROOT)
    app_exec, _ = verify_dev_bundle(
        resolved,
        team_id,
        require_probe=False,
        require_window=False,
        require_tivano_code_runtime=False,
    )
    payload, err = _executable_payload_bytes(app_exec)
    if err is not None:
        raise RuntimeError("Failed inspecting app binary (%s): %s" % (err, app_exec))
    for marker in (b"--interaction-bench", b"TIVANO_INTERACTION_LIB"):
        if marker not in payload:
            raise RuntimeError(
                "App binary lacks %s marker (%s). Build a Debug Tivano Dev.app that includes InteractionBench.swift."
                % (marker.decode("ascii"), resolved)
            )
    return resolved, app_exec


def ensure_library(lib_dir: Path) -> Path:
    resolved = lib_dir.expanduser().resolve()
    manifest = interaction_library.read_manifest(resolved)
    if manifest is not None:
        age_hours = (time.time() - float(manifest.get("generatedAt", 0))) / 3600.0
        if age_hours > 4.0:
            print(
                "Note: reusing library at %s generated %.1f h ago (some 24h focus leads may have aged out)."
                % (resolved, age_hours),
                file=sys.stderr,
            )
        return resolved
    if resolved.exists() and any(resolved.iterdir()):
        raise RuntimeError(
            "Library directory exists and is not a finished interaction_library folder: %s" % resolved
        )
    print("==> Generating synthetic interaction library at %s" % resolved, flush=True)
    interaction_library.generate(resolved)
    return resolved


def stop_child_process(proc: subprocess.Popen, grace_seconds: float = 5.0) -> None:
    """Stops only the child process started by this script."""
    if proc.poll() is not None:
        return
    try:
        proc.terminate()
    except OSError:
        return
    deadline = time.monotonic() + grace_seconds
    while time.monotonic() < deadline:
        if proc.poll() is not None:
            return
        time.sleep(0.1)
    if proc.poll() is None:
        try:
            proc.kill()
        except OSError:
            pass
        try:
            proc.wait(timeout=5.0)
        except subprocess.TimeoutExpired:
            pass


def read_results_if_ready(path: Path) -> Optional[Dict[str, Any]]:
    if not path.is_file():
        return None
    try:
        data = json.loads(path.read_text(encoding="utf-8"))
    except (OSError, ValueError):
        return None
    if isinstance(data, dict):
        return data
    return None


def write_results_atomically(path: Path, data: Dict[str, Any]) -> None:
    tmp = path.with_suffix(".json.tmp")
    tmp.write_text(json.dumps(data, indent=2, sort_keys=True) + "\n", encoding="utf-8")
    os.replace(tmp, path)


def tail_file(path: Path, max_lines: int = 25) -> str:
    try:
        lines = path.read_text(encoding="utf-8", errors="replace").splitlines()
    except OSError:
        return ""
    return "\n".join(lines[-max_lines:])


def summarize_scenario(entry: Dict[str, Any]) -> Dict[str, Any]:
    samples = entry.get("samples") or []
    blocked = [float(s["blocked_ms"]) for s in samples]
    longest = [float(s["longest_span_ms"]) for s in samples]
    busy = [float(s["busy_ms"]) for s in samples]
    over100 = sum(int(s.get("over_100_ms", 0)) for s in samples)
    unverified = sum(1 for s in samples if s.get("verified") is False)
    return {
        "name": str(entry.get("name", "")),
        "skipped": bool(entry.get("skipped", False)),
        "skip_reason": entry.get("skip_reason"),
        "n": len(samples),
        "blocked_med": median(blocked),
        "blocked_max": max(blocked) if blocked else None,
        "longest_med": median(longest),
        "busy_med": median(busy),
        "over_100": over100,
        "unverified": unverified,
        "memory": entry.get("memory"),
    }


def fmt_ms(value: Optional[float]) -> str:
    if value is None:
        return "-"
    return "%.1f" % value


def fmt_diff(before: Optional[float], after: Optional[float]) -> str:
    if before is None or after is None:
        return "-"
    delta = after - before
    return "%+.1f" % delta


def fmt_load(values: Optional[Sequence[float]]) -> str:
    if not values or len(values) < 3:
        return "n/a"
    return "%.2f / %.2f / %.2f" % (values[0], values[1], values[2])


def print_single_report(
    results: Dict[str, Any],
    results_path: Optional[Path] = None,
    load_before: Optional[Sequence[float]] = None,
    load_after: Optional[Sequence[float]] = None,
) -> None:
    host = results.get("host") if isinstance(results.get("host"), dict) else {}
    lb = load_before if load_before is not None else host.get("load_before")
    la = load_after if load_after is not None else host.get("load_after")

    if results_path is not None:
        print("Results: %s" % results_path)
    print("Load average: before %s   after %s" % (fmt_load(lb), fmt_load(la)))
    print()

    header = "%-20s %4s %11s %11s %11s %10s %7s" % (
        "Scenario", "n", "blocked med", "blocked max", "longest med", "busy med", ">100ms"
    )
    print(header)
    print("-" * len(header))

    open_many_memory: Optional[Dict[str, Any]] = None
    unverified_notes: List[str] = []

    for entry in results.get("scenarios", []):
        summary = summarize_scenario(entry)
        if summary["memory"]:
            open_many_memory = summary["memory"]
        if summary["skipped"]:
            reason = summary["skip_reason"] or "skipped"
            print("%-20s %4s   skipped (%s)" % (summary["name"], "-", reason))
            continue
        print(
            "%-20s %4d %9s ms %9s ms %9s ms %8s ms %7d"
            % (
                summary["name"],
                summary["n"],
                fmt_ms(summary["blocked_med"]),
                fmt_ms(summary["blocked_max"]),
                fmt_ms(summary["longest_med"]),
                fmt_ms(summary["busy_med"]),
                summary["over_100"],
            )
        )
        if summary["unverified"]:
            unverified_notes.append("%s (%d/%d unverified)" % (summary["name"], summary["unverified"], summary["n"]))

    if open_many_memory:
        print()
        wait_s = open_many_memory.get("wait_seconds", 70)
        opened = open_many_memory.get("opened_count", 0)
        print("open_many memory (wait %.0fs, %d chats):" % (float(wait_s), int(opened)))
        for label in ("before", "after", "end"):
            point = open_many_memory.get(label) or {}
            print(
                "  %-7s %10s  (%s live runtimes)"
                % (
                    label + ":",
                    format_mib(point.get("phys_footprint_bytes")),
                    point.get("live_runtimes", "n/a"),
                )
            )

    if unverified_notes:
        print()
        print("Warning: unverified actions: %s" % ", ".join(unverified_notes))


def resolve_results_json(path: Path) -> Path:
    resolved = path.expanduser().resolve()
    if resolved.is_dir():
        candidate = resolved / "results.json"
        if candidate.is_file():
            return candidate
    return resolved


def print_compare_report(path_a: Path, path_b: Path) -> int:
    file_a = resolve_results_json(path_a)
    file_b = resolve_results_json(path_b)
    data_a = read_results_if_ready(file_a)
    data_b = read_results_if_ready(file_b)
    if data_a is None:
        print("interaction_bench: could not read %s" % file_a, file=sys.stderr)
        return 1
    if data_b is None:
        print("interaction_bench: could not read %s" % file_b, file=sys.stderr)
        return 1

    host_a = data_a.get("host") if isinstance(data_a.get("host"), dict) else {}
    host_b = data_b.get("host") if isinstance(data_b.get("host"), dict) else {}
    print("A: %s  (load: %s -> %s)" % (file_a, fmt_load(host_a.get("load_before")), fmt_load(host_a.get("load_after"))))
    print("B: %s  (load: %s -> %s)" % (file_b, fmt_load(host_b.get("load_before")), fmt_load(host_b.get("load_after"))))
    print("Differences are B - A in ms (negative is faster).")
    print()

    map_a = {str(e.get("name")): summarize_scenario(e) for e in data_a.get("scenarios", [])}
    map_b = {str(e.get("name")): summarize_scenario(e) for e in data_b.get("scenarios", [])}

    ordered_names: List[str] = []
    for name in list(map_a.keys()) + list(map_b.keys()):
        if name not in ordered_names:
            ordered_names.append(name)

    header = (
        "%-19s %7s | %7s %7s %7s | %7s %7s %7s | %7s %7s %7s | %7s %7s %7s | %7s"
        % (
            "Scenario", "n(A/B)",
            "blk A", "blk B", "diff",
            "max A", "max B", "diff",
            "lng A", "lng B", "diff",
            "bsy A", "bsy B", "diff",
            ">100A/B",
        )
    )
    print(header)
    print("-" * len(header))

    mem_a: Optional[Dict[str, Any]] = None
    mem_b: Optional[Dict[str, Any]] = None

    for name in ordered_names:
        sa = map_a.get(name)
        sb = map_b.get(name)
        if sa and sa.get("memory"):
            mem_a = sa["memory"]
        if sb and sb.get("memory"):
            mem_b = sb["memory"]
        if (sa and sa["skipped"]) and (sb and sb["skipped"]):
            print("%-19s %7s | skipped in both" % (name, "-/-"))
            continue
        n_a = "-" if (sa is None or sa["skipped"]) else str(sa["n"])
        n_b = "-" if (sb is None or sb["skipped"]) else str(sb["n"])
        o_a = "-" if (sa is None or sa["skipped"]) else str(sa["over_100"])
        o_b = "-" if (sb is None or sb["skipped"]) else str(sb["over_100"])
        blk_a = None if (sa is None or sa["skipped"]) else sa["blocked_med"]
        blk_b = None if (sb is None or sb["skipped"]) else sb["blocked_med"]
        max_a = None if (sa is None or sa["skipped"]) else sa["blocked_max"]
        max_b = None if (sb is None or sb["skipped"]) else sb["blocked_max"]
        lng_a = None if (sa is None or sa["skipped"]) else sa["longest_med"]
        lng_b = None if (sb is None or sb["skipped"]) else sb["longest_med"]
        bsy_a = None if (sa is None or sa["skipped"]) else sa["busy_med"]
        bsy_b = None if (sb is None or sb["skipped"]) else sb["busy_med"]
        print(
            "%-19s %7s | %7s %7s %7s | %7s %7s %7s | %7s %7s %7s | %7s %7s %7s | %7s"
            % (
                name, "%s/%s" % (n_a, n_b),
                fmt_ms(blk_a), fmt_ms(blk_b), fmt_diff(blk_a, blk_b),
                fmt_ms(max_a), fmt_ms(max_b), fmt_diff(max_a, max_b),
                fmt_ms(lng_a), fmt_ms(lng_b), fmt_diff(lng_a, lng_b),
                fmt_ms(bsy_a), fmt_ms(bsy_b), fmt_diff(bsy_a, bsy_b),
                "%s/%s" % (o_a, o_b),
            )
        )

    if mem_a or mem_b:
        print()
        print("open_many memory (MiB, diff = B - A):")
        for label in ("before", "after", "end"):
            pa = (mem_a or {}).get(label) or {}
            pb = (mem_b or {}).get(label) or {}
            ba = pa.get("phys_footprint_bytes")
            bb = pb.get("phys_footprint_bytes")
            mib_a = ba / (1024.0 * 1024.0) if isinstance(ba, (int, float)) else None
            mib_b = bb / (1024.0 * 1024.0) if isinstance(bb, (int, float)) else None
            print(
                "  %-7s A=%8s MiB (rt=%s)   B=%8s MiB (rt=%s)   diff=%s MiB"
                % (
                    label + ":",
                    fmt_ms(mib_a),
                    pa.get("live_runtimes", "-"),
                    fmt_ms(mib_b),
                    pb.get("live_runtimes", "-"),
                    fmt_diff(mib_a, mib_b),
                )
            )
    return 0


def run_benchmark(args: argparse.Namespace) -> int:
    if args.app is None:
        print("interaction_bench: --app is required unless --compare is given", file=sys.stderr)
        return 2
    if args.repeats <= 0:
        print("interaction_bench: --repeats must be positive", file=sys.stderr)
        return 2
    if args.timeout <= 0:
        print("interaction_bench: --timeout must be positive", file=sys.stderr)
        return 2

    scenario_list: Optional[List[str]] = None
    if args.scenarios:
        scenario_list = [part.strip() for part in args.scenarios.split(",") if part.strip()]
        unknown = [name for name in scenario_list if name not in KNOWN_SCENARIOS]
        if unknown:
            print(
                "interaction_bench: unknown scenario(s): %s\nValid: %s"
                % (", ".join(unknown), ", ".join(KNOWN_SCENARIOS)),
                file=sys.stderr,
            )
            return 2

    app_bundle, app_exec = validate_app_bundle(args.app)
    lib_dir = ensure_library(args.lib)

    run_id = args.run_id or default_run_id()
    run_dir = (DEFAULT_BENCH_ROOT / run_id).resolve()
    if run_dir.exists():
        raise RuntimeError("Run directory already exists (choose a fresh --run-id): %s" % run_dir)
    run_dir.mkdir(parents=True, exist_ok=False)

    results_path = run_dir / "results.json"
    app_log_path = run_dir / "app.log"
    run_log_path = run_dir / "run.log"

    env = dict(os.environ)
    env["TIVANO_INTERACTION_LIB"] = str(lib_dir)
    env["TIVANO_INTERACTION_REPEATS"] = str(args.repeats)
    if scenario_list is not None:
        env["TIVANO_INTERACTION_SCENARIOS"] = ",".join(scenario_list)
    else:
        env.pop("TIVANO_INTERACTION_SCENARIOS", None)

    cmd = [
        str(app_exec),
        "--website-captures",
        str(run_dir),
        "--interaction-bench",
        "-NSAppSleepDisabled",
        "YES",
    ]
    if scenario_list is not None and "send" in scenario_list:
        # Replies are rehearsed locally; no provider is contacted.
        cmd.append("--rehearse-sends")
        env.setdefault("TIVANO_SEND_PREP_MS", "700")
    print("==> Run %s" % run_id, flush=True)
    print("    App: %s" % app_bundle, flush=True)
    print("    Lib: %s" % lib_dir, flush=True)
    print("    Dir: %s" % run_dir, flush=True)

    load_before = os.getloadavg()
    proc: Optional[subprocess.Popen] = None
    results: Optional[Dict[str, Any]] = None
    seen_scenarios = 0
    timed_out = False

    with app_log_path.open("w", encoding="utf-8") as log_handle:
        try:
            proc = subprocess.Popen(
                cmd,
                cwd=str(REPO_ROOT),
                env=env,
                stdin=subprocess.DEVNULL,
                stdout=log_handle,
                stderr=subprocess.STDOUT,
            )
            deadline = time.monotonic() + float(args.timeout)
            while True:
                current = read_results_if_ready(results_path)
                if current is not None:
                    scenarios = current.get("scenarios") or []
                    while seen_scenarios < len(scenarios):
                        name = scenarios[seen_scenarios].get("name", "?")
                        skipped = scenarios[seen_scenarios].get("skipped", False)
                        count = len(scenarios[seen_scenarios].get("samples") or [])
                        status = "skipped" if skipped else "n=%d" % count
                        print("    completed %-20s (%s)" % (name, status), flush=True)
                        seen_scenarios += 1
                    if current.get("done") is True:
                        results = current
                        break
                if proc.poll() is not None:
                    time.sleep(0.2)
                    current = read_results_if_ready(results_path)
                    if current is not None and current.get("done") is True:
                        results = current
                    break
                if time.monotonic() >= deadline:
                    timed_out = True
                    stop_child_process(proc)
                    break
                time.sleep(POLL_INTERVAL_SECONDS)

            if results is not None and proc.poll() is None:
                try:
                    proc.wait(timeout=10.0)
                except subprocess.TimeoutExpired:
                    stop_child_process(proc)
        except KeyboardInterrupt:
            if proc is not None:
                stop_child_process(proc)
            print("\ninteraction_bench: interrupted; stopped child process.", file=sys.stderr)
            return 130

    load_after = os.getloadavg()

    if timed_out:
        print(
            "interaction_bench: timed out after %.1fs; stopped pid %s.\n"
            "See %s and %s" % (args.timeout, proc.pid if proc else "?", app_log_path, run_log_path),
            file=sys.stderr,
        )
        tail = tail_file(run_log_path) or tail_file(app_log_path)
        if tail:
            print(tail, file=sys.stderr)
        return 1

    if results is None or results.get("done") is not True:
        code = proc.returncode if proc is not None else None
        print(
            "interaction_bench: app exited (rc=%s) before writing done=true in %s" % (code, results_path),
            file=sys.stderr,
        )
        tail = tail_file(run_log_path) or tail_file(app_log_path)
        if tail:
            print(tail, file=sys.stderr)
        return 1

    results["host"] = {
        "run_id": run_id,
        "app_bundle": str(app_bundle),
        "lib_dir": str(lib_dir),
        "load_before": [round(x, 3) for x in load_before],
        "load_after": [round(x, 3) for x in load_after],
    }
    write_results_atomically(results_path, results)
    print()
    print_single_report(results, results_path=results_path, load_before=load_before, load_after=load_after)
    return 0


def parse_args(argv: Optional[Sequence[str]] = None) -> argparse.Namespace:
    parser = argparse.ArgumentParser(
        description="Run or compare Tivano's repeatable interaction latency benchmark."
    )
    parser.add_argument(
        "--app",
        type=Path,
        default=None,
        help="Path to a built, Developer ID signed Tivano Dev.app bundle.",
    )
    parser.add_argument(
        "--run-id",
        type=str,
        default=None,
        help="Run identifier (output lives in build.noindex/interaction-bench/<run-id>).",
    )
    parser.add_argument(
        "--lib",
        type=Path,
        default=DEFAULT_LIB_DIR,
        help="Synthetic library directory (generated on demand if missing).",
    )
    parser.add_argument(
        "--scenarios",
        type=str,
        default=None,
        help="Comma-separated scenario names to run.",
    )
    parser.add_argument(
        "--repeats",
        type=float,
        default=1.0,
        help="Scale factor for scenario repeat counts (default 1.0).",
    )
    parser.add_argument(
        "--timeout",
        type=float,
        default=DEFAULT_TIMEOUT_SECONDS,
        help="Maximum run duration in seconds before stopping the child process (default 900).",
    )
    parser.add_argument(
        "--compare",
        nargs=2,
        metavar=("A_JSON", "B_JSON"),
        type=Path,
        default=None,
        help="Compare two results.json files (or run folders) and print ms differences.",
    )
    return parser.parse_args(argv)


def main(argv: Optional[Sequence[str]] = None) -> int:
    args = parse_args(argv)
    try:
        if args.compare is not None:
            return print_compare_report(args.compare[0], args.compare[1])
        return run_benchmark(args)
    except (RuntimeError, OSError) as error:
        print("interaction_bench: %s" % error, file=sys.stderr)
        return 1


if __name__ == "__main__":
    raise SystemExit(main())
