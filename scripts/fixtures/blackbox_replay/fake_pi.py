#!/usr/bin/env python3
"""Offline fake Pi CLI speaking Pi RPC (JSONL over stdio) for blackbox replay checks."""
from __future__ import annotations

import fcntl
import json
import os
from pathlib import Path
import sys
import tempfile
import threading
from typing import Any, Callable, Dict, List, Optional, Tuple
import uuid


DEFAULT_MODEL: Dict[str, Any] = {
    "provider": "anthropic",
    "id": "claude-sonnet-4-5",
    "contextWindow": 200000,
}

AVAILABLE_MODELS: List[Dict[str, Any]] = [
    {
        "provider": "anthropic",
        "id": "claude-sonnet-4-5",
        "name": "Claude Sonnet 4.5",
        "reasoning": True,
    }
]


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


class PiStateStore:
    """Process-safe and thread-safe persistent session store in <state_dir>/pi_state.json."""

    def __init__(self) -> None:
        self._thread_lock = threading.Lock()
        self._memory_state: Dict[str, Any] = {"sessions": {}}

    def _paths(self) -> Optional[Tuple[Path, Path]]:
        directory = _state_dir()
        if directory is None:
            return None
        return directory / "pi_state.json", directory / "pi_state.lock"

    def _read_unlocked(self, state_path: Path) -> Dict[str, Any]:
        if not state_path.exists():
            return {"sessions": {}}
        try:
            data = json.loads(state_path.read_text(encoding="utf-8"))
        except (OSError, json.JSONDecodeError):
            return {"sessions": {}}
        if not isinstance(data, dict) or not isinstance(data.get("sessions"), dict):
            return {"sessions": {}}
        return data

    def _write_unlocked(self, state_path: Path, data: Dict[str, Any]) -> None:
        tmp = state_path.parent / f".pi_state.tmp.{os.getpid()}.{threading.get_ident()}"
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


class _HoldState:
    def __init__(self, session_file: str, tag: str) -> None:
        self.session_file = session_file
        self.tag = tag
        self.event = threading.Event()
        self.aborted = False


def _send_jsonl(message: Dict[str, Any], lock: threading.Lock) -> None:
    line = json.dumps(message, separators=(",", ":")) + "\n"
    with lock:
        try:
            sys.stdout.write(line)
            sys.stdout.flush()
        except BrokenPipeError:
            pass


def _serve_catalog_probe() -> int:
    stdout_lock = threading.Lock()
    while True:
        raw_line = sys.stdin.readline()
        if not raw_line:
            break
        line = raw_line.strip()
        if not line:
            continue
        try:
            msg = json.loads(line)
        except json.JSONDecodeError:
            continue
        if not isinstance(msg, dict):
            continue
        msg_type = msg.get("type")
        if msg_type == "get_state":
            _send_jsonl(
                {
                    "type": "response",
                    "id": msg.get("id"),
                    "command": "get_state",
                    "success": True,
                    "data": {"model": dict(DEFAULT_MODEL)},
                },
                stdout_lock,
            )
        elif msg_type == "get_available_models":
            _send_jsonl(
                {
                    "type": "response",
                    "id": msg.get("id"),
                    "command": "get_available_models",
                    "success": True,
                    "data": {"models": [dict(item) for item in AVAILABLE_MODELS]},
                },
                stdout_lock,
            )
    return 0


