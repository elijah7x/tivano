"""Support utilities for scripts/perf/hydra_scale_bench.py.

Wraps (without modifying) scripts/blackbox_replay modules for isolated bundle
validation, replay handshake/canary checks, local control driving, and persisted
library/thread inspection. Python 3.9 stdlib only.
"""
from __future__ import annotations

import bisect
from datetime import datetime, timezone
import hashlib
import json
import math
import os
from pathlib import Path
import re
import resource
import shlex
import shutil
import signal
import subprocess
import sys
import threading
import time
from typing import Any, Callable, Dict, List, Optional, Sequence, Set, Tuple
import uuid


SCRIPTS_DIR = Path(__file__).resolve().parents[1]
REPO_ROOT = SCRIPTS_DIR.parent
if str(SCRIPTS_DIR) not in sys.path:
    sys.path.insert(0, str(SCRIPTS_DIR))

from blackbox_replay.assertions import _load_disk_turns_and_items
from blackbox_replay.bundle import (
    _app_binaries,
    _executable_payload_bytes,
    _validate_dev_app_reason,
)
from blackbox_replay.common import (
    _clean_git_env,
    _decode_content,
    _now_iso,
    _parse_json_object,
    _unwrap_enum_payload,
)
from blackbox_replay.runner import AppRunner, ControlCLI


MIB = 1024 * 1024
GIB = 1024 * 1024 * 1024

OWNER_MAX_STALL_GE_100MS = 0
OWNER_P99_LATENCY_MS = 33.0
OWNER_PEAK_FOOTPRINT_BYTES = 2 * GIB
OWNER_SETTLED_DELTA_BYTES = 300 * MIB
OWNER_ADMITTED_START_P95_S = 10.0

SWITCH_ATTRIBUTION_SECONDS = 1.0
_STALL_PHASES: Tuple[str, ...] = ("overall", "idle", "active", "settle", "other")
_STALL_CLASSES: Tuple[str, ...] = ("switch", "background")

HEAD_PROVIDER_BINARY_NAMES: Dict[str, str] = {
    "codex": "codex",
    "claude": "claude",
    "antigravity": "agy",
    "kimi": "kimi",
}

HEAD_PROVIDER_PROTOCOLS: Dict[str, str] = {
    "codex": "codex",
    "claude": "claude",
    "antigravity": "acp",
    "kimi": "acp",
}

HEAD_PROVIDER_CHOICES: Tuple[str, ...] = tuple(
    sorted(set(HEAD_PROVIDER_BINARY_NAMES.keys()) | {"tivanoCode"})
)
TIVANO_CODE_SCALE_ENDPOINT_ID = "scale"
TIVANO_CODE_SCALE_MODEL_ID = "scale-1"
TIVANO_CODE_SCALE_MODEL_REF = f"{TIVANO_CODE_SCALE_ENDPOINT_ID}/{TIVANO_CODE_SCALE_MODEL_ID}"
TIVANO_CODE_RUNTIME_NAME = "tivano-code-runtime"
_COMPARABLE_SHAPE_KEYS: Tuple[str, ...] = (
    "leads",
    "heads",
    "rate",
    "duration",
    "tool_every",
    "tool_lines",
    "writers",
)

_TEAM_ID_RE = re.compile(r"^\s*DEVELOPMENT_TEAM\s*=\s*([A-Z0-9]{10})\s*$", re.MULTILINE)
_FRAC_SEC_RE = re.compile(r"\.(\d+)")
_EMFILE_RE = re.compile(r"too many open files|\bemfile\b|errno\s*=\s*24", re.IGNORECASE)
_HTTP_503_RE = re.compile(
    r"(?:http(?:/[0-9.]+)?|status(?:\s*code)?|code|error|returned|response)[\s:=]+503\b"
    r"|\b503\s+service\s+unavailable\b"
    r"|\bservice\s+unavailable\b",
    re.IGNORECASE,
)
_TIMEOUT_RE = re.compile(r"timed?\s*out|\btimeout\b|deadline exceeded|\bstalled\b", re.IGNORECASE)
_VM_PAGE_SIZE_RE = re.compile(r"page size of (\d+) bytes")
_VM_STAT_LINE_RE = re.compile(r"^([^:]+):\s+(\d+)\.")


# ---------------------------------------------------------------------------
# Timestamp and statistics helpers
# ---------------------------------------------------------------------------


def parse_iso_timestamp(value: Any) -> Optional[float]:
    """Parses ISO-8601 UTC strings (Python 3.9 safe) or numeric Unix timestamps."""
    if value is None:
        return None
    if isinstance(value, (int, float)):
        return float(value)
    if not isinstance(value, str):
        return None
    text = value.strip()
    if not text:
        return None
    if text.endswith("Z"):
        text = text[:-1] + "+00:00"
    text = _FRAC_SEC_RE.sub(lambda m: "." + (m.group(1) + "000000")[:6], text, count=1)
    try:
        dt = datetime.fromisoformat(text)
    except ValueError:
        return None
    if dt.tzinfo is None:
        dt = dt.replace(tzinfo=timezone.utc)
    return dt.timestamp()


def percentile(values: Sequence[float], q: float) -> Optional[float]:
    if not values:
        return None
    ordered = sorted(float(v) for v in values)
    if len(ordered) == 1:
        return ordered[0]
    pos = max(0.0, min(1.0, q)) * (len(ordered) - 1)
    lo = int(math.floor(pos))
    hi = int(math.ceil(pos))
    if lo == hi:
        return ordered[lo]
    frac = pos - lo
    return ordered[lo] + (ordered[hi] - ordered[lo]) * frac


def median(values: Sequence[float]) -> Optional[float]:
    return percentile(values, 0.5)


def histogram_percentile(
    fine: Sequence[int],
    coarse: Sequence[int],
    fine_bucket_ms: float,
    coarse_bounds_ms: Sequence[float],
    max_ms: float,
    q: float,
) -> Optional[float]:
    """Computes an interpolated percentile from ScaleProbe's fine + coarse buckets."""
    total = sum(int(x) for x in fine) + sum(int(x) for x in coarse)
    if total <= 0:
        return None
    target = max(0.0, min(1.0, q)) * total
    cumulative = 0
    fine_limit = len(fine) * fine_bucket_ms

    for idx, raw_count in enumerate(fine):
        count = int(raw_count)
        if count <= 0:
            continue
        if cumulative + count >= target:
            lo = idx * fine_bucket_ms
            hi = (idx + 1) * fine_bucket_ms
            frac = max(0.0, min(1.0, (target - cumulative) / float(count)))
            return min(max_ms, lo + (hi - lo) * frac)
        cumulative += count

    prev_bound = fine_limit
    for idx, raw_count in enumerate(coarse):
        count = int(raw_count)
        upper = float(coarse_bounds_ms[idx]) if idx < len(coarse_bounds_ms) else max(max_ms, prev_bound)
        if count > 0 and cumulative + count >= target:
            lo = prev_bound
            hi = max(lo, min(upper, max_ms) if idx == len(coarse) - 1 else upper)
            frac = max(0.0, min(1.0, (target - cumulative) / float(count)))
            return min(max_ms, lo + (hi - lo) * frac)
        cumulative += count
        prev_bound = upper

    return max_ms


def format_mib(num_bytes: Optional[float]) -> str:
    if num_bytes is None:
        return "n/a"
    return f"{num_bytes / MIB:.1f} MiB"


def format_ms(value: Optional[float]) -> str:
    if value is None:
        return "n/a"
    return f"{value:.2f} ms"


def format_sec(value: Optional[float]) -> str:
    if value is None:
        return "n/a"
    return f"{value:.2f} s"


# ---------------------------------------------------------------------------
# Build & signing (reusing replay validation + Developer ID signing rules)
# ---------------------------------------------------------------------------


def resolve_team_id(source_dir: Path) -> str:
    xcconfig = source_dir / "config" / "dev.xcconfig"
    if not xcconfig.is_file():
        raise RuntimeError(f"Missing config/dev.xcconfig in source tree: {source_dir}")
    match = _TEAM_ID_RE.search(xcconfig.read_text(encoding="utf-8"))
    if not match:
        raise RuntimeError(f"Expected 10-character DEVELOPMENT_TEAM in {xcconfig}")
    return match.group(1)


def resolve_signing_identity(source_dir: Path) -> Tuple[str, str]:
    team_id = resolve_team_id(source_dir)
    proc = subprocess.run(
        ["security", "find-identity", "-v", "-p", "codesigning"],
        stdin=subprocess.DEVNULL,
        capture_output=True,
        text=True,
        timeout=30,
    )
    if proc.returncode != 0:
        raise RuntimeError(
            f"security find-identity failed (rc={proc.returncode}): {proc.stderr.strip()}"
        )
    pattern = re.compile(
        r'^\s*\d+\)\s+([0-9A-F]{40})\s+"Developer ID Application: .*\('
        + re.escape(team_id)
        + r'\)"'
    )
    hashes: List[str] = []
    for line in proc.stdout.splitlines():
        match = pattern.match(line)
        if match:
            hashes.append(match.group(1))
    # One certificate can be listed once per keychain in the search list; what must be
    # unambiguous is the identity itself, not how many keychains hold it.
    unique = sorted(set(hashes))
    if len(unique) != 1:
        raise RuntimeError(
            f"Expected exactly 1 usable Developer ID Application identity for team {team_id}; "
            f"found {len(unique)}"
        )
    return team_id, unique[0]


def verify_dev_bundle(
    app_bundle: Path,
    team_id: str,
    *,
    require_probe: bool = True,
    require_window: bool = False,
    require_tivano_code_runtime: bool = False,
) -> Tuple[Path, Path]:
    reason = _validate_dev_app_reason(app_bundle)
    if reason is not None:
        raise RuntimeError(f"App bundle rejected ({reason}): {app_bundle}")

    app_exec, cli_exec = _app_binaries(app_bundle)
    if require_tivano_code_runtime:
        override = os.environ.get("TIVANO_CODE_RUNTIME", "").strip()
        override_ok = (
            override.startswith("/")
            and Path(override).is_file()
            and os.access(override, os.X_OK)
        )
        bundled_runtime = app_bundle / "Contents" / "Helpers" / TIVANO_CODE_RUNTIME_NAME
        bundled_ok = bundled_runtime.is_file() and os.access(str(bundled_runtime), os.X_OK)
        if not (override_ok or bundled_ok):
            raise RuntimeError(
                f"Tivano Code runtime is missing: {bundled_runtime} is not executable "
                "(and TIVANO_CODE_RUNTIME is unset). Embed tivano-code-runtime in the app "
                "bundle or point TIVANO_CODE_RUNTIME at it."
            )

    if require_probe or require_window:
        app_bytes, app_err = _executable_payload_bytes(app_exec)
        if app_err is not None:
            raise RuntimeError(f"Failed inspecting app payload ({app_err}): {app_exec}")
        if require_probe and b"TIVANO_SCALE_PROBE_OUTPUT" not in app_bytes:
            raise RuntimeError(
                f"App binary lacks TIVANO_SCALE_PROBE_OUTPUT marker ({app_bundle}). "
                "Apply the minimal ScaleProbe baseline patch (Tivano/App/Captures/ScaleProbe.swift "
                "and the ScaleProbe hooks in Tivano/App/AppDelegate.swift) "
                "or pass --allow-missing-probe."
            )
        if require_window and b"TIVANO_SCALE_WINDOW" not in app_bytes:
            raise RuntimeError(
                f"App binary lacks TIVANO_SCALE_WINDOW marker ({app_bundle}). "
                "Update ScaleProbe.swift and AppDelegate.swift with windowed scale-run support "
                "or pass --headless."
            )

    requirement = (
        "anchor apple generic and "
        "certificate 1[field.1.2.840.113635.100.6.2.6] and "
        "certificate leaf[field.1.2.840.113635.100.6.1.13] and "
        f'certificate leaf[subject.OU] = "{team_id}" and '
        'identifier "dev.tivano.Tivano.dev"'
    )
    verify = subprocess.run(
        ["codesign", "--verify", "--deep", "--strict", f"-R={requirement}", str(app_bundle)],
        stdin=subprocess.DEVNULL,
        capture_output=True,
        text=True,
        timeout=60,
    )
    if verify.returncode != 0:
        raise RuntimeError(
            f"Developer ID codesign verification failed for {app_bundle} (rc={verify.returncode}): "
            f"{verify.stderr.strip() or verify.stdout.strip()}"
        )

    details = subprocess.run(
        ["codesign", "-dv", "--verbose=4", str(app_bundle)],
        stdin=subprocess.DEVNULL,
        capture_output=True,
        text=True,
        timeout=30,
    )
    combined = (details.stdout or "") + "\n" + (details.stderr or "")
    lines = [line.strip() for line in combined.splitlines()]
    if f"TeamIdentifier={team_id}" not in lines:
        raise RuntimeError(f"Expected TeamIdentifier={team_id} in codesign details for {app_bundle}")
    if not any(re.search(r"flags=.*runtime", line) for line in lines):
        raise RuntimeError(f"Expected hardened runtime flag in codesign details for {app_bundle}")
    if not any("Timestamp=" in line for line in lines):
        raise RuntimeError(f"Expected secure Timestamp= in codesign details for {app_bundle}")

    return app_exec, cli_exec


def build_optimized_dev_app(
    source_dir: Path,
    build_root: Path,
    *,
    require_probe: bool = True,
    require_window: bool = False,
    require_tivano_code_runtime: bool = False,
) -> Tuple[Path, Path, Path, Dict[str, Any]]:
    source_dir = source_dir.expanduser().resolve()
    team_id, identity_hash = resolve_signing_identity(source_dir)

    xcodeproj = source_dir / "Tivano.xcodeproj"
    if not xcodeproj.is_dir():
        gen_script = source_dir / "scripts" / "xcodegen_generate.py"
        if gen_script.is_file() and shutil.which("xcodegen"):
            subprocess.run(
                [sys.executable, str(gen_script)],
                cwd=source_dir,
                stdin=subprocess.DEVNULL,
                check=True,
                timeout=180,
            )
        else:
            raise RuntimeError(f"Missing Tivano.xcodeproj in {source_dir} and xcodegen is unavailable")

    derived_dir = build_root / "derived"
    derived_dir.mkdir(parents=True, exist_ok=True)
    build_log = build_root / "xcodebuild-scale.log"

    cmd = [
        "xcodebuild",
        "-project",
        "Tivano.xcodeproj",
        "-scheme",
        "Tivano",
        "-configuration",
        "Debug",
        "-destination",
        "platform=macOS",
        "-derivedDataPath",
        str(derived_dir),
        "-skipPackagePluginValidation",
        "-skipMacroValidation",
        "SWIFT_OPTIMIZATION_LEVEL=-O",
        "SWIFT_COMPILATION_MODE=wholemodule",
        "CODE_SIGN_STYLE=Manual",
        f"CODE_SIGN_IDENTITY={identity_hash}",
        f"DEVELOPMENT_TEAM={team_id}",
        "ENABLE_HARDENED_RUNTIME=YES",
        "OTHER_CODE_SIGN_FLAGS=--timestamp",
        "build",
    ]
    print(f"==> Building optimized Debug Tivano Dev.app from {source_dir} into {derived_dir}", flush=True)
    t0 = time.monotonic()
    with build_log.open("w", encoding="utf-8") as log_handle:
        res = subprocess.run(
            cmd,
            cwd=source_dir,
            stdin=subprocess.DEVNULL,
            stdout=log_handle,
            stderr=subprocess.STDOUT,
            timeout=3600,
        )
    build_seconds = time.monotonic() - t0
    if res.returncode != 0:
        tail = ""
        hint = ""
        try:
            log_text = build_log.read_text(encoding="utf-8", errors="replace")
            if "User interaction is not allowed" in log_text:
                hint = (
                    "\nHint: codesign hit 'User interaction is not allowed' on the login keychain; "
                    "run this benchmark inside the build host's logged-in GUI session (e.g. Rex terminal) "
                    "rather than a plain SSH session."
                )
            lines = log_text.splitlines()
            interesting = [line for line in lines if "error:" in line or "BUILD FAILED" in line][-25:]
            tail = "\n".join(interesting or lines[-25:])
        except OSError:
            pass
        raise RuntimeError(
            f"xcodebuild optimized Debug failed (exit {res.returncode}) after {build_seconds:.1f}s; "
            f"see {build_log}{hint}\n{tail}"
        )

    app_bundle = derived_dir / "Build" / "Products" / "Debug" / "Tivano Dev.app"
    app_exec, cli_exec = verify_dev_bundle(
        app_bundle,
        team_id,
        require_probe=require_probe,
        require_window=require_window,
        require_tivano_code_runtime=require_tivano_code_runtime,
    )
    meta = {
        "mode": "built",
        "source_dir": str(source_dir),
        "derived_dir": str(derived_dir),
        "build_log": str(build_log),
        "build_seconds": round(build_seconds, 2),
        "team_id": team_id,
        "optimization": "SWIFT_OPTIMIZATION_LEVEL=-O SWIFT_COMPILATION_MODE=wholemodule",
        "app_bundle": str(app_bundle),
    }
    return app_bundle, app_exec, cli_exec, meta


