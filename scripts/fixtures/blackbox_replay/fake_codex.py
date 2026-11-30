#!/usr/bin/env python3
"""Offline fake Codex CLI speaking app-server JSON-RPC for blackbox replay checks."""
from __future__ import annotations

import fcntl
import json
import os
from pathlib import Path
import sys
import threading
from typing import Any, Callable, Dict, List, Optional, Tuple
import uuid


def _state_dir() -> Optional[Path]:
    raw = os.environ.get("TIVANO_FAKE_PEER_STATE")
    if not raw:
        return None
    path = Path(raw)
    path.mkdir(parents=True, exist_ok=True)
    return path


def _write_marker_atomic(name: str, payload: Dict[str, Any]) -> None:
    directory = _state_dir()
    if directory is None:
        return
    target = directory / name
    tmp = directory / f".{name}.tmp.{os.getpid()}.{threading.get_ident()}"
    tmp.write_text(json.dumps(payload, sort_keys=True) + "\n", encoding="utf-8")
    os.replace(tmp, target)


def _extract_tag(prompt_text: str, marker: str) -> str:
    after = prompt_text.split(marker, 1)[1].strip()
    if not after:
        return "default"
    first_line = after.splitlines()[0].strip()
    if not first_line:
        return "default"
    return first_line.split()[0]


def _extract_input_text(params: Dict[str, Any]) -> str:
    items = params.get("input")
    if not isinstance(items, list):
        return ""
    parts: List[str] = []
    for item in items:
        if isinstance(item, dict):
            text = item.get("text")
            if isinstance(text, str):
                parts.append(text)
    return "".join(parts)


class CodexStateStore:
    """Process-safe and thread-safe persistent store in <state_dir>/codex_state.json."""

    def __init__(self) -> None:
        self._thread_lock = threading.Lock()
        self._memory_state: Dict[str, Any] = {"threads": {}}

    def _paths(self) -> Optional[Tuple[Path, Path]]:
        directory = _state_dir()
        if directory is None:
            return None
        return directory / "codex_state.json", directory / "codex_state.lock"

    def _read_unlocked(self, state_path: Path) -> Dict[str, Any]:
        if not state_path.exists():
            return {"threads": {}}
        try:
            data = json.loads(state_path.read_text(encoding="utf-8"))
        except (OSError, json.JSONDecodeError):
            return {"threads": {}}
        if not isinstance(data, dict) or not isinstance(data.get("threads"), dict):
            return {"threads": {}}
        return data

    def _write_unlocked(self, state_path: Path, data: Dict[str, Any]) -> None:
        tmp = state_path.parent / f".codex_state.tmp.{os.getpid()}.{threading.get_ident()}"
        tmp.write_text(json.dumps(data, indent=2, sort_keys=True) + "\n", encoding="utf-8")
        os.replace(tmp, state_path)

    def mutate(self, fn: Callable[[Dict[str, Any]], Any]) -> Any:
        with self._thread_lock:
            paths = self._paths()
            if paths is None:
                return fn(self._memory_state)
            state_path, lock_path = paths
            with lock_path.open("a+", encoding="utf-8") as lock_file:
                fcntl.flock(lock_file.fileno(), fcntl.LOCK_EX)
                try:
                    data = self._read_unlocked(state_path)
                    result = fn(data)
                    self._write_unlocked(state_path, data)
                    return result
                finally:
                    fcntl.flock(lock_file.fileno(), fcntl.LOCK_UN)

    def read(self, fn: Callable[[Dict[str, Any]], Any]) -> Any:
        with self._thread_lock:
            paths = self._paths()
            if paths is None:
                return fn(self._memory_state)
            state_path, lock_path = paths
            with lock_path.open("a+", encoding="utf-8") as lock_file:
                fcntl.flock(lock_file.fileno(), fcntl.LOCK_SH)
                try:
                    data = self._read_unlocked(state_path)
                    return fn(data)
                finally:
                    fcntl.flock(lock_file.fileno(), fcntl.LOCK_UN)


