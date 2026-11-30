from __future__ import annotations

import os
from pathlib import Path
import plistlib
import shlex
import subprocess
import sys
from typing import Optional, Tuple

from .common import ROOT, _clean_git_env


def _app_binaries(app_bundle: Path) -> Tuple[Path, Path]:
    app_exec = app_bundle / "Contents" / "MacOS" / "Tivano Dev"
    cli_exec = app_bundle / "Contents" / "Helpers" / "tivano-control"
    return app_exec, cli_exec


def _executable_payload_bytes(executable: Path) -> Tuple[bytes, Optional[str]]:
    raw = executable.read_bytes()
    dylib_name = f"{executable.name}.debug.dylib".encode("utf-8")
    if dylib_name in raw:
        debug_dylib = executable.parent / f"{executable.name}.debug.dylib"
        if not debug_dylib.is_file():
            return b"", f"Debug stub {executable.name} missing companion {debug_dylib.name}"
        return debug_dylib.read_bytes(), None
    return raw, None


def _validate_dev_app_reason(app_bundle: Path) -> Optional[str]:
    app_exec, cli_exec = _app_binaries(app_bundle)
    info_plist = app_bundle / "Contents" / "Info.plist"
    if not app_bundle.is_dir():
        return f"bundle directory missing: {app_bundle}"
    if not info_plist.is_file():
        return f"Info.plist missing: {info_plist}"
    try:
        plist = plistlib.loads(info_plist.read_bytes())
    except Exception as exc:
        return f"unreadable Info.plist ({exc}): {info_plist}"
    bundle_id = plist.get("CFBundleIdentifier") if isinstance(plist, dict) else None
    if bundle_id != "dev.tivano.Tivano.dev":
        return f"expected CFBundleIdentifier 'dev.tivano.Tivano.dev', got {bundle_id!r}"
    if not app_exec.is_file() or not os.access(app_exec, os.X_OK):
        return f"executable missing or not executable: {app_exec}"
    if not cli_exec.is_file() or not os.access(cli_exec, os.X_OK):
        return f"CLI helper missing or not executable: {cli_exec}"
    try:
        app_bytes, app_err = _executable_payload_bytes(app_exec)
        if app_err is not None:
            return app_err
        cli_bytes, cli_err = _executable_payload_bytes(cli_exec)
        if cli_err is not None:
            return cli_err
    except OSError as exc:
        return f"failed to inspect binary markers: {exc}"
    for marker in (b"--control-replay", b"TIVANO_REPLAY_HOME", b"TIVANO_CONTROL_SOCKET_DIR"):
        if marker not in app_bytes:
            return f"app binary lacks replay isolation marker {marker.decode('ascii')} (stale pre-replay bundle)"
    if b"TIVANO_CONTROL_SOCKET_DIR" not in cli_bytes:
        return "tivano-control binary lacks TIVANO_CONTROL_SOCKET_DIR isolation support (stale pre-replay bundle)"
    return None


def _is_valid_dev_app(app_bundle: Path) -> bool:
    return _validate_dev_app_reason(app_bundle) is None


def resolve_dev_app(explicit: Optional[Path], output: Path) -> Tuple[Path, Path, Path]:
    if explicit is not None:
        candidate = explicit.expanduser().resolve()
        reason = _validate_dev_app_reason(candidate)
        if reason is not None:
            raise RuntimeError(f"Specified --app rejected ({reason}): {candidate}")
        app_exec, cli_exec = _app_binaries(candidate)
        return candidate, app_exec, cli_exec

    env_override = os.environ.get("TIVANO_DEV_APP") or os.environ.get("TIVANO_APP_PATH")
    if env_override:
        candidate = Path(env_override).expanduser().resolve()
        reason = _validate_dev_app_reason(candidate)
        if reason is not None:
            raise RuntimeError(f"Environment override app rejected ({reason}): {candidate}")
        app_exec, cli_exec = _app_binaries(candidate)
        return candidate, app_exec, cli_exec

    # Never auto-discover unverified cached DerivedData bundles from earlier commits;
    # build fresh from ROOT into this run's isolated derived directory when no explicit app is passed.
    derived_dir = output / "derived"
    build_log = output / "xcodebuild-debug.log"
    build_cmd = [
        "xcodebuild",
        "-project",
        "Tivano.xcodeproj",
        "-scheme",
        "Tivano",
        "-configuration",
        "Debug",
        "-derivedDataPath",
        str(derived_dir),
        "-skipPackagePluginValidation",
        "-skipMacroValidation",
        "build",
    ]
    print(f"==> Building Debug Tivano Dev.app into {derived_dir}", flush=True)
    with build_log.open("w", encoding="utf-8") as log_handle:
        res = subprocess.run(build_cmd, cwd=ROOT, stdout=log_handle, stderr=subprocess.STDOUT, timeout=3600)
    if res.returncode != 0:
        raise RuntimeError(f"xcodebuild Debug failed (exit {res.returncode}); see {build_log}")
    built = derived_dir / "Build" / "Products" / "Debug" / "Tivano Dev.app"
    reason = _validate_dev_app_reason(built)
    if reason is not None:
        raise RuntimeError(f"xcodebuild succeeded but built bundle rejected ({reason}): {built}")
    app_exec, cli_exec = _app_binaries(built)
    return built, app_exec, cli_exec


def _write_wrapper(dest: Path, peer_state: Path, target_script: Path) -> None:
    content = (
        "#!/bin/sh\n"
        f"export TIVANO_FAKE_PEER_STATE={shlex.quote(str(peer_state))}\n"
        f"exec {shlex.quote(sys.executable)} -B {shlex.quote(str(target_script))} \"$@\"\n"
    )
    dest.write_text(content, encoding="utf-8")
    os.chmod(dest, 0o755)


def _init_empty_git_workspace(workspace: Path) -> None:
    workspace.mkdir(parents=True, mode=0o700, exist_ok=True)
    env = _clean_git_env()
    subprocess.run(["git", "init"], cwd=workspace, env=env, check=True, capture_output=True, text=True, timeout=30)
    subprocess.run(
        [
            "git",
            "-c",
            "user.name=Tivano Replay",
            "-c",
            "user.email=replay@tivano.invalid",
            "commit",
            "--allow-empty",
            "-m",
            "Initial replay commit",
        ],
        cwd=workspace,
        env=env,
        check=True,
        capture_output=True,
        text=True,
        timeout=30,
    )