def resolve_scale_app(
    source_dir: Path,
    explicit_app: Optional[Path],
    build_root: Path,
    *,
    require_probe: bool = True,
    require_window: bool = False,
    require_tivano_code_runtime: bool = False,
) -> Tuple[Path, Path, Path, Dict[str, Any]]:
    if explicit_app is not None:
        candidate = explicit_app.expanduser().resolve()
        team_id = resolve_team_id(source_dir if (source_dir / "config" / "dev.xcconfig").is_file() else REPO_ROOT)
        app_exec, cli_exec = verify_dev_bundle(
            candidate,
            team_id,
            require_probe=require_probe,
            require_window=require_window,
            require_tivano_code_runtime=require_tivano_code_runtime,
        )
        meta = {
            "mode": "explicit_app",
            "source_dir": str(source_dir),
            "team_id": team_id,
            "app_bundle": str(candidate),
        }
        return candidate, app_exec, cli_exec, meta

    return build_optimized_dev_app(
        source_dir,
        build_root,
        require_probe=require_probe,
        require_window=require_window,
        require_tivano_code_runtime=require_tivano_code_runtime,
    )


# ---------------------------------------------------------------------------
# Temporary git repo, fake wrappers, library & replay seed
# ---------------------------------------------------------------------------


def create_fixture_git_repo(workspace: Path, file_count: int = 200, seed: int = 42) -> Dict[str, Any]:
    """Creates a fresh temporary git repository with ~200 small deterministic files."""
    workspace.mkdir(parents=True, mode=0o700, exist_ok=True)
    env = dict(_clean_git_env())
    env["GIT_TERMINAL_PROMPT"] = "0"

    subprocess.run(
        ["git", "init"],
        cwd=workspace,
        env=env,
        stdin=subprocess.DEVNULL,
        check=True,
        capture_output=True,
        text=True,
        timeout=30,
    )
    subprocess.run(
        ["git", "symbolic-ref", "HEAD", "refs/heads/main"],
        cwd=workspace,
        env=env,
        stdin=subprocess.DEVNULL,
        check=True,
        capture_output=True,
        text=True,
        timeout=30,
    )

    (workspace / "README.md").write_text(
        f"# Hydra Scale Fixture Repo\n\nGenerated with seed={seed}, files={file_count}.\n",
        encoding="utf-8",
    )
    scale_dir = workspace / "scale"
    scale_dir.mkdir(parents=True, exist_ok=True)
    (scale_dir / ".gitkeep").write_text("", encoding="utf-8")

    packages = 10
    created_files = 0
    for idx in range(file_count):
        pkg = workspace / "src" / f"pkg_{idx % packages:02d}"
        pkg.mkdir(parents=True, exist_ok=True)
        digest = hashlib.sha256(f"fixture:{seed}:{idx}".encode("utf-8")).hexdigest()
        lines = [
            f"// Module {idx:03d} (pkg_{idx % packages:02d})",
            f"// Seed: {seed} Digest: {digest[:16]}",
            "",
        ]
        for row in range(1, 13):
            lines.append(f"entry_{idx:03d}_{row:02d} = \"{digest[(row * 2) % 48 : (row * 2) % 48 + 12]}\"")
        (pkg / f"module_{idx:03d}.txt").write_text("\n".join(lines) + "\n", encoding="utf-8")
        created_files += 1

    subprocess.run(
        ["git", "add", "-A"],
        cwd=workspace,
        env=env,
        stdin=subprocess.DEVNULL,
        check=True,
        capture_output=True,
        text=True,
        timeout=60,
    )
    subprocess.run(
        [
            "git",
            "-c",
            "user.name=Tivano Scale",
            "-c",
            "user.email=scale@tivano.invalid",
            "commit",
            "-m",
            f"Initial scale fixture ({created_files} files)",
        ],
        cwd=workspace,
        env=env,
        stdin=subprocess.DEVNULL,
        check=True,
        capture_output=True,
        text=True,
        timeout=60,
    )
    head_sha = subprocess.check_output(
        ["git", "rev-parse", "HEAD"],
        cwd=workspace,
        env=env,
        stdin=subprocess.DEVNULL,
        text=True,
        timeout=15,
    ).strip()
    return {
        "workspace": str(workspace),
        "file_count": created_files,
        "head_commit": head_sha,
    }


def write_scale_wrapper(dest: Path, target_script: Path, env_vars: Dict[str, str]) -> None:
    lines = ["#!/bin/sh"]
    for key in sorted(env_vars):
        lines.append(f"export {key}={shlex.quote(env_vars[key])}")
    lines.append(f"exec {shlex.quote(sys.executable)} -B {shlex.quote(str(target_script))} \"$@\"")
    dest.write_text("\n".join(lines) + "\n", encoding="utf-8")
    os.chmod(dest, 0o755)


def seed_library_project(storage_dir: Path, workspace: Path, project_name: str = "scale-repo") -> str:
    storage_dir.mkdir(parents=True, mode=0o700, exist_ok=True)
    (storage_dir / "threads").mkdir(parents=True, mode=0o700, exist_ok=True)
    project_id = str(uuid.uuid4()).upper()
    library_payload = {
        "projects": [
            {
                "id": project_id,
                "name": project_name,
                "path": str(workspace.resolve()),
                "addedAt": _now_iso(),
                "isExpanded": True,
                "isShelved": False,
                "scripts": [],
            }
        ],
        "threads": [],
    }
    (storage_dir / "library.json").write_text(
        json.dumps(library_payload, indent=2, sort_keys=True) + "\n",
        encoding="utf-8",
    )
    return project_id


def write_replay_seed(
    replay_dir: Path,
    *,
    head_provider: str,
    provider_bins: Dict[str, Path],
    windowed: bool = True,
    tivano_code_base_url: Optional[str] = None,
) -> str:
    pair_id = str(uuid.uuid4()).upper()
    pair_entry: Dict[str, Any] = {
        "id": pair_id,
        "provider": "claude",
        "concurrencyTier": "unlimited",
        "headProfiles": [],
    }
    if head_provider != "claude":
        pair_entry["workerProvider"] = head_provider

    seed_payload: Dict[str, Any] = {
        "externalControlEnabled": True,
        "controlLeftAlpha": True,
        "textGeneration": "off",
        "checksCLIUpdates": False,
        "chimeWhenFinished": False,
        "promptPredictionsEnabled": False,
        "threadCuesEnabled": False,
        "autoUpdateEnabled": False,
        "sidebarProjectsCollapsed": False,
        "hydraDefaultEnabled": True,
        "hydraEnabled": True,
        "hasSeenHydraIntro": True,
        "hydraConcurrencyTier": "unlimited",
        "hydraIsolateHeads": True,
        "hydraReviewEnabled": False,
        "hydraArchivesCodexHeads": False,
        "hydraAutoOpensPanels": True,
        "hydraPairs": [pair_entry],
        "providerBinaryPaths": {pid: str(path) for pid, path in provider_bins.items()},
    }
    if head_provider == "tivanoCode":
        if not tivano_code_base_url:
            raise ValueError("tivano_code_base_url is required when head_provider == 'tivanoCode'")
        pair_entry["workerModel"] = TIVANO_CODE_SCALE_MODEL_REF
        seed_payload["byokEndpoints"] = [
            {
                "id": TIVANO_CODE_SCALE_ENDPOINT_ID,
                "name": "Scale Fake OpenAI",
                "baseURL": tivano_code_base_url,
                "wireProtocol": "openAIChat",
                "autoRouteProtocol": False,
                "auth": {"kind": "none"},
                "compat": {
                    "maxTokensField": "maxTokens",
                    "systemRole": "system",
                    "supportsStreamUsage": True,
                    "thinkingFormat": "none",
                    "reasoningReplay": "none",
                    "supportsToolStream": False,
                    "supportsPromptCache": False,
                    "requiresStrictToolOrdering": False,
                    "supportsParallelToolCalls": True,
                    "extraHeaders": {},
                    "useBearerAuth": False,
                },
                "models": [
                    {
                        "id": TIVANO_CODE_SCALE_MODEL_ID,
                        "name": "Scale 1",
                        "contextWindow": 128_000,
                        "maxOutputTokens": 16_384,
                        "supportsVision": False,
                        "reasoningEfforts": [],
                        "isDefault": True,
                        "isCustom": True,
                    }
                ],
                "isEnabled": True,
                "autoDiscoverModels": True,
            }
        ]
        # Hydra heads are also hardcoded to runtimeMode = .fullAccess in AppModel.insertHydraHead;
        # seeding defaultRuntimeMode makes the approval-free expectation explicit.
        seed_payload["defaultRuntimeMode"] = "fullAccess"
        seed_payload["lastModels"] = {"tivanoCode": TIVANO_CODE_SCALE_MODEL_REF}
    if not windowed:
        seed_payload["weatherWindow"] = False
        seed_payload["weatherWindowMode"] = "off"
    (replay_dir / "replay-seed.json").write_text(
        json.dumps(seed_payload, indent=2, sort_keys=True) + "\n",
        encoding="utf-8",
    )
    return pair_id


# ---------------------------------------------------------------------------
# AppRunner & ControlCLI wrappers (without modifying blackbox_replay)
# ---------------------------------------------------------------------------


class ScaleAppRunner(AppRunner):
    """Wraps blackbox_replay.runner.AppRunner with RLIMIT_NOFILE, ScaleProbe env, and clean quit."""

    def __init__(
        self,
        app_exec: Path,
        replay_dir: Path,
        replay_home: Path,
        socket_dir: Path,
        workspace: Path,
        log_dir: Path,
        *,
        probe_output: Path,
        nofile: int = 256,
        windowed: bool = True,
        rotate_seconds: float = 5.0,
    ) -> None:
        super().__init__(app_exec, replay_dir, replay_home, socket_dir, workspace, log_dir)
        self.probe_output = probe_output
        self.nofile = nofile
        self.windowed = windowed
        self.rotate_seconds = rotate_seconds

    def start(self) -> Path:
        if self.proc is not None and self.proc.poll() is None:
            raise RuntimeError("ScaleAppRunner.start() called while a process is still running")
        self.launch_count += 1
        log_path = self.log_dir / f"tivano-dev-launch-{self.launch_count}.log"
        self.log_paths.append(str(log_path))
        self.log_file = log_path.open("w", encoding="utf-8")

        env = dict(os.environ)
        env["TIVANO_CONTROL_SOCKET_DIR"] = str(self.socket_dir)
        env["TIVANO_REPLAY_HOME"] = str(self.replay_home)
        env["HOME"] = str(self.replay_home)
        env["CFFIXED_USER_HOME"] = str(self.replay_home)
        env["PYTHONDONTWRITEBYTECODE"] = "1"
        env["TIVANO_SCALE_PROBE_OUTPUT"] = str(self.probe_output)
        for no_proxy_key in ("NO_PROXY", "no_proxy"):
            existing_np = env.get(no_proxy_key, "").strip()
            parts = [p.strip() for p in existing_np.split(",") if p.strip()]
            for loopback in ("127.0.0.1", "localhost"):
                if loopback not in parts:
                    parts.append(loopback)
            env[no_proxy_key] = ",".join(parts)
        if self.windowed:
            env["TIVANO_SCALE_WINDOW"] = "1"
            env["TIVANO_SCALE_ROTATE_SECONDS"] = str(self.rotate_seconds)
        else:
            env.pop("TIVANO_SCALE_WINDOW", None)
            env.pop("TIVANO_SCALE_ROTATE_SECONDS", None)

        target_nofile = int(self.nofile)

        def _preexec() -> None:
            soft, hard = resource.getrlimit(resource.RLIMIT_NOFILE)
            if target_nofile > 0:
                if hard != resource.RLIM_INFINITY:
                    clamped = min(target_nofile, hard)
                else:
                    clamped = target_nofile
                resource.setrlimit(resource.RLIMIT_NOFILE, (clamped, hard))
            _ = soft

        self.proc = subprocess.Popen(
            [
                str(self.app_exec),
                "--control-replay",
                str(self.replay_dir),
                "-NSAppSleepDisabled",
                "YES",
            ],
            cwd=str(self.workspace),
            env=env,
            stdin=subprocess.DEVNULL,
            stdout=self.log_file,
            stderr=subprocess.STDOUT,
            start_new_session=True,
            preexec_fn=_preexec,
        )
        return log_path

    def clean_quit(
        self,
        timeout: float = 30.0,
        observed_runtime_pids: Optional[Sequence[int]] = None,
    ) -> Dict[str, Any]:
        """Requests graceful AppKit termination so library saves and ScaleProbe flushes summary."""
        tracked_runtime_pids: Set[int] = {int(p) for p in (observed_runtime_pids or ()) if int(p) > 1}
        if self.proc is None:
            leftover = _find_runtime_processes(tracked_runtime_pids, pgid=None)
            return {
                "method": "not_running",
                "returncode": None,
                "clean": True,
                "runtime_left_after_clean_quit": bool(leftover),
                "leftover_runtime_pids_after_clean_quit": [r["pid"] for r in leftover],
            }

        pid = self.proc.pid
        already = self.proc.poll()
        if already is not None:
            leftover = _find_runtime_processes(tracked_runtime_pids, pgid=pid)
            self._close_handles()
            return {
                "method": "already_exited",
                "returncode": already,
                "clean": already == 0,
                "runtime_left_after_clean_quit": bool(leftover),
                "leftover_runtime_pids_after_clean_quit": [r["pid"] for r in leftover],
            }

        method = "nsrunningapplication_terminate"
        jxa = (
            "ObjC.import('AppKit');"
            f"var app = $.NSRunningApplication.runningApplicationWithProcessIdentifier({pid});"
            "if (app && !app.isNil()) { app.terminate(); }"
        )
        try:
            subprocess.run(
                ["osascript", "-l", "JavaScript", "-e", jxa],
                stdin=subprocess.DEVNULL,
                capture_output=True,
                text=True,
                timeout=10,
            )
        except Exception:
            pass

        rc: Optional[int] = None
        try:
            rc = self.proc.wait(timeout=timeout)
        except subprocess.TimeoutExpired:
            method = "sigterm"
            try:
                os.kill(pid, signal.SIGTERM)
            except ProcessLookupError:
                pass
            try:
                rc = self.proc.wait(timeout=10.0)
            except subprocess.TimeoutExpired:
                method = "sigkill"
                try:
                    os.killpg(pid, signal.SIGKILL)
                except ProcessLookupError:
                    pass
                try:
                    self.proc.kill()
                except ProcessLookupError:
                    pass
                rc = self.proc.wait(timeout=10.0)

        # Observe whether any tivano-code-runtime helper outlived the app's own clean-quit
        # shutdown BEFORE the harness's killpg safety sweep masks a leak.
        if method == "nsrunningapplication_terminate":
            time.sleep(0.25)
        leftover_runtime = _find_runtime_processes(tracked_runtime_pids, pgid=pid)
        leftover_pids = [r["pid"] for r in leftover_runtime]

        # Ensure no stray children from the isolated session outlive the app.
        try:
            os.killpg(pid, signal.SIGTERM)
            time.sleep(0.3)
            os.killpg(pid, signal.SIGKILL)
        except ProcessLookupError:
            pass
        except PermissionError:
            pass

        for stray_pid in leftover_pids:
            try:
                os.kill(stray_pid, signal.SIGTERM)
            except (ProcessLookupError, PermissionError):
                continue
        if leftover_pids:
            time.sleep(0.2)
            for stray_pid in leftover_pids:
                try:
                    os.kill(stray_pid, signal.SIGKILL)
                except (ProcessLookupError, PermissionError):
                    continue

        self._close_handles()
        return {
            "method": method,
            "returncode": rc,
            "clean": method == "nsrunningapplication_terminate" and rc == 0,
            "runtime_left_after_clean_quit": bool(leftover_pids),
            "leftover_runtime_pids_after_clean_quit": leftover_pids,
        }

    def _close_handles(self) -> None:
        self.proc = None
        if self.log_file is not None:
            try:
                self.log_file.close()
            except OSError:
                pass
            self.log_file = None


