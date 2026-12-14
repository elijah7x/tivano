#!/usr/bin/env python3
"""Offline A/B benchmark for agent output throughput through `StdioProcess.messages`.

Builds scripts/perf/StdioStreamBench.swift twice with `xcrun swiftc -O -wmo`: against
StdioProcess.swift, StdioFramer.swift, JSONValue.swift (and StreamCoalescing.swift when
present) at a Git ref (A, default HEAD) and in the working tree (B). Each binary replays
the same generated fixtures through `/bin/cat` and reads every frame. Rounds alternate
A, B, B, A so drift in machine load falls on both.

Fixtures (temporary, deterministic):
- `small`: 400,000 streaming-text notifications of about 200 bytes (unchanged for A/B).
- `large`: 20,000 tool-output notifications of about 4 KB (unchanged for A/B).
- `slow`: 20,000 ACP frames (100 bursts of 199 text deltas + 1 barrier) with simulated
  per-frame consumer work (`--slow-us`, default 50 us) and `.acpSessionUpdate` coalescing
  when supported, reporting merge ratio, frames delivered, and consumer cost per original
  frame.

Nothing outside the temporary directory is read or written, apart from the sources and
`git show`.
"""
from __future__ import annotations

import argparse
import json
from pathlib import Path
import random
import shutil
import statistics
import subprocess
import sys
import tempfile
from typing import Any, Dict, List, Tuple

sys.dont_write_bytecode = True

ROOT = Path(__file__).resolve().parents[2]
SOURCES = ("StdioProcess.swift", "StdioFramer.swift", "JSONValue.swift")
OPTIONAL_SOURCES = ("StreamCoalescing.swift",)
SUPPORT = "Tivano/Core/Support"
HARNESS = ROOT / "scripts/perf/StdioStreamBench.swift"
# The framer's one localized error string is all the sources need from the app.
SHIMS = "enum AppText { static func localized(_ text: String) -> String { text } }\n"
SLOW_BURSTS = 100
SLOW_DELTAS_PER_BURST = 199
SLOW_ORIGINAL_FRAMES = SLOW_BURSTS * (SLOW_DELTAS_PER_BURST + 1)


def fail(message: str) -> None:
    print(f"FAIL: {message}", file=sys.stderr)
    raise SystemExit(1)


def write_fixtures(directory: Path) -> Dict[str, Path]:
    rng = random.Random(7)
    words = "the quick brown fox jumps over a lazy dog while agents stream tokens".split()
    small = directory / "small.jsonl"
    with small.open("w", encoding="utf-8") as handle:
        for _ in range(400_000):
            text = " ".join(rng.choice(words) for _ in range(rng.randint(1, 6))) + " "
            update = {"sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": text}}
            message = {"jsonrpc": "2.0", "method": "session/update",
                       "params": {"sessionId": "8c1b2f3e-6f0a-4f62-9d1e-1b2c3d4e5f60", "update": update}}
            handle.write(json.dumps(message, separators=(",", ":")) + "\n")
    large = directory / "large.jsonl"
    letters = "abcdefghijklmnopqrstuvwxyz \n"
    with large.open("w", encoding="utf-8") as handle:
        for index in range(20_000):
            text = "".join(rng.choice(letters) for _ in range(4_000))
            update = {"sessionUpdate": "tool_call_update", "toolCallId": f"t{index}",
                      "content": [{"type": "content", "content": {"type": "text", "text": text}}]}
            message = {"jsonrpc": "2.0", "method": "session/update",
                       "params": {"sessionId": "8c1b2f3e", "update": update}}
            handle.write(json.dumps(message, separators=(",", ":")) + "\n")
    return {"small": small, "large": large}


def write_slow_fixture(directory: Path) -> Tuple[Path, int, int, int]:
    rng = random.Random(17)
    words = "the quick brown fox jumps over a lazy dog while agents stream tokens".split()
    slow = directory / "slow.jsonl"
    total_text_bytes = 0
    barriers = 0
    original_frames = 0
    with slow.open("w", encoding="utf-8") as handle:
        for burst in range(SLOW_BURSTS):
            for _ in range(SLOW_DELTAS_PER_BURST):
                text = " ".join(rng.choice(words) for _ in range(rng.randint(1, 6))) + " "
                total_text_bytes += len(text.encode("utf-8"))
                update = {"sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": text}}
                message = {"jsonrpc": "2.0", "method": "session/update",
                           "params": {"sessionId": "8c1b2f3e-6f0a-4f62-9d1e-1b2c3d4e5f60", "update": update}}
                handle.write(json.dumps(message, separators=(",", ":")) + "\n")
                original_frames += 1
            barrier_update = {
                "sessionUpdate": "tool_call_update",
                "toolCallId": f"b{burst}",
                "content": [{"type": "content", "content": {"type": "text", "text": "ok"}}],
            }
            barrier_message = {"jsonrpc": "2.0", "method": "session/update",
                               "params": {"sessionId": "8c1b2f3e-6f0a-4f62-9d1e-1b2c3d4e5f60", "update": barrier_update}}
            handle.write(json.dumps(barrier_message, separators=(",", ":")) + "\n")
            barriers += 1
            original_frames += 1
    return slow, original_frames, total_text_bytes, barriers


