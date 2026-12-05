#!/usr/bin/env python3
"""Offline A/B microbenchmark for composer per-keystroke serialization and attachment count.

Compiles the real FileMentions.swift and FileMentionText.swift with ComposerSerializeBench.swift
using `xcrun swiftc -O -wmo` into a temporary directory, then runs alternating old, new, old, new
rounds (at least two rounds per size) across 1k/10k/50k/200k-character drafts with 0/10/50 mention
attachments to compare the old model (2x serialized + UTF-16 scan) side by side with the new one
(1x memoized serialized + attribute-run count + cached compare).
"""
from __future__ import annotations

import argparse
import json
import os
from pathlib import Path
import platform
import subprocess
import sys
import tempfile
from typing import Any, Dict, List, Optional, Sequence

sys.dont_write_bytecode = True

ROOT = Path(__file__).resolve().parents[2]
SOURCES = (
    ROOT / "Tivano/Core/Support/FileMentions.swift",
    ROOT / "Tivano/App/Views/Composer/FileMentionText.swift",
    ROOT / "scripts/perf/ComposerSerializeBench.swift",
)


def fail(message: str) -> None:
    print(f"FAIL: {message}", file=sys.stderr)
    raise SystemExit(1)


def format_size(target_chars: int) -> str:
    if target_chars % 1000 == 0:
        return f"{target_chars // 1000}k"
    return str(target_chars)


def print_table(headers: Sequence[str], rows: List[List[str]]) -> None:
    widths = [len(h) for h in headers]
    for r in rows:
        for i, cell in enumerate(r):
            if len(cell) > widths[i]:
                widths[i] = len(cell)

    def fmt(cells: Sequence[str]) -> str:
        return "  ".join(cell.rjust(widths[i]) for i, cell in enumerate(cells))

    print(fmt(headers))
    print("  ".join("-" * w for w in widths))
    for r in rows:
        print(fmt(r))


def print_report(report: Dict[str, Any]) -> None:
    ser_calls = int(report["serializeCallsPerKeystroke"])
    scan_calls = int(report["utf16ScansPerKeystroke"])
    ime_ser_calls = int(report["serializeCallsPerIMEKeystroke"])
    new_ser_calls = int(report["newSerializeCallsPerKeystroke"])
    new_attr_calls = int(report["newAttributeScansPerKeystroke"])
    new_cmp_calls = int(report["newCachedComparesPerKeystroke"])
    rounds = int(report["rounds"])
    schedule = ", ".join(str(step) for step in report["roundSchedule"])
    cases: List[Dict[str, Any]] = report["cases"]

    print(
        "Composer per-keystroke serialization & attachment count A/B benchmark "
        "(swiftc -O -wmo, real FileMentionText.swift)"
    )
    print(
        f"Old model = {ser_calls}x serialized + {scan_calls}x UTF-16 scan; "
        f"New model = {new_ser_calls}x serialized + {new_attr_calls}x attribute-run count "
        f"+ {new_cmp_calls}x cached compare"
    )
    print(
        f"Alternating schedule: {schedule} ({rounds} rounds/case); "
        f"IME implied = {ime_ser_calls}x serialized + {scan_calls}x UTF-16 scan"
    )
    print()

    headers = (
        "Draft",
        "Mentions",
        "Storage",
        "Samples",
        "Ser p50 (us)",
        "Ser p95 (us)",
        "Scan p50 (us)",
        "Scan p95 (us)",
        "Key p50 (us)",
        "Key p95 (us)",
        "IME p50 (us)",
        "IME p95 (us)",
        "Attr p50 (us)",
        "Cmp p50 (us)",
        "Old p50 (us)",
        "Old p95 (us)",
        "New p50 (us)",
        "New p95 (us)",
        "Delta p50",
        "Speedup",
    )
    rows: List[List[str]] = []
    for row in cases:
        rows.append([
            format_size(int(row["targetChars"])),
            str(int(row["mentionCount"])),
            str(int(row["storageUTF16"])),
            str(int(row["samples"])),
            f"{float(row['serializeMedianUs']):.1f}",
            f"{float(row['serializeP95Us']):.1f}",
            f"{float(row['utf16ScanMedianUs']):.1f}",
            f"{float(row['utf16ScanP95Us']):.1f}",
            f"{float(row['impliedKeystrokeMedianUs']):.1f}",
            f"{float(row['impliedKeystrokeP95Us']):.1f}",
            f"{float(row['impliedIMEKeystrokeMedianUs']):.1f}",
            f"{float(row['impliedIMEKeystrokeP95Us']):.1f}",
            f"{float(row['attrScanMedianUs']):.1f}",
            f"{float(row['cachedCompareMedianUs']):.1f}",
            f"{float(row['oldModelMedianUs']):.1f}",
            f"{float(row['oldModelP95Us']):.1f}",
            f"{float(row['newModelMedianUs']):.1f}",
            f"{float(row['newModelP95Us']):.1f}",
            f"{float(row['deltaMedianPct']):+.1f}%",
            f"{float(row['speedupMedianRatio']):.2f}x",
        ])

    print_table(headers, rows)

    if cases and cases[0].get("roundResults"):
        print()
        print("Per-round medians (us, alternating old -> new each round):")
        round_headers: List[str] = ["Draft", "Mentions", "Per-Round"]
        for r_idx in range(1, rounds + 1):
            round_headers.append(f"R{r_idx} Old p50")
            round_headers.append(f"R{r_idx} New p50")
        round_rows: List[List[str]] = []
        for row in cases:
            cells = [
                format_size(int(row["targetChars"])),
                str(int(row["mentionCount"])),
                str(int(row["samplesPerRound"])),
            ]
            for r_entry in row["roundResults"]:
                cells.append(f"{float(r_entry['oldMedianUs']):.1f}")
                cells.append(f"{float(r_entry['newMedianUs']):.1f}")
            round_rows.append(cells)
        print_table(round_headers, round_rows)

    print()
    print(f"Sink checksum: {report['checksum']} (non-zero verification against DCE)")