class ScaleControlCLI(ControlCLI):
    """Extends blackbox_replay.runner.ControlCLI with projects/settings queries."""

    def projects(self) -> List[Dict[str, Any]]:
        rc, out, err = self.raw(["projects", "--limit", "100"])
        if rc != 0:
            raise RuntimeError(f"tivano-control projects failed (rc={rc}): stdout={out!r} stderr={err!r}")
        payload = _parse_json_object(out)
        if not payload:
            raise RuntimeError(f"Unparseable projects JSON: {out!r}")
        page = _unwrap_enum_payload(payload.get("result"), "projects")
        items = page.get("items") or []
        return [row for row in items if isinstance(row, dict)]

    def settings(self) -> List[Dict[str, Any]]:
        rc, out, err = self.raw(["settings", "get"])
        if rc != 0:
            raise RuntimeError(f"tivano-control settings failed (rc={rc}): stdout={out!r} stderr={err!r}")
        payload = _parse_json_object(out)
        if not payload:
            raise RuntimeError(f"Unparseable settings JSON: {out!r}")
        rows = _unwrap_enum_payload(payload.get("result"), "settings")
        if not isinstance(rows, list):
            return []
        return [row for row in rows if isinstance(row, dict)]


# ---------------------------------------------------------------------------
# External 1 Hz monitor (process tree, FDs, vm_stat, load average)
# ---------------------------------------------------------------------------


_LIBPROC: Any = None
_RUSAGE_INFO_V2 = 2
_RI_PHYS_FOOTPRINT_OFFSET = 72  # rusage_info_v2: 16-byte uuid, then uint64 fields; ri_phys_footprint is the 8th


def _phys_footprint_bytes(pid: int) -> Optional[int]:
    """The process's physical footprint (what Activity Monitor shows as Memory), via proc_pid_rusage.

    RSS keeps pages the allocator has already freed (MADV_FREE) until the system reclaims them, so a
    garbage-collected helper reads far higher in RSS than it costs; footprint matches the app's own probe.
    """
    global _LIBPROC
    try:
        import ctypes
        if _LIBPROC is None:
            _LIBPROC = ctypes.CDLL("/usr/lib/libproc.dylib", use_errno=True)
        buf = ctypes.create_string_buffer(512)
        if _LIBPROC.proc_pid_rusage(ctypes.c_int(pid), ctypes.c_int(_RUSAGE_INFO_V2), buf) != 0:
            return None
        return int.from_bytes(buf.raw[_RI_PHYS_FOOTPRINT_OFFSET:_RI_PHYS_FOOTPRINT_OFFSET + 8], "little")
    except (OSError, AttributeError):
        return None


def _is_tivano_code_runtime_comm(comm: str) -> bool:
    name = os.path.basename(comm.strip())
    return name == TIVANO_CODE_RUNTIME_NAME


def _find_runtime_processes(
    observed_pids: Set[int],
    pgid: Optional[int],
) -> List[Dict[str, Any]]:
    """Lists any surviving `tivano-code-runtime` processes belonging to this isolated run."""
    if not observed_pids and pgid is None:
        return []
    try:
        proc = subprocess.run(
            ["ps", "-axo", "pid=,ppid=,pgid=,rss=,comm="],
            stdin=subprocess.DEVNULL,
            capture_output=True,
            text=True,
            timeout=5,
        )
    except (OSError, subprocess.TimeoutExpired):
        return []
    if proc.returncode != 0:
        return []

    found: List[Dict[str, Any]] = []
    for line in proc.stdout.splitlines():
        parts = line.strip().split(None, 4)
        if len(parts) < 5:
            continue
        try:
            pid = int(parts[0])
            ppid = int(parts[1])
            row_pgid = int(parts[2])
            rss_kb = int(parts[3])
        except ValueError:
            continue
        comm = parts[4].strip()
        if not _is_tivano_code_runtime_comm(comm):
            continue
        if pid in observed_pids or (pgid is not None and row_pgid == pgid):
            found.append(
                {
                    "pid": pid,
                    "ppid": ppid,
                    "pgid": row_pgid,
                    "rss_bytes": rss_kb * 1024,
                    "comm": comm,
                }
            )
    found.sort(key=lambda item: item["pid"])
    return found


def _sample_process_tree(root_pid: int) -> Dict[str, Any]:
    proc = subprocess.run(
        ["ps", "-axo", "pid=,ppid=,rss=,comm="],
        stdin=subprocess.DEVNULL,
        capture_output=True,
        text=True,
        timeout=5,
    )
    if proc.returncode != 0:
        return {
            "app_alive": False,
            "app_rss_bytes": None,
            "descendant_count": 0,
            "tree_process_count": 0,
            "descendant_rss_bytes": 0,
            "tree_rss_bytes": 0,
            "tivano_code_runtime_count": 0,
            "tivano_code_runtime_rss_bytes": 0,
            "tivano_code_runtime_phys_footprint_bytes": 0,
            "tivano_code_runtime_pids": [],
        }

    children_by_ppid: Dict[int, List[int]] = {}
    rss_by_pid: Dict[int, int] = {}
    comm_by_pid: Dict[int, str] = {}
    for line in proc.stdout.splitlines():
        parts = line.strip().split(None, 3)
        if len(parts) < 3:
            continue
        try:
            pid = int(parts[0])
            ppid = int(parts[1])
            rss_kb = int(parts[2])
        except ValueError:
            continue
        rss_by_pid[pid] = rss_kb * 1024
        comm_by_pid[pid] = parts[3].strip() if len(parts) >= 4 else ""
        children_by_ppid.setdefault(ppid, []).append(pid)

    if root_pid not in rss_by_pid:
        return {
            "app_alive": False,
            "app_rss_bytes": None,
            "descendant_count": 0,
            "tree_process_count": 0,
            "descendant_rss_bytes": 0,
            "tree_rss_bytes": 0,
            "tivano_code_runtime_count": 0,
            "tivano_code_runtime_rss_bytes": 0,
            "tivano_code_runtime_phys_footprint_bytes": 0,
            "tivano_code_runtime_pids": [],
        }

    visited: Set[int] = {root_pid}
    stack: List[int] = list(children_by_ppid.get(root_pid, []))
    descendants: List[int] = []
    while stack:
        cur = stack.pop()
        if cur in visited:
            continue
        visited.add(cur)
        descendants.append(cur)
        stack.extend(children_by_ppid.get(cur, []))

    app_rss = rss_by_pid.get(root_pid, 0)
    desc_rss = sum(rss_by_pid.get(p, 0) for p in descendants)
    runtime_pids = sorted(
        p for p in descendants if _is_tivano_code_runtime_comm(comm_by_pid.get(p, ""))
    )
    runtime_rss = sum(rss_by_pid.get(p, 0) for p in runtime_pids)
    runtime_phys = sum(_phys_footprint_bytes(p) or 0 for p in runtime_pids)
    return {
        "app_alive": True,
        "app_rss_bytes": app_rss,
        "descendant_count": len(descendants),
        "tree_process_count": 1 + len(descendants),
        "descendant_rss_bytes": desc_rss,
        "tree_rss_bytes": app_rss + desc_rss,
        "tivano_code_runtime_count": len(runtime_pids),
        "tivano_code_runtime_rss_bytes": runtime_rss,
        "tivano_code_runtime_phys_footprint_bytes": runtime_phys,
        "tivano_code_runtime_pids": runtime_pids,
    }


def _sample_lsof_fd_count(pid: int) -> Optional[int]:
    try:
        proc = subprocess.run(
            ["lsof", "-n", "-P", "-F", "f", "-p", str(pid)],
            stdin=subprocess.DEVNULL,
            capture_output=True,
            text=True,
            timeout=5,
        )
    except (OSError, subprocess.TimeoutExpired):
        return None
    if proc.returncode != 0:
        return None
    count = 0
    for line in proc.stdout.splitlines():
        if line.startswith("f"):
            fd_token = line[1:]
            if fd_token.isdigit():
                count += 1
    return count


def _sample_vm_stat() -> Dict[str, Optional[int]]:
    try:
        proc = subprocess.run(
            ["vm_stat"],
            stdin=subprocess.DEVNULL,
            capture_output=True,
            text=True,
            timeout=5,
        )
    except (OSError, subprocess.TimeoutExpired):
        return {"page_size": None, "free_bytes": None, "reclaimable_bytes": None}
    if proc.returncode != 0:
        return {"page_size": None, "free_bytes": None, "reclaimable_bytes": None}

    page_size = 16384
    pages: Dict[str, int] = {}
    for idx, line in enumerate(proc.stdout.splitlines()):
        if idx == 0:
            m = _VM_PAGE_SIZE_RE.search(line)
            if m:
                page_size = int(m.group(1))
            continue
        m = _VM_STAT_LINE_RE.match(line.strip())
        if m:
            pages[m.group(1).strip().lower()] = int(m.group(2))

    free_pages = pages.get("pages free")
    inactive_pages = pages.get("pages inactive", 0)
    speculative_pages = pages.get("pages speculative", 0)
    purgeable_pages = pages.get("pages purgeable", 0)
    if free_pages is None:
        return {"page_size": page_size, "free_bytes": None, "reclaimable_bytes": None}
    return {
        "page_size": page_size,
        "free_bytes": free_pages * page_size,
        "reclaimable_bytes": (free_pages + inactive_pages + speculative_pages) * page_size,
        "purgeable_bytes": purgeable_pages * page_size,
    }


class ExternalMonitor:
    """Samples OS-level metrics outside Tivano every second into NDJSON."""

    def __init__(self, app_pid: int, output_path: Path, interval_sec: float = 1.0) -> None:
        self.app_pid = app_pid
        self.output_path = output_path
        self.interval_sec = max(0.25, interval_sec)
        self._stop_event = threading.Event()
        self._lock = threading.Lock()
        self._latest: Optional[Dict[str, Any]] = None
        self._observed_runtime_pids: Set[int] = set()
        self._thread: Optional[threading.Thread] = None
        self._started_mono = 0.0

    def start(self) -> None:
        self._started_mono = time.monotonic()
        self._thread = threading.Thread(target=self._loop, name="scale-external-monitor", daemon=True)
        self._thread.start()

    def stop(self) -> None:
        self._stop_event.set()
        if self._thread is not None:
            self._thread.join(timeout=6.0)
            self._thread = None

    def latest_sample(self) -> Optional[Dict[str, Any]]:
        with self._lock:
            return dict(self._latest) if self._latest is not None else None

    def observed_runtime_pids(self) -> List[int]:
        with self._lock:
            return sorted(self._observed_runtime_pids)

    def _loop(self) -> None:
        seq = 0
        next_tick = time.monotonic()
        with self.output_path.open("w", encoding="utf-8") as handle:
            while not self._stop_event.is_set():
                now_unix = time.time()
                elapsed = time.monotonic() - self._started_mono
                seq += 1

                tree = _sample_process_tree(self.app_pid)
                fd_count = _sample_lsof_fd_count(self.app_pid) if tree["app_alive"] else None
                vm = _sample_vm_stat()
                try:
                    load1, load5, load15 = os.getloadavg()
                    load_avg: Optional[List[float]] = [round(load1, 3), round(load5, 3), round(load15, 3)]
                except OSError:
                    load_avg = None

                record: Dict[str, Any] = {
                    "seq": seq,
                    "ts_unix": round(now_unix, 3),
                    "elapsed_sec": round(elapsed, 3),
                    "app_pid": self.app_pid,
                    "app_alive": tree["app_alive"],
                    "app_rss_bytes": tree["app_rss_bytes"],
                    "descendant_count": tree["descendant_count"],
                    "tree_process_count": tree["tree_process_count"],
                    "descendant_rss_bytes": tree["descendant_rss_bytes"],
                    "tree_rss_bytes": tree["tree_rss_bytes"],
                    "tivano_code_runtime_count": tree["tivano_code_runtime_count"],
                    "tivano_code_runtime_rss_bytes": tree["tivano_code_runtime_rss_bytes"],
                    "tivano_code_runtime_phys_footprint_bytes": tree["tivano_code_runtime_phys_footprint_bytes"],
                    "tivano_code_runtime_pids": tree["tivano_code_runtime_pids"],
                    "app_open_fds": fd_count,
                    "vm_free_bytes": vm.get("free_bytes"),
                    "vm_reclaimable_bytes": vm.get("reclaimable_bytes"),
                    "vm_page_size": vm.get("page_size"),
                    "load_avg": load_avg,
                }
                handle.write(json.dumps(record, separators=(",", ":"), sort_keys=True) + "\n")
                handle.flush()
                with self._lock:
                    self._latest = record
                    for rt_pid in tree["tivano_code_runtime_pids"]:
                        self._observed_runtime_pids.add(int(rt_pid))

                next_tick += self.interval_sec
                delay = next_tick - time.monotonic()
                if delay <= 0:
                    next_tick = time.monotonic()
                    delay = 0.05
                self._stop_event.wait(timeout=delay)


