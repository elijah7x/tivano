from __future__ import annotations

import copy
import json
import os
from pathlib import Path
import plistlib
import shutil
import time
from typing import Any, Callable, Dict, List, Optional, Sequence, Tuple

from .assertions import (
    _find_thread_head_path,
    _find_turn_shard_path,
    _find_turns_dir,
    assert_persisted_thread,
)
from .bundle import _app_binaries, resolve_dev_app
from .canary import (
    assert_host_canaries_unchanged,
    evaluate_post_run_canary,
    snapshot_host_canaries,
    verify_replay_handshake,
)
from .common import (
    ExpectedTurn,
    HandshakeError,
    PersistenceAssertionError,
    _decode_content,
    _read_json_file,
)
from .runner import ControlCLI, _wait_library_last_status


def _mutate_turn_on_disk(
    storage_dir: Path,
    thread_id: str,
    turn_id: str,
    mutator: Callable[[Dict[str, Any], List[Dict[str, Any]]], None],
) -> None:
    """Apply a fault mutation to a specific turn whether stored in a shard or head."""
    head_path = _find_thread_head_path(storage_dir, thread_id)
    head = _read_json_file(head_path)
    norm_tid = turn_id.lower()

    for ref in head.get("turnIndex") or []:
        if isinstance(ref, dict) and str(ref.get("id", "")).lower() == norm_tid:
            turns_dir = _find_turns_dir(storage_dir, thread_id)
            shard_path = _find_turn_shard_path(turns_dir, str(ref["id"]))
            shard = _read_json_file(shard_path)
            rev_key = str(ref["revision"])
            stored = shard["revisions"][rev_key]
            mutator(stored["turn"], stored["items"])
            shard_path.write_text(json.dumps(shard, sort_keys=True), encoding="utf-8")
            return

    for turn in head.get("turns") or []:
        if isinstance(turn, dict) and str(turn.get("id", "")).lower() == norm_tid:
            turn_items = [
                it
                for it in head.get("items") or []
                if isinstance(it, dict) and str(it.get("turnID", "")).lower() == norm_tid
            ]
            other_items = [
                it
                for it in head.get("items") or []
                if not (isinstance(it, dict) and str(it.get("turnID", "")).lower() == norm_tid)
            ]
            mutator(turn, turn_items)
            head["items"] = other_items + turn_items
            head_path.write_text(json.dumps(head, sort_keys=True), encoding="utf-8")
            return

    raise RuntimeError(f"Could not locate turn {turn_id} on disk for fault injection")


