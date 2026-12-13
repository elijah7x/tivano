#!/usr/bin/env python3
"""Offline fake Hydra lead speaking Claude Code stream-json for the scale benchmark.

On the first user prompt it emits a ```hydra delegation block for M tasks:
- A configurable share (`--writers` / `TIVANO_SCALE_WRITERS`) are writers owning
  `['scale/<lead>-<i>.txt']`.
- The remaining tasks are read-only with `files: []`.
On the follow-up carrying `Hydra reports:` it replies briefly with no delegation.
When `--head-provider claude` shares this binary for heads too, prompts containing
`"a Hydra head in Tivano"` delegate to `scale_head.run_claude_head_turn`.
"""
from __future__ import annotations

from dataclasses import dataclass
import hashlib
import json
import os
from pathlib import Path
import random
import re
import sys
import threading
from typing import Any, Dict, List, Optional, Set, Tuple
import uuid

_HERE = str(Path(__file__).resolve().parent)
if _HERE not in sys.path:
    sys.path.insert(0, _HERE)

from scale_head import HeadConfig, run_claude_head_turn


MODEL_ID = "claude-sonnet-4-6"
_KV_RE = re.compile(r"\b([a-zA-Z_][a-zA-Z0-9_]*)=([^\s]+)")


@dataclass(frozen=True)
class LeadConfig:
    heads: int = 10
    writers: float = 0.3
    seed: int = 42
    rate: float = 40.0
    duration: float = 45.0
    tool_every: float = 5.0
    tool_lines: int = 20


def _env_int(name: str, default: int) -> int:
    raw = os.environ.get(name)
    if not raw:
        return default
    try:
        return int(raw.strip())
    except ValueError:
        return default


def _env_float(name: str, default: float) -> float:
    raw = os.environ.get(name)
    if not raw:
        return default
    try:
        return float(raw.strip())
    except ValueError:
        return default


def _default_config_from_env() -> LeadConfig:
    return LeadConfig(
        heads=_env_int("TIVANO_SCALE_HEADS", 10),
        writers=_env_float("TIVANO_SCALE_WRITERS", 0.3),
        seed=_env_int("TIVANO_SCALE_SEED", 42),
        rate=_env_float("TIVANO_SCALE_RATE", 40.0),
        duration=_env_float("TIVANO_SCALE_DURATION", 45.0),
        tool_every=_env_float("TIVANO_SCALE_TOOL_EVERY", 5.0),
        tool_lines=_env_int("TIVANO_SCALE_TOOL_LINES", 20),
    )


def _strip_lead_args(argv: List[str], base: LeadConfig) -> Tuple[LeadConfig, List[str]]:
    heads = base.heads
    writers = base.writers
    seed = base.seed
    rate = base.rate
    duration = base.duration
    tool_every = base.tool_every
    tool_lines = base.tool_lines

    rest: List[str] = []
    idx = 0
    while idx < len(argv):
        token = argv[idx]
        if token == "--":
            rest.extend(argv[idx + 1 :])
            break

        def _take_value(flag: str) -> Optional[str]:
            nonlocal idx
            if token == flag and idx + 1 < len(argv):
                idx += 2
                return argv[idx - 1]
            prefix = flag + "="
            if token.startswith(prefix):
                idx += 1
                return token[len(prefix) :]
            return None

        val = _take_value("--heads")
        if val is not None:
            heads = int(val)
            continue
        val = _take_value("--writers")
        if val is not None:
            writers = float(val)
            continue
        val = _take_value("--seed")
        if val is not None:
            seed = int(val)
            continue
        val = _take_value("--rate")
        if val is not None:
            rate = float(val)
            continue
        val = _take_value("--duration")
        if val is not None:
            duration = float(val)
            continue
        val = _take_value("--tool-every")
        if val is not None:
            tool_every = float(val)
            continue
        val = _take_value("--tool-lines")
        if val is not None:
            tool_lines = int(val)
            continue

        rest.append(token)
        idx += 1

    return (
        LeadConfig(
            heads=heads,
            writers=writers,
            seed=seed,
            rate=rate,
            duration=duration,
            tool_every=tool_every,
            tool_lines=tool_lines,
        ),
        rest,
    )


def _flag_value(args: List[str], flag: str) -> Optional[str]:
    prefix = f"{flag}="
    for idx, token in enumerate(args):
        if token == flag:
            return args[idx + 1] if idx + 1 < len(args) else None
        if token.startswith(prefix):
            return token[len(prefix) :]
    return None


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


