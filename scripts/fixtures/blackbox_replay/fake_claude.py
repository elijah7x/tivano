#!/usr/bin/env python3
"""Offline fake Claude Code CLI speaking persistent stream-json over stdio for blackbox replay checks."""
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


MODEL_ID = "claude-sonnet-4-6"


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


def _extract_user_text(message: Dict[str, Any]) -> str:
    body = message.get("message")
    if not isinstance(body, dict):
        return ""
    content = body.get("content")
    if isinstance(content, str):
        return content
    if not isinstance(content, list):
        return ""
    parts: List[str] = []
    for block in content:
        if isinstance(block, dict) and block.get("type") == "text":
            text = block.get("text")
            if isinstance(text, str):
                parts.append(text)
    return "".join(parts)


def _has_flag(args: List[str], flag: str) -> bool:
    prefix = f"{flag}="
    return any(token == flag or token.startswith(prefix) for token in args)


def _flag_value(args: List[str], flag: str) -> Optional[str]:
    prefix = f"{flag}="
    for idx, token in enumerate(args):
        if token == flag:
            if idx + 1 < len(args):
                return args[idx + 1]
            return None
        if token.startswith(prefix):
            return token[len(prefix) :]
    return None


class ClaudeStateStore:
    """Process-safe and thread-safe persistent session store in <state_dir>/claude_state.json."""

    def __init__(self) -> None:
        self._thread_lock = threading.Lock()
        self._memory_state: Dict[str, Any] = {"sessions": {}}

    def _paths(self) -> Optional[Tuple[Path, Path]]:
        directory = _state_dir()
        if directory is None:
            return None
        return directory / "claude_state.json", directory / "claude_state.lock"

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
        tmp = state_path.parent / f".claude_state.tmp.{os.getpid()}.{threading.get_ident()}"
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
    def __init__(self, session_id: str, msg_id: str, tag: str) -> None:
        self.session_id = session_id
        self.msg_id = msg_id
        self.tag = tag
        self.event = threading.Event()
        self.interrupted = False
        self.interrupt_req_id: Optional[str] = None


