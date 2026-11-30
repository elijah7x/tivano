#!/usr/bin/env python3
"""Offline fake Antigravity CLI ('agy') speaking ACP (JSON-RPC 2.0 over stdio) for blackbox replay checks."""
from __future__ import annotations

import fcntl
import json
import os
from pathlib import Path
import sys
import threading
from typing import Any, Callable, Dict, List, Optional, Tuple
import uuid


MODEL_ID = "gemini-4-sonnet"
MODEL_NAME = "Gemini 4 Sonnet"
AVAILABLE_MODES = ("default", "accept-edits", "auto", "plan")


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


def _extract_prompt_text(params: Dict[str, Any]) -> str:
    blocks = params.get("prompt")
    if not isinstance(blocks, list):
        return ""
    parts: List[str] = []
    for block in blocks:
        if isinstance(block, dict):
            text = block.get("text")
            if isinstance(text, str):
                parts.append(text)
    return "".join(parts)


class AntigravityStateStore:
    """Process-safe and thread-safe persistent session store in <state_dir>/antigravity_state.json."""

    def __init__(self) -> None:
        self._thread_lock = threading.Lock()
        self._memory_state: Dict[str, Any] = {"sessions": {}}

    def _paths(self) -> Optional[Tuple[Path, Path]]:
        directory = _state_dir()
        if directory is None:
            return None
        return directory / "antigravity_state.json", directory / "antigravity_state.lock"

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
        tmp = state_path.parent / f".antigravity_state.tmp.{os.getpid()}.{threading.get_ident()}"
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
    def __init__(self, session_id: str, req_id: Any, tag: str) -> None:
        self.session_id = session_id
        self.req_id = req_id
        self.tag = tag
        self.event = threading.Event()
        self.cancelled = False


def _session_payload(sid: str) -> Dict[str, Any]:
    return {
        "sessionId": sid,
        "models": {
            "currentModelId": MODEL_ID,
            "availableModels": [
                {"modelId": MODEL_ID, "name": MODEL_NAME},
            ],
        },
        "modes": {
            "currentModeId": "default",
            "availableModes": [{"id": mode, "name": mode} for mode in AVAILABLE_MODES],
        },
        "configOptions": [
            {
                "id": "model",
                "category": "model",
                "name": "Model",
                "type": "select",
                "currentValue": MODEL_ID,
                "options": [
                    {"value": MODEL_ID, "name": MODEL_NAME},
                ],
            },
            {
                "id": "mode",
                "category": "mode",
                "name": "Mode",
                "type": "select",
                "currentValue": "default",
                "options": [{"value": mode, "name": mode} for mode in AVAILABLE_MODES],
            },
        ],
    }