# ---------------------------------------------------------------------------
# Post-run telemetry & library analysis
# ---------------------------------------------------------------------------


def _aggregate_latency(
    samples: Sequence[Dict[str, Any]],
    fine_bucket_ms: float,
    coarse_bounds_ms: Sequence[float],
    fine_count: int,
    coarse_count: int,
) -> Dict[str, Any]:
    fine = [0] * fine_count
    coarse = [0] * coarse_count
    count = 0
    weighted_sum_ms = 0.0
    max_ms = 0.0
    ge_16 = 0
    ge_33 = 0
    ge_50 = 0
    ge_100 = 0
    ge_250 = 0
    ge_1000 = 0

    for row in samples:
        lat = row.get("latency")
        if not isinstance(lat, dict):
            continue
        c = int(lat.get("count", 0))
        count += c
        weighted_sum_ms += float(lat.get("mean_ms", 0.0)) * c
        max_ms = max(max_ms, float(lat.get("max_ms", 0.0)))
        ge_16 += int(lat.get("ge_16_ms", 0))
        ge_33 += int(lat.get("ge_33_ms", 0))
        ge_50 += int(lat.get("ge_50_ms", 0))
        ge_100 += int(lat.get("ge_100_ms", 0))
        ge_250 += int(lat.get("ge_250_ms", 0))
        ge_1000 += int(lat.get("ge_1000_ms", 0))
        for idx, val in enumerate(lat.get("fine") or []):
            if idx < fine_count:
                fine[idx] += int(val)
        for idx, val in enumerate(lat.get("coarse") or []):
            if idx < coarse_count:
                coarse[idx] += int(val)

    return {
        "count": count,
        "mean_ms": round(weighted_sum_ms / count, 4) if count > 0 else None,
        "p50_ms": histogram_percentile(fine, coarse, fine_bucket_ms, coarse_bounds_ms, max_ms, 0.50),
        "p95_ms": histogram_percentile(fine, coarse, fine_bucket_ms, coarse_bounds_ms, max_ms, 0.95),
        "p99_ms": histogram_percentile(fine, coarse, fine_bucket_ms, coarse_bounds_ms, max_ms, 0.99),
        "max_ms": round(max_ms, 4) if count > 0 else None,
        "ge_16_ms": ge_16,
        "ge_33_ms": ge_33,
        "ge_50_ms": ge_50,
        "ge_100_ms": ge_100,
        "ge_250_ms": ge_250,
        "ge_1000_ms": ge_1000,
    }


def _empty_stall_bucket() -> Dict[str, Any]:
    return {
        "ge_33_ms": 0,
        "ge_50_ms": 0,
        "ge_100_ms": 0,
        "max_ms": None,
    }


def _empty_stall_attribution() -> Dict[str, Dict[str, Dict[str, Any]]]:
    return {
        phase: {cls: _empty_stall_bucket() for cls in _STALL_CLASSES}
        for phase in _STALL_PHASES
    }


def _classify_stall_phase(ts_unix: Optional[float], phases: Dict[str, Any]) -> str:
    if ts_unix is None:
        return "other"
    for phase_name, start_key, end_key in (
        ("idle", "idle_started_unix", "idle_ended_unix"),
        ("active", "active_started_unix", "active_ended_unix"),
        ("settle", "settle_started_unix", "settle_ended_unix"),
    ):
        t0 = phases.get(start_key)
        t1 = phases.get(end_key)
        if isinstance(t0, (int, float)) and isinstance(t1, (int, float)):
            if float(t0) <= ts_unix <= float(t1):
                return phase_name
    return "other"


def _analyze_stall_attribution(
    header: Optional[Dict[str, Any]],
    samples: Sequence[Dict[str, Any]],
    summary_rec: Optional[Dict[str, Any]],
    phases: Dict[str, Any],
) -> Dict[str, Any]:
    started_at_unix: Optional[float] = None
    if isinstance(header, dict) and isinstance(header.get("started_at_unix"), (int, float)):
        started_at_unix = float(header["started_at_unix"])
    else:
        for row in list(samples) + ([summary_rec] if isinstance(summary_rec, dict) else []):
            if (
                isinstance(row, dict)
                and isinstance(row.get("ts_unix"), (int, float))
                and isinstance(row.get("elapsed_sec"), (int, float))
            ):
                started_at_unix = float(row["ts_unix"]) - float(row["elapsed_sec"])
                break

    event_records: List[Dict[str, Any]] = list(samples)
    if isinstance(summary_rec, dict):
        event_records.append(summary_rec)

    raw_stalls: List[Tuple[float, float]] = []
    rotations_ms: List[float] = []
    stalls_dropped = 0

    for row in event_records:
        if not isinstance(row, dict):
            continue
        dropped = row.get("stalls_dropped")
        if isinstance(dropped, (int, float)) and dropped > 0:
            stalls_dropped += int(dropped)
        raw_rots = row.get("rotations_ms")
        if isinstance(raw_rots, list):
            for rot in raw_rots:
                if isinstance(rot, (int, float)):
                    rotations_ms.append(float(rot))
        row_stalls = row.get("stalls")
        if isinstance(row_stalls, list):
            for ev in row_stalls:
                if not isinstance(ev, dict):
                    continue
                sent = ev.get("sent_ms")
                lat = ev.get("latency_ms")
                if isinstance(sent, (int, float)) and isinstance(lat, (int, float)):
                    raw_stalls.append((float(sent), float(lat)))

    rotations_ms.sort()
    window_ms = SWITCH_ATTRIBUTION_SECONDS * 1000.0
    attribution = _empty_stall_attribution()
    raw_max: Dict[Tuple[str, str], float] = {}
    classified: List[Tuple[float, float, Dict[str, Any]]] = []

    for sent_ms, latency_ms in raw_stalls:
        ts_unix = (started_at_unix + sent_ms / 1000.0) if started_at_unix is not None else None
        phase = _classify_stall_phase(ts_unix, phases)
        idx = bisect.bisect_right(rotations_ms, sent_ms) - 1
        if idx >= 0:
            delta_ms = sent_ms - rotations_ms[idx]
            since_rotation_ms: Optional[float] = round(delta_ms, 4)
            stall_class = "switch" if delta_ms <= window_ms else "background"
        else:
            since_rotation_ms = None
            stall_class = "background"

        for target_phase in ("overall", phase):
            bucket = attribution[target_phase][stall_class]
            if latency_ms >= 33.0:
                bucket["ge_33_ms"] += 1
            if latency_ms >= 50.0:
                bucket["ge_50_ms"] += 1
            if latency_ms >= 100.0:
                bucket["ge_100_ms"] += 1
            key = (target_phase, stall_class)
            prev_max = raw_max.get(key)
            if prev_max is None or latency_ms > prev_max:
                raw_max[key] = latency_ms

        classified.append(
            (
                -latency_ms,
                sent_ms,
                {
                    "ts_unix": round(ts_unix, 6) if ts_unix is not None else None,
                    "phase": phase,
                    "class": stall_class,
                    "latency_ms": round(latency_ms, 4),
                    "since_rotation_ms": since_rotation_ms,
                },
            )
        )

    for (target_phase, stall_class), val in raw_max.items():
        attribution[target_phase][stall_class]["max_ms"] = round(val, 4)

    classified.sort(key=lambda item: (item[0], item[1]))
    top_stalls = [entry for _, _, entry in classified[:20]]

    return {
        "switch_attribution_seconds": SWITCH_ATTRIBUTION_SECONDS,
        "rotation_count": len(rotations_ms),
        "stalls_dropped": stalls_dropped,
        "stall_attribution": attribution,
        "top_stalls": top_stalls,
    }


def analyze_scale_probe(probe_path: Path, phases: Dict[str, Any]) -> Dict[str, Any]:
    if not probe_path.is_file():
        return {
            "present": False,
            "path": str(probe_path),
            "sample_count": 0,
            "summary_present": False,
            "latency": {},
            "memory": {},
            "resources": {},
            "switch_attribution_seconds": SWITCH_ATTRIBUTION_SECONDS,
            "rotation_count": 0,
            "stalls_dropped": 0,
            "stall_attribution": _empty_stall_attribution(),
            "top_stalls": [],
        }

    header: Optional[Dict[str, Any]] = None
    summary_rec: Optional[Dict[str, Any]] = None
    samples: List[Dict[str, Any]] = []
    for raw_line in probe_path.read_text(encoding="utf-8", errors="replace").splitlines():
        line = raw_line.strip()
        if not line:
            continue
        try:
            obj = json.loads(line)
        except json.JSONDecodeError:
            continue
        if not isinstance(obj, dict):
            continue
        kind = obj.get("kind")
        if kind == "header":
            header = obj
        elif kind == "sample":
            samples.append(obj)
        elif kind == "summary":
            summary_rec = obj

    meta = summary_rec or header or {}
    fine_bucket_ms = float(meta.get("fine_bucket_ms", 0.5))
    fine_count = int(meta.get("fine_bucket_count", 100))
    coarse_bounds = [float(x) for x in meta.get("coarse_upper_bounds_ms", [60, 75, 100, 150, 250, 500, 1000, 2000, 5000])]
    coarse_count = len(coarse_bounds) + 1

    # Cumulative latency prefers the authoritative summary record (captures final sub-second tail).
    if summary_rec and isinstance(summary_rec.get("latency"), dict):
        lat = summary_rec["latency"]
        fine = [int(x) for x in (lat.get("fine") or [])]
        coarse = [int(x) for x in (lat.get("coarse") or [])]
        count = int(lat.get("count", 0))
        max_ms = float(lat.get("max_ms", 0.0))
        overall_latency: Dict[str, Any] = {
            "count": count,
            "mean_ms": round(float(lat.get("mean_ms", 0.0)), 4) if count > 0 else None,
            "p50_ms": histogram_percentile(fine, coarse, fine_bucket_ms, coarse_bounds, max_ms, 0.50),
            "p95_ms": histogram_percentile(fine, coarse, fine_bucket_ms, coarse_bounds, max_ms, 0.95),
            "p99_ms": histogram_percentile(fine, coarse, fine_bucket_ms, coarse_bounds, max_ms, 0.99),
            "max_ms": round(max_ms, 4) if count > 0 else None,
            "ge_16_ms": int(lat.get("ge_16_ms", 0)),
            "ge_33_ms": int(lat.get("ge_33_ms", 0)),
            "ge_50_ms": int(lat.get("ge_50_ms", 0)),
            "ge_100_ms": int(lat.get("ge_100_ms", 0)),
            "ge_250_ms": int(lat.get("ge_250_ms", 0)),
            "ge_1000_ms": int(lat.get("ge_1000_ms", 0)),
            "unanswered_ping_ms": summary_rec.get("unanswered_ping_ms"),
        }
    else:
        overall_latency = _aggregate_latency(samples, fine_bucket_ms, coarse_bounds, fine_count, coarse_count)
        overall_latency["unanswered_ping_ms"] = None

    def _window_samples(start_key: str, end_key: str) -> List[Dict[str, Any]]:
        t0 = phases.get(start_key)
        t1 = phases.get(end_key)
        if not isinstance(t0, (int, float)) or not isinstance(t1, (int, float)):
            return []
        return [
            row
            for row in samples
            if isinstance(row.get("ts_unix"), (int, float)) and t0 <= float(row["ts_unix"]) <= t1
        ]

    idle_samples = _window_samples("idle_started_unix", "idle_ended_unix")
    active_samples = _window_samples("active_started_unix", "active_ended_unix")
    settle_samples = _window_samples("settle_started_unix", "settle_ended_unix")

    def _tail_median_phys(window: Sequence[Dict[str, Any]], tail_fraction: float = 0.5) -> Optional[float]:
        vals = [
            float(row["phys_footprint_bytes"])
            for row in window
            if isinstance(row.get("phys_footprint_bytes"), (int, float))
        ]
        if not vals:
            return None
        tail_len = max(1, int(math.ceil(len(vals) * tail_fraction)))
        return median(vals[-tail_len:])

    idle_phys = _tail_median_phys(idle_samples, tail_fraction=0.5)
    settled_phys = _tail_median_phys(settle_samples, tail_fraction=0.25)
    if settled_phys is None and summary_rec and isinstance(summary_rec.get("final_phys_footprint_bytes"), (int, float)):
        settled_phys = float(summary_rec["final_phys_footprint_bytes"])

    all_phys = [float(row["phys_footprint_bytes"]) for row in samples if isinstance(row.get("phys_footprint_bytes"), (int, float))]
    all_res = [float(row["resident_bytes"]) for row in samples if isinstance(row.get("resident_bytes"), (int, float))]
    all_fds = [int(row["open_fds"]) for row in samples if isinstance(row.get("open_fds"), int)]
    all_threads = [int(row["thread_count"]) for row in samples if isinstance(row.get("thread_count"), int)]

    peak_phys = max(all_phys) if all_phys else None
    if summary_rec and isinstance(summary_rec.get("peak_phys_footprint_bytes"), (int, float)):
        sv = float(summary_rec["peak_phys_footprint_bytes"])
        peak_phys = max(peak_phys, sv) if peak_phys is not None else sv

    peak_res = max(all_res) if all_res else None
    if summary_rec and isinstance(summary_rec.get("peak_resident_bytes"), (int, float)):
        sv = float(summary_rec["peak_resident_bytes"])
        peak_res = max(peak_res, sv) if peak_res is not None else sv

    peak_fds = max(all_fds) if all_fds else None
    if summary_rec and isinstance(summary_rec.get("peak_open_fds"), int):
        sv_i = int(summary_rec["peak_open_fds"])
        peak_fds = max(peak_fds, sv_i) if peak_fds is not None else sv_i

    peak_threads = max(all_threads) if all_threads else None
    if summary_rec and isinstance(summary_rec.get("peak_thread_count"), int):
        sv_t = int(summary_rec["peak_thread_count"])
        peak_threads = max(peak_threads, sv_t) if peak_threads is not None else sv_t

    settled_delta = (
        (settled_phys - idle_phys)
        if (settled_phys is not None and idle_phys is not None)
        else None
    )
    stall_info = _analyze_stall_attribution(header, samples, summary_rec, phases)

    return {
        "present": True,
        "path": str(probe_path),
        "sample_count": len(samples),
        "summary_present": summary_rec is not None,
        "summary_reason": summary_rec.get("reason") if summary_rec else None,
        "header": {
            "rlimit_nofile_soft": header.get("rlimit_nofile_soft") if header else None,
            "rlimit_nofile_hard": header.get("rlimit_nofile_hard") if header else None,
            "windowed": header.get("windowed") if header else None,
            "rotate_seconds": header.get("rotate_seconds") if header else None,
        },
        "latency": overall_latency,
        "latency_by_phase": {
            "idle": _aggregate_latency(idle_samples, fine_bucket_ms, coarse_bounds, fine_count, coarse_count),
            "active": _aggregate_latency(active_samples, fine_bucket_ms, coarse_bounds, fine_count, coarse_count),
            "settle": _aggregate_latency(settle_samples, fine_bucket_ms, coarse_bounds, fine_count, coarse_count),
        },
        "switch_attribution_seconds": stall_info["switch_attribution_seconds"],
        "rotation_count": stall_info["rotation_count"],
        "stalls_dropped": stall_info["stalls_dropped"],
        "stall_attribution": stall_info["stall_attribution"],
        "top_stalls": stall_info["top_stalls"],
        "memory": {
            "idle_phys_footprint_bytes": int(round(idle_phys)) if idle_phys is not None else None,
            "peak_phys_footprint_bytes": int(round(peak_phys)) if peak_phys is not None else None,
            "settled_phys_footprint_bytes": int(round(settled_phys)) if settled_phys is not None else None,
            "settled_minus_idle_bytes": int(round(settled_delta)) if settled_delta is not None else None,
            "peak_resident_bytes": int(round(peak_res)) if peak_res is not None else None,
            "final_phys_footprint_bytes": summary_rec.get("final_phys_footprint_bytes") if summary_rec else None,
        },
        "resources": {
            "rlimit_nofile_soft": header.get("rlimit_nofile_soft") if header else None,
            "rlimit_nofile_hard": header.get("rlimit_nofile_hard") if header else None,
            "peak_open_fds": peak_fds,
            "final_open_fds": summary_rec.get("final_open_fds") if summary_rec else (all_fds[-1] if all_fds else None),
            "peak_thread_count": peak_threads,
            "final_thread_count": summary_rec.get("final_thread_count") if summary_rec else (all_threads[-1] if all_threads else None),
        },
    }


