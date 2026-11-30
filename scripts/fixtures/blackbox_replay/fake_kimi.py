#!/usr/bin/env python3
"""Offline fake Kimi CLI speaking ACP (JSON-RPC 2.0 over stdio) for blackbox replay checks."""
from __future__ import annotations

import fcntl
import json
import os
from pathlib import Path
import sys
import threading
import time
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


class KimiStateStore:
    """Process-safe and thread-safe persistent session store in <state_dir>/kimi_state.json."""

    def __init__(self) -> None:
        self._thread_lock = threading.Lock()
        self._memory_state: Dict[str, Any] = {"sessions": {}}

    def _paths(self) -> Optional[Tuple[Path, Path]]:
        directory = _state_dir()
        if directory is None:
            return None
        return directory / "kimi_state.json", directory / "kimi_state.lock"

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
        tmp = state_path.parent / f".kimi_state.tmp.{os.getpid()}.{threading.get_ident()}"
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
            "currentModelId": "kimi-k2.5",
            "availableModels": [
                {"modelId": "kimi-k2.5", "name": "Kimi K2.5"},
            ],
        },
        "modes": {
            "currentModeId": "default",
            "availableModes": [
                {"id": mode, "name": mode}
                for mode in ("default", "auto", "yolo", "plan")
            ],
        },
    }