def run_negative_control_a(
    output: Path,
    live_storage: Path,
    sample_thread_id: str,
    sample_turn_id: str,
    sample_cli_thread: Dict[str, Any],
    sample_cli_history: List[Dict[str, Any]],
    sample_expected_turns: Sequence[ExpectedTurn],
    sample_last_status: str,
    sample_provider_session_id: str,
) -> Dict[str, Any]:
    """Negative Control (a): clone real persisted data, inject faults, assert unified asserter rejects every fault."""
    # First confirm the unmutated clone passes cleanly (control baseline).
    neg_root = output / "neg-control"
    neg_root.mkdir(parents=True, mode=0o700, exist_ok=True)

    # Verify resolve_dev_app rejects an older pre-replay Debug bundle whose executables exist without replay markers.
    stale_bundle = neg_root / "StaleTivanoDev.app"
    stale_app_exec, stale_cli_exec = _app_binaries(stale_bundle)
    stale_app_exec.parent.mkdir(parents=True, mode=0o700, exist_ok=True)
    stale_cli_exec.parent.mkdir(parents=True, mode=0o700, exist_ok=True)
    (stale_bundle / "Contents" / "Info.plist").write_bytes(
        plistlib.dumps({"CFBundleIdentifier": "dev.tivano.Tivano.dev"})
    )
    stale_app_exec.write_text("#!/bin/sh\n# Tivano Dev.debug.dylib\necho stale-app\n", encoding="utf-8")
    (stale_app_exec.parent / "Tivano Dev.debug.dylib").write_text("stale-debug-dylib\n", encoding="utf-8")
    stale_cli_exec.write_text("#!/bin/sh\necho stale-cli\n", encoding="utf-8")
    os.chmod(stale_app_exec, 0o755)
    os.chmod(stale_cli_exec, 0o755)
    try:
        resolve_dev_app(stale_bundle, neg_root)
    except RuntimeError as exc:
        stale_bundle_rejected_reason = str(exc)
    else:
        raise RuntimeError("NEGATIVE CONTROL FAILED: stale pre-replay app bundle was accepted!")

    # Verify replay handshake rejects missing/false controlReplay and storageRoot outside replay_dir.
    hs_replay_dir = neg_root / "handshake-replay"
    hs_storage_dir = hs_replay_dir / "storage"
    hs_storage_dir.mkdir(parents=True, mode=0o700, exist_ok=True)
    verify_replay_handshake(
        {
            "edition": "dev",
            "instance": "00000000-0000-0000-0000-000000000001",
            "controlReplay": True,
            "storageRoot": str(hs_storage_dir),
        },
        hs_replay_dir,
        hs_storage_dir,
    )
    handshake_cases: List[Tuple[str, Dict[str, Any]]] = [
        (
            "missing_control_replay",
            {
                "edition": "dev",
                "instance": "00000000-0000-0000-0000-000000000002",
                "storageRoot": str(hs_storage_dir),
            },
        ),
        (
            "control_replay_false",
            {
                "edition": "dev",
                "instance": "00000000-0000-0000-0000-000000000003",
                "controlReplay": False,
                "storageRoot": str(hs_storage_dir),
            },
        ),
        (
            "storage_root_outside_replay_dir",
            {
                "edition": "dev",
                "instance": "00000000-0000-0000-0000-000000000004",
                "controlReplay": True,
                "storageRoot": str(neg_root / "outside-storage"),
            },
        ),
        (
            "missing_storage_root",
            {
                "edition": "dev",
                "instance": "00000000-0000-0000-0000-000000000005",
                "controlReplay": True,
            },
        ),
    ]
    handshake_case_results: Dict[str, Any] = {}
    for hs_name, bad_info in handshake_cases:
        try:
            verify_replay_handshake(bad_info, hs_replay_dir, hs_storage_dir)
        except HandshakeError as exc:
            handshake_case_results[hs_name] = {"rejected": True, "reason": str(exc)}
        else:
            raise RuntimeError(
                f"NEGATIVE CONTROL FAILED: handshake case {hs_name!r} was NOT rejected by verify_replay_handshake!"
            )
    handshake_rejections: Dict[str, Any] = {
        "baseline_passed": True,
        "cases": handshake_case_results,
    }

    # Verify host Dev canary assertions pass when unmutated and reject all 4 synthetic mutations.
    canary_home = neg_root / "canary-home"
    (canary_home / "Library" / "Application Support" / "Tivano Dev" / "threads").mkdir(
        parents=True, mode=0o700, exist_ok=True
    )
    canary_plist = canary_home / "Library" / "Preferences" / "dev.tivano.Tivano.dev.plist"
    canary_plist.parent.mkdir(parents=True, mode=0o700, exist_ok=True)
    canary_plist.write_bytes(plistlib.dumps({"externalControlEnabled": False}))
    canary_bin = canary_home / ".local" / "bin" / "tivano"
    canary_bin.parent.mkdir(parents=True, mode=0o700, exist_ok=True)
    canary_bin.write_text("#!/bin/sh\necho original-tivano\n", encoding="utf-8")
    os.chmod(canary_bin, 0o755)
    assert_host_canaries_unchanged(
        snapshot_host_canaries(canary_home),
        snapshot_host_canaries(canary_home),
    )

    def canary_mut_create_dot_tivano_dev(home: Path) -> None:
        (home / ".tivano-dev").mkdir(mode=0o700)

    def canary_mut_touch_dev_plist(home: Path) -> None:
        plist_path = home / "Library" / "Preferences" / "dev.tivano.Tivano.dev.plist"
        st = os.lstat(plist_path)
        os.utime(plist_path, ns=(st.st_atime_ns, st.st_mtime_ns + 1_000_000_000))

    def canary_mut_add_app_support_leak(home: Path) -> None:
        leak_path = home / "Library" / "Application Support" / "Tivano Dev" / "threads" / "leak.json"
        leak_path.write_text('{"leaked": true}\n', encoding="utf-8")

    def canary_mut_modify_local_bin(home: Path) -> None:
        bin_path = home / ".local" / "bin" / "tivano"
        st = os.lstat(bin_path)
        bin_path.write_text("#!/bin/sh\necho mutated-tivano-cli\n", encoding="utf-8")
        os.utime(bin_path, ns=(st.st_atime_ns, st.st_mtime_ns + 1_000_000_000))

    canary_mutations: List[Tuple[str, Callable[[Path], None]]] = [
        ("create_missing_dot_tivano_dev", canary_mut_create_dot_tivano_dev),
        ("touch_dev_preferences_plist", canary_mut_touch_dev_plist),
        ("add_app_support_leak_file", canary_mut_add_app_support_leak),
        ("modify_local_bin_tivano", canary_mut_modify_local_bin),
    ]
    canary_case_results: Dict[str, Any] = {}
    for mut_name, mut_fn in canary_mutations:
        case_home = neg_root / "canary-home-cases" / mut_name
        shutil.copytree(canary_home, case_home, symlinks=True)
        before_snap = snapshot_host_canaries(case_home)
        mut_fn(case_home)
        after_snap = snapshot_host_canaries(case_home)
        try:
            assert_host_canaries_unchanged(before_snap, after_snap)
        except PersistenceAssertionError as exc:
            canary_case_results[mut_name] = {"rejected": True, "reason": str(exc)}
        else:
            raise RuntimeError(
                f"NEGATIVE CONTROL FAILED: canary mutation {mut_name!r} was NOT rejected by assert_host_canaries_unchanged!"
            )

    # Symlink target mutations: modifying a symlinked file's or directory's target without touching the link itself must fail.
    symlink_targets_root = neg_root / "canary-symlink-targets"
    ext_bin = symlink_targets_root / "external-tivano-cli"
    ext_dir = symlink_targets_root / "external-dot-tivano-dev"
    ext_dir.mkdir(parents=True, mode=0o700, exist_ok=True)
    ext_bin.write_text("#!/bin/sh\necho external-v1\n", encoding="utf-8")
    os.chmod(ext_bin, 0o755)

    sym_home = neg_root / "canary-home-cases" / "symlink_targets"
    shutil.copytree(canary_home, sym_home, symlinks=True)
    sym_local_bin = sym_home / ".local" / "bin" / "tivano"
    sym_local_bin.unlink()
    sym_local_bin.symlink_to(ext_bin)
    (sym_home / ".tivano-dev").symlink_to(ext_dir)

    sym_before = snapshot_host_canaries(sym_home)
    assert_host_canaries_unchanged(sym_before, snapshot_host_canaries(sym_home))

    st_ext = os.lstat(ext_bin)
    ext_bin.write_text("#!/bin/sh\necho external-v2-mutated-target\n", encoding="utf-8")
    os.utime(ext_bin, ns=(st_ext.st_atime_ns, st_ext.st_mtime_ns + 1_000_000_000))
    try:
        assert_host_canaries_unchanged(sym_before, snapshot_host_canaries(sym_home))
    except PersistenceAssertionError as exc:
        canary_case_results["modify_symlink_file_target"] = {"rejected": True, "reason": str(exc)}
    else:
        raise RuntimeError(
            "NEGATIVE CONTROL FAILED: symlink file target mutation was NOT rejected by assert_host_canaries_unchanged!"
        )

    sym_dir_before = snapshot_host_canaries(sym_home)
    (ext_dir / "leaked-via-symlink.json").write_text('{"leak": 1}\n', encoding="utf-8")
    try:
        assert_host_canaries_unchanged(sym_dir_before, snapshot_host_canaries(sym_home))
    except PersistenceAssertionError as exc:
        canary_case_results["modify_symlink_dir_target"] = {"rejected": True, "reason": str(exc)}
    else:
        raise RuntimeError(
            "NEGATIVE CONTROL FAILED: symlink directory target mutation was NOT rejected by assert_host_canaries_unchanged!"
        )

    # Post-failure canary evaluation: primary error must not skip canary comparison and must preserve both results.
    recorded_steps: List[str] = []

    def _local_step(step_name: str, fn: Callable[[], Dict[str, Any]]) -> Dict[str, Any]:
        recorded_steps.append(step_name)
        return fn()

    both_canary, both_err = evaluate_post_run_canary(
        sym_before,
        lambda: snapshot_host_canaries(sym_home),
        _local_step,
        HandshakeError("simulated handshake failure"),
    )
    if (
        both_canary.get("unchanged") is not False
        or both_err is None
        or "simulated handshake failure" not in both_err
        or "[host canary ALSO failed:" not in both_err
    ):
        raise RuntimeError(
            f"NEGATIVE CONTROL FAILED: evaluate_post_run_canary did not preserve both primary and canary errors: "
            f"canary={both_canary!r} err={both_err!r}"
        )

    clean_canary, clean_err = evaluate_post_run_canary(
        snapshot_host_canaries(sym_home),
        lambda: snapshot_host_canaries(sym_home),
        _local_step,
        HandshakeError("simulated handshake failure"),
    )
    if clean_canary.get("unchanged") is not True or clean_err != "simulated handshake failure":
        raise RuntimeError(
            f"NEGATIVE CONTROL FAILED: evaluate_post_run_canary failed clean-canary error path: "
            f"canary={clean_canary!r} err={clean_err!r}"
        )

    canary_fault_rejections: Dict[str, Any] = {
        "baseline_passed": True,
        "post_failure_canary_verified": True,
        "cases": canary_case_results,
    }

    baseline_storage = neg_root / "baseline" / "storage"
    shutil.copytree(live_storage, baseline_storage)
    assert_persisted_thread(
        baseline_storage,
        sample_thread_id,
        copy.deepcopy(sample_cli_thread),
        copy.deepcopy(sample_cli_history),
        sample_expected_turns,
        sample_last_status,
        expected_provider_session_id=sample_provider_session_id,
    )

    def fault_turn_running(storage: Path, _cli_thread: Dict[str, Any], _cli_hist: List[Dict[str, Any]]) -> None:
        def _mut(turn: Dict[str, Any], _items: List[Dict[str, Any]]) -> None:
            turn["status"] = "running"

        _mutate_turn_on_disk(storage, sample_thread_id, sample_turn_id, _mut)

    def fault_streaming_residue(storage: Path, _cli_thread: Dict[str, Any], _cli_hist: List[Dict[str, Any]]) -> None:
        def _mut(_turn: Dict[str, Any], items: List[Dict[str, Any]]) -> None:
            for item in items:
                kind, payload = _decode_content(item)
                if kind == "assistant" and isinstance(payload, dict):
                    payload["isStreaming"] = True
                    return
            raise RuntimeError("No assistant item found to inject isStreaming=True")

        _mutate_turn_on_disk(storage, sample_thread_id, sample_turn_id, _mut)

    def fault_missing_turn_end(storage: Path, _cli_thread: Dict[str, Any], _cli_hist: List[Dict[str, Any]]) -> None:
        def _mut(_turn: Dict[str, Any], items: List[Dict[str, Any]]) -> None:
            before = len(items)
            items[:] = [it for it in items if _decode_content(it)[0] != "turnEnd"]
            if len(items) == before:
                raise RuntimeError("No turnEnd item found to remove")

        _mutate_turn_on_disk(storage, sample_thread_id, sample_turn_id, _mut)

    def fault_missing_assistant_text(
        storage: Path, _cli_thread: Dict[str, Any], _cli_hist: List[Dict[str, Any]]
    ) -> None:
        def _mut(_turn: Dict[str, Any], items: List[Dict[str, Any]]) -> None:
            before = len(items)
            items[:] = [it for it in items if _decode_content(it)[0] != "assistant"]
            if len(items) == before:
                raise RuntimeError("No assistant item found to remove")

        _mutate_turn_on_disk(storage, sample_thread_id, sample_turn_id, _mut)

    def fault_library_last_status(
        storage: Path, _cli_thread: Dict[str, Any], _cli_hist: List[Dict[str, Any]]
    ) -> None:
        lib_path = storage / "library.json"
        lib = _read_json_file(lib_path)
        for row in lib.get("threads", []):
            if isinstance(row, dict) and str(row.get("id", "")).lower() == sample_thread_id.lower():
                row["lastStatus"] = "running"
                lib_path.write_text(json.dumps(lib, sort_keys=True), encoding="utf-8")
                return
        raise RuntimeError("Thread not found in library.json clone")

    def fault_cli_active_turn_present(
        _storage: Path, cli_thread: Dict[str, Any], _cli_hist: List[Dict[str, Any]]
    ) -> None:
        cli_thread["activeTurnID"] = sample_turn_id

    def fault_provider_session_replaced(
        storage: Path, _cli_thread: Dict[str, Any], _cli_hist: List[Dict[str, Any]]
    ) -> None:
        lib_path = storage / "library.json"
        lib = _read_json_file(lib_path)
        for row in lib.get("threads", []):
            if isinstance(row, dict) and str(row.get("id", "")).lower() == sample_thread_id.lower():
                row["providerSessionID"] = "replaced-session-id"
                lib_path.write_text(json.dumps(lib, sort_keys=True), encoding="utf-8")
                return
        raise RuntimeError("Thread not found in library.json clone")

    faults: List[Tuple[str, Callable[[Path, Dict[str, Any], List[Dict[str, Any]]], None]]] = [
        ("tamper_turn_status_running", fault_turn_running),
        ("tamper_streaming_residue", fault_streaming_residue),
        ("tamper_missing_turn_end", fault_missing_turn_end),
        ("tamper_missing_assistant_text", fault_missing_assistant_text),
        ("tamper_library_last_status_running", fault_library_last_status),
        ("tamper_cli_active_turn_non_null", fault_cli_active_turn_present),
        ("tamper_provider_session_replaced", fault_provider_session_replaced),
    ]

    results: Dict[str, Any] = {}
    for name, inject in faults:
        case_storage = neg_root / name / "storage"
        shutil.copytree(live_storage, case_storage)
        cli_t = copy.deepcopy(sample_cli_thread)
        cli_h = copy.deepcopy(sample_cli_history)
        inject(case_storage, cli_t, cli_h)
        try:
            assert_persisted_thread(
                case_storage,
                sample_thread_id,
                cli_t,
                cli_h,
                sample_expected_turns,
                sample_last_status,
                expected_provider_session_id=sample_provider_session_id,
            )
        except PersistenceAssertionError as exc:
            results[name] = {"rejected": True, "reason": str(exc)}
        else:
            raise RuntimeError(
                f"NEGATIVE CONTROL FAILED: fault {name!r} was NOT rejected by assert_persisted_thread!"
            )

    return {
        "baseline_passed": True,
        "stale_bundle_rejected": stale_bundle_rejected_reason,
        "handshake_rejections": handshake_rejections,
        "canary_fault_rejections": canary_fault_rejections,
        "faults": results,
    }