def analyze_external_monitor(
    ext_path: Path,
    phases: Dict[str, Any],
    *,
    quit_info: Optional[Dict[str, Any]] = None,
) -> Dict[str, Any]:
    left_after_quit: Optional[bool] = None
    leftover_pids: List[int] = []
    if isinstance(quit_info, dict):
        if "runtime_left_after_clean_quit" in quit_info:
            left_after_quit = bool(quit_info.get("runtime_left_after_clean_quit"))
        raw_leftover = quit_info.get("leftover_runtime_pids_after_clean_quit")
        if isinstance(raw_leftover, list):
            leftover_pids = [int(p) for p in raw_leftover if isinstance(p, int)]

    if not ext_path.is_file():
        return {
            "present": False,
            "path": str(ext_path),
            "sample_count": 0,
            "tivano_code_runtime": {
                "peak_process_count": 0,
                "final_settle_process_count": 0,
                "observed_unique_pids": 0,
                "peak_rss_bytes": None,
                "settled_rss_bytes": None,
                "peak_phys_footprint_bytes": None,
                "settled_phys_footprint_bytes": None,
                "left_after_clean_quit": left_after_quit,
                "leftover_pids_after_clean_quit": leftover_pids,
            },
        }

    samples: List[Dict[str, Any]] = []
    for raw_line in ext_path.read_text(encoding="utf-8", errors="replace").splitlines():
        line = raw_line.strip()
        if not line:
            continue
        try:
            obj = json.loads(line)
        except json.JSONDecodeError:
            continue
        if isinstance(obj, dict):
            samples.append(obj)

    tree_counts = [int(r["tree_process_count"]) for r in samples if isinstance(r.get("tree_process_count"), int)]
    desc_counts = [int(r["descendant_count"]) for r in samples if isinstance(r.get("descendant_count"), int)]
    tree_rss = [int(r["tree_rss_bytes"]) for r in samples if isinstance(r.get("tree_rss_bytes"), int)]
    app_rss = [int(r["app_rss_bytes"]) for r in samples if isinstance(r.get("app_rss_bytes"), int)]
    rt_counts = [
        int(r["tivano_code_runtime_count"])
        for r in samples
        if isinstance(r.get("tivano_code_runtime_count"), int)
    ]
    rt_rss = [
        int(r["tivano_code_runtime_rss_bytes"])
        for r in samples
        if isinstance(r.get("tivano_code_runtime_rss_bytes"), int)
    ]
    rt_phys = [
        int(r["tivano_code_runtime_phys_footprint_bytes"])
        for r in samples
        if isinstance(r.get("tivano_code_runtime_phys_footprint_bytes"), int)
    ]
    observed_rt_pids: Set[int] = set()
    for row in samples:
        raw_pids = row.get("tivano_code_runtime_pids")
        if isinstance(raw_pids, list):
            for p in raw_pids:
                if isinstance(p, int):
                    observed_rt_pids.add(p)

    fds = [int(r["app_open_fds"]) for r in samples if isinstance(r.get("app_open_fds"), int)]
    vm_free = [int(r["vm_free_bytes"]) for r in samples if isinstance(r.get("vm_free_bytes"), int)]
    vm_reclaim = [int(r["vm_reclaimable_bytes"]) for r in samples if isinstance(r.get("vm_reclaimable_bytes"), int)]
    load1 = [
        float(r["load_avg"][0])
        for r in samples
        if isinstance(r.get("load_avg"), list) and len(r["load_avg"]) >= 1
    ]

    settle_t0 = phases.get("settle_started_unix")
    settle_t1 = phases.get("settle_ended_unix")
    settle_samples = [
        r
        for r in samples
        if isinstance(settle_t0, (int, float))
        and isinstance(settle_t1, (int, float))
        and isinstance(r.get("ts_unix"), (int, float))
        and settle_t0 <= float(r["ts_unix"]) <= settle_t1
    ]
    settle_desc = [
        int(r["descendant_count"])
        for r in settle_samples
        if isinstance(r.get("descendant_count"), int)
    ]
    settle_rt_counts = [
        int(r["tivano_code_runtime_count"])
        for r in settle_samples
        if isinstance(r.get("tivano_code_runtime_count"), int)
    ]
    settle_rt_rss = [
        float(r["tivano_code_runtime_rss_bytes"])
        for r in settle_samples
        if isinstance(r.get("tivano_code_runtime_rss_bytes"), int)
    ]
    settled_rt_rss: Optional[float] = None
    if settle_rt_rss:
        tail_len = max(1, int(math.ceil(len(settle_rt_rss) * 0.25)))
        settled_rt_rss = median(settle_rt_rss[-tail_len:])
    settle_rt_phys = [
        float(r["tivano_code_runtime_phys_footprint_bytes"])
        for r in settle_samples
        if isinstance(r.get("tivano_code_runtime_phys_footprint_bytes"), int)
    ]
    settled_rt_phys: Optional[float] = None
    if settle_rt_phys:
        tail_len = max(1, int(math.ceil(len(settle_rt_phys) * 0.25)))
        settled_rt_phys = median(settle_rt_phys[-tail_len:])

    return {
        "present": True,
        "path": str(ext_path),
        "sample_count": len(samples),
        "peak_tree_process_count": max(tree_counts) if tree_counts else None,
        "peak_descendant_count": max(desc_counts) if desc_counts else None,
        "final_settle_descendant_count": settle_desc[-1] if settle_desc else None,
        "peak_tree_rss_bytes": max(tree_rss) if tree_rss else None,
        "peak_app_rss_bytes": max(app_rss) if app_rss else None,
        "peak_app_open_fds": max(fds) if fds else None,
        "min_vm_free_bytes": min(vm_free) if vm_free else None,
        "min_vm_reclaimable_bytes": min(vm_reclaim) if vm_reclaim else None,
        "peak_load_1m": round(max(load1), 3) if load1 else None,
        "mean_load_1m": round(sum(load1) / len(load1), 3) if load1 else None,
        "tivano_code_runtime": {
            "peak_process_count": max(rt_counts) if rt_counts else 0,
            "final_settle_process_count": settle_rt_counts[-1] if settle_rt_counts else 0,
            "observed_unique_pids": len(observed_rt_pids),
            "peak_rss_bytes": max(rt_rss) if rt_rss else None,
            "settled_rss_bytes": int(round(settled_rt_rss)) if settled_rt_rss is not None else None,
            "peak_phys_footprint_bytes": max(rt_phys) if rt_phys else None,
            "settled_phys_footprint_bytes": int(round(settled_rt_phys)) if settled_rt_phys is not None else None,
            "left_after_clean_quit": left_after_quit,
            "leftover_pids_after_clean_quit": leftover_pids,
        },
    }


def load_all_library_threads(storage_dir: Path) -> Dict[str, Dict[str, Any]]:
    """Loads threads from both library-cold.json (if present) and library.json (hot wins)."""
    threads: Dict[str, Dict[str, Any]] = {}
    for filename in ("library-cold.json", "library.json"):
        path = storage_dir / filename
        if not path.is_file():
            continue
        try:
            data = json.loads(path.read_text(encoding="utf-8"))
        except (OSError, json.JSONDecodeError):
            continue
        rows = data.get("threads")
        if not isinstance(rows, list):
            continue
        for row in rows:
            if isinstance(row, dict) and row.get("id"):
                threads[str(row["id"]).lower()] = row
    return threads


def _flag_texts(texts: Sequence[str]) -> Dict[str, bool]:
    joined = "\n".join(t for t in texts if t)
    return {
        "too_many_open_files": bool(_EMFILE_RE.search(joined)),
        "http_503": bool(_HTTP_503_RE.search(joined)),
        "timeout": bool(_TIMEOUT_RE.search(joined)),
    }


def _inspect_head_disk_thread(storage_dir: Path, head_id: str) -> Tuple[Optional[float], List[str]]:
    """Extracts earliest assistant/tool output timestamp and notice/error texts from persisted head files."""
    first_output_ts: Optional[float] = None
    failure_texts: List[str] = []
    try:
        head, turns, items_by_turn, _sharded_turn_ids = _load_disk_turns_and_items(storage_dir, head_id)
    except Exception:
        return None, []

    all_items: List[Dict[str, Any]] = []
    for turn_items in items_by_turn.values():
        if isinstance(turn_items, list):
            all_items.extend(turn_items)
    if isinstance(head, dict):
        for item in head.get("items") or []:
            if isinstance(item, dict):
                tid = item.get("turnID")
                if not isinstance(tid, str) or tid.lower() not in items_by_turn:
                    all_items.append(item)

    for item in all_items:
        if not isinstance(item, dict):
            continue
        kind, payload = _decode_content(item)
        item_ts = parse_iso_timestamp(item.get("date"))
        if kind in ("assistant", "tool") and item_ts is not None:
            if first_output_ts is None or item_ts < first_output_ts:
                first_output_ts = item_ts
        if kind == "notice" and isinstance(payload, dict):
            level = str(payload.get("level") or "").lower()
            msg = str(payload.get("message") or "").strip()
            if msg and level in ("error", "warning", ""):
                failure_texts.append(msg)
        if kind == "turnEnd" and isinstance(payload, dict):
            status = str(payload.get("status") or "").lower()
            if status in ("failed", "interrupted"):
                err_msg = str(payload.get("error") or payload.get("message") or "").strip()
                if err_msg:
                    failure_texts.append(err_msg)

    for turn in turns:
        if isinstance(turn, dict) and str(turn.get("status") or "").lower() == "failed":
            err = str(turn.get("error") or "").strip()
            if err:
                failure_texts.append(err)

    return first_output_ts, failure_texts


def _scan_app_log_infra_flags(log_paths: Sequence[str]) -> Dict[str, Any]:
    emfile_lines: List[str] = []
    http503_lines: List[str] = []
    timeout_lines: List[str] = []
    for raw_path in log_paths:
        path = Path(raw_path)
        if not path.is_file():
            continue
        for line in path.read_text(encoding="utf-8", errors="replace").splitlines():
            if _EMFILE_RE.search(line) and len(emfile_lines) < 50:
                emfile_lines.append(line.strip())
            if _HTTP_503_RE.search(line) and len(http503_lines) < 50:
                http503_lines.append(line.strip())
            if _TIMEOUT_RE.search(line) and len(timeout_lines) < 50:
                timeout_lines.append(line.strip())
    return {
        "too_many_open_files_count": len(emfile_lines),
        "http_503_count": len(http503_lines),
        "timeout_count": len(timeout_lines),
        "too_many_open_files_samples": emfile_lines[:10],
        "http_503_samples": http503_lines[:10],
        "timeout_samples": timeout_lines[:10],
    }