class _HoldState:
    def __init__(self, thread_id: str, turn_id: str, item_id: str, tag: str) -> None:
        self.thread_id = thread_id
        self.turn_id = turn_id
        self.item_id = item_id
        self.tag = tag
        self.event = threading.Event()
        self.interrupted = False
        self.interrupt_req_id: Any = None


class FakeCodexAppServer:
    def __init__(self) -> None:
        self._stdout_lock = threading.Lock()
        self._hold_lock = threading.Lock()
        self._store = CodexStateStore()
        self._active_holds: List[_HoldState] = []
        self._stdin_closed = False
        self._workers: List[threading.Thread] = []

    def _send(self, message: Dict[str, Any]) -> None:
        line = json.dumps(message, separators=(",", ":")) + "\n"
        with self._stdout_lock:
            try:
                sys.stdout.write(line)
                sys.stdout.flush()
            except BrokenPipeError:
                pass

    def _send_result(self, req_id: Any, result: Any) -> None:
        self._send({"id": req_id, "result": result})

    def _send_error(self, req_id: Any, code: int, message: str) -> None:
        self._send({"id": req_id, "error": {"code": code, "message": message}})

    def _notify(self, method: str, params: Dict[str, Any]) -> None:
        self._send({"method": method, "params": params})

    def _ensure_thread(self, data: Dict[str, Any], thread_id: str) -> Dict[str, Any]:
        threads = data.setdefault("threads", {})
        thread = threads.get(thread_id)
        if not isinstance(thread, dict):
            thread = {"id": thread_id, "turns": []}
            threads[thread_id] = thread
        if not isinstance(thread.get("turns"), list):
            thread["turns"] = []
        return thread

    def _update_turn(
        self,
        thread_id: str,
        turn_id: str,
        *,
        status: Optional[str] = None,
        items: Optional[List[Dict[str, Any]]] = None,
    ) -> None:
        def _apply(data: Dict[str, Any]) -> None:
            thread = self._ensure_thread(data, thread_id)
            for turn in thread["turns"]:
                if isinstance(turn, dict) and turn.get("id") == turn_id:
                    if status is not None:
                        turn["status"] = status
                    if items is not None:
                        turn["items"] = items
                    return
            entry: Dict[str, Any] = {
                "id": turn_id,
                "status": status or "inProgress",
                "items": items if items is not None else [],
            }
            thread["turns"].append(entry)

        self._store.mutate(_apply)

    def _run_hold_worker(self, hold: _HoldState) -> None:
        try:
            partial_text = f"Codex partial [{hold.tag}]."
            self._notify(
                "item/agentMessage/delta",
                {
                    "threadId": hold.thread_id,
                    "turnId": hold.turn_id,
                    "itemId": hold.item_id,
                    "delta": partial_text,
                },
            )
            # Keep status='inProgress' so a SIGKILL leaves the turn non-completed in thread/read.
            self._update_turn(
                hold.thread_id,
                hold.turn_id,
                status="inProgress",
                items=[{"id": hold.item_id, "type": "agentMessage", "text": partial_text}],
            )
            _write_marker_atomic(
                f"{hold.tag}.streaming",
                {
                    "provider": "codex",
                    "threadId": hold.thread_id,
                    "turnId": hold.turn_id,
                    "tag": hold.tag,
                    "pid": os.getpid(),
                },
            )
            hold.event.wait()
            if hold.interrupted:
                self._update_turn(hold.thread_id, hold.turn_id, status="interrupted")
                _write_marker_atomic(
                    f"{hold.tag}.cancelled",
                    {
                        "provider": "codex",
                        "threadId": hold.thread_id,
                        "turnId": hold.turn_id,
                        "tag": hold.tag,
                        "pid": os.getpid(),
                    },
                )
                if hold.interrupt_req_id is not None:
                    self._send_result(hold.interrupt_req_id, {})
                self._notify(
                    "turn/completed",
                    {
                        "threadId": hold.thread_id,
                        "turn": {"id": hold.turn_id, "status": "interrupted"},
                    },
                )
        finally:
            with self._hold_lock:
                if hold in self._active_holds:
                    self._active_holds.remove(hold)

    def _handle_interrupt(self, req_id: Any, params: Dict[str, Any]) -> None:
        target_tid = params.get("threadId")
        target_turn = params.get("turnId")
        matched: Optional[_HoldState] = None
        with self._hold_lock:
            for hold in self._active_holds:
                if (target_turn and hold.turn_id == target_turn) or (
                    not target_turn and (not target_tid or hold.thread_id == target_tid)
                ):
                    matched = hold
                    break
            if matched is not None:
                matched.interrupted = True
                matched.interrupt_req_id = req_id
                matched.event.set()
        if matched is None:
            if req_id is not None:
                self._send_result(req_id, {})

    def _handle_message(self, message: Dict[str, Any]) -> None:
        method = message.get("method")
        req_id = message.get("id")
        params = message.get("params")
        if not isinstance(params, dict):
            params = {}

        if method == "initialize":
            self._send_result(req_id, {"userAgent": "codex-fake"})
            return

        if method == "initialized":
            return

        if method == "model/list":
            self._send_result(
                req_id,
                {
                    "data": [
                        {
                            "id": "gpt-5-codex",
                            "displayName": "GPT-5 Codex",
                            "isDefault": True,
                            "supportedReasoningEfforts": [{"reasoningEffort": "medium"}],
                            "defaultReasoningEffort": "medium",
                        }
                    ],
                    "nextCursor": None,
                },
            )
            return

        if method == "skills/list":
            self._send_result(req_id, {"data": []})
            return

        if method == "account/rateLimits/read":
            self._send_result(req_id, {"rateLimits": None})
            return

        if method == "thread/start":
            thread_id = f"codex-thread-{uuid.uuid4().hex[:12]}"

            def _create(data: Dict[str, Any]) -> None:
                threads = data.setdefault("threads", {})
                threads[thread_id] = {"id": thread_id, "resumes": 0, "turns": []}

            self._store.mutate(_create)
            self._send_result(req_id, {"thread": {"id": thread_id}, "model": "gpt-5-codex"})
            return

        if method == "thread/resume":
            tid = params.get("threadId")
            if not isinstance(tid, str) or not tid:
                self._send_error(req_id, -32602, "Missing threadId")
                return

            def _resume_existing(data: Dict[str, Any]) -> bool:
                thread = data.get("threads", {}).get(tid)
                if not isinstance(thread, dict):
                    return False
                thread["resumes"] = int(thread.get("resumes", 0)) + 1
                return True

            if not self._store.mutate(_resume_existing):
                self._send_error(req_id, -32002, f"Unknown Codex thread: {tid}")
                return
            self._send_result(req_id, {"thread": {"id": tid}, "model": "gpt-5-codex"})
            return

        if method == "thread/read":
            tid = params.get("threadId")
            if not isinstance(tid, str) or not tid:
                self._send_error(req_id, -32602, "Missing threadId")
                return

            def _read_turns(data: Dict[str, Any]) -> Optional[List[Dict[str, Any]]]:
                thread = data.get("threads", {}).get(tid)
                if not isinstance(thread, dict):
                    return None
                if isinstance(thread.get("turns"), list):
                    return list(thread["turns"])
                return []

            turns = self._store.read(_read_turns)
            if turns is None:
                self._send_error(req_id, -32002, f"Unknown Codex thread: {tid}")
                return
            self._send_result(
                req_id,
                {
                    "thread": {
                        "id": tid,
                        "ephemeral": False,
                        "parentThreadId": None,
                        "forkedFromId": None,
                        "originator": "tivano",
                        "status": {"type": "idle"},
                        "turns": turns,
                    }
                },
            )
            return

        if method == "turn/interrupt":
            self._handle_interrupt(req_id, params)
            return

        if method == "turn/start":
            tid = params.get("threadId")
            if not isinstance(tid, str) or not tid:
                self._send_error(req_id, -32602, "Missing threadId")
                return
            prompt_text = _extract_input_text(params)
            turn_id = f"codex-turn-{uuid.uuid4().hex[:12]}"
            item_id = f"codex-item-{uuid.uuid4().hex[:12]}"

            def _record_start(data: Dict[str, Any]) -> bool:
                thread = data.get("threads", {}).get(tid)
                if not isinstance(thread, dict):
                    return False
                turns = thread.setdefault("turns", [])
                turns.append(
                    {
                        "id": turn_id,
                        "prompt": prompt_text.strip(),
                        "status": "inProgress",
                        "items": [{"id": item_id, "type": "agentMessage", "text": ""}],
                    }
                )
                return True

            if not self._store.mutate(_record_start):
                self._send_error(req_id, -32002, f"Unknown Codex thread: {tid}")
                return
            self._send_result(req_id, {"turn": {"id": turn_id}})
            self._notify("turn/started", {"threadId": tid, "turn": {"id": turn_id}})
            self._notify(
                "item/started",
                {
                    "threadId": tid,
                    "turnId": turn_id,
                    "item": {"id": item_id, "type": "agentMessage", "text": ""},
                },
            )

            if "REPLAY_HOLD:" in prompt_text:
                tag = _extract_tag(prompt_text, "REPLAY_HOLD:")
                hold = _HoldState(thread_id=tid, turn_id=turn_id, item_id=item_id, tag=tag)
                with self._hold_lock:
                    if self._stdin_closed:
                        return
                    self._active_holds.append(hold)
                worker = threading.Thread(target=self._run_hold_worker, args=(hold,), daemon=True)
                self._workers.append(worker)
                worker.start()
                return

            if "REPLAY_ERROR:" in prompt_text:
                tag = _extract_tag(prompt_text, "REPLAY_ERROR:")
                self._update_turn(tid, turn_id, status="failed")
                self._notify(
                    "turn/completed",
                    {
                        "threadId": tid,
                        "turn": {
                            "id": turn_id,
                            "status": "failed",
                            "error": {"message": f"Simulated Codex failure [{tag}]"},
                        },
                    },
                )
                return

            reply_text = f"Codex reply [{prompt_text.strip()}]."
            self._notify(
                "item/agentMessage/delta",
                {
                    "threadId": tid,
                    "turnId": turn_id,
                    "itemId": item_id,
                    "delta": reply_text,
                },
            )
            self._notify(
                "item/completed",
                {
                    "threadId": tid,
                    "turnId": turn_id,
                    "item": {"id": item_id, "type": "agentMessage", "text": reply_text},
                },
            )
            self._update_turn(
                tid,
                turn_id,
                status="completed",
                items=[{"id": item_id, "type": "agentMessage", "text": reply_text}],
            )
            self._notify(
                "turn/completed",
                {"threadId": tid, "turn": {"id": turn_id, "status": "completed"}},
            )
            return

        if req_id is not None:
            self._send_error(req_id, -32601, f"Method not found: {method}")

    def serve(self) -> int:
        try:
            while True:
                raw_line = sys.stdin.readline()
                if not raw_line:
                    break
                line = raw_line.strip()
                if not line:
                    continue
                try:
                    message = json.loads(line)
                except json.JSONDecodeError:
                    continue
                if isinstance(message, dict):
                    self._handle_message(message)
        finally:
            with self._hold_lock:
                self._stdin_closed = True
                holds = list(self._active_holds)
            for hold in holds:
                hold.event.set()
            for worker in self._workers:
                worker.join(timeout=1.0)
        return 0


def main() -> int:
    args = sys.argv[1:]
    if "--version" in args:
        sys.stdout.write("codex 0.165.0-fake\n")
        sys.stdout.flush()
        return 0
    if args[:2] == ["login", "status"]:
        sys.stdout.write("Logged in using an API key\n")
        sys.stdout.flush()
        return 0
    if "app-server" in args:
        return FakeCodexAppServer().serve()
    sys.stderr.write(f"fake_codex.py: unsupported arguments: {args!r}\n")
    return 2


if __name__ == "__main__":
    raise SystemExit(main())
