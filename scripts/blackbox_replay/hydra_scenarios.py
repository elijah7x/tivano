from __future__ import annotations

import json
import os
from pathlib import Path
import time
from typing import Any, Callable, Dict, List, Optional, Tuple

from .assertions import (
    _find_thread_head_path,
    _load_disk_turns_and_items,
    assert_persisted_thread,
)
from .common import (
    ExpectedTurn,
    PersistenceAssertionError,
    _decode_content,
    _parse_json_object,
    _read_json_file,
    _unwrap_enum_payload,
)
from .runner import ControlCLI, _poll_until


def _find_library_thread(storage_dir: Path, thread_id: str) -> Optional[Dict[str, Any]]:
    lib_path = storage_dir / "library.json"
    if not lib_path.is_file():
        return None
    data = json.loads(lib_path.read_text(encoding="utf-8"))
    threads = data.get("threads")
    if not isinstance(threads, list):
        return None
    target = thread_id.lower()
    for row in threads:
        if isinstance(row, dict) and str(row.get("id", "")).lower() == target:
            return row
    return None


def _list_cli_heads(cli: ControlCLI) -> List[Dict[str, Any]]:
    heads: List[Dict[str, Any]] = []
    cursor: Optional[str] = None
    for _ in range(50):
        cmd = ["threads", "--role", "head", "--limit", "100"]
        if cursor is not None:
            cmd.extend(["--cursor", cursor])
        rc, out, err = cli.raw(cmd)
        if rc != 0:
            raise RuntimeError(
                f"tivano-control threads --role head failed (rc={rc}): stdout={out!r} stderr={err!r}"
            )
        payload = _parse_json_object(out)
        if not payload:
            raise RuntimeError(f"Unparseable threads --role head JSON: {out!r}")
        page = _unwrap_enum_payload(payload.get("result"), "threads")
        items = page.get("items") or []
        if isinstance(items, list):
            heads.extend(row for row in items if isinstance(row, dict))
        cursor = page.get("nextCursor")
        if not cursor:
            return heads
    raise RuntimeError("threads --role head pagination exceeded 50 pages")


def _read_claude_prompts(peer_state: Path) -> Tuple[int, List[str], Dict[str, List[str]]]:
    state_path = peer_state / "claude_state.json"
    if not state_path.is_file():
        return 0, [], {}
    state = _read_json_file(state_path)
    sessions = state.get("sessions") or {}
    if not isinstance(sessions, dict):
        return 0, [], {}
    all_prompts: List[str] = []
    by_session: Dict[str, List[str]] = {}
    for sid, row in sessions.items():
        if not isinstance(row, dict):
            continue
        raw_prompts = row.get("prompts") or []
        if not isinstance(raw_prompts, list):
            continue
        prompts = [str(p) for p in raw_prompts]
        by_session[str(sid)] = prompts
        all_prompts.extend(prompts)
    return len(all_prompts), all_prompts, by_session


def _touch_release_marker(peer_state: Path, tag: str) -> Path:
    target = peer_state / f"{tag}.release"
    tmp = peer_state / f".{tag}.release.tmp.{os.getpid()}"
    tmp.write_text("release\n", encoding="utf-8")
    os.replace(tmp, target)
    return target


def _wait_hydra_job_completed(
    cli: ControlCLI, storage_dir: Path, lead_id: str, timeout: float = 60.0
) -> Tuple[Dict[str, Any], Dict[str, Any]]:
    def _check() -> Optional[Tuple[Dict[str, Any], Dict[str, Any]]]:
        lead_row = _find_library_thread(storage_dir, lead_id)
        if not isinstance(lead_row, dict):
            return None
        jobs = lead_row.get("hydraJobs") or []
        if not isinstance(jobs, list) or not jobs:
            return None
        first_job = jobs[0]
        if not isinstance(first_job, dict) or first_job.get("ending") != "completed":
            return None
        cli_thread = cli.thread(lead_id)
        if cli_thread.get("activeTurnID") is not None:
            return None
        return lead_row, cli_thread

    return _poll_until(
        f"lead {lead_id} hydraJobs[0].ending=='completed' and activeTurnID is None",
        _check,
        timeout=timeout,
        interval=0.1,
    )