class FakeAntigravityACP:
    def __init__(self) -> None:
        self._stdout_lock = threading.Lock()
        self._state_lock = threading.Lock()
        self._store = AntigravityStateStore()
        self._active_holds: List[_HoldState] = []
        self._stdin_closed = False
        self._workers: List[threading.Thread] = []

    def _send(self, message: Dict[str, Any]) -> None:
        frame = {"jsonrpc": "2.0", **message}
        line = json.dumps(frame, separators=(",", ":")) + "\n"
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

    def _send_text_chunk(self, session_id: str, text: str) -> None:
        self._send(
            {
                "method": "session/update",
                "params": {
                    "sessionId": session_id,
                    "update": {
                        "sessionUpdate": "agent_message_chunk",
                        "content": {"type": "text", "text": text},
                    },
                },
            }
        )

    def _run_hold_worker(self, hold: _HoldState) -> None:
        try:
            self._send_text_chunk(hold.session_id, f"Antigravity partial [{hold.tag}].")
            _write_marker_atomic(
                f"{hold.tag}.streaming",
                {"provider": "antigravity", "sessionId": hold.session_id, "tag": hold.tag, "pid": os.getpid()},
            )
            hold.event.wait()
            if hold.cancelled:
                _write_marker_atomic(
                    f"{hold.tag}.cancelled",
                    {"provider": "antigravity", "sessionId": hold.session_id, "tag": hold.tag, "pid": os.getpid()},
                )
                self._send_result(hold.req_id, {"stopReason": "cancelled"})
        finally:
            with self._state_lock:
                if hold in self._active_holds:
                    self._active_holds.remove(hold)

    def _handle_cancel(self, params: Dict[str, Any]) -> None:
        target_sid = params.get("sessionId")
        with self._state_lock:
            matched: List[_HoldState] = []
            for hold in self._active_holds:
                if target_sid is None or hold.session_id == target_sid:
                    matched.append(hold)
            for hold in matched:
                hold.cancelled = True
                hold.event.set()

    def _handle_message(self, message: Dict[str, Any]) -> None:
        method = message.get("method")
        req_id = message.get("id")
        params = message.get("params")
        if not isinstance(params, dict):
            params = {}

        if method == "initialize":
            self._send_result(
                req_id,
                {
                    "protocolVersion": 1,
                    "agentInfo": {"name": "agy", "version": "0.2.30-fake"},
                    "agentCapabilities": {
                        "loadSession": True,
                        "sessionCapabilities": {"resume": {}},
                    },
                    "authMethods": [{"id": "oauth-personal", "name": "Google"}],
                },
            )
            return

        if method == "authenticate":
            self._send_result(req_id, {})
            return

        if method == "session/new":
            sid = f"agy-sess-{uuid.uuid4().hex[:12]}"

            def _create(data: Dict[str, Any]) -> None:
                sessions = data.setdefault("sessions", {})
                sessions[sid] = {"id": sid, "resumes": 0, "prompts": []}

            self._store.mutate(_create)
            self._send_result(req_id, _session_payload(sid))
            return

        if method in ("session/resume", "session/load"):
            sid = params.get("sessionId")
            if not isinstance(sid, str) or not sid:
                self._send_error(req_id, -32602, "Missing sessionId")
                return

            def _resume(data: Dict[str, Any]) -> bool:
                session = data.setdefault("sessions", {}).get(sid)
                if not isinstance(session, dict):
                    return False
                session["resumes"] = int(session.get("resumes", 0)) + 1
                return True

            if not self._store.mutate(_resume):
                self._send_error(req_id, -32002, f"Unknown Antigravity session: {sid}")
                return
            self._send_result(req_id, _session_payload(sid))
            return

        if method in ("session/set_mode", "session/set_model", "session/set_config_option"):
            self._send_result(req_id, {})
            return

        if method == "session/cancel":
            self._handle_cancel(params)
            return

        if method == "session/prompt":
            sid = params.get("sessionId")
            if not isinstance(sid, str) or not sid:
                self._send_error(req_id, -32602, "Missing sessionId")
                return
            prompt_text = _extract_prompt_text(params)

            def _record_prompt(data: Dict[str, Any]) -> bool:
                session = data.setdefault("sessions", {}).get(sid)
                if not isinstance(session, dict):
                    return False
                prompts = session.setdefault("prompts", [])
                if isinstance(prompts, list):
                    prompts.append(prompt_text.strip())
                return True

            if not self._store.mutate(_record_prompt):
                self._send_error(req_id, -32002, f"Unknown Antigravity session: {sid}")
                return

            if "REPLAY_HOLD:" in prompt_text:
                tag = _extract_tag(prompt_text, "REPLAY_HOLD:")
                hold = _HoldState(session_id=sid, req_id=req_id, tag=tag)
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
                self._send_error(req_id, -32603, f"Simulated Antigravity failure [{tag}]")
                return

            self._send_text_chunk(sid, f"Antigravity reply [{prompt_text.strip()}].")
            self._send_result(
                req_id,
                {
                    "stopReason": "end_turn",
                    "usage": {"inputTokens": 10, "outputTokens": 12, "totalTokens": 22},
                },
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
            with self._state_lock:
                self._stdin_closed = True
                holds = list(self._active_holds)
            for hold in holds:
                hold.event.set()
            for worker in self._workers:
                worker.join(timeout=1.0)
        return 0


def _touch_log_file_if_requested(args: List[str]) -> None:
    idx = 0
    while idx < len(args):
        arg = args[idx]
        raw_path: Optional[str] = None
        if arg == "--log-file" and idx + 1 < len(args):
            raw_path = args[idx + 1]
            idx += 2
        elif arg.startswith("--log-file="):
            raw_path = arg.split("=", 1)[1]
            idx += 1
        else:
            idx += 1
        if raw_path:
            log_path = Path(raw_path)
            log_path.parent.mkdir(parents=True, exist_ok=True)
            log_path.touch(exist_ok=True)


def main() -> int:
    args = sys.argv[1:]
    if "--version" in args:
        sys.stdout.write("agy 0.2.30-fake\n")
        sys.stdout.flush()
        return 0
    if args[:1] == ["models"]:
        sys.stdout.write(f"{MODEL_ID}\t{MODEL_NAME}\n")
        sys.stdout.flush()
        return 0
    if "-p" in args and "/model" in args:
        sys.stdout.write(json.dumps({"command": {"data": {"id": MODEL_ID}}}) + "\n")
        sys.stdout.flush()
        return 0
    if "acp" in args:
        _touch_log_file_if_requested(args)
        return FakeAntigravityACP().serve()
    sys.stderr.write(f"fake_antigravity.py: unsupported arguments: {args!r}\n")
    return 2


if __name__ == "__main__":
    raise SystemExit(main())