class FakePiRPC:
    def __init__(self, store: PiStateStore, session_file: str) -> None:
        self._store = store
        self._session_file = session_file
        self._stdout_lock = threading.Lock()
        self._state_lock = threading.Lock()
        self._active_holds: List[_HoldState] = []
        self._stdin_closed = False
        self._workers: List[threading.Thread] = []

    def _send(self, message: Dict[str, Any]) -> None:
        _send_jsonl(message, self._stdout_lock)

    def _run_hold_worker(self, hold: _HoldState) -> None:
        partial_text = f"Pi partial [{hold.tag}]."
        try:
            self._send({"type": "message_start", "message": {"role": "assistant"}})
            self._send(
                {
                    "type": "message_update",
                    "assistantMessageEvent": {"type": "text_delta", "delta": partial_text},
                }
            )
            _write_marker_atomic(
                f"{hold.tag}.streaming",
                {
                    "provider": "pi",
                    "sessionFile": hold.session_file,
                    "sessionId": hold.session_file,
                    "tag": hold.tag,
                    "pid": os.getpid(),
                },
            )
            hold.event.wait()
            if hold.aborted:
                _write_marker_atomic(
                    f"{hold.tag}.cancelled",
                    {
                        "provider": "pi",
                        "sessionFile": hold.session_file,
                        "sessionId": hold.session_file,
                        "tag": hold.tag,
                        "pid": os.getpid(),
                    },
                )
                self._send(
                    {
                        "type": "message_end",
                        "message": {
                            "role": "assistant",
                            "content": [{"type": "text", "text": partial_text}],
                        },
                    }
                )
                self._send({"type": "agent_end"})
        finally:
            with self._state_lock:
                if hold in self._active_holds:
                    self._active_holds.remove(hold)

    def _handle_abort(self) -> None:
        with self._state_lock:
            holds = list(self._active_holds)
            for hold in holds:
                hold.aborted = True
                hold.event.set()

    def _handle_message(self, msg: Dict[str, Any]) -> None:
        msg_type = msg.get("type")

        if msg_type == "get_state":
            self._send(
                {
                    "type": "response",
                    "id": msg.get("id"),
                    "command": "get_state",
                    "success": True,
                    "data": {
                        "sessionFile": self._session_file,
                        "sessionId": Path(self._session_file).stem,
                        "model": dict(DEFAULT_MODEL),
                    },
                }
            )
            return

        if msg_type == "get_commands":
            self._send(
                {
                    "type": "response",
                    "id": msg.get("id"),
                    "command": "get_commands",
                    "success": True,
                    "data": {"commands": []},
                }
            )
            return

        if msg_type in ("set_model", "set_thinking_level"):
            if msg.get("id") is not None:
                self._send(
                    {
                        "type": "response",
                        "id": msg.get("id"),
                        "command": msg_type,
                        "success": True,
                        "data": {},
                    }
                )
            return

        if msg_type == "abort":
            self._handle_abort()
            return

        if msg_type == "prompt":
            prompt_text = str(msg.get("message") or "")
            stripped_prompt = prompt_text.strip()

            def _record_prompt(data: Dict[str, Any]) -> None:
                sessions = data.setdefault("sessions", {})
                session = sessions.get(self._session_file)
                if not isinstance(session, dict):
                    session = {"id": self._session_file, "resumes": 0, "prompts": []}
                    sessions[self._session_file] = session
                prompts = session.setdefault("prompts", [])
                if isinstance(prompts, list):
                    prompts.append(stripped_prompt)

            self._store.mutate(_record_prompt)

            if "REPLAY_HOLD:" in prompt_text:
                tag = _extract_tag(prompt_text, "REPLAY_HOLD:")
                hold = _HoldState(session_file=self._session_file, tag=tag)
                with self._state_lock:
                    if self._stdin_closed:
                        return
                    self._active_holds.append(hold)
                worker = threading.Thread(target=self._run_hold_worker, args=(hold,), daemon=True)
                self._workers.append(worker)
                worker.start()
                return

            if "REPLAY_ERROR:" in prompt_text:
                tag = _extract_tag(prompt_text, "REPLAY_ERROR:")
                self._send(
                    {
                        "type": "message_end",
                        "message": {
                            "role": "assistant",
                            "stopReason": "error",
                            "errorMessage": f"Simulated Pi failure [{tag}]",
                            "content": [],
                        },
                    }
                )
                self._send({"type": "agent_end"})
                return

            reply_text = f"Pi reply [{stripped_prompt}]."
            self._send({"type": "message_start", "message": {"role": "assistant"}})
            self._send(
                {
                    "type": "message_update",
                    "assistantMessageEvent": {"type": "text_delta", "delta": reply_text},
                }
            )
            self._send(
                {
                    "type": "message_end",
                    "message": {
                        "role": "assistant",
                        "content": [{"type": "text", "text": reply_text}],
                    },
                }
            )
            self._send({"type": "agent_end"})
            return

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
                    msg = json.loads(line)
                except json.JSONDecodeError:
                    continue
                if isinstance(msg, dict):
                    self._handle_message(msg)
        finally:
            with self._state_lock:
                self._stdin_closed = True
                holds = list(self._active_holds)
            for hold in holds:
                hold.event.set()
            for worker in self._workers:
                worker.join(timeout=1.0)
        return 0


def _start_interactive_rpc(args: List[str]) -> int:
    store = PiStateStore()
    if "--session" in args:
        idx = args.index("--session")
        session_file = args[idx + 1] if idx + 1 < len(args) else ""

        def _resume(data: Dict[str, Any]) -> bool:
            if not session_file or not Path(session_file).is_file():
                return False
            session = data.setdefault("sessions", {}).get(session_file)
            if not isinstance(session, dict):
                return False
            session["resumes"] = int(session.get("resumes", 0)) + 1
            return True

        if not store.mutate(_resume):
            sys.stderr.write(f"Unknown Pi session: {session_file}\n")
            sys.stderr.flush()
            return 1
    else:
        sessions_dir = (_state_dir() or Path(tempfile.gettempdir())) / "pi-sessions"
        sessions_dir.mkdir(parents=True, exist_ok=True)
        session_path = sessions_dir / f"pi-sess-{uuid.uuid4().hex[:12]}.jsonl"
        session_path.write_text("{}\n", encoding="utf-8")
        session_file = str(session_path)

        def _create(data: Dict[str, Any]) -> None:
            sessions = data.setdefault("sessions", {})
            sessions[session_file] = {"id": session_file, "resumes": 0, "prompts": []}

        store.mutate(_create)

    return FakePiRPC(store=store, session_file=session_file).serve()


def main() -> int:
    args = sys.argv[1:]
    if "--version" in args:
        sys.stdout.write("pi 0.52.0-fake\n")
        sys.stdout.flush()
        return 0
    if "--mode" in args and "rpc" in args and "--no-session" in args:
        return _serve_catalog_probe()
    if "--mode" in args and "rpc" in args:
        return _start_interactive_rpc(args)
    sys.stderr.write(f"fake_pi.py: unsupported arguments: {args!r}\n")
    sys.stderr.flush()
    return 2


if __name__ == "__main__":
    raise SystemExit(main())
