#!/usr/bin/env python3
"""Offline fake sub-agent provider for the Hydra scale benchmark.

Speaks Codex app-server JSON-RPC by default, and also supports Claude Code
stream-json and ACP (Antigravity / Kimi) JSON-RPC 2.0 when invoked with their
corresponding CLI arguments or `--protocol`.

Behavior per turn:
- Streams agent-message deltas of 1-12 deterministic words at R deltas/sec for D seconds.
- Emits a tool call with N output lines every T seconds.
- Writes its owned file (`scale/<lead>-<i>.txt`) inside its working directory for writer tasks.
- Completes with a short report carrying the Hydra v2 trailer lines.
- Fully deterministic for a given `--seed` and head task identity; zero network, zero lockfile contention.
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
import time
from typing import Any, Callable, Dict, List, Optional, Tuple
import uuid


CODEX_MODEL_ID = "gpt-5-codex"
CLAUDE_MODEL_ID = "claude-sonnet-4-6"
ACP_MODEL_ID = "gemini-4-sonnet"
ACP_MODEL_NAME = "Gemini 4 Sonnet"
ACP_MODES = ("default", "accept-edits", "auto", "plan")

VOCABULARY: Tuple[str, ...] = (
    "adapter",
    "align",
    "anchor",
    "apply",
    "audit",
    "batch",
    "bound",
    "branch",
    "bridge",
    "buffer",
    "cache",
    "capture",
    "channel",
    "check",
    "chunk",
    "clean",
    "coalesce",
    "commit",
    "compact",
    "delta",
    "derive",
    "diff",
    "dispatch",
    "drain",
    "emit",
    "encode",
    "evict",
    "fence",
    "filter",
    "flush",
    "frame",
    "guard",
    "handle",
    "head",
    "index",
    "inspect",
    "isolate",
    "lane",
    "latch",
    "layer",
    "lease",
    "ledger",
    "limit",
    "load",
    "merge",
    "metric",
    "node",
    "offset",
    "order",
    "parse",
    "patch",
    "phase",
    "pipe",
    "probe",
    "queue",
    "range",
    "record",
    "replay",
    "report",
    "route",
    "sample",
    "scale",
    "scope",
    "shard",
    "signal",
    "slice",
    "slot",
    "snapshot",
    "socket",
    "span",
    "stage",
    "state",
    "store",
    "stream",
    "sync",
    "table",
    "task",
    "thread",
    "ticket",
    "timer",
    "token",
    "trace",
    "track",
    "tree",
    "turn",
    "update",
    "verify",
    "watch",
    "window",
    "worker",
    "worktree",
    "write",
)

_KV_RE = re.compile(r"\b([a-zA-Z_][a-zA-Z0-9_]*)=([^\s]+)")


@dataclass(frozen=True)
class HeadConfig:
    seed: int = 42
    rate: float = 40.0
    duration: float = 45.0
    tool_every: float = 5.0
    tool_lines: int = 20
    protocol: str = "auto"


@dataclass(frozen=True)
class HeadTask:
    lead: str
    index: int
    is_writer: bool
    rel_file: Optional[str]
    seed: int
    rate: float
    duration: float
    tool_every: float
    tool_lines: int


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


def _default_config_from_env() -> HeadConfig:
    return HeadConfig(
        seed=_env_int("TIVANO_SCALE_SEED", 42),
        rate=_env_float("TIVANO_SCALE_RATE", 40.0),
        duration=_env_float("TIVANO_SCALE_DURATION", 45.0),
        tool_every=_env_float("TIVANO_SCALE_TOOL_EVERY", 5.0),
        tool_lines=_env_int("TIVANO_SCALE_TOOL_LINES", 20),
        protocol=os.environ.get("TIVANO_SCALE_PROTOCOL", "auto").strip().lower() or "auto",
    )


def _strip_scale_args(argv: List[str], base: HeadConfig) -> Tuple[HeadConfig, List[str]]:
    seed = base.seed
    rate = base.rate
    duration = base.duration
    tool_every = base.tool_every
    tool_lines = base.tool_lines
    protocol = base.protocol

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
        val = _take_value("--protocol")
        if val is not None:
            protocol = val.strip().lower() or "auto"
            continue

        rest.append(token)
        idx += 1

    return (
        HeadConfig(
            seed=seed,
            rate=rate,
            duration=duration,
            tool_every=tool_every,
            tool_lines=tool_lines,
            protocol=protocol,
        ),
        rest,
    )


def parse_head_task(prompt_text: str, config: HeadConfig) -> HeadTask:
    kv: Dict[str, str] = {}
    for line in prompt_text.splitlines():
        if "SCALE_HEAD" in line:
            after = line.split("SCALE_HEAD", 1)[1]
            for match in _KV_RE.finditer(after):
                kv[match.group(1)] = match.group(2)
            break

    lead = kv.get("lead", "L00")
    try:
        index = int(kv.get("index", "0"))
    except ValueError:
        index = 0
    writer_raw = kv.get("writer", "0").lower()
    is_writer = writer_raw in ("1", "true", "yes")
    file_raw = kv.get("file", "none")
    rel_file = None if not file_raw or file_raw.lower() == "none" else file_raw
    if not is_writer:
        rel_file = None

    def _opt_int(key: str, fallback: int) -> int:
        raw = kv.get(key)
        if raw is None:
            return fallback
        try:
            return int(raw)
        except ValueError:
            return fallback

    def _opt_float(key: str, fallback: float) -> float:
        raw = kv.get(key)
        if raw is None:
            return fallback
        try:
            return float(raw)
        except ValueError:
            return fallback

    return HeadTask(
        lead=lead,
        index=index,
        is_writer=is_writer,
        rel_file=rel_file,
        seed=_opt_int("seed", config.seed),
        rate=_opt_float("rate", config.rate),
        duration=_opt_float("duration", config.duration),
        tool_every=_opt_float("tool_every", config.tool_every),
        tool_lines=_opt_int("tool_lines", config.tool_lines),
    )


def _task_rng(task: HeadTask) -> random.Random:
    material = f"{task.seed}:{task.lead}:{task.index}:{task.rel_file or 'ro'}".encode("utf-8")
    digest = hashlib.sha256(material).digest()
    seed_int = int.from_bytes(digest[:8], "big")
    return random.Random(seed_int)


def _next_delta_chunk(rng: random.Random, delta_seq: int) -> str:
    word_count = rng.randint(1, 12)
    words = [VOCABULARY[rng.randrange(len(VOCABULARY))] for _ in range(word_count)]
    suffix = "\n" if delta_seq % 12 == 0 else " "
    return " ".join(words) + suffix


def _build_tool_output(rng: random.Random, task: HeadTask, tool_seq: int) -> List[str]:
    count = max(1, task.tool_lines)
    lines: List[str] = []
    for line_idx in range(1, count + 1):
        words = " ".join(VOCABULARY[rng.randrange(len(VOCABULARY))] for _ in range(6))
        lines.append(f"[{task.lead}:{task.index} tool={tool_seq} line={line_idx:03d}] {words}\n")
    return lines


def _write_owned_file(work_cwd: str, task: HeadTask, rng: random.Random) -> Optional[str]:
    if not task.is_writer or not task.rel_file:
        return None
    base = Path(work_cwd).resolve()
    target = (base / task.rel_file).resolve()
    try:
        target.relative_to(base)
    except ValueError:
        return None
    target.parent.mkdir(parents=True, exist_ok=True)
    digest_token = hashlib.sha256(
        f"writer:{task.seed}:{task.lead}:{task.index}:{task.rel_file}".encode("utf-8")
    ).hexdigest()[:16]
    body_words = " ".join(VOCABULARY[rng.randrange(len(VOCABULARY))] for _ in range(12))
    content = (
        f"lead={task.lead}\n"
        f"head_index={task.index}\n"
        f"seed={task.seed}\n"
        f"token={digest_token}\n"
        f"summary={body_words}\n"
    )
    target.write_text(content, encoding="utf-8")
    return task.rel_file


def _final_report(task: HeadTask, deltas: int, tools: int, written_file: Optional[str]) -> str:
    role = f"writer ({written_file})" if written_file else "read-only"
    return (
        f"\nScale head {task.lead}-{task.index} finished ({role}; "
        f"{deltas} deltas, {tools} tool calls).\n"
        "Deviations: none\n"
        "Unfinished: none\n"
        "Uncertain: none"
    )


def _run_paced_workload(
    task: HeadTask,
    work_cwd: str,
    cancel_event: threading.Event,
    on_text_delta: Callable[[str], None],
    on_tool_call: Callable[[int, str, List[str]], None],
) -> Tuple[bool, str]:
    """Drives the deterministic streaming + periodic tool workload.

    Returns `(was_cancelled, final_report_text)`.
    """
    rng = _task_rng(task)
    start = time.monotonic()
    duration = max(0.0, task.duration)
    end = start + duration
    rate = task.rate
    delta_interval = (1.0 / rate) if rate > 0 else duration
    tool_every = task.tool_every

    next_delta = start
    next_tool = (start + tool_every) if tool_every > 0 else float("inf")
    delta_count = 0
    tool_count = 0

    while not cancel_event.is_set():
        now = time.monotonic()
        if now >= end:
            break

        did_work = False
        if now >= next_tool:
            tool_count += 1
            command = f"scale-check {task.lead} head-{task.index} step-{tool_count}"
            lines = _build_tool_output(rng, task, tool_count)
            on_tool_call(tool_count, command, lines)
            next_tool += tool_every
            if next_tool <= now:
                next_tool = now + tool_every
            did_work = True

        if now >= next_delta and rate > 0:
            delta_count += 1
            chunk = _next_delta_chunk(rng, delta_count)
            on_text_delta(chunk)
            next_delta += delta_interval
            if now - next_delta > 1.0:
                next_delta = now + delta_interval
            did_work = True

        if not did_work:
            wake_at = min(end, next_delta if rate > 0 else end, next_tool)
            wait_s = wake_at - time.monotonic()
            if wait_s > 0:
                cancel_event.wait(timeout=min(wait_s, 0.25))

    if cancel_event.is_set():
        return True, ""

    written_file = _write_owned_file(work_cwd, task, rng)
    report = _final_report(task, delta_count, tool_count, written_file)
    return False, report


# ---------------------------------------------------------------------------
# Codex app-server protocol
# ---------------------------------------------------------------------------


def _codex_extract_input_text(params: Dict[str, Any]) -> str:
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


class _CodexActiveTurn:
    def __init__(self, thread_id: str, turn_id: str) -> None:
        self.thread_id = thread_id
        self.turn_id = turn_id
        self.cancel_event = threading.Event()
        self.interrupt_req_id: Any = None


class ScaleCodexAppServer:
    def __init__(self, config: HeadConfig) -> None:
        self._config = config
        self._stdout_lock = threading.Lock()
        self._state_lock = threading.Lock()
        self._threads: Dict[str, Dict[str, Any]] = {}
        self._active_turns: Dict[str, _CodexActiveTurn] = {}
        self._workers: List[threading.Thread] = []
        self._stdin_closed = False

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

    def _run_turn(self, active: _CodexActiveTurn, prompt_text: str, work_cwd: str) -> None:
        tid = active.thread_id
        turn_id = active.turn_id
        msg_item_id = f"scale-msg-{uuid.uuid4().hex[:12]}"
        task = parse_head_task(prompt_text, self._config)
        accumulated: List[str] = []

        try:
            self._notify("turn/started", {"threadId": tid, "turn": {"id": turn_id}})
            self._notify(
                "item/started",
                {
                    "threadId": tid,
                    "turnId": turn_id,
                    "item": {"id": msg_item_id, "type": "agentMessage", "text": ""},
                },
            )

            def _emit_delta(chunk: str) -> None:
                accumulated.append(chunk)
                self._notify(
                    "item/agentMessage/delta",
                    {
                        "threadId": tid,
                        "turnId": turn_id,
                        "itemId": msg_item_id,
                        "delta": chunk,
                    },
                )

            def _emit_tool(tool_seq: int, command: str, lines: List[str]) -> None:
                tool_id = f"scale-tool-{turn_id}-{tool_seq}"
                self._notify(
                    "item/started",
                    {
                        "threadId": tid,
                        "turnId": turn_id,
                        "item": {
                            "id": tool_id,
                            "type": "commandExecution",
                            "command": command,
                            "status": "inProgress",
                        },
                    },
                )
                for line in lines:
                    if active.cancel_event.is_set():
                        break
                    self._notify(
                        "item/commandExecution/outputDelta",
                        {
                            "threadId": tid,
                            "turnId": turn_id,
                            "itemId": tool_id,
                            "delta": line,
                        },
                    )
                self._notify(
                    "item/completed",
                    {
                        "threadId": tid,
                        "turnId": turn_id,
                        "item": {
                            "id": tool_id,
                            "type": "commandExecution",
                            "command": command,
                            "status": "completed",
                            "exitCode": 0,
                            "aggregatedOutput": "".join(lines),
                        },
                    },
                )

            cancelled, report = _run_paced_workload(
                task=task,
                work_cwd=work_cwd,
                cancel_event=active.cancel_event,
                on_text_delta=_emit_delta,
                on_tool_call=_emit_tool,
            )

            if cancelled:
                with self._state_lock:
                    interrupt_req = active.interrupt_req_id
                    self._record_turn_state(tid, turn_id, "interrupted", msg_item_id, "".join(accumulated))
                if interrupt_req is not None:
                    self._send_result(interrupt_req, {})
                self._notify(
                    "turn/completed",
                    {"threadId": tid, "turn": {"id": turn_id, "status": "interrupted"}},
                )
                return

            accumulated.append(report)
            self._notify(
                "item/agentMessage/delta",
                {
                    "threadId": tid,
                    "turnId": turn_id,
                    "itemId": msg_item_id,
                    "delta": report,
                },
            )
            full_text = "".join(accumulated)
            self._notify(
                "item/completed",
                {
                    "threadId": tid,
                    "turnId": turn_id,
                    "item": {"id": msg_item_id, "type": "agentMessage", "text": full_text},
                },
            )
            with self._state_lock:
                self._record_turn_state(tid, turn_id, "completed", msg_item_id, full_text)
            self._notify(
                "turn/completed",
                {"threadId": tid, "turn": {"id": turn_id, "status": "completed"}},
            )
        finally:
            with self._state_lock:
                self._active_turns.pop(turn_id, None)

    def _record_turn_state(
        self, thread_id: str, turn_id: str, status: str, item_id: str, text: str
    ) -> None:
        thread = self._threads.get(thread_id)
        if not isinstance(thread, dict):
            return
        turns = thread.setdefault("turns", [])
        item = {"id": item_id, "type": "agentMessage", "text": text}
        for turn in turns:
            if isinstance(turn, dict) and turn.get("id") == turn_id:
                turn["status"] = status
                turn["items"] = [item]
                return
        turns.append({"id": turn_id, "status": status, "items": [item]})

    def _handle_message(self, message: Dict[str, Any]) -> None:
        method = message.get("method")
        req_id = message.get("id")
        params = message.get("params")
        if not isinstance(params, dict):
            params = {}

        if method == "initialize":
            self._send_result(req_id, {"userAgent": "codex-scale-head"})
            return

        if method == "initialized":
            return

        if method == "model/list":
            self._send_result(
                req_id,
                {
                    "data": [
                        {
                            "id": CODEX_MODEL_ID,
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
            tid = f"scale-codex-thread-{uuid.uuid4().hex[:12]}"
            cwd = params.get("cwd") if isinstance(params.get("cwd"), str) else os.getcwd()
            with self._state_lock:
                self._threads[tid] = {"id": tid, "cwd": cwd, "turns": []}
            self._send_result(req_id, {"thread": {"id": tid}, "model": CODEX_MODEL_ID})
            return

        if method == "thread/resume":
            tid = params.get("threadId")
            if not isinstance(tid, str) or not tid:
                self._send_error(req_id, -32602, "Missing threadId")
                return
            cwd = params.get("cwd") if isinstance(params.get("cwd"), str) else os.getcwd()
            with self._state_lock:
                if tid not in self._threads:
                    self._threads[tid] = {"id": tid, "cwd": cwd, "turns": []}
            self._send_result(req_id, {"thread": {"id": tid}, "model": CODEX_MODEL_ID})
            return

        if method == "thread/read":
            tid = params.get("threadId")
            with self._state_lock:
                thread = self._threads.get(tid) if isinstance(tid, str) else None
                turns = list(thread.get("turns", [])) if isinstance(thread, dict) else []
            if thread is None:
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

        if method in ("thread/archive", "thread/unarchive"):
            self._send_result(req_id, {})
            return

        if method == "thread/list":
            with self._state_lock:
                data = [{"id": tid} for tid in self._threads]
            self._send_result(req_id, {"data": data, "nextCursor": None})
            return

        if method == "turn/interrupt":
            target_turn = params.get("turnId")
            target_tid = params.get("threadId")
            matched: Optional[_CodexActiveTurn] = None
            with self._state_lock:
                if isinstance(target_turn, str) and target_turn in self._active_turns:
                    matched = self._active_turns[target_turn]
                elif isinstance(target_tid, str):
                    for candidate in self._active_turns.values():
                        if candidate.thread_id == target_tid:
                            matched = candidate
                            break
                if matched is not None:
                    matched.interrupt_req_id = req_id
                    matched.cancel_event.set()
            if matched is None and req_id is not None:
                self._send_result(req_id, {})
            return

        if method == "turn/start":
            tid = params.get("threadId")
            if not isinstance(tid, str) or not tid:
                self._send_error(req_id, -32602, "Missing threadId")
                return
            prompt_text = _codex_extract_input_text(params)
            turn_id = f"scale-codex-turn-{uuid.uuid4().hex[:12]}"
            with self._state_lock:
                thread = self._threads.get(tid)
                if thread is None:
                    self._send_error(req_id, -32002, f"Unknown Codex thread: {tid}")
                    return
                work_cwd = (
                    params.get("cwd")
                    if isinstance(params.get("cwd"), str) and params.get("cwd")
                    else str(thread.get("cwd") or os.getcwd())
                )
                thread.setdefault("turns", []).append({"id": turn_id, "status": "inProgress", "items": []})
                active = _CodexActiveTurn(thread_id=tid, turn_id=turn_id)
                self._active_turns[turn_id] = active
            self._send_result(req_id, {"turn": {"id": turn_id}})
            worker = threading.Thread(
                target=self._run_turn,
                args=(active, prompt_text, work_cwd),
                daemon=True,
            )
            self._workers.append(worker)
            worker.start()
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
                active = list(self._active_turns.values())
            for turn in active:
                turn.cancel_event.set()
            for worker in self._workers:
                worker.join(timeout=1.0)
        return 0


# ---------------------------------------------------------------------------
# Claude stream-json protocol (also reusable from scale_lead.py)
# ---------------------------------------------------------------------------


def _claude_extract_user_text(message: Dict[str, Any]) -> str:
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


def run_claude_head_turn(
    send: Callable[[Dict[str, Any]], None],
    next_msg_id: Callable[[], str],
    session_id: str,
    prompt_text: str,
    config: HeadConfig,
    cancel_event: threading.Event,
    work_cwd: Optional[str] = None,
) -> Tuple[bool, str]:
    """Streams a single head turn using Claude Code stream-json events."""
    task = parse_head_task(prompt_text, config)
    cwd = work_cwd or os.getcwd()
    current_msg_id = next_msg_id()
    current_text: List[str] = []
    text_open = False

    def _open_text_block() -> None:
        nonlocal current_msg_id, text_open
        if text_open:
            return
        current_msg_id = next_msg_id()
        current_text.clear()
        send({"type": "stream_event", "event": {"type": "message_start", "message": {"id": current_msg_id}}})
        send(
            {
                "type": "stream_event",
                "event": {
                    "type": "content_block_start",
                    "index": 0,
                    "content_block": {"type": "text", "text": ""},
                },
            }
        )
        text_open = True

    def _close_text_block() -> None:
        nonlocal text_open
        if not text_open:
            return
        send(
            {
                "type": "assistant",
                "message": {
                    "id": current_msg_id,
                    "model": CLAUDE_MODEL_ID,
                    "role": "assistant",
                    "content": [{"type": "text", "text": "".join(current_text)}],
                },
                "session_id": session_id,
            }
        )
        current_text.clear()
        text_open = False

    def _on_delta(chunk: str) -> None:
        _open_text_block()
        current_text.append(chunk)
        send(
            {
                "type": "stream_event",
                "event": {
                    "type": "content_block_delta",
                    "index": 0,
                    "delta": {"type": "text_delta", "text": chunk},
                },
            }
        )

    def _on_tool(tool_seq: int, command: str, lines: List[str]) -> None:
        _close_text_block()
        tool_id = f"toolu_{uuid.uuid4().hex[:16]}_{tool_seq}"
        tool_msg_id = next_msg_id()
        send(
            {
                "type": "assistant",
                "message": {
                    "id": tool_msg_id,
                    "model": CLAUDE_MODEL_ID,
                    "role": "assistant",
                    "content": [
                        {
                            "type": "tool_use",
                            "id": tool_id,
                            "name": "Bash",
                            "input": {"command": command},
                        }
                    ],
                },
                "session_id": session_id,
            }
        )
        send(
            {
                "type": "user",
                "message": {
                    "role": "user",
                    "content": [
                        {
                            "type": "tool_result",
                            "tool_use_id": tool_id,
                            "is_error": False,
                            "content": "".join(lines),
                        }
                    ],
                },
                "session_id": session_id,
            }
        )

    cancelled, report = _run_paced_workload(
        task=task,
        work_cwd=cwd,
        cancel_event=cancel_event,
        on_text_delta=_on_delta,
        on_tool_call=_on_tool,
    )
    if cancelled:
        _close_text_block()
        return True, ""

    _on_delta(report)
    _close_text_block()
    return False, report


class ScaleClaudeHeadSession:
    def __init__(self, session_id: str, config: HeadConfig) -> None:
        self._session_id = session_id
        self._config = config
        self._stdout_lock = threading.Lock()
        self._state_lock = threading.Lock()
        self._msg_counter = 0
        self._active_cancel: Optional[threading.Event] = None
        self._interrupt_req_id: Optional[str] = None
        self._workers: List[threading.Thread] = []

    def _next_msg_id(self) -> str:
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

    def _run_turn(self, prompt_text: str, cancel_event: threading.Event) -> None:
        try:
            cancelled, report = run_claude_head_turn(
                send=self._send,
                next_msg_id=self._next_msg_id,
                session_id=self._session_id,
                prompt_text=prompt_text,
                config=self._config,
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

    def _handle_message(self, message: Dict[str, Any]) -> None:
        msg_type = message.get("type")
        if msg_type == "control_request":
            req_id = message.get("request_id") if isinstance(message.get("request_id"), str) else None
            request = message.get("request") if isinstance(message.get("request"), dict) else {}
            subtype = request.get("subtype")
            if subtype == "initialize":
                self._send_control_success(
                    req_id,
                    {
                        "models": [
                            {
                                "value": CLAUDE_MODEL_ID,
                                "displayName": "Claude Sonnet 4.6",
                                "description": "Offline scale head Claude",
                            }
                        ],
                        "commands": [],
                    },
                )
                self._send({"type": "system", "subtype": "init", "session_id": self._session_id})
            elif subtype == "get_context_usage":
                self._send_control_success(req_id, {"totalTokens": 256, "maxTokens": 200000})
            elif subtype == "interrupt":
                with self._state_lock:
                    active = self._active_cancel
                    if active is not None:
                        self._interrupt_req_id = req_id
                        active.set()
                if active is None:
                    self._send_control_success(req_id, {})
            else:
                self._send_control_success(req_id, {})
        elif msg_type == "user":
            prompt_text = _claude_extract_user_text(message)
            cancel_event = threading.Event()
            with self._state_lock:
                self._active_cancel = cancel_event
            worker = threading.Thread(target=self._run_turn, args=(prompt_text, cancel_event), daemon=True)
            self._workers.append(worker)
            worker.start()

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
                active = self._active_cancel
            if active is not None:
                active.set()
            for worker in self._workers:
                worker.join(timeout=1.0)
        return 0


# ---------------------------------------------------------------------------
# ACP (JSON-RPC 2.0) protocol
# ---------------------------------------------------------------------------


def _acp_extract_prompt_text(params: Dict[str, Any]) -> str:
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


def _acp_session_payload(sid: str) -> Dict[str, Any]:
    return {
        "sessionId": sid,
        "models": {
            "currentModelId": ACP_MODEL_ID,
            "availableModels": [{"modelId": ACP_MODEL_ID, "name": ACP_MODEL_NAME}],
        },
        "modes": {
            "currentModeId": "default",
            "availableModes": [{"id": mode, "name": mode} for mode in ACP_MODES],
        },
        "configOptions": [
            {
                "id": "model",
                "category": "model",
                "name": "Model",
                "type": "select",
                "currentValue": ACP_MODEL_ID,
                "options": [{"value": ACP_MODEL_ID, "name": ACP_MODEL_NAME}],
            },
            {
                "id": "mode",
                "category": "mode",
                "name": "Mode",
                "type": "select",
                "currentValue": "default",
                "options": [{"value": mode, "name": mode} for mode in ACP_MODES],
            },
        ],
    }


class ScaleACPHeadServer:
    def __init__(self, config: HeadConfig) -> None:
        self._config = config
        self._stdout_lock = threading.Lock()
        self._state_lock = threading.Lock()
        self._sessions: Dict[str, str] = {}
        self._active_cancels: Dict[str, threading.Event] = {}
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

    def _send_update(self, sid: str, update: Dict[str, Any]) -> None:
        self._send({"method": "session/update", "params": {"sessionId": sid, "update": update}})

    def _run_prompt(self, sid: str, req_id: Any, prompt_text: str, work_cwd: str, cancel_event: threading.Event) -> None:
        task = parse_head_task(prompt_text, self._config)
        try:
            def _on_delta(chunk: str) -> None:
                self._send_update(
                    sid,
                    {
                        "sessionUpdate": "agent_message_chunk",
                        "content": {"type": "text", "text": chunk},
                    },
                )

            def _on_tool(tool_seq: int, command: str, lines: List[str]) -> None:
                tool_id = f"acp-tool-{uuid.uuid4().hex[:10]}-{tool_seq}"
                self._send_update(
                    sid,
                    {
                        "sessionUpdate": "tool_call",
                        "toolCallId": tool_id,
                        "title": command,
                        "kind": "execute",
                        "status": "in_progress",
                    },
                )
                self._send_update(
                    sid,
                    {
                        "sessionUpdate": "tool_call_update",
                        "toolCallId": tool_id,
                        "status": "completed",
                        "content": [{"type": "content", "content": {"type": "text", "text": "".join(lines)}}],
                    },
                )

            cancelled, report = _run_paced_workload(
                task=task,
                work_cwd=work_cwd,
                cancel_event=cancel_event,
                on_text_delta=_on_delta,
                on_tool_call=_on_tool,
            )
            if cancelled:
                self._send_result(req_id, {"stopReason": "cancelled"})
            else:
                _on_delta(report)
                self._send_result(
                    req_id,
                    {
                        "stopReason": "end_turn",
                        "usage": {"inputTokens": 32, "outputTokens": max(16, len(report.split())), "totalTokens": 96},
                    },
                )
        finally:
            with self._state_lock:
                if self._active_cancels.get(sid) is cancel_event:
                    self._active_cancels.pop(sid, None)

    def _handle_message(self, message: Dict[str, Any]) -> None:
        method = message.get("method")
        req_id = message.get("id")
        params = message.get("params") if isinstance(message.get("params"), dict) else {}

        if method == "initialize":
            self._send_result(
                req_id,
                {
                    "protocolVersion": 1,
                    "agentInfo": {"name": "scale-acp-head", "version": "0.2.30-scale"},
                    "agentCapabilities": {
                        "loadSession": True,
                        "sessionCapabilities": {"resume": {}},
                    },
                    "authMethods": [{"id": "oauth-personal", "name": "Scale"}],
                },
            )
            return

        if method == "authenticate":
            self._send_result(req_id, {})
            return

        if method == "session/new":
            sid = f"scale-acp-sess-{uuid.uuid4().hex[:12]}"
            cwd = params.get("cwd") if isinstance(params.get("cwd"), str) else os.getcwd()
            with self._state_lock:
                self._sessions[sid] = cwd
            self._send_result(req_id, _acp_session_payload(sid))
            return

        if method in ("session/resume", "session/load"):
            sid = params.get("sessionId")
            if not isinstance(sid, str) or not sid:
                self._send_error(req_id, -32602, "Missing sessionId")
                return
            cwd = params.get("cwd") if isinstance(params.get("cwd"), str) else os.getcwd()
            with self._state_lock:
                self._sessions.setdefault(sid, cwd)
            self._send_result(req_id, _acp_session_payload(sid))
            return

        if method in ("session/set_mode", "session/set_model", "session/set_config_option"):
            self._send_result(req_id, {})
            return

        if method == "session/cancel":
            sid = params.get("sessionId")
            with self._state_lock:
                if isinstance(sid, str) and sid in self._active_cancels:
                    self._active_cancels[sid].set()
                elif sid is None:
                    for ev in self._active_cancels.values():
                        ev.set()
            return

        if method == "session/prompt":
            sid = params.get("sessionId")
            if not isinstance(sid, str) or not sid:
                self._send_error(req_id, -32602, "Missing sessionId")
                return
            prompt_text = _acp_extract_prompt_text(params)
            cancel_event = threading.Event()
            with self._state_lock:
                work_cwd = self._sessions.get(sid, os.getcwd())
                self._active_cancels[sid] = cancel_event
            worker = threading.Thread(
                target=self._run_prompt,
                args=(sid, req_id, prompt_text, work_cwd, cancel_event),
                daemon=True,
            )
            self._workers.append(worker)
            worker.start()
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
                cancels = list(self._active_cancels.values())
            for ev in cancels:
                ev.set()
            for worker in self._workers:
                worker.join(timeout=1.0)
        return 0


# ---------------------------------------------------------------------------
# Entrypoint & protocol dispatch
# ---------------------------------------------------------------------------


def _flag_value(args: List[str], flag: str) -> Optional[str]:
    prefix = f"{flag}="
    for idx, token in enumerate(args):
        if token == flag:
            return args[idx + 1] if idx + 1 < len(args) else None
        if token.startswith(prefix):
            return token[len(prefix) :]
    return None


def _touch_log_file_if_requested(args: List[str]) -> None:
    raw_path = _flag_value(args, "--log-file")
    if raw_path:
        path = Path(raw_path)
        path.parent.mkdir(parents=True, exist_ok=True)
        path.touch(exist_ok=True)


def _detect_protocol(config: HeadConfig, args: List[str]) -> str:
    if config.protocol in ("codex", "claude", "acp"):
        return config.protocol
    if ("--input-format" in args and "stream-json" in args) or "--input-format=stream-json" in args:
        return "claude"
    if "auth" in args and "status" in args:
        return "claude"
    if "acp" in args or args[:1] == ["models"] or ("-p" in args and "/model" in args):
        return "acp"
    return "codex"


def main(argv: Optional[List[str]] = None) -> int:
    raw_args = list(sys.argv[1:] if argv is None else argv)
    config, args = _strip_scale_args(raw_args, _default_config_from_env())
    proto = _detect_protocol(config, args)

    if proto == "claude":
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
                    {"loggedIn": True, "authMethod": "claude.ai", "email": "scale-head@tivano.invalid"}
                )
                + "\n"
            )
            sys.stdout.flush()
            return 0
        if ("--input-format" in args and "stream-json" in args) or "--input-format=stream-json" in args:
            sid = _flag_value(args, "--resume") or _flag_value(args, "--session-id") or f"scale-claude-head-{uuid.uuid4().hex[:12]}"
            return ScaleClaudeHeadSession(session_id=sid, config=config).serve()
        sys.stderr.write(f"scale_head.py (claude): unsupported arguments: {args!r}\n")
        return 2

    if proto == "acp":
        if "--version" in args:
            sys.stdout.write("agy 0.2.30-scale\n")
            sys.stdout.flush()
            return 0
        if args[:1] == ["models"]:
            sys.stdout.write(f"{ACP_MODEL_ID}\t{ACP_MODEL_NAME}\n")
            sys.stdout.flush()
            return 0
        if "-p" in args and "/model" in args:
            sys.stdout.write(json.dumps({"command": {"data": {"id": ACP_MODEL_ID}}}) + "\n")
            sys.stdout.flush()
            return 0
        if "acp" in args:
            _touch_log_file_if_requested(args)
            return ScaleACPHeadServer(config=config).serve()
        sys.stderr.write(f"scale_head.py (acp): unsupported arguments: {args!r}\n")
        return 2

    # Default: Codex app-server
    if "--version" in args:
        sys.stdout.write("codex 0.165.0-scale\n")
        sys.stdout.flush()
        return 0
    if args[:2] == ["login", "status"]:
        sys.stdout.write("Logged in using an API key\n")
        sys.stdout.flush()
        return 0
    if "app-server" in args:
        return ScaleCodexAppServer(config=config).serve()

    sys.stderr.write(f"scale_head.py (codex): unsupported arguments: {args!r}\n")
    return 2


if __name__ == "__main__":
    raise SystemExit(main())