class FakeClaudeSession:
    def __init__(self, session_id: str, store: ClaudeStateStore) -> None:
        self._session_id = session_id
        self._store = store
        self._stdout_lock = threading.Lock()
        self._state_lock = threading.Lock()
        self._msg_counter = 0
        self._active_holds: List[_HoldState] = []
        self._stdin_closed = False
        self._workers: List[threading.Thread] = []

    def _next_message_id(self) -> str:
        with self._state_lock:
            self._msg_counter += 1
            return f"msg_{uuid.uuid4().hex[:16]}_{self._msg_counter}"

    def _send(self, payload: Dict[str, Any]) -> None:
        line = json.dumps(payload, separators=(",", ":")) + "\n"
        with self._stdout_lock:
            try:
                sys.stdout.write(line)
                sys.stdout.flush()
            except BrokenPipeError:
                pass

    def _send_control_success(self, req_id: Optional[str], response: Dict[str, Any]) -> None:
        if not req_id:
            return
        self._send(
            {
                "type": "control_response",
                "response": {
                    "subtype": "success",
                    "request_id": req_id,
                    "response": response,
                },
            }
        )

    def _emit_stream_text(self, msg_id: str, text: str) -> None:
        self._send(
            {
                "type": "stream_event",
                "event": {
                    "type": "message_start",
                    "message": {"id": msg_id},
                },
            }
        )
        self._send(
            {
                "type": "stream_event",
                "event": {
                    "type": "content_block_start",
                    "index": 0,
                    "content_block": {"type": "text", "text": ""},
                },
            }
        )
        self._send(
            {
                "type": "stream_event",
                "event": {
                    "type": "content_block_delta",
                    "index": 0,
                    "delta": {"type": "text_delta", "text": text},
                },
            }
        )

    def _emit_assistant_text(self, msg_id: str, text: str) -> None:
        self._send(
            {
                "type": "assistant",
                "message": {
                    "id": msg_id,
                    "model": MODEL_ID,
                    "role": "assistant",
                    "content": [{"type": "text", "text": text}],
                },
                "session_id": self._session_id,
            }
        )

    def _run_hold_worker(self, hold: _HoldState) -> None:
        partial_text = f"Claude partial [{hold.tag}]."
        try:
            self._emit_stream_text(hold.msg_id, partial_text)
            _write_marker_atomic(
                f"{hold.tag}.streaming",
                {
                    "provider": "claude",
                    "sessionId": hold.session_id,
                    "tag": hold.tag,
                    "pid": os.getpid(),
                },
            )
            hold.event.wait()
            with self._state_lock:
                interrupted = hold.interrupted
                interrupt_req_id = hold.interrupt_req_id
            if interrupted:
                _write_marker_atomic(
                    f"{hold.tag}.cancelled",
                    {
                        "provider": "claude",
                        "sessionId": hold.session_id,
                        "tag": hold.tag,
                        "pid": os.getpid(),
                    },
                )
                self._emit_assistant_text(hold.msg_id, partial_text)
                if interrupt_req_id:
                    self._send_control_success(interrupt_req_id, {})
                self._send(
                    {
                        "type": "result",
                        "subtype": "error_during_execution",
                        "is_error": True,
                        "result": "Interrupted",
                        "session_id": self._session_id,
                    }
                )
        finally:
            with self._state_lock:
                if hold in self._active_holds:
                    self._active_holds.remove(hold)

    def _run_gate_worker(self, hold: _HoldState) -> None:
        partial_text = f"Claude gate partial [{hold.tag}]."
        state_dir = _state_dir()
        release_marker = state_dir / f"{hold.tag}.release" if state_dir is not None else None
        try:
            self._emit_stream_text(hold.msg_id, partial_text)
            _write_marker_atomic(
                f"{hold.tag}.streaming",
                {
                    "provider": "claude",
                    "sessionId": hold.session_id,
                    "tag": hold.tag,
                    "pid": os.getpid(),
                },
            )
            deadline = time.monotonic() + 30.0
            released = False
            while True:
                if release_marker is not None and release_marker.exists():
                    released = True
                    break
                with self._state_lock:
                    if hold.interrupted or self._stdin_closed:
                        break
                remaining = deadline - time.monotonic()
                if remaining <= 0:
                    break
                hold.event.wait(timeout=min(0.05, remaining))
            with self._state_lock:
                interrupted = hold.interrupted
                interrupt_req_id = hold.interrupt_req_id
            if interrupted:
                _write_marker_atomic(
                    f"{hold.tag}.cancelled",
                    {
                        "provider": "claude",
                        "sessionId": hold.session_id,
                        "tag": hold.tag,
                        "pid": os.getpid(),
                    },
                )
                self._emit_assistant_text(hold.msg_id, partial_text)
                if interrupt_req_id:
                    self._send_control_success(interrupt_req_id, {})
                self._send(
                    {
                        "type": "result",
                        "subtype": "error_during_execution",
                        "is_error": True,
                        "result": "Interrupted",
                        "session_id": self._session_id,
                    }
                )
            elif released:
                _write_marker_atomic(
                    f"{hold.tag}.released",
                    {
                        "provider": "claude",
                        "sessionId": hold.session_id,
                        "tag": hold.tag,
                        "pid": os.getpid(),
                    },
                )
                final_text = f"Claude gate partial [{hold.tag}]. Released."
                self._emit_assistant_text(hold.msg_id, final_text)
                self._send(
                    {
                        "type": "result",
                        "subtype": "success",
                        "is_error": False,
                        "result": final_text,
                        "session_id": self._session_id,
                        "usage": {"input_tokens": 10, "output_tokens": 12},
                    }
                )
        finally:
            with self._state_lock:
                if hold in self._active_holds:
                    self._active_holds.remove(hold)

    def _handle_control_request(self, message: Dict[str, Any]) -> None:
        req_id = message.get("request_id")
        if not isinstance(req_id, str):
            req_id = None
        request = message.get("request")
        if not isinstance(request, dict):
            request = {}
        subtype = request.get("subtype")

        if subtype == "initialize":
            self._send_control_success(
                req_id,
                {
                    "models": [
                        {
                            "value": MODEL_ID,
                            "displayName": "Claude Sonnet 4.6",
                            "description": "Offline fake Claude",
                        }
                    ],
                    "commands": [],
                },
            )
            self._send(
                {
                    "type": "system",
                    "subtype": "init",
                    "session_id": self._session_id,
                }
            )
            return

        if subtype in ("set_permission_mode", "set_model"):
            self._send_control_success(req_id, {})
            return

        if subtype == "get_context_usage":
            self._send_control_success(
                req_id,
                {"totalTokens": 128, "maxTokens": 200000},
            )
            return

        if subtype == "interrupt":
            with self._state_lock:
                active = list(self._active_holds)
                self._active_holds.clear()
                for idx, hold in enumerate(active):
                    hold.interrupted = True
                    if idx == 0:
                        hold.interrupt_req_id = req_id
                    hold.event.set()
            if not active:
                self._send_control_success(req_id, {})
            return

        self._send_control_success(req_id, {})

    def _handle_user_message(self, message: Dict[str, Any]) -> None:
        prompt_text = _extract_user_text(message)
        stripped = prompt_text.strip()

        def _record_prompt(data: Dict[str, Any]) -> None:
            sessions = data.setdefault("sessions", {})
            session = sessions.get(self._session_id)
            if not isinstance(session, dict):
                session = {"id": self._session_id, "resumes": 0, "prompts": []}
                sessions[self._session_id] = session
            prompts = session.setdefault("prompts", [])
            if isinstance(prompts, list):
                prompts.append(stripped)

        self._store.mutate(_record_prompt)

        if "REPLAY_HOLD:" in prompt_text:
            tag = _extract_tag(prompt_text, "REPLAY_HOLD:")
            hold = _HoldState(
                session_id=self._session_id,
                msg_id=self._next_message_id(),
                tag=tag,
            )
            with self._state_lock:
                if self._stdin_closed:
                    return
                self._active_holds.append(hold)
            worker = threading.Thread(target=self._run_hold_worker, args=(hold,), daemon=True)
            self._workers.append(worker)
            worker.start()
            return

        if "REPLAY_GATE:" in prompt_text:
            tag = _extract_tag(prompt_text, "REPLAY_GATE:")
            hold = _HoldState(
                session_id=self._session_id,
                msg_id=self._next_message_id(),
                tag=tag,
            )
            with self._state_lock:
                if self._stdin_closed:
                    return
                self._active_holds.append(hold)
            worker = threading.Thread(target=self._run_gate_worker, args=(hold,), daemon=True)
            self._workers.append(worker)
            worker.start()
            return

        if "REPLAY_HEAD_STARTUP_FAIL:" in prompt_text:
            tag = _extract_tag(prompt_text, "REPLAY_HEAD_STARTUP_FAIL:")
            err = f"Head auth configuration invalid [{tag}]"
            self._send(
                {
                    "type": "result",
                    "subtype": "error_during_execution",
                    "is_error": True,
                    "result": err,
                    "errors": [err],
                    "session_id": self._session_id,
                }
            )
            return

        if "REPLAY_ERROR:" in prompt_text:
            tag = _extract_tag(prompt_text, "REPLAY_ERROR:")
            err = f"Simulated Claude failure [{tag}]"
            self._send(
                {
                    "type": "result",
                    "subtype": "error_during_execution",
                    "is_error": True,
                    "result": err,
                    "errors": [err],
                    "session_id": self._session_id,
                }
            )
            return

        if "Hydra reports:" in prompt_text:
            reply_text = "Claude lead settled Hydra report."
            msg_id = self._next_message_id()
            self._emit_stream_text(msg_id, reply_text)
            self._emit_assistant_text(msg_id, reply_text)
            self._send(
                {
                    "type": "result",
                    "subtype": "success",
                    "is_error": False,
                    "result": reply_text,
                    "session_id": self._session_id,
                    "usage": {"input_tokens": 10, "output_tokens": 12},
                }
            )
            return

        is_head_prompt = "a Hydra head in Tivano" in prompt_text
        if not is_head_prompt and "REPLAY_NORMAL:" not in prompt_text and "REPLAY_HYDRA_DELEGATE_FAIL:" in prompt_text:
            tag = _extract_tag(prompt_text, "REPLAY_HYDRA_DELEGATE_FAIL:")
            fence = chr(96) * 3
            delegations = [
                {
                    "name": "FailSub",
                    "task": "Test startup failure",
                    "prompt": f"REPLAY_HEAD_STARTUP_FAIL:{tag}",
                    "files": [],
                }
            ]
            reply_text = (
                f"Delegating startup failure [{tag}].\n\n"
                + fence
                + "hydra\n"
                + json.dumps(delegations)
                + "\n"
                + fence
            )
            msg_id = self._next_message_id()
            self._emit_stream_text(msg_id, reply_text)
            self._emit_assistant_text(msg_id, reply_text)
            self._send(
                {
                    "type": "result",
                    "subtype": "success",
                    "is_error": False,
                    "result": reply_text,
                    "session_id": self._session_id,
                    "usage": {"input_tokens": 10, "output_tokens": 12},
                }
            )
            return

        if not is_head_prompt and "REPLAY_NORMAL:" not in prompt_text and "REPLAY_HYDRA_CAP:" in prompt_text:
            tag = _extract_tag(prompt_text, "REPLAY_HYDRA_CAP:")
            fence = chr(96) * 3
            delegations = [
                {
                    "name": "CapOne",
                    "task": "Hold slot 1",
                    "prompt": f"REPLAY_GATE:{tag}-h1",
                    "files": [],
                },
                {
                    "name": "CapTwo",
                    "task": "Run in slot after CapOne",
                    "prompt": f"REPLAY_NORMAL:{tag}-h2",
                    "files": [],
                },
            ]
            reply_text = (
                f"Delegating cap test [{tag}].\n\n"
                + fence
                + "hydra\n"
                + json.dumps(delegations)
                + "\n"
                + fence
            )
            msg_id = self._next_message_id()
            self._emit_stream_text(msg_id, reply_text)
            self._emit_assistant_text(msg_id, reply_text)
            self._send(
                {
                    "type": "result",
                    "subtype": "success",
                    "is_error": False,
                    "result": reply_text,
                    "session_id": self._session_id,
                    "usage": {"input_tokens": 10, "output_tokens": 12},
                }
            )
            return

        if is_head_prompt and "REPLAY_NORMAL:" in prompt_text:
            tag = _extract_tag(prompt_text, "REPLAY_NORMAL:")
            reply_text = (
                f"Claude head completed [{tag}].\n"
                "Deviations: none\n"
                "Unfinished: none\n"
                "Uncertain: none"
            )
        else:
            reply_text = f"Claude reply [{stripped}]."
        msg_id = self._next_message_id()
        self._emit_stream_text(msg_id, reply_text)
        self._emit_assistant_text(msg_id, reply_text)
        self._send(
            {
                "type": "result",
                "subtype": "success",
                "is_error": False,
                "result": reply_text,
                "session_id": self._session_id,
                "usage": {"input_tokens": 10, "output_tokens": 12},
            }
        )

    def _handle_message(self, message: Dict[str, Any]) -> None:
        msg_type = message.get("type")
        if msg_type == "control_request":
            self._handle_control_request(message)
        elif msg_type == "user":
            self._handle_user_message(message)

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


