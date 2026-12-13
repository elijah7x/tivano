#!/usr/bin/env python3
"""Offline benchmark for Tivano library decode, startup sequence, save encode,
and ThreadSearchIndex.syncLibrary stat costs.

Compiles scripts/perf/LibraryCodecBench.swift together with the real Tivano/Core and
Tivano/Services/Store Swift sources using `swiftc -O -wmo` into a temporary directory,
then runs against `--library-dir <dir>` strictly read-only or creates isolated
temporary capture roots for `--synthetic`. Never writes, renames, or
deletes anything in `--library-dir` or the repository.
"""
from __future__ import annotations

import argparse
import os
from pathlib import Path
import platform
import stat
import subprocess
import sys
import tempfile

ROOT = Path(__file__).resolve().parents[2]
SCRIPT_DIR = Path(__file__).resolve().parent
BENCH_SWIFT = SCRIPT_DIR / "LibraryCodecBench.swift"
SHIMS_SWIFT = SCRIPT_DIR / "LibraryCodecShims.swift"


def resolve_toolchain() -> tuple[str, str, str]:
    try:
        swiftc = subprocess.check_output(
            ["xcrun", "--find", "swiftc"],
            text=True,
            timeout=30,
        ).strip()
        sdk = subprocess.check_output(
            ["xcrun", "--sdk", "macosx", "--show-sdk-path"],
            text=True,
            timeout=30,
        ).strip()
    except (OSError, subprocess.SubprocessError) as exc:
        raise RuntimeError(f"failed to resolve swiftc / macOS SDK via xcrun: {exc}") from exc

    arch = platform.machine().strip()
    if not swiftc or not sdk or not arch:
        raise RuntimeError("failed to resolve swiftc, macOS SDK, or host architecture")
    return swiftc, sdk, arch


def collect_sources() -> list[str]:
    core_dir = ROOT / "Tivano" / "Core"
    if not core_dir.is_dir():
        raise RuntimeError(f"missing core source directory: {core_dir}")
    files = [str(p) for p in sorted(core_dir.rglob("*.swift")) if p.is_file()]
    if not files:
        raise RuntimeError(f"no Swift sources found under {core_dir}")

    store_files = [
        ROOT / "Tivano" / "Services" / "Store" / "Storage.swift",
        ROOT / "Tivano" / "Services" / "Store" / "LibraryPartitionStore.swift",
        ROOT / "Tivano" / "Services" / "Store" / "HydraReportStore.swift",
        ROOT / "Tivano" / "Services" / "Store" / "ControlHistoryReader.swift",
        ROOT / "Tivano" / "Services" / "Store" / "ThreadSearchIndex.swift",
        ROOT / "Tivano" / "Services" / "Store" / "DocumentPrefetch.swift",
    ]
    for path in store_files:
        if not path.is_file():
            raise RuntimeError(f"missing required store source file: {path}")
        files.append(str(path))

    if not BENCH_SWIFT.is_file():
        raise RuntimeError(f"missing benchmark harness source file: {BENCH_SWIFT}")
    files.append(str(BENCH_SWIFT))

    if SHIMS_SWIFT.is_file():
        files.append(str(SHIMS_SWIFT))

    return files


def validate_library_dir(raw_arg: str) -> Path:
    if not raw_arg or not raw_arg.strip():
        raise ValueError("--library-dir must not be empty")
    raw = Path(raw_arg).expanduser()
    try:
        st = os.stat(raw)
    except OSError as exc:
        raise ValueError(f"--library-dir does not exist or cannot be inspected: {raw}") from exc
    if not stat.S_ISDIR(st.st_mode):
        raise ValueError(f"--library-dir is not a directory: {raw}")
    if not os.access(raw, os.R_OK | os.X_OK):
        raise ValueError(f"--library-dir is not readable: {raw}")

    resolved = raw.resolve(strict=True)
    hot_file = resolved / "library.json"
    try:
        hot_st = os.stat(hot_file)
    except OSError as exc:
        raise ValueError(f"missing required library.json in {resolved}") from exc
    if not stat.S_ISREG(hot_st.st_mode):
        raise ValueError(f"library.json is not a regular file: {hot_file}")
    if not os.access(hot_file, os.R_OK):
        raise ValueError(f"library.json is not readable: {hot_file}")

    return resolved