def analyze_subagents(
    *,
    storage_dir: Path,
    lead_records: Sequence[Dict[str, Any]],
    cli_heads: Sequence[Dict[str, Any]],
    cli_history_fallbacks: Dict[str, List[Dict[str, Any]]],
    expected_heads_per_lead: int,
    log_paths: Sequence[str],
    workspace_dir: Optional[Path] = None,
) -> Dict[str, Any]:
    all_threads = load_all_library_threads(storage_dir)
    cli_heads_by_id: Dict[str, Dict[str, Any]] = {
        str(row["id"]).lower(): row
        for row in cli_heads
        if isinstance(row, dict) and row.get("id")
    }
    lead_meta_by_id: Dict[str, Dict[str, Any]] = {
        str(rec["thread_id"]).lower(): rec for rec in lead_records
    }

    # Index hydraJobs[0].heads metadata from each lead in library.json.
    job_head_meta: Dict[str, Tuple[Dict[str, Any], Dict[str, Any]]] = {}
    lead_summaries: List[Dict[str, Any]] = []
    for rec in lead_records:
        lid = str(rec["thread_id"]).lower()
        row = all_threads.get(lid) or {}
        jobs = row.get("hydraJobs") or []
        first_job = jobs[0] if isinstance(jobs, list) and jobs and isinstance(jobs[0], dict) else {}
        job_heads = first_job.get("heads") if isinstance(first_job.get("heads"), list) else []
        for jh in job_heads:
            if isinstance(jh, dict) and jh.get("headID"):
                job_head_meta[str(jh["headID"]).lower()] = (first_job, jh)
        lead_summaries.append(
            {
                "lead_tag": rec.get("lead_tag"),
                "thread_id": rec.get("thread_id"),
                "prompt_sent_unix": rec.get("prompt_sent_unix"),
                "delegation_turn_ended_unix": rec.get("delegation_turn_ended_unix"),
                "job_started_unix": parse_iso_timestamp(first_job.get("startedAt")),
                "job_finished_unix": parse_iso_timestamp(first_job.get("finishedAt")),
                "job_ending": first_job.get("ending"),
                "heads_recorded_in_job": len(job_heads),
                "last_status": row.get("lastStatus"),
            }
        )

    # Collect every head thread ID from library, CLI heads, and lead job records.
    head_ids: Set[str] = set(cli_heads_by_id.keys()) | set(job_head_meta.keys())
    for tid, row in all_threads.items():
        parent_id = str(row.get("parentThreadID") or "").lower()
        if parent_id in lead_meta_by_id or isinstance(row.get("hydra"), dict):
            head_ids.add(tid)

    subagent_records: List[Dict[str, Any]] = []
    created_to_first_output: List[float] = []
    exec_to_first_output: List[float] = []
    admitted_start_latencies: List[float] = []
    delegated_to_first_output: List[float] = []
    created_to_exec_start: List[float] = []

    status_counts: Dict[str, int] = {}
    writer_expected = 0
    writer_landed = 0
    writer_files_on_disk = 0
    completed_with_report_count = 0
    report_format_ok_count = 0
    infra_failed_heads = 0
    flag_counts = {"too_many_open_files": 0, "http_503": 0, "timeout": 0}
    all_failure_samples: List[Dict[str, Any]] = []

    for hid in sorted(head_ids):
        lib_row = all_threads.get(hid) or {}
        cli_row = cli_heads_by_id.get(hid) or {}
        hydra = lib_row.get("hydra") if isinstance(lib_row.get("hydra"), dict) else {}
        job_pair = job_head_meta.get(hid)
        first_job = job_pair[0] if job_pair else {}
        job_head = job_pair[1] if job_pair else {}

        parent_id = str(lib_row.get("parentThreadID") or "").lower()
        lead_rec = lead_meta_by_id.get(parent_id, {})

        delegated_ts = (
            lead_rec.get("delegation_turn_ended_unix")
            or parse_iso_timestamp(first_job.get("startedAt"))
            or lead_rec.get("prompt_sent_unix")
        )
        created_ts = (
            parse_iso_timestamp(lib_row.get("createdAt"))
            or parse_iso_timestamp(cli_row.get("createdAt"))
            or parse_iso_timestamp(hydra.get("startedAt"))
        )
        queued_ts = parse_iso_timestamp(hydra.get("queuedAt"))
        admitted_ts_explicit = parse_iso_timestamp(hydra.get("admittedAt"))
        exec_started_ts = parse_iso_timestamp(hydra.get("executionStartedAt"))
        exec_finished_ts = parse_iso_timestamp(hydra.get("executionFinishedAt"))
        finished_ts = parse_iso_timestamp(hydra.get("finishedAt")) or exec_finished_ts
        landing_started_ts = parse_iso_timestamp(hydra.get("landingStartedAt"))
        landing_finished_ts = parse_iso_timestamp(hydra.get("landingFinishedAt"))

        first_output_ts, disk_failure_texts = _inspect_head_disk_thread(storage_dir, hid)
        if first_output_ts is None and hid in cli_history_fallbacks:
            for entry in cli_history_fallbacks[hid]:
                if not isinstance(entry, dict):
                    continue
                kind = str(entry.get("kind") or "").lower()
                if kind in ("assistant", "tool"):
                    ts = parse_iso_timestamp(entry.get("date") or entry.get("timestamp"))
                    if ts is not None and (first_output_ts is None or ts < first_output_ts):
                        first_output_ts = ts

        status = str(
            hydra.get("status")
            or job_head.get("status")
            or lib_row.get("lastStatus")
            or cli_row.get("lastStatus")
            or "unknown"
        )
        status_counts[status] = status_counts.get(status, 0) + 1

        owned_files = job_head.get("files") if isinstance(job_head.get("files"), list) else []
        is_writer = bool(owned_files) or bool(hydra.get("baseTree"))
        if is_writer:
            writer_expected += 1

        landing = hydra.get("landing") if isinstance(hydra.get("landing"), dict) else None
        landing_files = landing.get("files") if isinstance(landing, dict) and isinstance(landing.get("files"), list) else []
        landed_paths = [
            str(entry["path"])
            for entry in landing_files
            if isinstance(entry, dict) and isinstance(entry.get("path"), str) and entry["path"]
        ]
        landing_error = landing.get("error") if isinstance(landing, dict) else None
        landing_patch = landing.get("patchPath") if isinstance(landing, dict) else None
        landed_ok = bool(
            (landing is not None and len(landing_files) > 0 and not landing_patch and not landing_error)
            or (int(job_head.get("landedFiles") or 0) > 0 and not landing_error)
        )
        if is_writer and landed_ok:
            writer_landed += 1

        owned_files_on_disk: Optional[bool] = None
        if is_writer and workspace_dir is not None:
            check_paths = [str(p) for p in owned_files if isinstance(p, str) and p] or landed_paths
            owned_files_on_disk = bool(check_paths) and all(
                (workspace_dir / rel).is_file() for rel in check_paths
            )
            if owned_files_on_disk:
                writer_files_on_disk += 1

        head_provider_id = lib_row.get("provider") or cli_row.get("provider") or job_head.get("provider")
        provider_session_id = lib_row.get("providerSessionID") or cli_row.get("providerSessionID")

        summary_text_raw = hydra.get("summary")
        has_report = isinstance(summary_text_raw, str) and bool(summary_text_raw.strip())
        if isinstance(job_head.get("followedReportFormat"), bool):
            followed_report_format: Optional[bool] = bool(job_head["followedReportFormat"])
        elif status == "completed":
            followed_report_format = isinstance(hydra.get("reportNotes"), dict)
        else:
            followed_report_format = None
        if status == "completed" and has_report:
            completed_with_report_count += 1
        if status == "completed" and followed_report_format is True:
            report_format_ok_count += 1

        failure_texts: List[str] = list(disk_failure_texts)
        if status != "completed":
            summary_text = hydra.get("summary")
            if isinstance(summary_text, str) and summary_text.strip():
                failure_texts.append(summary_text.strip())
        if isinstance(landing_error, str) and landing_error.strip():
            failure_texts.append(f"landing error: {landing_error.strip()}")
        if isinstance(hydra.get("providerHistoryIssue"), str) and hydra["providerHistoryIssue"].strip():
            failure_texts.append(hydra["providerHistoryIssue"].strip())
        if isinstance(hydra.get("stopReason"), str) and hydra["stopReason"].strip():
            failure_texts.append(f"stopReason={hydra['stopReason']}")
        if hid in cli_history_fallbacks and status != "completed":
            for entry in cli_history_fallbacks[hid]:
                if isinstance(entry, dict) and str(entry.get("kind") or "").lower() == "notice":
                    txt = str(entry.get("text") or entry.get("message") or "").strip()
                    if txt:
                        failure_texts.append(txt)

        # Deduplicate failure texts while preserving order.
        dedup_failures: List[str] = []
        seen_fail: Set[str] = set()
        for txt in failure_texts:
            if txt not in seen_fail:
                seen_fail.add(txt)
                dedup_failures.append(txt)

        flags = _flag_texts(dedup_failures)
        for key in flag_counts:
            if flags[key]:
                flag_counts[key] += 1
        has_infra_flag = any(flags.values())
        if status != "completed" and has_infra_flag:
            infra_failed_heads += 1

        if status != "completed" or has_infra_flag or dedup_failures:
            all_failure_samples.append(
                {
                    "head_id": hid,
                    "lead_tag": lead_rec.get("lead_tag"),
                    "status": status,
                    "flags": flags,
                    "texts": dedup_failures[:5],
                }
            )

        # Start-latency metrics.
        c_to_fo = (
            max(0.0, first_output_ts - created_ts)
            if (first_output_ts is not None and created_ts is not None)
            else None
        )
        e_to_fo = (
            max(0.0, first_output_ts - exec_started_ts)
            if (first_output_ts is not None and exec_started_ts is not None)
            else None
        )
        d_to_fo = (
            max(0.0, first_output_ts - delegated_ts)
            if (first_output_ts is not None and delegated_ts is not None)
            else None
        )
        c_to_exec = (
            max(0.0, exec_started_ts - created_ts)
            if (exec_started_ts is not None and created_ts is not None)
            else None
        )

        # Admitted start time:
        # - If explicit `admittedAt` exists, measure `first_output - admittedAt`.
        # - If queued behind an admission cap (`queuedAt` present), measure `first_output - executionStartedAt`.
        # - Otherwise (immediately admitted, e.g. baseline main 3ad69add4), measure `first_output - createdAt`.
        admitted_start: Optional[float] = None
        if first_output_ts is not None:
            if admitted_ts_explicit is not None:
                admitted_start = max(0.0, first_output_ts - admitted_ts_explicit)
            elif queued_ts is not None and exec_started_ts is not None:
                admitted_start = max(0.0, first_output_ts - exec_started_ts)
            elif created_ts is not None:
                admitted_start = max(0.0, first_output_ts - created_ts)
            elif exec_started_ts is not None:
                admitted_start = max(0.0, first_output_ts - exec_started_ts)

        if c_to_fo is not None:
            created_to_first_output.append(c_to_fo)
        if e_to_fo is not None:
            exec_to_first_output.append(e_to_fo)
        if d_to_fo is not None:
            delegated_to_first_output.append(d_to_fo)
        if c_to_exec is not None:
            created_to_exec_start.append(c_to_exec)
        if admitted_start is not None:
            admitted_start_latencies.append(admitted_start)

        subagent_records.append(
            {
                "head_id": hid,
                "parent_thread_id": parent_id or None,
                "lead_tag": lead_rec.get("lead_tag"),
                "name": job_head.get("name"),
                "provider": head_provider_id,
                "provider_session_id": provider_session_id,
                "is_writer": is_writer,
                "owned_files": owned_files,
                "landed_paths": landed_paths,
                "owned_files_on_disk": owned_files_on_disk,
                "status": status,
                "has_report": has_report,
                "followed_report_format": followed_report_format,
                "delegated_unix": delegated_ts,
                "created_unix": created_ts,
                "queued_unix": queued_ts,
                "execution_started_unix": exec_started_ts,
                "first_output_unix": first_output_ts,
                "execution_finished_unix": exec_finished_ts,
                "finished_unix": finished_ts,
                "landing_started_unix": landing_started_ts,
                "landing_finished_unix": landing_finished_ts,
                "landed": landed_ok if is_writer else None,
                "landed_files": len(landing_files) if landing is not None else int(job_head.get("landedFiles") or 0),
                "admitted_start_s": round(admitted_start, 3) if admitted_start is not None else None,
                "created_to_first_output_s": round(c_to_fo, 3) if c_to_fo is not None else None,
                "execution_to_first_output_s": round(e_to_fo, 3) if e_to_fo is not None else None,
                "failure_texts": dedup_failures,
                "flags": flags,
            }
        )

    expected_total = len(lead_records) * expected_heads_per_lead
    log_flags = _scan_app_log_infra_flags(log_paths)

    def _dist(vals: Sequence[float]) -> Dict[str, Optional[float]]:
        if not vals:
            return {"count": 0, "p50_s": None, "p95_s": None, "max_s": None}
        return {
            "count": len(vals),
            "p50_s": round(percentile(vals, 0.50) or 0.0, 3),
            "p95_s": round(percentile(vals, 0.95) or 0.0, 3),
            "max_s": round(max(vals), 3),
        }

    return {
        "expected_total": expected_total,
        "observed_total": len(subagent_records),
        "completed_count": status_counts.get("completed", 0),
        "completed_with_report_count": completed_with_report_count,
        "report_format_ok_count": report_format_ok_count,
        "failed_count": status_counts.get("failed", 0),
        "stopped_count": status_counts.get("stopped", 0),
        "running_count": status_counts.get("running", 0),
        "status_counts": status_counts,
        "writer_expected": writer_expected,
        "writer_landed": writer_landed,
        "writer_files_on_disk": writer_files_on_disk if workspace_dir is not None else None,
        "infra_failed_heads": infra_failed_heads,
        "head_flag_counts": flag_counts,
        "app_log_flags": log_flags,
        "admitted_start_latency": _dist(admitted_start_latencies),
        "created_to_first_output_latency": _dist(created_to_first_output),
        "execution_to_first_output_latency": _dist(exec_to_first_output),
        "delegated_to_first_output_latency": _dist(delegated_to_first_output),
        "created_to_execution_start_latency": _dist(created_to_exec_start),
        "failure_samples": all_failure_samples[:50],
        "leads": lead_summaries,
        "subagents": subagent_records,
    }


def evaluate_thresholds(summary: Dict[str, Any]) -> Dict[str, Any]:
    probe = summary.get("scale_probe") or {}
    lat = probe.get("latency") or {}
    mem = probe.get("memory") or {}
    sub = summary.get("subagents_summary") or {}
    run_info = summary.get("run") or {}
    canary_info = summary.get("host_canary") or {}

    ge_100 = lat.get("ge_100_ms")
    unanswered_ms = lat.get("unanswered_ping_ms")
    stall_ok = (
        isinstance(ge_100, int)
        and ge_100 <= OWNER_MAX_STALL_GE_100MS
        and (unanswered_ms is None or float(unanswered_ms) < 100.0)
    )

    p99_ms = lat.get("p99_ms")
    p99_ok = isinstance(p99_ms, (int, float)) and float(p99_ms) < OWNER_P99_LATENCY_MS

    peak_phys = mem.get("peak_phys_footprint_bytes")
    peak_mem_ok = isinstance(peak_phys, (int, float)) and float(peak_phys) <= OWNER_PEAK_FOOTPRINT_BYTES

    settled_delta = mem.get("settled_minus_idle_bytes")
    settled_ok = isinstance(settled_delta, (int, float)) and float(settled_delta) <= OWNER_SETTLED_DELTA_BYTES

    head_flags = sub.get("head_flag_counts") or {}
    log_flags = sub.get("app_log_flags") or {}
    expected_total = int(sub.get("expected_total") or 0)
    completed_count = int(sub.get("completed_count") or 0)
    timed_out = bool(run_info.get("timed_out"))
    crashed = bool(run_info.get("crashed"))
    infra_flag_total = (
        int(head_flags.get("too_many_open_files", 0))
        + int(head_flags.get("http_503", 0))
        + int(head_flags.get("timeout", 0))
        + int(log_flags.get("too_many_open_files_count", 0))
        + int(log_flags.get("http_503_count", 0))
    )
    infra_ok = (
        not timed_out
        and not crashed
        and int(sub.get("infra_failed_heads") or 0) == 0
        and infra_flag_total == 0
        and expected_total > 0
        and completed_count == expected_total
    )

    admitted_p95 = (sub.get("admitted_start_latency") or {}).get("p95_s")
    start_ok = (
        isinstance(admitted_p95, (int, float))
        and float(admitted_p95) <= OWNER_ADMITTED_START_P95_S
        and int((sub.get("admitted_start_latency") or {}).get("count") or 0) > 0
    )

    probe_ok = bool(probe.get("present")) and int(probe.get("sample_count") or 0) > 0
    canary_ok = canary_info.get("status") == "pass"

    checks: Dict[str, Dict[str, Any]] = {
        "probe_telemetry_present": {
            "passed": probe_ok,
            "actual": {"present": probe.get("present"), "sample_count": probe.get("sample_count")},
            "threshold": "ScaleProbe NDJSON present with >= 1 sample",
        },
        "host_canary_clean": {
            "passed": canary_ok,
            "actual": canary_info.get("status"),
            "threshold": "pass",
        },
        "no_stall_ge_100ms": {
            "passed": stall_ok,
            "actual": {"ge_100_ms": ge_100, "unanswered_ping_ms": unanswered_ms},
            "threshold": "== 0 stalls >= 100 ms",
        },
        "main_thread_p99_under_33ms": {
            "passed": p99_ok,
            "actual": p99_ms,
            "threshold": f"< {OWNER_P99_LATENCY_MS} ms",
        },
        "peak_footprint_le_2gb": {
            "passed": peak_mem_ok,
            "actual": peak_phys,
            "threshold": f"<= {OWNER_PEAK_FOOTPRINT_BYTES} bytes (2.0 GiB)",
        },
        "settled_within_300mb_of_idle": {
            "passed": settled_ok,
            "actual": settled_delta,
            "threshold": f"<= {OWNER_SETTLED_DELTA_BYTES} bytes (300.0 MiB)",
        },
        "no_infra_limit_failures": {
            "passed": infra_ok,
            "actual": {
                "completed": completed_count,
                "expected": expected_total,
                "failed": sub.get("failed_count"),
                "infra_failed_heads": sub.get("infra_failed_heads"),
                "head_flags": head_flags,
                "app_log_emfile": log_flags.get("too_many_open_files_count", 0),
                "app_log_503": log_flags.get("http_503_count", 0),
                "timed_out": timed_out,
                "crashed": crashed,
            },
            "threshold": "0 infra-limit failures (EMFILE/503/timeout) and all expected heads completed",
        },
        "admitted_start_p95_le_10s": {
            "passed": start_ok,
            "actual": admitted_p95,
            "threshold": f"<= {OWNER_ADMITTED_START_P95_S} s",
        },
    }

    failed_names = [name for name, entry in checks.items() if not entry["passed"]]
    return {
        "all_passed": len(failed_names) == 0,
        "failed": failed_names,
        "checks": checks,
    }


