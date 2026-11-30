from __future__ import annotations

from pathlib import Path
from typing import Any, Dict, List, Optional, Sequence, Tuple

from .common import ExpectedTurn, PersistenceAssertionError, _decode_content, _read_json_file


def _find_thread_head_path(storage_dir: Path, thread_id: str) -> Path:
    threads_dir = storage_dir / "threads"
    direct = threads_dir / f"{thread_id.upper()}.json"
    if direct.is_file():
        return direct
    exact = threads_dir / f"{thread_id}.json"
    if exact.is_file():
        return exact
    if threads_dir.is_dir():
        wanted = f"{thread_id.lower()}.json"
        for child in threads_dir.iterdir():
            if child.name.lower() == wanted and child.is_file():
                return child
    return direct


def _find_turns_dir(storage_dir: Path, thread_id: str) -> Path:
    threads_dir = storage_dir / "threads"
    direct = threads_dir / f"{thread_id.upper()}.turns"
    if direct.is_dir():
        return direct
    exact = threads_dir / f"{thread_id}.turns"
    if exact.is_dir():
        return exact
    if threads_dir.is_dir():
        wanted = f"{thread_id.lower()}.turns"
        for child in threads_dir.iterdir():
            if child.name.lower() == wanted and child.is_dir():
                return child
    return direct


def _find_turn_shard_path(turns_dir: Path, turn_id: str) -> Path:
    direct = turns_dir / f"{turn_id.upper()}.json"
    if direct.is_file():
        return direct
    exact = turns_dir / f"{turn_id}.json"
    if exact.is_file():
        return exact
    if turns_dir.is_dir():
        wanted = f"{turn_id.lower()}.json"
        for child in turns_dir.iterdir():
            if child.name.lower() == wanted and child.is_file():
                return child
    return direct


def _load_disk_turns_and_items(
    storage_dir: Path, thread_id: str
) -> Tuple[Dict[str, Any], List[Dict[str, Any]], Dict[str, List[Dict[str, Any]]], set]:
    """Load persisted head + turn shards matching ControlHistoryReader/Storage semantics."""
    head_path = _find_thread_head_path(storage_dir, thread_id)
    head = _read_json_file(head_path)
    head_tid = head.get("threadID")
    if not isinstance(head_tid, str) or head_tid.lower() != thread_id.lower():
        raise PersistenceAssertionError(
            f"Head threadID mismatch in {head_path}: {head_tid!r} != {thread_id!r}"
        )

    turns_dir = _find_turns_dir(storage_dir, thread_id)
    turn_index = head.get("turnIndex") or []
    if not isinstance(turn_index, list):
        raise PersistenceAssertionError(f"Malformed turnIndex in {head_path}")

    all_turns: List[Dict[str, Any]] = []
    items_by_turn: Dict[str, List[Dict[str, Any]]] = {}
    seen_turn_ids: set = set()
    sharded_turn_ids: set = set()

    for ref in turn_index:
        if not isinstance(ref, dict):
            raise PersistenceAssertionError(f"Malformed turnIndex reference: {ref!r}")
        ref_id = ref.get("id")
        ref_rev = ref.get("revision")
        if not isinstance(ref_id, str) or not isinstance(ref_rev, int):
            raise PersistenceAssertionError(f"Invalid turnIndex entry: {ref!r}")
        norm_id = ref_id.lower()
        if norm_id in seen_turn_ids:
            raise PersistenceAssertionError(f"Duplicate turn ID {ref_id} in turnIndex")
        seen_turn_ids.add(norm_id)
        sharded_turn_ids.add(norm_id)

        shard_path = _find_turn_shard_path(turns_dir, ref_id)
        shard = _read_json_file(shard_path)
        revisions = shard.get("revisions")
        if not isinstance(revisions, dict):
            raise PersistenceAssertionError(f"Shard missing revisions map: {shard_path}")
        stored = revisions.get(str(ref_rev))
        if not isinstance(stored, dict):
            raise PersistenceAssertionError(
                f"Shard {shard_path} missing revision {ref_rev!r} (available: {list(revisions.keys())})"
            )
        turn = stored.get("turn")
        items = stored.get("items")
        if not isinstance(turn, dict) or not isinstance(items, list):
            raise PersistenceAssertionError(f"Shard {shard_path} missing turn/items")
        if str(turn.get("id", "")).lower() != norm_id:
            raise PersistenceAssertionError(
                f"Shard {shard_path} turn.id {turn.get('id')!r} != reference {ref_id!r}"
            )
        for item in items:
            if not isinstance(item, dict) or str(item.get("turnID", "")).lower() != norm_id:
                raise PersistenceAssertionError(
                    f"Shard {shard_path} item has mismatched turnID: {item!r}"
                )
        all_turns.append(turn)
        items_by_turn[norm_id] = items

    head_turns = head.get("turns") or []
    head_items = head.get("items") or []
    if not isinstance(head_turns, list) or not isinstance(head_items, list):
        raise PersistenceAssertionError(f"Malformed head turns/items in {head_path}")

    for turn in head_turns:
        if not isinstance(turn, dict) or not isinstance(turn.get("id"), str):
            raise PersistenceAssertionError(f"Malformed head turn record: {turn!r}")
        norm_id = turn["id"].lower()
        if norm_id in seen_turn_ids:
            raise PersistenceAssertionError(f"Turn {turn['id']} appears in both turnIndex and head.turns")
        seen_turn_ids.add(norm_id)
        all_turns.append(turn)
        items_by_turn[norm_id] = [
            it
            for it in head_items
            if isinstance(it, dict) and isinstance(it.get("turnID"), str) and it["turnID"].lower() == norm_id
        ]

    all_turns.sort(key=lambda t: (t.get("index", 0), str(t.get("id", ""))))
    return head, all_turns, items_by_turn, sharded_turn_ids