def _run_stream_json(args: List[str]) -> int:
    store = ClaudeStateStore()

    if _has_flag(args, "--resume"):
        resume_id = _flag_value(args, "--resume") or ""

        def _resume(data: Dict[str, Any]) -> bool:
            if not resume_id:
                return False
            session = data.setdefault("sessions", {}).get(resume_id)
            if not isinstance(session, dict):
                return False
            session["resumes"] = int(session.get("resumes", 0)) + 1
            return True

        if not store.mutate(_resume):
            payload = {
                "type": "result",
                "subtype": "error_during_execution",
                "is_error": True,
                "errors": [f"No conversation found with session ID: {resume_id}"],
            }
            sys.stdout.write(json.dumps(payload, separators=(",", ":")) + "\n")
            sys.stdout.flush()
            return 1
        sid = resume_id
    else:
        requested_sid = _flag_value(args, "--session-id")
        sid = requested_sid if requested_sid else f"claude-sess-{uuid.uuid4().hex[:12]}"

        def _register(data: Dict[str, Any]) -> None:
            sessions = data.setdefault("sessions", {})
            sessions[sid] = {"id": sid, "resumes": 0, "prompts": []}

        store.mutate(_register)

    return FakeClaudeSession(session_id=sid, store=store).serve()


def main() -> int:
    args = sys.argv[1:]
    if "--version" in args:
        sys.stdout.write("2.1.80 (Claude Code)\n")
        sys.stdout.flush()
        return 0
    if "--help" in args:
        sys.stdout.write(
            "Usage: claude [options]\n"
            "  --system-prompt-snapshot\n"
            "  --resume <id>\n"
            "  --session-id <id>\n"
        )
        sys.stdout.flush()
        return 0
    if "auth" in args and "status" in args:
        payload = {
            "loggedIn": True,
            "authMethod": "claude.ai",
            "email": "replay@tivano.invalid",
        }
        sys.stdout.write(json.dumps(payload) + "\n")
        sys.stdout.flush()
        return 0
    if ("--input-format" in args and "stream-json" in args) or "--input-format=stream-json" in args:
        return _run_stream_json(args)
    sys.stderr.write(f"fake_claude.py: unsupported arguments: {args!r}\n")
    return 2


if __name__ == "__main__":
    raise SystemExit(main())