class FakeKimiACP:
    def __init__(self) -> None:
        self._stdout_lock = threading.Lock()
        self._state_lock = threading.Lock()
        self._wire_lock = threading.Lock()
        self._stop_event = threading.Event()
        self._store = KimiStateStore()
        self._active_holds: List[_HoldState] = []
        self._stdin_closed = False
        self._workers: List[threading.Thread] = []

    def _wire_file(self, sid: str) -> Path:
        kimi_home = os.environ.get("KIMI_CODE_HOME")
        base = Path(kimi_home) if kimi_home else (Path(os.environ["HOME"]) / ".kimi-code")
        return base / "sessions" / sid / "agents" / "main" / "wire.jsonl"

    def _append_wire(self, sid: str, *records: Dict[str, Any]) -> None:
        path = self._wire_file(sid)
        payload = "".join(json.dumps(record, separators=(",", ":")) + "\n" for record in records)
        with self._wire_lock:
            path.parent.mkdir(parents=True, exist_ok=True)
            with path.open("a", encoding="utf-8") as handle:
                handle.write(payload)
                handle.flush()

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
            self._send_text_chunk(hold.session_id, f"Kimi partial [{hold.tag}].")
            _write_marker_atomic(
                f"{hold.tag}.streaming",
                {"provider": "kimi", "sessionId": hold.session_id, "tag": hold.tag, "pid": os.getpid()},
            )
            hold.event.wait()
            if hold.cancelled:
                _write_marker_atomic(
                    f"{hold.tag}.cancelled",
                    {"provider": "kimi", "sessionId": hold.session_id, "tag": hold.tag, "pid": os.getpid()},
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
                    "agentInfo": {"name": "kimi", "version": "offline"},
                    "agentCapabilities": {"loadSession": True},
                    "authMethods": [{"id": "login", "name": "Login"}],
                },
            )
            return

        if method == "authenticate":
            self._send_result(req_id, {})
            return

        if method == "session/new":
            sid = f"kimi-sess-{uuid.uuid4().hex[:12]}"

            def _create(data: Dict[str, Any]) -> None:
                sessions = data.setdefault("sessions", {})
                sessions[sid] = {"id": sid, "loads": 0, "prompts": []}

            self._store.mutate(_create)
            self._send_result(req_id, _session_payload(sid))
            return

        if method in ("session/load", "session/resume"):
            sid = params.get("sessionId")
            if not isinstance(sid, str) or not sid:
                self._send_error(req_id, -32602, "Missing sessionId")
                return

            def _load(data: Dict[str, Any]) -> bool:
                session = data.setdefault("sessions", {}).get(sid)
                if not isinstance(session, dict):
                    return False
                session["loads"] = int(session.get("loads", 0)) + 1
                return True

            if not self._store.mutate(_load):
                self._send_error(req_id, -32002, f"Unknown Kimi session: {sid}")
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
                self._send_error(req_id, -32002, f"Unknown Kimi session: {sid}")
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
                self._send_error(req_id, -32603, f"Simulated Kimi failure [{tag}]")
                return

            if "REPLAY_WIRE_CONT:" in prompt_text:
                tag = _extract_tag(prompt_text, "REPLAY_WIRE_CONT:")
                self._append_wire(
                    sid,
                    {"type": "turn.prompt", "agentId": "main", "turnId": 1, "trigger": "normal"},
                    {
                        "type": "turn.ended",
                        "agentId": "main",
                        "turnId": 1,
                        "reason": "completed",
                        "stopReason": "prompt_only",
                        "continuation": "turn",
                    },
                )
                self._send_result(req_id, {"stopReason": "prompt_only"})

                def _run_wire_cont() -> None:
                    if self._stop_event.wait(0.15):
                        return
                    self._append_wire(
                        sid,
                        {"type": "turn.prompt", "agentId": "main", "turnId": 2, "trigger": "notify"},
                        {
                            "type": "context.append_loop_event",
                            "agentId": "main",
                            "event": {"type": "step.begin", "turnId": "2", "step": 1},
                        },
                        {
                            "type": "context.append_loop_event",
                            "agentId": "main",
                            "event": {
                                "type": "content.part",
                                "turnId": "2",
                                "part": {"type": "text", "text": f"Kimi wire continuation [{tag}]."},
                            },
                        },
                        {
                            "type": "turn.ended",
                            "agentId": "main",
                            "turnId": 2,
                            "reason": "completed",
                            "stopReason": "end_turn",
                            "continuation": "none",
                        },
                    )

                with self._state_lock:
                    if self._stdin_closed:
                        return
                worker = threading.Thread(target=_run_wire_cont, daemon=True)
                self._workers.append(worker)
                worker.start()
                return

            if "REPLAY_WIRE_BG:" in prompt_text:
                tag = _extract_tag(prompt_text, "REPLAY_WIRE_BG:")
                self._append_wire(
                    sid,
                    {"type": "turn.prompt", "agentId": "main", "turnId": 10, "trigger": "normal"},
                    {
                        "type": "turn.ended",
                        "agentId": "main",
                        "turnId": 10,
                        "reason": "completed",
                        "stopReason": "end_turn",
                        "continuation": "background",
                    },
                )
                self._send_text_chunk(sid, f"Kimi bg initial [{tag}].")
                self._send_result(req_id, {"stopReason": "end_turn"})

                def _run_wire_bg() -> None:
                    directory = _state_dir()
                    if directory is None:
                        return
                    gate_file = directory / f"{tag}.wakeup"
                    deadline = time.monotonic() + 20.0
                    while time.monotonic() < deadline:
                        if self._stop_event.is_set():
                            return
                        if gate_file.exists():
                            self._append_wire(
                                sid,
                                {"type": "turn.prompt", "agentId": "main", "turnId": 11, "trigger": "notify"},
                                {
                                    "type": "context.append_loop_event",
                                    "agentId": "main",
                                    "event": {"type": "step.begin", "turnId": "11", "step": 1},
                                },
                                {
                                    "type": "context.append_loop_event",
                                    "agentId": "main",
                                    "event": {
                                        "type": "content.part",
                                        "turnId": "11",
                                        "part": {"type": "text", "text": f"Kimi spontaneous wakeup [{tag}]."},
                                    },
                                },
                                {
                                    "type": "turn.ended",
                                    "agentId": "main",
                                    "turnId": 11,
                                    "reason": "completed",
                                    "stopReason": "end_turn",
                                    "continuation": "none",
                                },
                            )
                            return
                        if self._stop_event.wait(0.05):
                            return

                with self._state_lock:
                    if self._stdin_closed:
                        return
                worker = threading.Thread(target=_run_wire_bg, daemon=True)
                self._workers.append(worker)
                worker.start()
                return

            if "REPLAY_WIRE_FAIL:" in prompt_text:
                tag = _extract_tag(prompt_text, "REPLAY_WIRE_FAIL:")
                self._append_wire(
                    sid,
                    {"type": "turn.prompt", "agentId": "main", "turnId": 20, "trigger": "normal"},
                    {
                        "type": "turn.ended",
                        "agentId": "main",
                        "turnId": 20,
                        "reason": "failed",
                        "stopReason": "end_turn",
                        "continuation": "none",
                        "error": {
                            "code": "provider.rate_limit",
                            "message": f"Simulated Kimi wire failure [{tag}]",
                        },
                    },
                )
                self._send_result(req_id, {"stopReason": "end_turn"})
                return

            self._send_text_chunk(sid, f"Kimi reply [{prompt_text.strip()}].")
            self._send_result(req_id, {"stopReason": "end_turn"})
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
            self._stop_event.set()
            for hold in holds:
                hold.event.set()
            for worker in self._workers:
                worker.join(timeout=1.0)
        return 0


def main() -> int:
    args = sys.argv[1:]
    if "--version" in args:
        sys.stdout.write("kimi 2.8.1-fake\n")
        sys.stdout.flush()
        return 0
    if "acp" in args:
        return FakeKimiACP().serve()
    sys.stderr.write(f"fake_kimi.py: unsupported arguments: {args!r}\n")
    return 2


if __name__ == "__main__":
    raise SystemExit(main())