# ---------------------------------------------------------------------------
# Mode validation, Markdown reporting and A/B comparison
# ---------------------------------------------------------------------------


def summary_mode(summary: Dict[str, Any]) -> Optional[str]:
    raw = summary.get("mode") or (summary.get("config") or {}).get("mode")
    if isinstance(raw, str) and raw.strip():
        return raw.strip().lower()
    header = (summary.get("scale_probe") or {}).get("header")
    if isinstance(header, dict) and isinstance(header.get("windowed"), bool):
        return "window" if header["windowed"] else "headless"
    return None


def assert_comparable_modes(
    base: Dict[str, Any],
    candidate_mode: Optional[str],
    *,
    base_label: str = "baseline",
    candidate_label: str = "candidate",
    candidate_config: Optional[Dict[str, Any]] = None,
) -> str:
    base_mode = summary_mode(base)
    if base_mode not in ("window", "headless"):
        raise SystemExit(
            f"Refusing to compare: {base_label} summary has unknown/missing mode ({base_mode!r}); "
            "re-run baseline with the current harness recording 'mode' ('window' or 'headless')."
        )
    if candidate_mode not in ("window", "headless"):
        raise SystemExit(
            f"Refusing to compare: {candidate_label} summary has unknown/missing mode ({candidate_mode!r})."
        )
    if base_mode != candidate_mode:
        raise SystemExit(
            f"Refusing to compare across modes: {base_label} mode is {base_mode!r}, "
            f"but {candidate_label} mode is {candidate_mode!r}. "
            "Compare window runs only against window baselines, and headless only against headless."
        )
    base_cfg = base.get("config")
    if isinstance(base_cfg, dict) and isinstance(candidate_config, dict):
        if (
            base_cfg.get("head_provider") == "tivanoCode"
            and candidate_config.get("head_provider") == "tivanoCode"
        ):
            mismatches: List[str] = []
            for key in _COMPARABLE_SHAPE_KEYS:
                b_val = base_cfg.get(key)
                c_val = candidate_config.get(key)
                if b_val is None or c_val is None:
                    continue
                if isinstance(b_val, (int, float)) and isinstance(c_val, (int, float)):
                    if abs(float(b_val) - float(c_val)) > 1e-6:
                        mismatches.append(f"{key} ({b_val} vs {c_val})")
                elif b_val != c_val:
                    mismatches.append(f"{key} ({b_val!r} vs {c_val!r})")
            if mismatches:
                raise SystemExit(
                    f"Refusing to compare Tivano Code runs with different workload shapes "
                    f"({base_label} vs {candidate_label}): {', '.join(mismatches)}."
                )
    return base_mode


def _fmt_delta(base_val: Optional[float], cand_val: Optional[float], unit: str, scale: float = 1.0) -> str:
    if base_val is None or cand_val is None:
        return "n/a"
    diff = (cand_val - base_val) / scale
    sign = "+" if diff > 0 else ""
    if base_val != 0:
        pct = ((cand_val - base_val) / abs(base_val)) * 100.0
        return f"{sign}{diff:.2f} {unit} ({sign}{pct:.1f}%)"
    return f"{sign}{diff:.2f} {unit}"


def _stall_bucket(probe: Dict[str, Any], phase: str, stall_class: str) -> Optional[Dict[str, Any]]:
    attr = probe.get("stall_attribution")
    if not isinstance(attr, dict):
        return None
    phase_map = attr.get(phase)
    if not isinstance(phase_map, dict):
        return None
    bucket = phase_map.get(stall_class)
    return bucket if isinstance(bucket, dict) else None


def _fmt_stall_bucket(bucket: Optional[Dict[str, Any]]) -> str:
    if not isinstance(bucket, dict):
        return "n/a"
    return (
        f"{bucket.get('ge_33_ms', 0)} / {bucket.get('ge_50_ms', 0)} / {bucket.get('ge_100_ms', 0)} "
        f"({format_ms(bucket.get('max_ms'))})"
    )


def _fmt_provider_engine(cfg: Dict[str, Any]) -> str:
    provider = str(cfg.get("head_provider") or "unknown")
    engine = cfg.get("tivano_code_engine")
    # Older summaries recorded the replaced engine; keep labeling it beside the provider.
    if provider == "tivanoCode" and isinstance(engine, str) and engine.strip():
        return f"`{provider}` (`{engine.strip()}`)"
    return f"`{provider}`"


def _fmt_runtime_left_after_quit(rt: Dict[str, Any]) -> str:
    left = rt.get("left_after_clean_quit")
    if left is None:
        return "n/a"
    if left:
        pids = rt.get("leftover_pids_after_clean_quit") or []
        return f"YES ({', '.join(str(p) for p in pids)})" if pids else "YES"
    return "no"


def render_comparison_markdown(base: Dict[str, Any], candidate: Dict[str, Any]) -> str:
    mode = assert_comparable_modes(
        base,
        summary_mode(candidate),
        base_label=str(base.get("run_id") or "baseline"),
        candidate_label=str(candidate.get("run_id") or "candidate"),
        candidate_config=candidate.get("config") if isinstance(candidate.get("config"), dict) else None,
    )
    b_cfg = base.get("config") or {}
    c_cfg = candidate.get("config") or {}
    b_probe = base.get("scale_probe") or {}
    c_probe = candidate.get("scale_probe") or {}
    b_lat = b_probe.get("latency") or {}
    c_lat = c_probe.get("latency") or {}
    b_mem = b_probe.get("memory") or {}
    c_mem = c_probe.get("memory") or {}
    b_res = b_probe.get("resources") or {}
    c_res = c_probe.get("resources") or {}
    b_ext = base.get("external_monitor") or {}
    c_ext = candidate.get("external_monitor") or {}
    b_rt = b_ext.get("tivano_code_runtime") or {}
    c_rt = c_ext.get("tivano_code_runtime") or {}
    b_sub = base.get("subagents_summary") or {}
    c_sub = candidate.get("subagents_summary") or {}
    b_thr = base.get("thresholds") or {}
    c_thr = candidate.get("thresholds") or {}

    base_label = str(b_cfg.get("label") or base.get("run_id") or "baseline")
    cand_label = str(c_cfg.get("label") or candidate.get("run_id") or "candidate")

    show_tivano_code_rows = (
        b_cfg.get("head_provider") == "tivanoCode"
        or c_cfg.get("head_provider") == "tivanoCode"
        or int(b_rt.get("peak_process_count") or 0) > 0
        or int(c_rt.get("peak_process_count") or 0) > 0
    )

    rows: List[Tuple[str, str, str, str]] = []
    if show_tivano_code_rows:
        rows.append(
            (
                "Head provider / engine",
                _fmt_provider_engine(b_cfg),
                _fmt_provider_engine(c_cfg),
                "—",
            )
        )
    rows.extend(
        [
            (
                "RLIMIT_NOFILE at start (soft / hard)",
                f"{b_res.get('rlimit_nofile_soft', 'n/a')} / {b_res.get('rlimit_nofile_hard', 'n/a')}",
                f"{c_res.get('rlimit_nofile_soft', 'n/a')} / {c_res.get('rlimit_nofile_hard', 'n/a')}",
                _fmt_delta(b_res.get("rlimit_nofile_soft"), c_res.get("rlimit_nofile_soft"), "FDs"),
            ),
        (
            "Main-thread p50",
            format_ms(b_lat.get("p50_ms")),
            format_ms(c_lat.get("p50_ms")),
            _fmt_delta(b_lat.get("p50_ms"), c_lat.get("p50_ms"), "ms"),
        ),
        (
            "Main-thread p95",
            format_ms(b_lat.get("p95_ms")),
            format_ms(c_lat.get("p95_ms")),
            _fmt_delta(b_lat.get("p95_ms"), c_lat.get("p95_ms"), "ms"),
        ),
        (
            "Main-thread p99 (< 33 ms)",
            format_ms(b_lat.get("p99_ms")),
            format_ms(c_lat.get("p99_ms")),
            _fmt_delta(b_lat.get("p99_ms"), c_lat.get("p99_ms"), "ms"),
        ),
        (
            "Main-thread max",
            format_ms(b_lat.get("max_ms")),
            format_ms(c_lat.get("max_ms")),
            _fmt_delta(b_lat.get("max_ms"), c_lat.get("max_ms"), "ms"),
        ),
        (
            "Stalls >= 100 ms (== 0)",
            str(b_lat.get("ge_100_ms", "n/a")),
            str(c_lat.get("ge_100_ms", "n/a")),
            _fmt_delta(b_lat.get("ge_100_ms"), c_lat.get("ge_100_ms"), "stalls"),
        ),
        (
            "Stalls >= 33 ms / >= 250 ms / >= 1000 ms",
            f"{b_lat.get('ge_33_ms', 'n/a')} / {b_lat.get('ge_250_ms', 'n/a')} / {b_lat.get('ge_1000_ms', 'n/a')}",
            f"{c_lat.get('ge_33_ms', 'n/a')} / {c_lat.get('ge_250_ms', 'n/a')} / {c_lat.get('ge_1000_ms', 'n/a')}",
            "—",
        ),
        (
            "Stalls (switch, overall) >=33 / >=50 / >=100 ms (max)",
            _fmt_stall_bucket(_stall_bucket(b_probe, "overall", "switch")),
            _fmt_stall_bucket(_stall_bucket(c_probe, "overall", "switch")),
            _fmt_delta(
                (_stall_bucket(b_probe, "overall", "switch") or {}).get("ge_33_ms"),
                (_stall_bucket(c_probe, "overall", "switch") or {}).get("ge_33_ms"),
                "stalls",
            ),
        ),
        (
            "Stalls (background, overall) >=33 / >=50 / >=100 ms (max)",
            _fmt_stall_bucket(_stall_bucket(b_probe, "overall", "background")),
            _fmt_stall_bucket(_stall_bucket(c_probe, "overall", "background")),
            _fmt_delta(
                (_stall_bucket(b_probe, "overall", "background") or {}).get("ge_33_ms"),
                (_stall_bucket(c_probe, "overall", "background") or {}).get("ge_33_ms"),
                "stalls",
            ),
        ),
        (
            "Stalls (switch, active) >=33 / >=50 / >=100 ms (max)",
            _fmt_stall_bucket(_stall_bucket(b_probe, "active", "switch")),
            _fmt_stall_bucket(_stall_bucket(c_probe, "active", "switch")),
            _fmt_delta(
                (_stall_bucket(b_probe, "active", "switch") or {}).get("ge_33_ms"),
                (_stall_bucket(c_probe, "active", "switch") or {}).get("ge_33_ms"),
                "stalls",
            ),
        ),
        (
            "Stalls (background, active) >=33 / >=50 / >=100 ms (max)",
            _fmt_stall_bucket(_stall_bucket(b_probe, "active", "background")),
            _fmt_stall_bucket(_stall_bucket(c_probe, "active", "background")),
            _fmt_delta(
                (_stall_bucket(b_probe, "active", "background") or {}).get("ge_33_ms"),
                (_stall_bucket(c_probe, "active", "background") or {}).get("ge_33_ms"),
                "stalls",
            ),
        ),
        (
            "Lead rotations / stalls dropped",
            f"{b_probe.get('rotation_count', 'n/a')} / {b_probe.get('stalls_dropped', 'n/a')}",
            f"{c_probe.get('rotation_count', 'n/a')} / {c_probe.get('stalls_dropped', 'n/a')}",
            "—",
        ),
        (
            "Idle phys_footprint",
            format_mib(b_mem.get("idle_phys_footprint_bytes")),
            format_mib(c_mem.get("idle_phys_footprint_bytes")),
            _fmt_delta(b_mem.get("idle_phys_footprint_bytes"), c_mem.get("idle_phys_footprint_bytes"), "MiB", MIB),
        ),
        (
            "Peak phys_footprint (<= 2048 MiB)",
            format_mib(b_mem.get("peak_phys_footprint_bytes")),
            format_mib(c_mem.get("peak_phys_footprint_bytes")),
            _fmt_delta(b_mem.get("peak_phys_footprint_bytes"), c_mem.get("peak_phys_footprint_bytes"), "MiB", MIB),
        ),
        (
            "Settled - idle phys_footprint (<= 300 MiB)",
            format_mib(b_mem.get("settled_minus_idle_bytes")),
            format_mib(c_mem.get("settled_minus_idle_bytes")),
            _fmt_delta(b_mem.get("settled_minus_idle_bytes"), c_mem.get("settled_minus_idle_bytes"), "MiB", MIB),
        ),
        (
            "Peak open FDs (probe / lsof)",
            f"{b_res.get('peak_open_fds', 'n/a')} / {b_ext.get('peak_app_open_fds', 'n/a')}",
            f"{c_res.get('peak_open_fds', 'n/a')} / {c_ext.get('peak_app_open_fds', 'n/a')}",
            _fmt_delta(b_res.get("peak_open_fds"), c_res.get("peak_open_fds"), "FDs"),
        ),
        (
            "Peak threads",
            str(b_res.get("peak_thread_count", "n/a")),
            str(c_res.get("peak_thread_count", "n/a")),
            _fmt_delta(b_res.get("peak_thread_count"), c_res.get("peak_thread_count"), "threads"),
        ),
        (
            "Peak process tree count / RSS",
            f"{b_ext.get('peak_tree_process_count', 'n/a')} / {format_mib(b_ext.get('peak_tree_rss_bytes'))}",
            f"{c_ext.get('peak_tree_process_count', 'n/a')} / {format_mib(c_ext.get('peak_tree_rss_bytes'))}",
            _fmt_delta(b_ext.get("peak_tree_rss_bytes"), c_ext.get("peak_tree_rss_bytes"), "MiB", MIB),
        ),
        *(
            [
                (
                    "tivano-code-runtime count (peak / settle)",
                    f"{b_rt.get('peak_process_count', 'n/a')} / {b_rt.get('final_settle_process_count', 'n/a')}",
                    f"{c_rt.get('peak_process_count', 'n/a')} / {c_rt.get('final_settle_process_count', 'n/a')}",
                    _fmt_delta(b_rt.get("peak_process_count"), c_rt.get("peak_process_count"), "procs"),
                ),
                (
                    "tivano-code-runtime peak RSS",
                    format_mib(b_rt.get("peak_rss_bytes")),
                    format_mib(c_rt.get("peak_rss_bytes")),
                    _fmt_delta(b_rt.get("peak_rss_bytes"), c_rt.get("peak_rss_bytes"), "MiB", MIB),
                ),
                (
                    "tivano-code-runtime settled RSS",
                    format_mib(b_rt.get("settled_rss_bytes")),
                    format_mib(c_rt.get("settled_rss_bytes")),
                    _fmt_delta(b_rt.get("settled_rss_bytes"), c_rt.get("settled_rss_bytes"), "MiB", MIB),
                ),
                (
                    "tivano-code-runtime peak footprint",
                    format_mib(b_rt.get("peak_phys_footprint_bytes")),
                    format_mib(c_rt.get("peak_phys_footprint_bytes")),
                    _fmt_delta(b_rt.get("peak_phys_footprint_bytes"), c_rt.get("peak_phys_footprint_bytes"), "MiB", MIB),
                ),
                (
                    "tivano-code-runtime settled footprint",
                    format_mib(b_rt.get("settled_phys_footprint_bytes")),
                    format_mib(c_rt.get("settled_phys_footprint_bytes")),
                    _fmt_delta(b_rt.get("settled_phys_footprint_bytes"), c_rt.get("settled_phys_footprint_bytes"), "MiB", MIB),
                ),
                (
                    "tivano-code-runtime left after clean quit",
                    _fmt_runtime_left_after_quit(b_rt),
                    _fmt_runtime_left_after_quit(c_rt),
                    "—",
                ),
            ]
            if show_tivano_code_rows
            else []
        ),
        (
            "Sub-agents completed / expected",
            f"{b_sub.get('completed_count', 'n/a')} / {b_sub.get('expected_total', 'n/a')}",
            f"{c_sub.get('completed_count', 'n/a')} / {c_sub.get('expected_total', 'n/a')}",
            _fmt_delta(b_sub.get("completed_count"), c_sub.get("completed_count"), "heads"),
        ),
        (
            "Sub-agent infra-limit failures",
            str(b_sub.get("infra_failed_heads", "n/a")),
            str(c_sub.get("infra_failed_heads", "n/a")),
            _fmt_delta(b_sub.get("infra_failed_heads"), c_sub.get("infra_failed_heads"), "heads"),
        ),
        (
            "Admitted start p95 (<= 10 s)",
            format_sec((b_sub.get("admitted_start_latency") or {}).get("p95_s")),
            format_sec((c_sub.get("admitted_start_latency") or {}).get("p95_s")),
            _fmt_delta(
                (b_sub.get("admitted_start_latency") or {}).get("p95_s"),
                (c_sub.get("admitted_start_latency") or {}).get("p95_s"),
                "s",
            ),
        ),
        (
            "Created -> first output p95",
            format_sec((b_sub.get("created_to_first_output_latency") or {}).get("p95_s")),
            format_sec((c_sub.get("created_to_first_output_latency") or {}).get("p95_s")),
            _fmt_delta(
                (b_sub.get("created_to_first_output_latency") or {}).get("p95_s"),
                (c_sub.get("created_to_first_output_latency") or {}).get("p95_s"),
                "s",
            ),
        ),
        (
            "Active phase wall time",
            format_sec((base.get("phases") or {}).get("active_duration_sec")),
            format_sec((candidate.get("phases") or {}).get("active_duration_sec")),
            _fmt_delta(
                (base.get("phases") or {}).get("active_duration_sec"),
                (candidate.get("phases") or {}).get("active_duration_sec"),
                "s",
            ),
        ),
        (
            "Owner thresholds",
            "PASS" if b_thr.get("all_passed") else f"FAIL ({', '.join(b_thr.get('failed') or [])})",
            "PASS" if c_thr.get("all_passed") else f"FAIL ({', '.join(c_thr.get('failed') or [])})",
            "—",
        ),
        ]
    )

    lines = [
        f"## A/B Comparison ({mode} mode): `{base_label}` vs `{cand_label}`",
        "",
        f"| Metric | Baseline (`{base_label}`) | Candidate (`{cand_label}`) | Delta |",
        "| --- | ---: | ---: | ---: |",
    ]
    for metric, b_val, c_val, delta in rows:
        lines.append(f"| {metric} | {b_val} | {c_val} | {delta} |")
    return "\n".join(lines) + "\n"