def parse_args(argv: list[str] | None = None) -> argparse.Namespace:
    parser = argparse.ArgumentParser(
        description=(
            "Compile and run Tivano's offline, read-only library codec benchmark "
            "(startup decode, save encode, and ThreadSearchIndex.syncLibrary stat pass)."
        )
    )
    mode = parser.add_mutually_exclusive_group(required=True)
    mode.add_argument("--synthetic", action="store_true",
                      help="Measure saves and startup with 2,000 and 5,000 threads in fresh temporary roots.")
    mode.add_argument(
        "--library-dir",
        metavar="DIR",
        help="Path to a read-only copy of a Tivano library directory containing library.json.",
    )
    parser.add_argument(
        "--runs",
        type=int,
        default=15,
        metavar="N",
        help="Number of measured iterations per step after 1 warm-up run (default: 15).",
    )
    args = parser.parse_args(argv)
    if args.runs < 1:
        parser.error("--runs must be >= 1")
    return args


def main(argv: list[str] | None = None) -> int:
    args = parse_args(argv)
    try:
        library_dir = None if args.synthetic else validate_library_dir(args.library_dir)
    except ValueError as exc:
        print(f"FAIL: {exc}", file=sys.stderr)
        return 2

    try:
        swiftc, sdk, arch = resolve_toolchain()
        sources = collect_sources()
    except RuntimeError as exc:
        print(f"FAIL: {exc}", file=sys.stderr)
        return 1

    with tempfile.TemporaryDirectory(prefix="tivano-library-codec-bench-") as tmp:
        tmp_root = Path(tmp).resolve()
        binary = tmp_root / "library-codec-bench"
        module_cache = tmp_root / "ModuleCache"
        module_cache.mkdir()

        compile_cmd = [
            swiftc,
            "-O",
            "-wmo",
            *(["-D", "DEBUG"] if args.synthetic else []),
            "-parse-as-library",
            "-swift-version", "6",
            "-enable-upcoming-feature", "InferIsolatedConformances",
            "-enable-upcoming-feature", "NonisolatedNonsendingByDefault",
            "-sdk", sdk,
            "-target", f"{arch}-apple-macosx15.0",
            "-module-name", "LibraryCodecBench",
            "-module-cache-path", str(module_cache),
            "-lsqlite3",
            *sources,
            "-o", str(binary),
        ]
        try:
            compiled = subprocess.run(
                compile_cmd,
                cwd=ROOT,
                capture_output=True,
                text=True,
                timeout=300,
            )
        except subprocess.TimeoutExpired:
            print("FAIL: swiftc -O -wmo compilation timed out after 300s", file=sys.stderr)
            return 1
        if compiled.returncode != 0:
            if compiled.stdout:
                print(compiled.stdout, file=sys.stderr, end="" if compiled.stdout.endswith("\n") else "\n")
            if compiled.stderr:
                print(compiled.stderr, file=sys.stderr, end="" if compiled.stderr.endswith("\n") else "\n")
            print(f"FAIL: swiftc -O -wmo compilation failed (exit {compiled.returncode})", file=sys.stderr)
            return 1

        try:
            if args.synthetic:
                for size in (2000, 5000):
                    run = subprocess.run(
                        [str(binary), "--synthetic", str(size), "--runs", str(args.runs),
                         "--website-captures", str(tmp_root / str(size))], cwd=tmp_root, timeout=600)
                    if run.returncode:
                        return run.returncode
                return 0
            run = subprocess.run(
                [str(binary), "--library-dir", str(library_dir), "--runs", str(args.runs)],
                cwd=tmp_root,
                timeout=600,
            )
        except subprocess.TimeoutExpired:
            print("FAIL: benchmark execution timed out after 600s", file=sys.stderr)
            return 1
        return run.returncode


if __name__ == "__main__":
    raise SystemExit(main())
