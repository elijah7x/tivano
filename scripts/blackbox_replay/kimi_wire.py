from __future__ import annotations

from pathlib import Path
import time
from typing import Any, Callable, Dict, List, Optional

from .assertions import _load_disk_turns_and_items, assert_persisted_thread
from .common import ExpectedTurn, PersistenceAssertionError, _decode_content, _read_json_file
from .runner import ControlCLI, _poll_until, _wait_library_last_status


def _find_library_thread(storage_dir: Path, thread_id: str) -> Optional[Dict[str, Any]]:
    lib_path = storage_dir / "library.json"
    if not lib_path.is_file():
        return None
    library = _read_json_file(lib_path)
    lib_threads = library.get("threads")
    if not isinstance(lib_threads, list):
        raise PersistenceAssertionError("library.json missing 'threads' list")
    for row in lib_threads:
        if isinstance(row, dict) and str(row.get("id", "")).lower() == thread_id.lower():
            return row
    return None


def _assert_no_streaming_residue(
    head: Dict[str, Any],
    disk_turns: List[Dict[str, Any]],
    items_by_turn: Dict[str, List[Dict[str, Any]]],
    sharded_turn_ids: set,
) -> None:
    all_disk_items: List[Dict[str, Any]] = list(head.get("items") or [])
    for norm_id in sharded_turn_ids:
        all_disk_items.extend(items_by_turn.get(norm_id, []))

    for turn in disk_turns:
        if turn.get("status") == "running":
            raise PersistenceAssertionError(
                f"Persisted turn {turn.get('id')} still has status='running' while thread is idle"
            )
    for item in all_disk_items:
        kind, payload = _decode_content(item)
        if kind in ("assistant", "reasoning") and isinstance(payload, dict):
            if payload.get("isStreaming") is True:
                raise PersistenceAssertionError(
                    f"Persisted {kind} item {item.get('id')} has isStreaming=True residue"
                )
        elif kind == "plan" and isinstance(payload, dict):
            if payload.get("state") == "drafting":
                raise PersistenceAssertionError(
                    f"Persisted plan item {item.get('id')} still in state='drafting'"
                )
        elif kind == "tool" and isinstance(payload, dict):
            if payload.get("status") == "running":
                raise PersistenceAssertionError(
                    f"Persisted tool item {item.get('id')} still in status='running'"
                )