def render_summary_markdown(summary: Dict[str, Any], comparison_md: Optional[str] = None) -> str:
    cfg = summary.get("config") or {}
    phases = summary.get("phases") or {}
    probe = summary.get("scale_probe") or {}
    lat = probe.get("latency") or {}
    mem = probe.get("memory") or {}
    res = probe.get("resources") or {}
    ext = summary.get("external_monitor") or {}
    sub = summary.get("subagents_summary") or {}
    thr = summary.get("thresholds") or {}
    checks = thr.get("checks") or {}

    mode = summary_mode(summary) or "unknown"
    rotate_note = (
        f", rotate `{cfg.get('rotate_seconds')}` s"
        if mode == "window" and cfg.get("rotate_seconds") is not None
        else ""
    )
    provider_note = (
        f"`{cfg.get('head_provider')}` / engine `{cfg.get('tivano_code_engine')}`"
        if cfg.get("head_provider") == "tivanoCode" and cfg.get("tivano_code_engine")
        else f"`{cfg.get('head_provider')}`"
    )
    verdict = "PASS" if thr.get("all_passed") else "FAIL"
    lines: List[str] = [
        f"# Hydra Scale Benchmark Summary — `{summary.get('run_id')}` ({verdict})",
        "",
        "## Configuration",
        "",
        f"- **Mode**: `{mode}`{rotate_note} | **Label**: `{cfg.get('label')}` | **Source**: `{cfg.get('source_dir')}`",
        f"- **App**: `{cfg.get('app_bundle')}`",
        f"- **Shape**: `{cfg.get('leads')}` leads × `{cfg.get('heads')}` sub-agents ({provider_note}), "
        f"rate `{cfg.get('rate')}` deltas/s, duration `{cfg.get('duration')}` s, tool every `{cfg.get('tool_every')}` s "
        f"(`{cfg.get('tool_lines')}` lines), writers `{cfg.get('writers')}`, stagger `{cfg.get('stagger_ms')}` ms, "
        f"child `RLIMIT_NOFILE={cfg.get('nofile')}`, seed `{cfg.get('seed')}`",
        f"- **Phases**: idle `{format_sec(phases.get('idle_duration_sec'))}`, "
        f"active `{format_sec(phases.get('active_duration_sec'))}`, "
        f"settle `{format_sec(phases.get('settle_duration_sec'))}`",
        "",
        "## Owner-Commission Thresholds",
        "",
        "| Check | Result | Threshold | Actual |",
        "| --- | :---: | --- | --- |",
    ]

    for name, entry in checks.items():
        status = "PASS" if entry.get("passed") else "FAIL"
        actual = entry.get("actual")
        if isinstance(actual, dict):
            actual_str = ", ".join(f"{k}={v}" for k, v in actual.items())
        elif name in ("peak_footprint_le_2gb", "settled_within_300mb_of_idle") and isinstance(actual, (int, float)):
            actual_str = format_mib(actual)
        elif name == "main_thread_p99_under_33ms" and isinstance(actual, (int, float)):
            actual_str = format_ms(actual)
        elif name == "admitted_start_p95_le_10s" and isinstance(actual, (int, float)):
            actual_str = format_sec(actual)
        else:
            actual_str = str(actual)
        lines.append(f"| `{name}` | **{status}** | {entry.get('threshold')} | {actual_str} |")

    lines.extend(
        [
            "",
            "## Main-Thread Latency & App Footprint (ScaleProbe)",
            "",
            f"- **Samples**: `{lat.get('count', 0)}` pings across `{probe.get('sample_count', 0)}` 1 Hz snapshots "
            f"(summary line present: `{probe.get('summary_present')}`, reason: `{probe.get('summary_reason')}`)",
            f"- **Latency**: p50 `{format_ms(lat.get('p50_ms'))}`, p95 `{format_ms(lat.get('p95_ms'))}`, "
            f"p99 `{format_ms(lat.get('p99_ms'))}`, max `{format_ms(lat.get('max_ms'))}`",
            f"- **Stall counts**: >=16 ms `{lat.get('ge_16_ms', 0)}`, >=33 ms `{lat.get('ge_33_ms', 0)}`, "
            f">=50 ms `{lat.get('ge_50_ms', 0)}`, >=100 ms `{lat.get('ge_100_ms', 0)}`, "
            f">=250 ms `{lat.get('ge_250_ms', 0)}`, >=1000 ms `{lat.get('ge_1000_ms', 0)}`",
            f"- **Memory (`phys_footprint`)**: idle `{format_mib(mem.get('idle_phys_footprint_bytes'))}`, "
            f"peak `{format_mib(mem.get('peak_phys_footprint_bytes'))}`, "
            f"settled `{format_mib(mem.get('settled_phys_footprint_bytes'))}`, "
            f"settled − idle `{format_mib(mem.get('settled_minus_idle_bytes'))}` "
            f"(peak RSS `{format_mib(mem.get('peak_resident_bytes'))}`)",
            f"- **FDs & Threads**: `RLIMIT_NOFILE` at start soft=`{res.get('rlimit_nofile_soft')}` / hard=`{res.get('rlimit_nofile_hard')}`, "
            f"peak open FDs `{res.get('peak_open_fds')}` (final `{res.get('final_open_fds')}`), "
            f"peak threads `{res.get('peak_thread_count')}` (final `{res.get('final_thread_count')}`)",
        ]
    )

    stall_attr = probe.get("stall_attribution")
    if isinstance(stall_attr, dict):
        window_s = probe.get("switch_attribution_seconds", SWITCH_ATTRIBUTION_SECONDS)
        lines.extend(
            [
                "",
                "### Stall Attribution (Informational)",
                "",
                f"- **Window**: `switch` = ping sent within `{window_s}` s after a lead rotation, "
                f"`background` otherwise (`rotations={probe.get('rotation_count', 0)}`, "
                f"`stalls_dropped={probe.get('stalls_dropped', 0)}`; `no_stall_ge_100ms` still counts every stall)",
                "",
                "| Phase | Switch (`>=33 / >=50 / >=100 ms`, max) | Background (`>=33 / >=50 / >=100 ms`, max) |",
                "| --- | ---: | ---: |",
            ]
        )
        for phase_name in _STALL_PHASES:
            sw_cell = _fmt_stall_bucket(_stall_bucket(probe, phase_name, "switch"))
            bg_cell = _fmt_stall_bucket(_stall_bucket(probe, phase_name, "background"))
            lines.append(f"| `{phase_name}` | {sw_cell} | {bg_cell} |")

    rt = ext.get("tivano_code_runtime") or {}
    writer_disk_str = (
        f" (on disk `{sub.get('writer_files_on_disk')}` / `{sub.get('writer_expected')}`)"
        if sub.get("writer_files_on_disk") is not None
        else ""
    )
    report_str = (
        f", with report `{sub.get('completed_with_report_count')}` "
        f"(v2 trailer ok `{sub.get('report_format_ok_count')}`)"
        if sub.get("completed_with_report_count") is not None
        else ""
    )
    lines.extend(
        [
            "",
            "## External Monitor (1 Hz)",
            "",
            f"- **Process tree**: peak `{ext.get('peak_tree_process_count')}` processes "
            f"(peak `{ext.get('peak_descendant_count')}` descendants, final settle `{ext.get('final_settle_descendant_count')}`)",
            f"- **RSS**: peak tree `{format_mib(ext.get('peak_tree_rss_bytes'))}`, "
            f"peak app `{format_mib(ext.get('peak_app_rss_bytes'))}`",
            f"- **`tivano-code-runtime` helper**: peak `{rt.get('peak_process_count', 0)}` / "
            f"settle `{rt.get('final_settle_process_count', 0)}` processes "
            f"(unique PIDs `{rt.get('observed_unique_pids', 0)}`), "
            f"peak RSS `{format_mib(rt.get('peak_rss_bytes'))}`, "
            f"settled RSS `{format_mib(rt.get('settled_rss_bytes'))}`, "
            f"peak footprint `{format_mib(rt.get('peak_phys_footprint_bytes'))}`, "
            f"settled footprint `{format_mib(rt.get('settled_phys_footprint_bytes'))}`, "
            f"left after clean quit `{_fmt_runtime_left_after_quit(rt)}`",
            f"- **Open FDs (lsof)**: peak `{ext.get('peak_app_open_fds')}`",
            f"- **Host memory & load**: min `vm_stat` free `{format_mib(ext.get('min_vm_free_bytes'))}` "
            f"(reclaimable `{format_mib(ext.get('min_vm_reclaimable_bytes'))}`), "
            f"load avg 1m peak `{ext.get('peak_load_1m')}` / mean `{ext.get('mean_load_1m')}`",
            "",
            "## Sub-Agent Outcomes & Start Latency",
            "",
            f"- **Counts**: observed `{sub.get('observed_total')}` / expected `{sub.get('expected_total')}` — "
            f"completed `{sub.get('completed_count')}`{report_str}, failed `{sub.get('failed_count')}`, "
            f"stopped `{sub.get('stopped_count')}`, running `{sub.get('running_count')}`",
            f"- **Writers landed**: `{sub.get('writer_landed')}` / `{sub.get('writer_expected')}`{writer_disk_str}",
        ]
    )
    lines.extend(
        [
            f"- **Admitted start latency**: p50 `{format_sec((sub.get('admitted_start_latency') or {}).get('p50_s'))}`, "
            f"p95 `{format_sec((sub.get('admitted_start_latency') or {}).get('p95_s'))}`, "
            f"max `{format_sec((sub.get('admitted_start_latency') or {}).get('max_s'))}`",
            f"- **Created -> first output**: p50 `{format_sec((sub.get('created_to_first_output_latency') or {}).get('p50_s'))}`, "
            f"p95 `{format_sec((sub.get('created_to_first_output_latency') or {}).get('p95_s'))}`, "
            f"max `{format_sec((sub.get('created_to_first_output_latency') or {}).get('max_s'))}`",
            f"- **Execution start -> first output**: p50 `{format_sec((sub.get('execution_to_first_output_latency') or {}).get('p50_s'))}`, "
            f"p95 `{format_sec((sub.get('execution_to_first_output_latency') or {}).get('p95_s'))}`, "
            f"max `{format_sec((sub.get('execution_to_first_output_latency') or {}).get('max_s'))}`",
            f"- **Infra-limit flags (heads)**: `Too many open files`=`{(sub.get('head_flag_counts') or {}).get('too_many_open_files', 0)}`, "
            f"`503`=`{(sub.get('head_flag_counts') or {}).get('http_503', 0)}`, "
            f"`timeout`=`{(sub.get('head_flag_counts') or {}).get('timeout', 0)}`",
            f"- **Infra-limit flags (app log)**: `Too many open files`=`{(sub.get('app_log_flags') or {}).get('too_many_open_files_count', 0)}`, "
            f"`503`=`{(sub.get('app_log_flags') or {}).get('http_503_count', 0)}`, "
            f"`timeout`=`{(sub.get('app_log_flags') or {}).get('timeout_count', 0)}`",
        ]
    )

    failure_samples = sub.get("failure_samples") or []
    if failure_samples:
        lines.extend(["", "### Failure & Flag Samples", ""])
        for sample in failure_samples[:15]:
            flags_on = [k for k, v in (sample.get("flags") or {}).items() if v]
            flag_str = f" [{', '.join(flags_on)}]" if flags_on else ""
            texts = " | ".join(sample.get("texts") or [])[:240]
            lines.append(
                f"- `{sample.get('lead_tag')}` head `{sample.get('head_id')}` "
                f"(`{sample.get('status')}`){flag_str}: {texts or '(no text)'}"
            )

    if comparison_md:
        lines.extend(["", comparison_md.rstrip()])

    return "\n".join(lines) + "\n"
