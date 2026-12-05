#!/usr/bin/env python3
"""Offline A/B benchmark for agent output throughput through `StdioProcess.messages`.

Builds scripts/perf/StdioStreamBench.swift twice with `xcrun swiftc -O -wmo`: against
StdioProcess.swift, StdioFramer.swift and JSONValue.swift at a Git ref (A, default HEAD) and
in the working tree (B). Each binary replays the same generated fixtures through `/bin/cat`
and reads every frame. Rounds alternate A, B, B, A so drift in machine load falls on both.

Fixtures (temporary, deterministic): `small`, 400,000 streaming-text notifications of about
200 bytes; `large`, 20,000 tool-output notifications of about 4 KB. Nothing outside the
temporary directory is read or written, apart from the three sources and `git show`.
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
from typing import Dict, List

sys.dont_write_bytecode = True

ROOT = Path(__file__).resolve().parents[2]
SOURCES = ("StdioProcess.swift", "StdioFramer.swift", "JSONValue.swift")
SUPPORT = "Tivano/Core/Support"
HARNESS = ROOT / "scripts/perf/StdioStreamBench.swift"
# The framer's one localized error string is all the sources need from the app.
SHIMS = "enum AppText { static func localized(_ text: String) -> String { text } }\n"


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


def build(variant: Path, sources: Dict[str, str]) -> Path:
    variant.mkdir()
    for name, text in sources.items():
        (variant / name).write_text(text, encoding="utf-8")
    (variant / "Shims.swift").write_text(SHIMS, encoding="utf-8")
    binary = variant / "bench"
    command = ["xcrun", "swiftc", "-O", "-wmo", "-swift-version", "6", "-parse-as-library",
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


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--base", default="HEAD", help="Git ref for variant A (default: HEAD)")
    parser.add_argument("--rounds", type=int, default=5, help="A, B, B, A rounds per fixture (default: 5)")
    options = parser.parse_args()
    if options.rounds < 2:
        fail("use at least 2 rounds")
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

    temp = Path(tempfile.mkdtemp(prefix="tivano-stdio-stream-bench-"))
    try:
        fixtures = write_fixtures(temp)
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
        print()
        print(f"A = {options.base}, B = working tree; ns per frame, {options.rounds} rounds of A B B A")
        for name in fixtures:
            a, b = samples[name]["A"], samples[name]["B"]
            print(f"{name:5}  A median {statistics.median(a):,.0f} min {min(a):,.0f}  "
                  f"B median {statistics.median(b):,.0f} min {min(b):,.0f}  "
                  f"B/A per round median {statistics.median(ratios[name]):.3f} "
                  f"(range {min(ratios[name]):.3f}-{max(ratios[name]):.3f})")
    finally:
        shutil.rmtree(temp, ignore_errors=True)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