def _assert_turn_record(
    idx: int,
    disk_turn: Dict[str, Any],
    items_by_turn: Dict[str, List[Dict[str, Any]]],
    sharded_turn_ids: set,
    cli_by_turn: Dict[str, List[Dict[str, Any]]],
    *,
    expected_turn_id: Optional[str],
    expected_status: str,
    user_contains: Optional[str],
    assistant_contains: str,
    require_sharded: bool,
) -> Dict[str, Any]:
    actual_tid = str(disk_turn.get("id", ""))
    norm_tid = actual_tid.lower()
    if not actual_tid:
        raise PersistenceAssertionError(f"Turn[{idx}] missing id: {disk_turn!r}")
    if expected_turn_id is not None and norm_tid != expected_turn_id.lower():
        raise PersistenceAssertionError(
            f"Turn[{idx}] id mismatch: disk={actual_tid!r}, expected={expected_turn_id!r}"
        )
    actual_status = disk_turn.get("status")
    if actual_status != expected_status:
        raise PersistenceAssertionError(
            f"Turn[{idx}] ({actual_tid}) disk status={actual_status!r}, expected {expected_status!r}"
        )
    if require_sharded and norm_tid not in sharded_turn_ids:
        raise PersistenceAssertionError(
            f"Turn[{idx}] ({actual_tid}) expected in threads/<tid>.turns shard, only in head"
        )

    d_items = items_by_turn.get(norm_tid, [])
    d_users: List[str] = []
    d_assistants: List[str] = []
    d_turn_ends: List[Dict[str, Any]] = []
    for item in d_items:
        kind, payload = _decode_content(item)
        if kind == "user" and isinstance(payload, dict):
            d_users.append(str(payload.get("text", "")))
        elif kind == "assistant" and isinstance(payload, dict):
            if payload.get("isStreaming") is True:
                raise PersistenceAssertionError(
                    f"Turn[{idx}] ({actual_tid}) assistant item {item.get('id')} has isStreaming=True"
                )
            d_assistants.append(str(payload.get("text", "")))
        elif kind == "turnEnd" and isinstance(payload, dict):
            d_turn_ends.append(payload)

    if user_contains is not None:
        joined_d_user = "\n".join(d_users)
        if user_contains not in joined_d_user:
            raise PersistenceAssertionError(
                f"Turn[{idx}] ({actual_tid}) disk user text missing {user_contains!r}; got {joined_d_user!r}"
            )

    joined_d_assistant = "".join(d_assistants)
    if assistant_contains not in joined_d_assistant:
        raise PersistenceAssertionError(
            f"Turn[{idx}] ({actual_tid}) disk assistant text missing {assistant_contains!r}; got {joined_d_assistant!r}"
        )

    matching_ends = [
        te
        for te in d_turn_ends
        if te.get("status") == expected_status and str(te.get("turnID", "")).lower() == norm_tid
    ]
    if not matching_ends:
        raise PersistenceAssertionError(
            f"Turn[{idx}] ({actual_tid}) disk missing turnEnd(status={expected_status!r}); found {d_turn_ends!r}"
        )

    c_entries = cli_by_turn.get(norm_tid, [])
    if not c_entries:
        raise PersistenceAssertionError(
            f"Turn[{idx}] ({actual_tid}) missing from CLI history entries"
        )
    for entry in c_entries:
        if entry.get("turnStatus") != expected_status:
            raise PersistenceAssertionError(
                f"Turn[{idx}] ({actual_tid}) CLI history entry {entry.get('id')} has "
                f"turnStatus={entry.get('turnStatus')!r}, expected {expected_status!r}"
            )

    if user_contains is not None:
        c_users = "\n".join(str(e.get("text", "")) for e in c_entries if e.get("kind") == "user")
        if user_contains not in c_users:
            raise PersistenceAssertionError(
                f"Turn[{idx}] ({actual_tid}) CLI history user text missing {user_contains!r}; got {c_users!r}"
            )

    c_assistants = "".join(str(e.get("text", "")) for e in c_entries if e.get("kind") == "assistant")
    if assistant_contains not in c_assistants:
        raise PersistenceAssertionError(
            f"Turn[{idx}] ({actual_tid}) CLI history assistant text missing {assistant_contains!r}; "
            f"got {c_assistants!r}"
        )

    c_ends = [
        e for e in c_entries if e.get("kind") == "turnEnd" and e.get("text") == expected_status
    ]
    if not c_ends:
        raise PersistenceAssertionError(
            f"Turn[{idx}] ({actual_tid}) CLI history missing turnEnd({expected_status!r}); "
            f"kinds={[(e.get('kind'), e.get('text')) for e in c_entries]}"
        )

    return {
        "turn_id": actual_tid,
        "status": actual_status,
        "sharded": norm_tid in sharded_turn_ids,
        "disk_item_count": len(d_items),
        "cli_entry_count": len(c_entries),
    }