def build(variant: Path, sources: Dict[str, str]) -> Path:
    variant.mkdir()
    for name, text in sources.items():
        (variant / name).write_text(text, encoding="utf-8")
    (variant / "Shims.swift").write_text(SHIMS, encoding="utf-8")
    binary = variant / "bench"
    defines = ["-DHAS_STREAM_COALESCING"] if "StreamCoalescing.swift" in sources else []
    command = ["xcrun", "swiftc", "-O", "-wmo", "-swift-version", "6", "-parse-as-library",
               *defines,
               *(str(variant / name) for name in sources), str(variant / "Shims.swift"), str(HARNESS),
               "-o", str(binary)]
    built = subprocess.run(command, capture_output=True, text=True)
    if built.returncode != 0:
        fail(f"{variant.name} did not compile:\n{(built.stderr or built.stdout).strip()}")
    return binary


def run(binary: Path, fixture: Path) -> float:
    result = subprocess.run([str(binary), str(fixture)], capture_output=True, text=True, timeout=600)
    if result.returncode != 0:
        fail(f"{binary.parent.name} failed on {fixture.name}: {(result.stderr or result.stdout).strip()}")
    report = json.loads(result.stdout.strip().splitlines()[-1])
    return report["nanoseconds"] / report["frames"]


def run_slow(
    binary: Path,
    fixture: Path,
    slow_us: int,
    expected_text_bytes: int,
    expected_barriers: int,
) -> Dict[str, Any]:
    result = subprocess.run(
        [str(binary), str(fixture), "--slow-us", str(slow_us), "--coalesce"],
        capture_output=True,
        text=True,
        timeout=600,
    )
    if result.returncode != 0:
        fail(f"{binary.parent.name} failed on {fixture.name}: {(result.stderr or result.stdout).strip()}")
    report = json.loads(result.stdout.strip().splitlines()[-1])
    if report.get("text_bytes") != expected_text_bytes:
        fail(f"{binary.parent.name} slow text_bytes mismatch: got {report.get('text_bytes')}, expected {expected_text_bytes}")
    if report.get("barriers") != expected_barriers:
        fail(f"{binary.parent.name} slow barriers mismatch: got {report.get('barriers')}, expected {expected_barriers}")
    return report


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--base", default="HEAD", help="Git ref for variant A (default: HEAD)")
    parser.add_argument("--rounds", type=int, default=5, help="A, B, B, A rounds per fixture (default: 5)")
    parser.add_argument("--slow-us", type=int, default=50, help="Per-frame simulated consumer work in us for slow scenario (default: 50)")
    parser.add_argument("--skip-slow", action="store_true", help="Run only the original small and large fast-consumer scenarios")
    options = parser.parse_args()
    if options.rounds < 2:
        fail("use at least 2 rounds")
    if options.slow_us < 1:
        fail("--slow-us must be >= 1")
    if not HARNESS.is_file():
        fail(f"missing {HARNESS}")

    base_sources: Dict[str, str] = {}
    work_sources: Dict[str, str] = {}
    for name in SOURCES:
        path = f"{SUPPORT}/{name}"
        shown = subprocess.run(["git", "-C", str(ROOT), "show", f"{options.base}:{path}"],
                               capture_output=True, text=True)
        if shown.returncode != 0:
            fail(f"git show {options.base}:{path} failed: {shown.stderr.strip()}")
        base_sources[name] = shown.stdout
        work_sources[name] = (ROOT / path).read_text(encoding="utf-8")
    for name in OPTIONAL_SOURCES:
        path = f"{SUPPORT}/{name}"
        shown = subprocess.run(["git", "-C", str(ROOT), "show", f"{options.base}:{path}"],
                               capture_output=True, text=True)
        if shown.returncode == 0:
            base_sources[name] = shown.stdout
        work_file = ROOT / path
        if work_file.is_file():
            work_sources[name] = work_file.read_text(encoding="utf-8")

    temp = Path(tempfile.mkdtemp(prefix="tivano-stdio-stream-bench-"))
    try:
        fixtures = write_fixtures(temp)
        slow_fixture, slow_orig_frames, slow_text_bytes, slow_barriers = write_slow_fixture(temp)
        binaries = {"A": build(temp / "A", base_sources), "B": build(temp / "B", work_sources)}
        samples: Dict[str, Dict[str, List[float]]] = {name: {"A": [], "B": []} for name in fixtures}
        ratios: Dict[str, List[float]] = {name: [] for name in fixtures}
        for round_index in range(options.rounds):
            for name, fixture in fixtures.items():
                timings: Dict[str, List[float]] = {"A": [], "B": []}
                for variant in ("A", "B", "B", "A"):
                    timings[variant].append(run(binaries[variant], fixture))
                for variant in ("A", "B"):
                    samples[name][variant].extend(timings[variant])
                ratio = statistics.mean(timings["B"]) / statistics.mean(timings["A"])
                ratios[name].append(ratio)
                print(f"round {round_index + 1} {name}: A {statistics.mean(timings['A']):,.0f} ns/frame, "
                      f"B {statistics.mean(timings['B']):,.0f} ns/frame, B/A {ratio:.3f}", flush=True)

        slow_delivered: Dict[str, List[int]] = {"A": [], "B": []}
        slow_merge_ratio: Dict[str, List[float]] = {"A": [], "B": []}
        slow_consumer_ns: Dict[str, List[float]] = {"A": [], "B": []}
        slow_wall_ns: Dict[str, List[float]] = {"A": [], "B": []}
        slow_consumer_ba: List[float] = []
        slow_wall_ba: List[float] = []
        if not options.skip_slow:
            for round_index in range(options.rounds):
                round_delivered: Dict[str, List[int]] = {"A": [], "B": []}
                round_consumer: Dict[str, List[float]] = {"A": [], "B": []}
                round_wall: Dict[str, List[float]] = {"A": [], "B": []}
                for variant in ("A", "B", "B", "A"):
                    report = run_slow(
                        binaries[variant],
                        slow_fixture,
                        options.slow_us,
                        slow_text_bytes,
                        slow_barriers,
                    )
                    delivered = int(report["frames"])
                    consumer_per_orig = report["consumer_nanoseconds"] / slow_orig_frames
                    wall_per_orig = report["nanoseconds"] / slow_orig_frames
                    round_delivered[variant].append(delivered)
                    round_consumer[variant].append(consumer_per_orig)
                    round_wall[variant].append(wall_per_orig)
                    slow_delivered[variant].append(delivered)
                    slow_merge_ratio[variant].append(slow_orig_frames / delivered)
                    slow_consumer_ns[variant].append(consumer_per_orig)
                    slow_wall_ns[variant].append(wall_per_orig)
                c_ratio = statistics.mean(round_consumer["B"]) / statistics.mean(round_consumer["A"])
                w_ratio = statistics.mean(round_wall["B"]) / statistics.mean(round_wall["A"])
                slow_consumer_ba.append(c_ratio)
                slow_wall_ba.append(w_ratio)
                print(
                    f"round {round_index + 1} slow({options.slow_us}us): "
                    f"A {statistics.mean(round_delivered['A']):,.0f} frames "
                    f"({slow_orig_frames / statistics.mean(round_delivered['A']):.2f}x, "
                    f"consumer {statistics.mean(round_consumer['A']):,.0f} ns/orig), "
                    f"B {statistics.mean(round_delivered['B']):,.0f} frames "
                    f"({slow_orig_frames / statistics.mean(round_delivered['B']):.2f}x, "
                    f"consumer {statistics.mean(round_consumer['B']):,.0f} ns/orig), "
                    f"consumer B/A {c_ratio:.3f}, wall B/A {w_ratio:.3f}",
                    flush=True,
                )

        print()
        print(f"A = {options.base}, B = working tree; ns per frame, {options.rounds} rounds of A B B A")
        for name in fixtures:
            a, b = samples[name]["A"], samples[name]["B"]
            print(f"{name:5}  A median {statistics.median(a):,.0f} min {min(a):,.0f}  "
                  f"B median {statistics.median(b):,.0f} min {min(b):,.0f}  "
                  f"B/A per round median {statistics.median(ratios[name]):.3f} "
                  f"(range {min(ratios[name]):.3f}-{max(ratios[name]):.3f})")
        if not options.skip_slow:
            print()
            print(
                f"slow ({slow_orig_frames:,} original frames = {SLOW_BURSTS}x({SLOW_DELTAS_PER_BURST} deltas + 1 barrier), "
                f"{options.slow_us} us/delivered-frame consumer work):"
            )
            print(
                f"  frames delivered:          A median {statistics.median(slow_delivered['A']):,.0f}  "
                f"B median {statistics.median(slow_delivered['B']):,.0f}"
            )
            print(
                f"  merge ratio (orig/deliv):  A median {statistics.median(slow_merge_ratio['A']):.2f}x  "
                f"B median {statistics.median(slow_merge_ratio['B']):.2f}x"
            )
            print(
                f"  consumer ns / orig frame:  A median {statistics.median(slow_consumer_ns['A']):,.0f}  "
                f"B median {statistics.median(slow_consumer_ns['B']):,.0f}  "
                f"B/A median {statistics.median(slow_consumer_ba):.3f} "
                f"(range {min(slow_consumer_ba):.3f}-{max(slow_consumer_ba):.3f})"
            )
            print(
                f"  wall ns / orig frame:      A median {statistics.median(slow_wall_ns['A']):,.0f}  "
                f"B median {statistics.median(slow_wall_ns['B']):,.0f}  "
                f"B/A median {statistics.median(slow_wall_ba):.3f} "
                f"(range {min(slow_wall_ba):.3f}-{max(slow_wall_ba):.3f})"
            )
    finally:
        shutil.rmtree(temp, ignore_errors=True)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