def assert_persisted_thread(
    storage_dir: Path,
    thread_id: str,
    cli_thread: Dict[str, Any],
    cli_history_entries: List[Dict[str, Any]],
    expected_turns: Sequence[ExpectedTurn],
    expected_last_status: str,
    expect_active_turn_id: Optional[str] = None,
    expected_provider_session_id: Optional[str] = None,
) -> Dict[str, Any]:
    """Unified pure-persistence asserter validating CLI thread/history AND disk files."""
    # 1. CLI thread assertions
    if not isinstance(cli_thread, dict):
        raise PersistenceAssertionError(f"cli_thread must be dict, got {type(cli_thread).__name__}")
    if str(cli_thread.get("id", "")).lower() != thread_id.lower():
        raise PersistenceAssertionError(
            f"CLI thread id mismatch: {cli_thread.get('id')!r} != {thread_id!r}"
        )
    actual_active = cli_thread.get("activeTurnID")
    if expect_active_turn_id is None:
        if actual_active is not None:
            raise PersistenceAssertionError(f"Expected CLI activeTurnID=null, got {actual_active!r}")
    else:
        if not isinstance(actual_active, str) or actual_active.lower() != expect_active_turn_id.lower():
            raise PersistenceAssertionError(
                f"Expected CLI activeTurnID={expect_active_turn_id!r}, got {actual_active!r}"
            )
    if cli_thread.get("lastStatus") != expected_last_status:
        raise PersistenceAssertionError(
            f"CLI thread lastStatus={cli_thread.get('lastStatus')!r}, expected {expected_last_status!r}"
        )

    # 2. Disk library.json assertions
    library = _read_json_file(storage_dir / "library.json")
    lib_threads = library.get("threads")
    if not isinstance(lib_threads, list):
        raise PersistenceAssertionError("library.json missing 'threads' list")
    lib_match = None
    for row in lib_threads:
        if isinstance(row, dict) and str(row.get("id", "")).lower() == thread_id.lower():
            lib_match = row
            break
    if lib_match is None:
        raise PersistenceAssertionError(f"Thread {thread_id} not found in library.json")
    if lib_match.get("lastStatus") != expected_last_status:
        raise PersistenceAssertionError(
            f"library.json lastStatus={lib_match.get('lastStatus')!r}, expected {expected_last_status!r}"
        )
    actual_psid = lib_match.get("providerSessionID")
    if not isinstance(actual_psid, str) or not actual_psid:
        raise PersistenceAssertionError(
            f"library.json missing non-empty providerSessionID for {thread_id}: {actual_psid!r}"
        )
    if expected_provider_session_id is not None and actual_psid != expected_provider_session_id:
        raise PersistenceAssertionError(
            f"library.json providerSessionID={actual_psid!r}, expected preserved {expected_provider_session_id!r}"
        )

    # 3. Disk threads/<tid>.json & threads/<tid>.turns/<turn_id>.json assertions
    head, disk_turns, items_by_turn, sharded_turn_ids = _load_disk_turns_and_items(storage_dir, thread_id)

    # Check streaming residue across ALL persisted items (head + all shards) when idle.
    all_disk_items: List[Dict[str, Any]] = list(head.get("items") or [])
    for norm_id in sharded_turn_ids:
        all_disk_items.extend(items_by_turn.get(norm_id, []))

    if expect_active_turn_id is None:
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

    if len(disk_turns) != len(expected_turns):
        raise PersistenceAssertionError(
            f"Expected {len(expected_turns)} persisted turns, found {len(disk_turns)}: "
            f"{[(t.get('id'), t.get('status')) for t in disk_turns]}"
        )

    # 4. Group CLI history entries by turnID
    if not isinstance(cli_history_entries, list):
        raise PersistenceAssertionError("cli_history_entries must be list")
    cli_by_turn: Dict[str, List[Dict[str, Any]]] = {}
    for entry in cli_history_entries:
        if not isinstance(entry, dict):
            raise PersistenceAssertionError(f"Malformed CLI history entry: {entry!r}")
        etid = entry.get("turnID")
        if isinstance(etid, str):
            cli_by_turn.setdefault(etid.lower(), []).append(entry)

    checked_turns: List[Dict[str, Any]] = []
    for idx, (disk_turn, exp) in enumerate(zip(disk_turns, expected_turns)):
        actual_tid = str(disk_turn.get("id", ""))
        norm_tid = actual_tid.lower()
        if exp.turn_id is not None and norm_tid != exp.turn_id.lower():
            raise PersistenceAssertionError(
                f"Turn[{idx}] id mismatch: disk={actual_tid!r}, expected={exp.turn_id!r}"
            )
        actual_status = disk_turn.get("status")
        if actual_status != exp.status:
            raise PersistenceAssertionError(
                f"Turn[{idx}] ({actual_tid}) disk status={actual_status!r}, expected {exp.status!r}"
            )
        if exp.require_sharded and norm_tid not in sharded_turn_ids:
            raise PersistenceAssertionError(
                f"Turn[{idx}] ({actual_tid}) expected in threads/<tid>.turns shard, only in head"
            )

        # Disk items for this turn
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

        joined_d_user = "\n".join(d_users)
        if exp.user_contains not in joined_d_user:
            raise PersistenceAssertionError(
                f"Turn[{idx}] ({actual_tid}) disk user text missing {exp.user_contains!r}; got {joined_d_user!r}"
            )

        joined_d_assistant = "".join(d_assistants)
        if exp.assistant_contains is not None and exp.assistant_contains not in joined_d_assistant:
            raise PersistenceAssertionError(
                f"Turn[{idx}] ({actual_tid}) disk assistant text missing {exp.assistant_contains!r}; got {joined_d_assistant!r}"
            )

        if exp.require_turn_end:
            matching_ends = [
                te
                for te in d_turn_ends
                if te.get("status") == exp.status and str(te.get("turnID", "")).lower() == norm_tid
            ]
            if not matching_ends:
                raise PersistenceAssertionError(
                    f"Turn[{idx}] ({actual_tid}) disk missing turnEnd(status={exp.status!r}); found {d_turn_ends!r}"
                )

        # CLI history entries for this turn
        c_entries = cli_by_turn.get(norm_tid, [])
        if not c_entries:
            raise PersistenceAssertionError(
                f"Turn[{idx}] ({actual_tid}) missing from CLI history entries"
            )
        for entry in c_entries:
            if entry.get("turnStatus") != exp.status:
                raise PersistenceAssertionError(
                    f"Turn[{idx}] ({actual_tid}) CLI history entry {entry.get('id')} has "
                    f"turnStatus={entry.get('turnStatus')!r}, expected {exp.status!r}"
                )

        c_users = "\n".join(str(e.get("text", "")) for e in c_entries if e.get("kind") == "user")
        if exp.user_contains not in c_users:
            raise PersistenceAssertionError(
                f"Turn[{idx}] ({actual_tid}) CLI history user text missing {exp.user_contains!r}; got {c_users!r}"
            )

        c_assistants = "".join(str(e.get("text", "")) for e in c_entries if e.get("kind") == "assistant")
        if exp.assistant_contains is not None and exp.assistant_contains not in c_assistants:
            raise PersistenceAssertionError(
                f"Turn[{idx}] ({actual_tid}) CLI history assistant text missing {exp.assistant_contains!r}; "
                f"got {c_assistants!r}"
            )

        if exp.require_turn_end:
            c_ends = [
                e for e in c_entries if e.get("kind") == "turnEnd" and e.get("text") == exp.status
            ]
            if not c_ends:
                raise PersistenceAssertionError(
                    f"Turn[{idx}] ({actual_tid}) CLI history missing turnEnd({exp.status!r}); "
                    f"kinds={[(e.get('kind'), e.get('text')) for e in c_entries]}"
                )

        checked_turns.append(
            {
                "turn_id": actual_tid,
                "status": actual_status,
                "sharded": norm_tid in sharded_turn_ids,
                "disk_item_count": len(d_items),
                "cli_entry_count": len(c_entries),
            }
        )

    return {
        "thread_id": thread_id,
        "last_status": expected_last_status,
        "provider_session_id": actual_psid,
        "turns": checked_turns,
        "sharded_turn_count": len(sharded_turn_ids),
    }