def _is_non_empty_timestamp(value: Any) -> bool:
    if value is None:
        return False
    if isinstance(value, (int, float)):
        return True
    return isinstance(value, str) and bool(value.strip())


def run_hydra_scenarios(
    cli: ControlCLI,
    storage_dir: Path,
    peer_state: Path,
    record_step: Callable[[str, Callable[[], Dict[str, Any]]], Dict[str, Any]],
) -> Dict[str, Any]:
    """Run Hydra blackbox replay scenarios covering startup failure persistence, cap queuing, and busy put-back."""
    report: Dict[str, Any] = {}

    def _head_startup_failure_persisted() -> Dict[str, Any]:
        lead_id, create_ticket = cli.create_thread("claude", extra_args=("--hydra", "on"))
        lead_prompt = "REPLAY_HYDRA_DELEGATE_FAIL:hfail-1"
        send_ticket, lead_turn_id = cli.send_text(lead_id, lead_prompt)
        send_outcome = cli.wait_operation(send_ticket, terminal_states=("ended",), timeout=45.0)
        if send_outcome.get("turnStatus") != "completed":
            raise RuntimeError(
                f"Hydra delegate-fail lead turn expected turnStatus=='completed', got {send_outcome!r}"
            )

        lead_row, lead_cli_thread = _wait_hydra_job_completed(cli, storage_dir, lead_id, timeout=60.0)
        jobs = lead_row.get("hydraJobs") or []
        first_job = jobs[0]
        job_heads = first_job.get("heads") or []
        if not isinstance(job_heads, list) or len(job_heads) != 1:
            raise PersistenceAssertionError(
                f"Expected exactly 1 Hydra head in lead hydraJobs[0].heads, got {job_heads!r}"
            )
        job_head = job_heads[0]
        if job_head.get("status") != "failed":
            raise PersistenceAssertionError(
                f"Expected lead hydraJobs[0].heads[0].status=='failed', got {job_head!r}"
            )
        head_id = str(job_head.get("headID") or "")
        if not head_id:
            raise PersistenceAssertionError(f"Lead hydraJobs[0].heads[0] missing headID: {job_head!r}")

        head_row = _find_library_thread(storage_dir, head_id)
        if not isinstance(head_row, dict):
            raise PersistenceAssertionError(f"Spawned head {head_id} missing from library.json")
        if str(head_row.get("parentThreadID") or "").lower() != lead_id.lower():
            raise PersistenceAssertionError(
                f"Spawned head {head_id} parentThreadID={head_row.get('parentThreadID')!r} != {lead_id!r}"
            )
        if head_row.get("lastStatus") != "failed":
            raise PersistenceAssertionError(
                f"Spawned head {head_id} library.json lastStatus={head_row.get('lastStatus')!r}, expected 'failed'"
            )
        hydra_info = head_row.get("hydra")
        if not isinstance(hydra_info, dict):
            raise PersistenceAssertionError(f"Spawned head {head_id} missing hydra metadata in library.json")
        if hydra_info.get("status") != "failed":
            raise PersistenceAssertionError(
                f"Spawned head {head_id} hydra.status={hydra_info.get('status')!r}, expected 'failed'"
            )
        if not _is_non_empty_timestamp(hydra_info.get("finishedAt")):
            raise PersistenceAssertionError(
                f"Spawned head {head_id} hydra.finishedAt is empty: {hydra_info.get('finishedAt')!r}"
            )

        cli_heads = _list_cli_heads(cli)
        cli_head_match = next(
            (row for row in cli_heads if str(row.get("id", "")).lower() == head_id.lower()),
            None,
        )
        if cli_head_match is None:
            raise PersistenceAssertionError(
                f"Spawned head {head_id} missing from `tivano-control threads --role head`"
            )
        if cli_head_match.get("lastStatus") != "failed":
            raise PersistenceAssertionError(
                f"CLI --role head {head_id} lastStatus={cli_head_match.get('lastStatus')!r}, expected 'failed'"
            )
        if cli_head_match.get("activeTurnID") is not None:
            raise PersistenceAssertionError(
                f"CLI --role head {head_id} expected activeTurnID=None, got {cli_head_match.get('activeTurnID')!r}"
            )

        _, disk_turns, items_by_turn, _ = _load_disk_turns_and_items(storage_dir, head_id)
        if len(disk_turns) != 1:
            raise PersistenceAssertionError(
                f"Expected 1 persisted disk turn for failed head {head_id}, found {len(disk_turns)}: "
                f"{[(t.get('id'), t.get('status')) for t in disk_turns]}"
            )
        head_turn = disk_turns[0]
        head_turn_id = str(head_turn.get("id") or "")
        if head_turn.get("status") != "failed":
            raise PersistenceAssertionError(
                f"Failed head {head_id} disk turn {head_turn_id} status={head_turn.get('status')!r}, expected 'failed'"
            )
        turn_items = items_by_turn.get(head_turn_id.lower(), [])
        turn_ends: List[Dict[str, Any]] = []
        for item in turn_items:
            kind, payload = _decode_content(item)
            if kind == "turnEnd" and isinstance(payload, dict):
                turn_ends.append(payload)
        matching_failed_ends = [
            te
            for te in turn_ends
            if te.get("status") == "failed" and str(te.get("turnID", "")).lower() == head_turn_id.lower()
        ]
        if not matching_failed_ends:
            raise PersistenceAssertionError(
                f"Failed head {head_id} disk turn {head_turn_id} missing turnEnd(status='failed'); found {turn_ends!r}"
            )

        head_cli_thread = cli.thread(head_id)
        head_cli_history = cli.history_all(head_id)
        try:
            assert_persisted_thread(
                storage_dir,
                head_id,
                head_cli_thread,
                head_cli_history,
                [
                    ExpectedTurn(
                        turn_id=head_turn_id,
                        status="completed",
                        user_contains="REPLAY_HEAD_STARTUP_FAIL:hfail-1",
                        assistant_contains=None,
                        require_turn_end=True,
                    )
                ],
                expected_last_status="completed",
                expect_active_turn_id=None,
            )
        except PersistenceAssertionError as exc:
            negative_control_error = str(exc)
        else:
            raise RuntimeError(
                "NEGATIVE CONTROL FAILED: assert_persisted_thread(..., status='completed') "
                f"accepted failed Hydra head {head_id}"
            )

        return {
            "lead_thread_id": lead_id,
            "create_ticket": create_ticket,
            "lead_turn_id": lead_turn_id,
            "lead_active_turn_id": lead_cli_thread.get("activeTurnID"),
            "head_thread_id": head_id,
            "head_turn_id": head_turn_id,
            "head_last_status": head_row.get("lastStatus"),
            "head_hydra_status": hydra_info.get("status"),
            "head_finished_at": hydra_info.get("finishedAt"),
            "job_ending": first_job.get("ending"),
            "job_head_status": job_head.get("status"),
            "negative_control_rejected_error": negative_control_error,
        }

    report["head_startup_failure_persisted"] = record_step(
        "hydra.head_startup_failure_persisted",
        _head_startup_failure_persisted,
    )

    def _busy_putback_and_cap_no_spin() -> Dict[str, Any]:
        # Sub-case A: concurrency cap queuing (hydraMaxHeads=1) without spinning
        cap_lead_id, cap_create_ticket = cli.create_thread("claude", extra_args=("--hydra", "on"))
        cap_send_ticket, cap_lead_turn_id = cli.send_text(cap_lead_id, "REPLAY_HYDRA_CAP:hcap-1")
        cap_send_outcome = cli.wait_operation(cap_send_ticket, terminal_states=("ended",), timeout=45.0)
        if cap_send_outcome.get("turnStatus") != "completed":
            raise RuntimeError(
                f"Hydra cap lead turn expected turnStatus=='completed', got {cap_send_outcome!r}"
            )

        cap_h1_streaming = peer_state / "hcap-1-h1.streaming"
        _poll_until(
            f"{cap_h1_streaming} exists",
            lambda: cap_h1_streaming.is_file(),
            timeout=45.0,
            interval=0.05,
        )
        time.sleep(0.6)
        _, gated_prompts, _ = _read_claude_prompts(peer_state)
        if not any("REPLAY_GATE:hcap-1-h1" in p for p in gated_prompts):
            raise PersistenceAssertionError(
                f"Expected CapOne prompt 'REPLAY_GATE:hcap-1-h1' in claude_state.json while gated; got {gated_prompts!r}"
            )
        if any("REPLAY_NORMAL:hcap-1-h2" in p for p in gated_prompts):
            raise PersistenceAssertionError(
                "CapTwo prompt 'REPLAY_NORMAL:hcap-1-h2' started while CapOne held the sole Hydra slot (hydraMaxHeads=1)"
            )

        _touch_release_marker(peer_state, "hcap-1-h1")
        cap_lead_row, cap_lead_cli = _wait_hydra_job_completed(cli, storage_dir, cap_lead_id, timeout=60.0)
        cap_jobs = cap_lead_row.get("hydraJobs") or []
        cap_job = cap_jobs[0]
        cap_job_heads = cap_job.get("heads") or []
        if not isinstance(cap_job_heads, list) or len(cap_job_heads) != 2:
            raise PersistenceAssertionError(
                f"Expected 2 Hydra heads in cap lead hydraJobs[0].heads, got {cap_job_heads!r}"
            )

        cap_head_details: List[Dict[str, Any]] = []
        _, cap_prompts_after, cap_by_session = _read_claude_prompts(peer_state)
        h1_hits = [p for p in cap_prompts_after if "REPLAY_GATE:hcap-1-h1" in p]
        h2_hits = [p for p in cap_prompts_after if "REPLAY_NORMAL:hcap-1-h2" in p]
        if len(h1_hits) != 1 or len(h2_hits) != 1:
            raise PersistenceAssertionError(
                f"Expected exact prompt count 1 for each cap head; h1={len(h1_hits)}, h2={len(h2_hits)}"
            )
        for jh in cap_job_heads:
            if jh.get("status") != "completed":
                raise PersistenceAssertionError(
                    f"Expected cap job head status=='completed', got {jh!r}"
                )
            hid = str(jh.get("headID") or "")
            hrow = _find_library_thread(storage_dir, hid)
            if not isinstance(hrow, dict):
                raise PersistenceAssertionError(f"Cap head {hid} missing from library.json")
            if str(hrow.get("parentThreadID") or "").lower() != cap_lead_id.lower():
                raise PersistenceAssertionError(
                    f"Cap head {hid} parentThreadID={hrow.get('parentThreadID')!r} != {cap_lead_id!r}"
                )
            if hrow.get("lastStatus") != "completed":
                raise PersistenceAssertionError(
                    f"Cap head {hid} lastStatus={hrow.get('lastStatus')!r}, expected 'completed'"
                )
            h_hydra = hrow.get("hydra") or {}
            if h_hydra.get("status") != "completed":
                raise PersistenceAssertionError(
                    f"Cap head {hid} hydra.status={h_hydra.get('status')!r}, expected 'completed'"
                )
            psid = str(hrow.get("providerSessionID") or "")
            session_prompts = cap_by_session.get(psid) or []
            if len(session_prompts) != 1:
                raise PersistenceAssertionError(
                    f"Cap head {hid} (session {psid!r}) expected exact prompt count 1, got {len(session_prompts)}: {session_prompts!r}"
                )
            cap_head_details.append(
                {
                    "head_id": hid,
                    "provider_session_id": psid,
                    "prompt_count": len(session_prompts),
                    "last_status": hrow.get("lastStatus"),
                }
            )

        # Sub-case B: busy put-back non-spinning
        putback_thread_id, putback_create_ticket = cli.create_thread("claude")
        gate_prompt = "REPLAY_GATE:putback-1"
        followup_prompt = "REPLAY_NORMAL:putback-followup"
        gate_ticket, gate_turn_id = cli.send_text(putback_thread_id, gate_prompt)
        putback_streaming = peer_state / "putback-1.streaming"
        _poll_until(
            f"{putback_streaming} exists",
            lambda: putback_streaming.is_file(),
            timeout=30.0,
            interval=0.05,
        )

        prompts_before, _, _ = _read_claude_prompts(peer_state)
        putback_ticket = cli.replay_putback(putback_thread_id, followup_prompt)

        def _check_followup_persisted() -> Optional[int]:
            head_path = _find_thread_head_path(storage_dir, putback_thread_id)
            if not head_path.is_file():
                return None
            head_doc = json.loads(head_path.read_text(encoding="utf-8"))
            follow_ups = head_doc.get("followUps") or []
            return len(follow_ups) if len(follow_ups) == 1 else None

        _poll_until(
            f"threads/{putback_thread_id}.json followUps length == 1",
            _check_followup_persisted,
            timeout=15.0,
            interval=0.05,
        )

        time.sleep(0.6)
        head_doc_gated = _read_json_file(_find_thread_head_path(storage_dir, putback_thread_id))
        follow_ups_gated = head_doc_gated.get("followUps") or []
        if len(follow_ups_gated) != 1:
            raise PersistenceAssertionError(
                f"Expected followUps length == 1 while gated after 0.6s, got {len(follow_ups_gated)}: {follow_ups_gated!r}"
            )
        prompts_during_gate, _, _ = _read_claude_prompts(peer_state)
        if prompts_during_gate != prompts_before:
            raise PersistenceAssertionError(
                f"Busy put-back spun while gated: prompts grew from {prompts_before} to {prompts_during_gate}"
            )

        _touch_release_marker(peer_state, "putback-1")
        gate_outcome = cli.wait_operation(gate_ticket, terminal_states=("ended",), timeout=30.0)
        if gate_outcome.get("turnStatus") != "completed":
            raise RuntimeError(
                f"Put-back gate turn expected turnStatus=='completed', got {gate_outcome!r}"
            )

        def _check_putback_settled() -> Optional[Dict[str, Any]]:
            row = _find_library_thread(storage_dir, putback_thread_id)
            if not isinstance(row, dict) or row.get("lastStatus") != "completed":
                return None
            c_thread = cli.thread(putback_thread_id)
            if c_thread.get("activeTurnID") is not None:
                return None
            head_doc, turns, _, _ = _load_disk_turns_and_items(storage_dir, putback_thread_id)
            if len(turns) != 2:
                return None
            if any(t.get("status") != "completed" for t in turns):
                return None
            if len(head_doc.get("followUps") or []) != 0:
                return None
            return c_thread

        putback_cli_thread = _poll_until(
            f"put-back thread {putback_thread_id} completed with 2 disk turns and empty followUps",
            _check_putback_settled,
            timeout=45.0,
            interval=0.1,
        )
        putback_cli_history = cli.history_all(putback_thread_id)
        putback_persisted = assert_persisted_thread(
            storage_dir,
            putback_thread_id,
            putback_cli_thread,
            putback_cli_history,
            [
                ExpectedTurn(
                    turn_id=gate_turn_id,
                    status="completed",
                    user_contains=gate_prompt,
                    assistant_contains="Claude gate partial [putback-1]. Released.",
                    require_turn_end=True,
                    require_sharded=True,
                ),
                ExpectedTurn(
                    turn_id=None,
                    status="completed",
                    user_contains=followup_prompt,
                    assistant_contains=f"Claude reply [{followup_prompt}].",
                    require_turn_end=True,
                ),
            ],
            expected_last_status="completed",
            expect_active_turn_id=None,
        )

        return {
            "cap_queuing": {
                "lead_thread_id": cap_lead_id,
                "create_ticket": cap_create_ticket,
                "lead_turn_id": cap_lead_turn_id,
                "lead_active_turn_id": cap_lead_cli.get("activeTurnID"),
                "job_ending": cap_job.get("ending"),
                "heads": cap_head_details,
                "h1_prompt_count": len(h1_hits),
                "h2_prompt_count": len(h2_hits),
            },
            "busy_putback": {
                "thread_id": putback_thread_id,
                "create_ticket": putback_create_ticket,
                "gate_turn_id": gate_turn_id,
                "putback_ticket": putback_ticket,
                "prompts_before_putback": prompts_before,
                "prompts_during_gate": prompts_during_gate,
                "persisted": putback_persisted,
            },
        }

    report["busy_putback_and_cap_no_spin"] = record_step(
        "hydra.busy_putback_and_cap_no_spin",
        _busy_putback_and_cap_no_spin,
    )
    return report