def _parse_lead_prompt(prompt_text: str, config: LeadConfig, fallback_tag: str) -> Tuple[str, LeadConfig]:
    kv: Dict[str, str] = {}
    for line in prompt_text.splitlines():
        if "SCALE_LEAD" in line:
            after = line.split("SCALE_LEAD", 1)[1]
            for match in _KV_RE.finditer(after):
                kv[match.group(1)] = match.group(2)
            break

    lead_tag = re.sub(r"[^a-zA-Z0-9_-]", "", kv.get("lead", fallback_tag)) or fallback_tag

    def _opt_int(key: str, default: int) -> int:
        raw = kv.get(key)
        if raw is None:
            return default
        try:
            return int(raw)
        except ValueError:
            return default

    def _opt_float(key: str, default: float) -> float:
        raw = kv.get(key)
        if raw is None:
            return default
        try:
            return float(raw)
        except ValueError:
            return default

    resolved = LeadConfig(
        heads=max(0, _opt_int("heads", config.heads)),
        writers=min(1.0, max(0.0, _opt_float("writers", config.writers))),
        seed=_opt_int("seed", config.seed),
        rate=_opt_float("rate", config.rate),
        duration=_opt_float("duration", config.duration),
        tool_every=_opt_float("tool_every", config.tool_every),
        tool_lines=_opt_int("tool_lines", config.tool_lines),
    )
    return lead_tag, resolved


def _choose_writer_indices(lead_tag: str, heads: int, writers: float, seed: int) -> Set[int]:
    if heads <= 0 or writers <= 0.0:
        return set()
    count = min(heads, max(0, int(round(heads * writers))))
    if count <= 0:
        return set()
    digest = hashlib.sha256(f"writers:{seed}:{lead_tag}:{heads}".encode("utf-8")).digest()
    rng = random.Random(int.from_bytes(digest[:8], "big"))
    return set(rng.sample(range(heads), count))


def _build_delegation_reply(lead_tag: str, config: LeadConfig) -> str:
    writer_indices = _choose_writer_indices(lead_tag, config.heads, config.writers, config.seed)
    tasks: List[Dict[str, Any]] = []
    for idx in range(config.heads):
        is_writer = idx in writer_indices
        rel_file = f"scale/{lead_tag}-{idx}.txt"
        tasks.append(
            {
                "name": f"Scale-{lead_tag}-{idx}",
                "task": f"{'Write' if is_writer else 'Analyze'} shard {idx} for {lead_tag}",
                "prompt": (
                    f"SCALE_HEAD lead={lead_tag} index={idx} writer={1 if is_writer else 0} "
                    f"file={rel_file if is_writer else 'none'} seed={config.seed} "
                    f"rate={config.rate} duration={config.duration} "
                    f"tool_every={config.tool_every} tool_lines={config.tool_lines}"
                ),
                "files": [rel_file] if is_writer else [],
            }
        )
    fence = chr(96) * 3
    return (
        f"Delegating {len(tasks)} scale tasks for {lead_tag} "
        f"({len(writer_indices)} writers, {len(tasks) - len(writer_indices)} read-only).\n\n"
        + fence
        + "hydra\n"
        + json.dumps(tasks, separators=(",", ":"))
        + "\n"
        + fence
    )