def run_kimi_wire_scenarios(
    cli: ControlCLI,
    storage_dir: Path,
    peer_state: Path,
    record_step: Callable[[str, Callable[[], Dict[str, Any]]], Dict[str, Any]],
) -> Dict[str, Any]:
    """Run Kimi wire.jsonl continuation, spontaneous background wakeup, and detached-failure controls."""

    def _wire_continuation_and_wakeup() -> Dict[str, Any]:
        thread_id, create_ticket = cli.create_thread("kimi")

        # Turn 0: wire.jsonl continuation turn (prompt_only + notify continuation delivered solely via KimiWireTailer).
        cont_prompt = "REPLAY_WIRE_CONT:wcont-1"
        cont_ticket, turn0_id = cli.send_text(thread_id, cont_prompt)
        cont_outcome = cli.wait_operation(cont_ticket, terminal_states=("ended",), timeout=45.0)
        if cont_outcome.get("turnStatus") != "completed":
            raise RuntimeError(
                f"Kimi wire continuation expected turnStatus=='completed', got {cont_outcome!r}"
            )
        _wait_library_last_status(storage_dir, thread_id, "completed", timeout=10.0)
        cli_thread_0 = cli.thread(thread_id)
        cli_history_0 = cli.history_all(thread_id)
        persisted_cont = assert_persisted_thread(
            storage_dir,
            thread_id,
            cli_thread_0,
            cli_history_0,
            [
                ExpectedTurn(
                    turn_id=turn0_id,
                    status="completed",
                    user_contains=cont_prompt,
                    assistant_contains="Kimi wire continuation [wcont-1].",
                    require_turn_end=True,
                )
            ],
            expected_last_status="completed",
            expect_active_turn_id=None,
        )
        provider_session_id = str(persisted_cont["provider_session_id"])

        # Turn 1: background-continuation turn on the same thread, then trigger spontaneous wakeup Turn 2.
        bg_prompt = "REPLAY_WIRE_BG:wbg-1"
        bg_ticket, turn1_id = cli.send_text(thread_id, bg_prompt)
        bg_outcome = cli.wait_operation(bg_ticket, terminal_states=("ended",), timeout=45.0)
        if bg_outcome.get("turnStatus") != "completed":
            raise RuntimeError(
                f"Kimi wire background initial turn expected turnStatus=='completed', got {bg_outcome!r}"
            )
        _wait_library_last_status(storage_dir, thread_id, "completed", timeout=10.0)
        _poll_until(
            f"CLI thread {thread_id} idle after Turn 1 (activeTurnID is None)",
            lambda: (
                t
                if (t := cli.thread(thread_id)).get("activeTurnID") is None
                and t.get("lastStatus") == "completed"
                else None
            ),
            timeout=15.0,
            interval=0.1,
        )

        wakeup_gate = peer_state / "wbg-1.wakeup"
        wakeup_gate.write_text("wakeup\n", encoding="utf-8")

        def _wakeup_settled() -> Optional[bool]:
            try:
                _, disk_turns, _, _ = _load_disk_turns_and_items(storage_dir, thread_id)
            except PersistenceAssertionError:
                return None
            if len(disk_turns) < 3:
                return None
            if any(t.get("status") == "running" for t in disk_turns):
                return None
            if disk_turns[2].get("status") != "completed":
                return None
            lib_row = _find_library_thread(storage_dir, thread_id)
            if not lib_row or lib_row.get("lastStatus") != "completed":
                return None
            c_thread = cli.thread(thread_id)
            if c_thread.get("activeTurnID") is not None or c_thread.get("lastStatus") != "completed":
                return None
            return True

        _poll_until(
            f"spontaneous wakeup turn 3 persisted and idle for {thread_id}",
            _wakeup_settled,
            timeout=30.0,
            interval=0.1,
        )

        # Full disk + CLI persistence assertions across Turn 0, Turn 1, and spontaneous Turn 2.
        final_cli_thread = cli.thread(thread_id)
        if final_cli_thread.get("activeTurnID") is not None:
            raise PersistenceAssertionError(
                f"Expected CLI activeTurnID=null after wakeup, got {final_cli_thread.get('activeTurnID')!r}"
            )
        if final_cli_thread.get("lastStatus") != "completed":
            raise PersistenceAssertionError(
                f"Expected CLI lastStatus='completed' after wakeup, got {final_cli_thread.get('lastStatus')!r}"
            )

        lib_row = _find_library_thread(storage_dir, thread_id)
        if lib_row is None:
            raise PersistenceAssertionError(f"Thread {thread_id} missing from library.json after wakeup")
        if lib_row.get("lastStatus") != "completed":
            raise PersistenceAssertionError(
                f"library.json lastStatus={lib_row.get('lastStatus')!r}, expected 'completed'"
            )
        if lib_row.get("providerSessionID") != provider_session_id:
            raise PersistenceAssertionError(
                f"library.json providerSessionID={lib_row.get('providerSessionID')!r}, "
                f"expected preserved {provider_session_id!r}"
            )

        head, disk_turns, items_by_turn, sharded_turn_ids = _load_disk_turns_and_items(storage_dir, thread_id)
        _assert_no_streaming_residue(head, disk_turns, items_by_turn, sharded_turn_ids)
        if len(disk_turns) != 3:
            raise PersistenceAssertionError(
                f"Expected 3 persisted turns after wakeup, found {len(disk_turns)}: "
                f"{[(t.get('id'), t.get('status')) for t in disk_turns]}"
            )

        final_cli_history = cli.history_all(thread_id)
        cli_by_turn: Dict[str, List[Dict[str, Any]]] = {}
        for entry in final_cli_history:
            if not isinstance(entry, dict):
                raise PersistenceAssertionError(f"Malformed CLI history entry: {entry!r}")
            etid = entry.get("turnID")
            if isinstance(etid, str):
                cli_by_turn.setdefault(etid.lower(), []).append(entry)

        checked_turn0 = _assert_turn_record(
            0,
            disk_turns[0],
            items_by_turn,
            sharded_turn_ids,
            cli_by_turn,
            expected_turn_id=turn0_id,
            expected_status="completed",
            user_contains="wcont-1",
            assistant_contains="Kimi wire continuation [wcont-1].",
            require_sharded=True,
        )
        checked_turn1 = _assert_turn_record(
            1,
            disk_turns[1],
            items_by_turn,
            sharded_turn_ids,
            cli_by_turn,
            expected_turn_id=turn1_id,
            expected_status="completed",
            user_contains="wbg-1",
            assistant_contains="Kimi bg initial [wbg-1].",
            require_sharded=True,
        )
        # Spontaneous wakeup turn has no user message; assert its assistant + turnEnd directly.
        checked_turn2 = _assert_turn_record(
            2,
            disk_turns[2],
            items_by_turn,
            sharded_turn_ids,
            cli_by_turn,
            expected_turn_id=None,
            expected_status="completed",
            user_contains=None,
            assistant_contains="Kimi spontaneous wakeup [wbg-1].",
            require_sharded=False,
        )
        if checked_turn2["turn_id"].lower() in (turn0_id.lower(), turn1_id.lower()):
            raise PersistenceAssertionError(
                f"Spontaneous wakeup turn reused an existing turn ID: {checked_turn2['turn_id']!r}"
            )

        return {
            "thread_id": thread_id,
            "create_ticket": create_ticket,
            "provider_session_id": provider_session_id,
            "persisted_after_continuation": persisted_cont,
            "turns_after_wakeup": [checked_turn0, checked_turn1, checked_turn2],
            "sharded_turn_count": len(sharded_turn_ids),
        }

    def _wire_detached_failure_control() -> Dict[str, Any]:
        prompt = "REPLAY_WIRE_FAIL:wfail-1"
        thread_id, create_ticket = cli.create_thread("kimi")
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

        if final_outcome.get("turnStatus") != "failed":
            raise RuntimeError(
                f"NEGATIVE CONTROL FAILED: {prompt} expected turnStatus=='failed', got "
                f"rc={final_rc} outcome={final_outcome!r}"
            )

        _wait_library_last_status(storage_dir, thread_id, "failed", timeout=10.0)
        cli_thread = cli.thread(thread_id)
        cli_history = cli.history_all(thread_id)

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
                        assistant_contains="Kimi",
                    )
                ],
                expected_last_status="completed",
                expect_active_turn_id=None,
            )
        except PersistenceAssertionError as exc:
            normal_rejected_reason = str(exc)
        else:
            raise RuntimeError(
                f"NEGATIVE CONTROL FAILED: {prompt} falsely passed normal-completion asserter!"
            )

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
            expect_active_turn_id=None,
        )

        return {
            "thread_id": thread_id,
            "create_ticket": create_ticket,
            "turn_id": turn_id,
            "operation_exit_code": final_rc,
            "operation_state": final_outcome.get("state"),
            "turn_status": final_outcome.get("turnStatus"),
            "normal_completion_rejected": True,
            "normal_rejection_reason": normal_rejected_reason,
            "failed_persisted": failed_persisted,
        }

    return {
        "wire_continuation_and_wakeup": record_step(
            "kimi.wire_continuation_and_wakeup", _wire_continuation_and_wakeup
        ),
        "wire_detached_failure_control": record_step(
            "kimi.wire_detached_failure_control", _wire_detached_failure_control
        ),
    }