def _run_provider_replay_error_control(
    cli: ControlCLI, storage_dir: Path, provider_id: str, reply_prefix: str
) -> Dict[str, Any]:
    prompt = f"REPLAY_ERROR:neg-{provider_id}"
    thread_id, _ = cli.create_thread(provider_id)
    ticket, turn_id = cli.send_text(thread_id, prompt)

    deadline = time.monotonic() + 30.0
    final_rc = -1
    final_outcome: Optional[Dict[str, Any]] = None
    while time.monotonic() < deadline:
        rc, outcome, _, _ = cli.operation_raw(ticket)
        if outcome is not None and outcome.get("state") in ("ended", "failed", "unknown"):
            final_rc = rc
            final_outcome = outcome
            break
        time.sleep(0.1)

    if final_outcome is None:
        raise RuntimeError(f"Timed out waiting for {prompt} operation {ticket}")

    failed_detected = (
        final_rc == 3
        or final_outcome.get("state") == "failed"
        or final_outcome.get("turnStatus") == "failed"
    )
    if not failed_detected:
        raise RuntimeError(
            f"NEGATIVE CONTROL FAILED: {prompt} did not fail: "
            f"rc={final_rc} outcome={final_outcome!r}"
        )

    _wait_library_last_status(storage_dir, thread_id, "failed", timeout=10.0)
    cli_thread = cli.thread(thread_id)
    cli_history = cli.history_all(thread_id)

    # Must NEVER pass the normal-completion assertion.
    try:
        assert_persisted_thread(
            storage_dir,
            thread_id,
            cli_thread,
            cli_history,
            [
                ExpectedTurn(
                    turn_id=turn_id,
                    status="completed",
                    user_contains=prompt,
                    assistant_contains=f"{reply_prefix} reply",
                )
            ],
            expected_last_status="completed",
        )
    except PersistenceAssertionError as exc:
        normal_rejected_reason = str(exc)
    else:
        raise RuntimeError(
            f"NEGATIVE CONTROL FAILED: {prompt} falsely passed normal-completion asserter!"
        )

    # Confirm the failed turn itself persisted cleanly as failed without streaming residue.
    failed_persisted = assert_persisted_thread(
        storage_dir,
        thread_id,
        cli_thread,
        cli_history,
        [
            ExpectedTurn(
                turn_id=turn_id,
                status="failed",
                user_contains=prompt,
                assistant_contains=None,
                require_turn_end=True,
            )
        ],
        expected_last_status="failed",
    )

    return {
        "thread_id": thread_id,
        "turn_id": turn_id,
        "operation_exit_code": final_rc,
        "operation_state": final_outcome.get("state"),
        "turn_status": final_outcome.get("turnStatus"),
        "normal_completion_rejected": True,
        "normal_rejection_reason": normal_rejected_reason,
        "failed_persisted": failed_persisted,
    }


def run_negative_control_b(
    cli: ControlCLI, storage_dir: Path, providers: Sequence[Any] = ()
) -> Dict[str, Any]:
    """Negative Control (b): live REPLAY_ERROR:neg-<provider> must fail for every registered provider."""
    by_provider: Dict[str, Any] = {}
    if providers:
        for spec in providers:
            by_provider[spec.provider_id] = _run_provider_replay_error_control(
                cli, storage_dir, spec.provider_id, spec.reply_prefix
            )
    else:
        by_provider["kimi"] = _run_provider_replay_error_control(cli, storage_dir, "kimi", "Kimi")

    primary = by_provider.get("kimi") or next(iter(by_provider.values()))
    return {
        **primary,
        "by_provider": by_provider,
    }