class ScaleLeadSession:
    def __init__(self, session_id: str, config: LeadConfig) -> None:
        self._session_id = session_id
        self._config = config
        self._stdout_lock = threading.Lock()
        self._state_lock = threading.Lock()
        self._msg_counter = 0
        self._delegated_once = False
        self._lead_tag = f"lead-{session_id[-6:]}"
        self._active_cancel: Optional[threading.Event] = None
        self._interrupt_req_id: Optional[str] = None
        self._workers: List[threading.Thread] = []

    def _next_message_id(self) -> str:
        with self._state_lock:
            self._msg_counter += 1
            return f"msg_{uuid.uuid4().hex[:12]}_{self._msg_counter}"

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

    def _emit_simple_reply(self, reply_text: str) -> None:
        msg_id = self._next_message_id()
        self._send({"type": "stream_event", "event": {"type": "message_start", "message": {"id": msg_id}}})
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
                    "delta": {"type": "text_delta", "text": reply_text},
                },
            }
        )
        self._send(
            {
                "type": "assistant",
                "message": {
                    "id": msg_id,
                    "model": MODEL_ID,
                    "role": "assistant",
                    "content": [{"type": "text", "text": reply_text}],
                },
                "session_id": self._session_id,
            }
        )
        self._send(
            {
                "type": "result",
                "subtype": "success",
                "is_error": False,
                "result": reply_text,
                "session_id": self._session_id,
                "usage": {"input_tokens": 32, "output_tokens": max(16, len(reply_text.split()))},
            }
        )

    def _run_claude_head_worker(self, prompt_text: str, cancel_event: threading.Event) -> None:
        head_cfg = HeadConfig(
            seed=self._config.seed,
            rate=self._config.rate,
            duration=self._config.duration,
            tool_every=self._config.tool_every,
            tool_lines=self._config.tool_lines,
            protocol="claude",
        )
        try:
            cancelled, report = run_claude_head_turn(
                send=self._send,
                next_msg_id=self._next_message_id,
                session_id=self._session_id,
                prompt_text=prompt_text,
                config=head_cfg,
                cancel_event=cancel_event,
            )
            if cancelled:
                with self._state_lock:
                    req_id = self._interrupt_req_id
                    self._interrupt_req_id = None
                if req_id:
                    self._send_control_success(req_id, {})
                self._send(
                    {
                        "type": "result",
                        "subtype": "error_during_execution",
                        "is_error": True,
                        "result": "Interrupted",
                        "session_id": self._session_id,
                    }
                )
            else:
                self._send(
                    {
                        "type": "result",
                        "subtype": "success",
                        "is_error": False,
                        "result": report,
                        "session_id": self._session_id,
                        "usage": {"input_tokens": 32, "output_tokens": max(16, len(report.split()))},
                    }
                )
        finally:
            with self._state_lock:
                if self._active_cancel is cancel_event:
                    self._active_cancel = None

    def _handle_control_request(self, message: Dict[str, Any]) -> None:
        req_id = message.get("request_id") if isinstance(message.get("request_id"), str) else None
        request = message.get("request") if isinstance(message.get("request"), dict) else {}
        subtype = request.get("subtype")

        if subtype == "initialize":
            self._send_control_success(
                req_id,
                {
                    "models": [
                        {
                            "value": MODEL_ID,
                            "displayName": "Claude Sonnet 4.6",
                            "description": "Offline scale lead Claude",
                        }
                    ],
                    "commands": [],
                },
            )
            self._send({"type": "system", "subtype": "init", "session_id": self._session_id})
            return

        if subtype in ("set_permission_mode", "set_model"):
            self._send_control_success(req_id, {})
            return

        if subtype == "get_context_usage":
            self._send_control_success(req_id, {"totalTokens": 256, "maxTokens": 200000})
            return

        if subtype == "interrupt":
            with self._state_lock:
                active = self._active_cancel
                if active is not None:
                    self._interrupt_req_id = req_id
                    active.set()
            if active is None:
                self._send_control_success(req_id, {})
            return

        self._send_control_success(req_id, {})

    def _handle_user_message(self, message: Dict[str, Any]) -> None:
        prompt_text = _extract_user_text(message)

        # Support running Claude heads on the same wrapper binary when --head-provider claude.
        if "a Hydra head in Tivano" in prompt_text:
            cancel_event = threading.Event()
            with self._state_lock:
                self._active_cancel = cancel_event
            worker = threading.Thread(
                target=self._run_claude_head_worker,
                args=(prompt_text, cancel_event),
                daemon=True,
            )
            self._workers.append(worker)
            worker.start()
            return

        # Follow-up turn carrying settled head reports: settle cleanly with no delegation.
        if (
            "Hydra reports:" in prompt_text
            or "Your heads reported back below." in prompt_text
            or self._delegated_once
        ):
            self._emit_simple_reply(f"Scale lead {self._lead_tag} settled all sub-agent reports.")
            return

        lead_tag, resolved = _parse_lead_prompt(prompt_text, self._config, self._lead_tag)
        self._lead_tag = lead_tag
        self._delegated_once = True
        self._emit_simple_reply(_build_delegation_reply(lead_tag, resolved))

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
                if not isinstance(message, dict):
                    continue
                msg_type = message.get("type")
                if msg_type == "control_request":
                    self._handle_control_request(message)
                elif msg_type == "user":
                    self._handle_user_message(message)
        finally:
            with self._state_lock:
                active = self._active_cancel
            if active is not None:
                active.set()
            for worker in self._workers:
                worker.join(timeout=1.0)
        return 0


def main(argv: Optional[List[str]] = None) -> int:
    raw_args = list(sys.argv[1:] if argv is None else argv)
    config, args = _strip_lead_args(raw_args, _default_config_from_env())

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
        sys.stdout.write(
            json.dumps(
                {
                    "loggedIn": True,
                    "authMethod": "claude.ai",
                    "email": "scale-lead@tivano.invalid",
                }
            )
            + "\n"
        )
        sys.stdout.flush()
        return 0
    if ("--input-format" in args and "stream-json" in args) or "--input-format=stream-json" in args:
        sid = (
            _flag_value(args, "--resume")
            or _flag_value(args, "--session-id")
            or f"scale-lead-sess-{uuid.uuid4().hex[:12]}"
        )
        return ScaleLeadSession(session_id=sid, config=config).serve()

    sys.stderr.write(f"scale_lead.py: unsupported arguments: {args!r}\n")
    return 2


if __name__ == "__main__":
    raise SystemExit(main())