def main(argv: Optional[List[str]] = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--json", action="store_true", help="emit raw JSON report")
    parser.add_argument(
        "--samples",
        type=int,
        default=None,
        help="override per-case sample count (positive integer)",
    )
    parser.add_argument(
        "--rounds",
        type=int,
        default=None,
        help="override alternating old/new round count (integer >= 2)",
    )
    args = parser.parse_args(argv)

    if platform.system() != "Darwin":
        fail("requires macOS with xcrun swiftc")
    if args.samples is not None and args.samples <= 0:
        fail("--samples must be a positive integer")
    if args.rounds is not None and args.rounds < 2:
        fail("--rounds must be an integer >= 2")

    for source in SOURCES:
        if not source.is_file():
            fail(f"missing source file: {source.relative_to(ROOT)}")

    with tempfile.TemporaryDirectory(prefix="tivano-composer-serialize-bench-") as temp:
        work = Path(temp)
        binary = work / "composer_serialize_bench"
        module_cache = work / "ModuleCache"

        build_cmd = [
            "xcrun",
            "swiftc",
            "-O",
            "-wmo",
            "-swift-version",
            "6",
            "-parse-as-library",
            "-module-cache-path",
            str(module_cache),
            *(str(source) for source in SOURCES),
            "-o",
            str(binary),
        ]
        try:
            build = subprocess.run(
                build_cmd,
                capture_output=True,
                text=True,
                timeout=180,
            )
        except (OSError, subprocess.SubprocessError) as error:
            fail(f"failed to invoke swiftc: {error}")
        if build.returncode != 0:
            detail = (build.stderr or build.stdout).strip()
            fail(f"failed to compile benchmark (exit {build.returncode}):\n{detail}")

        run_cmd = [str(binary), "--json"]
        if args.samples is not None:
            run_cmd.extend(["--samples", str(args.samples)])
        if args.rounds is not None:
            run_cmd.extend(["--rounds", str(args.rounds)])

        env = dict(os.environ, TMPDIR=str(work))
        try:
            run = subprocess.run(
                run_cmd,
                env=env,
                capture_output=True,
                text=True,
                timeout=180,
            )
        except (OSError, subprocess.SubprocessError) as error:
            fail(f"failed to execute benchmark binary: {error}")
        if run.returncode != 0:
            detail = (run.stderr or run.stdout).strip()
            fail(f"benchmark binary failed (exit {run.returncode}):\n{detail}")

    try:
        report = json.loads(run.stdout)
    except json.JSONDecodeError as error:
        fail(f"benchmark printed invalid JSON ({error}):\n{run.stdout}")

    if args.json:
        print(json.dumps(report, indent=2))
    else:
        print_report(report)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
