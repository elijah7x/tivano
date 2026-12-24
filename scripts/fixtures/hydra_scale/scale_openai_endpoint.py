#!/usr/bin/env python3
"""Stateless loopback fake OpenAI Chat Completions endpoint for Hydra scale benchmarks.

Serves OpenAI Chat Completions SSE at `/v1/chat/completions` and a minimal model
catalog at `/v1/models` on `127.0.0.1` with an ephemeral port (port 0 by default).
Python 3.9 stdlib only; zero network beyond loopback.

Behavior per head turn mirrors `scale_head.py`:
- Derives the head's task identity (`lead`, `index`, `is_writer`, `rel_file`,
  `seed`, `rate`, `duration`, `tool_every`, `tool_lines`) from the `SCALE_HEAD`
  line inside the brief user message.
- Keeps the server stateless by counting tool result messages (`role == "tool"`)
  already present in `messages`.
- Streams 1-12 deterministic words per delta at `R` deltas/s; every `T` seconds
  ends the response with one tool call; after `D` seconds of streaming in total
  emits the final report carrying the Hydra v2 three-line trailer.
- Inspects the request's `tools` array for Tivano Code's Pi engine:
  - shell tool `bash` (`{command}`), write tool `write` (`{path, content}`).
  - with `--scripts` (codemode), shell steps run inside `codemode` scripts that call
    `tools.bash`.
"""
from __future__ import annotations

import argparse
import hashlib
import http.server
import json
import os
from pathlib import Path
import random
import resource
import shlex
import signal
import sys
import threading
import time
from typing import Any, Dict, List, Optional, Sequence, Tuple
import uuid

_HERE = str(Path(__file__).resolve().parent)
if _HERE not in sys.path:
    sys.path.insert(0, _HERE)

from scale_head import (
    VOCABULARY,
    HeadConfig,
    HeadTask,
    _build_tool_output,
    _final_report,
    _next_delta_chunk,
    parse_head_task,
)


DEFAULT_MODEL_ID = "scale-1"
DEFAULT_CONTEXT_WINDOW = 128_000
DEFAULT_MAX_OUTPUT_TOKENS = 16_384


def _round_rng(task: HeadTask, round_index: int) -> random.Random:
    material = (
        f"{task.seed}:{task.lead}:{task.index}:{task.rel_file or 'ro'}:round:{round_index}"
    ).encode("utf-8")
    digest = hashlib.sha256(material).digest()
    return random.Random(int.from_bytes(digest[:8], "big"))


def _owned_file_content(task: HeadTask) -> str:
    """Produces the same deterministic file content layout as `scale_head.py`."""
    digest_token = hashlib.sha256(
        f"writer:{task.seed}:{task.lead}:{task.index}:{task.rel_file}".encode("utf-8")
    ).hexdigest()[:16]
    rng = _round_rng(task, -1)
    body_words = " ".join(VOCABULARY[rng.randrange(len(VOCABULARY))] for _ in range(12))
    return (
        f"lead={task.lead}\n"
        f"head_index={task.index}\n"
        f"seed={task.seed}\n"
        f"token={digest_token}\n"
        f"summary={body_words}\n"
    )


def _shell_print_lines_command(lines: Sequence[str]) -> str:
    """Builds a POSIX shell builtin command (works in bash and zsh) printing `lines`."""
    stripped = [line.rstrip("\r\n") for line in lines]
    if not stripped:
        return "true"
    chunks: List[str] = []
    batch_size = 200
    for offset in range(0, len(stripped), batch_size):
        batch = stripped[offset : offset + batch_size]
        chunks.append("printf '%s\\n' " + " ".join(shlex.quote(line) for line in batch))
    return "; ".join(chunks)


def _extract_user_texts(messages: Sequence[Any]) -> List[str]:
    texts: List[str] = []
    for msg in messages:
        if not isinstance(msg, dict) or msg.get("role") != "user":
            continue
        content = msg.get("content")
        if isinstance(content, str):
            texts.append(content)
        elif isinstance(content, list):
            parts: List[str] = []
            for block in content:
                if not isinstance(block, dict):
                    continue
                if block.get("type") in ("text", "input_text") and isinstance(block.get("text"), str):
                    parts.append(block["text"])
            if parts:
                texts.append("\n".join(parts))
    return texts


def _extract_tool_names(tools: Any) -> List[str]:
    if not isinstance(tools, list):
        return []
    names: List[str] = []
    for entry in tools:
        if not isinstance(entry, dict):
            continue
        fn = entry.get("function")
        if isinstance(fn, dict) and isinstance(fn.get("name"), str) and fn["name"]:
            names.append(fn["name"])
        elif isinstance(entry.get("name"), str) and entry["name"]:
            names.append(entry["name"])
    return names


def _pick_tools(tool_names: Sequence[str]) -> Tuple[Optional[str], Optional[str]]:
    """Selects (shell_tool, write_tool) for Tivano Code's Pi engine."""
    available = set(tool_names)
    shell_tool: Optional[str] = "bash" if "bash" in available else None
    write_tool: Optional[str] = "write" if "write" in available else None
    return shell_tool, write_tool


def _build_round_plan(task: HeadTask) -> List[Tuple[str, float]]:
    """Computes the deterministic per-round plan `[(step_kind, stream_seconds), ...]`.

    Total `stream_seconds` across all rounds equals `task.duration`. Every
    `task.tool_every` seconds ends a round with one tool call; writer heads use
    the write tool on their last tool round (or on a dedicated round when
    `duration <= tool_every` or `tool_every <= 0`). The final round streams the
    remaining duration and finishes with the Hydra v2 report trailer.
    """
    duration = max(0.0, float(task.duration))
    tool_every = float(task.tool_every)
    is_writer = bool(task.is_writer and task.rel_file)

    if duration <= 0.0:
        return [("write", 0.0), ("final", 0.0)] if is_writer else [("final", 0.0)]

    if tool_every > 0.0 and duration > tool_every + 1e-6:
        slices: List[float] = []
        remaining = duration
        while remaining > tool_every + 1e-6:
            slices.append(tool_every)
            remaining -= tool_every
        slices.append(max(0.0, remaining))
        plan: List[Tuple[str, float]] = [("shell", s) for s in slices[:-1]]
        if is_writer:
            plan[-1] = ("write", plan[-1][1])
        plan.append(("final", slices[-1]))
        return plan

    if is_writer:
        return [("write", duration), ("final", 0.0)]
    return [("final", duration)]


def _raise_soft_nofile_for_server(target: int = 4096) -> None:
    """Raises only this server process's soft RLIMIT_NOFILE so 120+ loopback sockets never hit EMFILE."""
    try:
        soft, hard = resource.getrlimit(resource.RLIMIT_NOFILE)
        if soft >= target:
            return
        if hard == resource.RLIM_INFINITY:
            new_soft = target
        else:
            new_soft = min(target, hard)
        if new_soft > soft:
            resource.setrlimit(resource.RLIMIT_NOFILE, (new_soft, hard))
    except (OSError, ValueError):
        pass


class _ScaleThreadingHTTPServer(http.server.ThreadingHTTPServer):
    daemon_threads = True
    block_on_close = False
    allow_reuse_address = True
    request_queue_size = 256


class _ScaleOpenAIHandler(http.server.BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, *_args: Any) -> None:
        return

    def _send_json(self, status: int, payload: Dict[str, Any]) -> None:
        raw = json.dumps(payload, separators=(",", ":"), ensure_ascii=False).encode("utf-8")
        self.send_response(status)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(raw)))
        self.send_header("Connection", "close")
        self.end_headers()
        self.close_connection = True
        try:
            self.wfile.write(raw)
            self.wfile.flush()
        except (BrokenPipeError, ConnectionResetError, OSError):
            pass

    def do_GET(self) -> None:
        endpoint: ScaleOpenAIServer = self.server.scale_endpoint  # type: ignore[attr-defined]
        route = self.path.split("?", 1)[0].rstrip("/") or "/"
        if route in ("/v1/models", "/models"):
            endpoint._inc("models_requests")
            self._send_json(
                200,
                {
                    "object": "list",
                    "data": [
                        {
                            "id": endpoint.model_id,
                            "object": "model",
                            "created": 1700000000,
                            "owned_by": "tivano-scale",
                            "name": "Scale 1",
                            "display_name": "Scale 1",
                            "context_window": DEFAULT_CONTEXT_WINDOW,
                            "max_output_tokens": DEFAULT_MAX_OUTPUT_TOKENS,
                        }
                    ],
                },
            )
            return
        endpoint._inc("errors")
        self._send_json(404, {"error": {"message": f"Unknown path: {route}"}})

    def do_POST(self) -> None:
        endpoint: ScaleOpenAIServer = self.server.scale_endpoint  # type: ignore[attr-defined]
        route = self.path.split("?", 1)[0].rstrip("/") or "/"
        if route not in ("/v1/chat/completions", "/chat/completions"):
            endpoint._inc("errors")
            self._send_json(404, {"error": {"message": f"Unknown path: {route}"}})
            return

        try:
            length = int(self.headers.get("Content-Length", "0") or 0)
        except ValueError:
            length = 0
        raw = self.rfile.read(length) if length > 0 else b""
        try:
            body = json.loads(raw.decode("utf-8")) if raw else {}
        except (UnicodeDecodeError, json.JSONDecodeError):
            endpoint._inc("errors")
            self._send_json(400, {"error": {"message": "Request body is not valid JSON"}})
            return
        if not isinstance(body, dict):
            endpoint._inc("errors")
            self._send_json(400, {"error": {"message": "Request body must be a JSON object"}})
            return

        endpoint._inc("chat_requests")
        messages = body.get("messages") if isinstance(body.get("messages"), list) else []
        user_texts = _extract_user_texts(messages)
        prompt_text = "\n".join(user_texts)
        task = parse_head_task(prompt_text, endpoint.config)

        tool_result_count = sum(
            1 for msg in messages if isinstance(msg, dict) and msg.get("role") == "tool"
        )
        tool_names = _extract_tool_names(body.get("tools"))
        shell_tool, write_tool = _pick_tools(tool_names)
        if endpoint.scripts and shell_tool == "bash" and "codemode" in tool_names:
            shell_tool = "codemode"

        plan = _build_round_plan(task)
        if tool_result_count >= len(plan):
            step_kind, slice_duration = "final", 0.0
        else:
            step_kind, slice_duration = plan[tool_result_count]

        if step_kind == "write" and write_tool is None:
            step_kind = "shell" if shell_tool is not None else "final"
        if step_kind == "shell" and shell_tool is None:
            step_kind = "final"

        model_name = body.get("model") if isinstance(body.get("model"), str) and body["model"] else endpoint.model_id
        prompt_tokens = max(16, len(raw) // 4)
        stream = body.get("stream", True) is not False

        if not stream:
            self._respond_non_streaming(
                endpoint=endpoint,
                task=task,
                plan=plan,
                round_index=tool_result_count,
                step_kind=step_kind,
                shell_tool=shell_tool,
                write_tool=write_tool,
                model_name=model_name,
                prompt_tokens=prompt_tokens,
            )
            return

        try:
            self._respond_streaming(
                endpoint=endpoint,
                task=task,
                plan=plan,
                round_index=tool_result_count,
                step_kind=step_kind,
                slice_duration=slice_duration,
                shell_tool=shell_tool,
                write_tool=write_tool,
                model_name=model_name,
                prompt_tokens=prompt_tokens,
            )
        except (BrokenPipeError, ConnectionResetError, OSError):
            return

    def _build_step_action(
        self,
        *,
        endpoint: ScaleOpenAIServer,
        task: HeadTask,
        round_rng: random.Random,
        round_index: int,
        step_kind: str,
        shell_tool: Optional[str],
        write_tool: Optional[str],
    ) -> Optional[Dict[str, Any]]:
        call_id = f"call_{task.lead}_{task.index}_{round_index}_{uuid.uuid4().hex[:6]}"
        if step_kind == "shell" and shell_tool is not None:
            lines = _build_tool_output(round_rng, task, tool_seq=round_index + 1)
            command = _shell_print_lines_command(lines)
            endpoint._inc("tool_calls_emitted")
            arguments = {"command": command}
            if shell_tool == "codemode":
                endpoint._inc("script_calls_emitted")
                arguments = {"code": "const shell = await tools.bash(%s);\nreturn shell.output;" % json.dumps(arguments)}
            return {
                "id": call_id,
                "name": shell_tool,
                "arguments": json.dumps(arguments, separators=(",", ":"), ensure_ascii=False),
            }
        if step_kind == "write" and write_tool is not None and task.rel_file:
            content = _owned_file_content(task)
            endpoint._inc("tool_calls_emitted")
            endpoint._inc("write_calls_emitted")
            return {
                "id": call_id,
                "name": write_tool,
                "arguments": json.dumps(
                    {"path": task.rel_file, "content": content},
                    separators=(",", ":"),
                    ensure_ascii=False,
                ),
            }
        return None

    def _respond_non_streaming(
        self,
        *,
        endpoint: ScaleOpenAIServer,
        task: HeadTask,
        plan: Sequence[Tuple[str, float]],
        round_index: int,
        step_kind: str,
        shell_tool: Optional[str],
        write_tool: Optional[str],
        model_name: str,
        prompt_tokens: int,
    ) -> None:
        round_rng = _round_rng(task, round_index)
        tool_call = self._build_step_action(
            endpoint=endpoint,
            task=task,
            round_rng=round_rng,
            round_index=round_index,
            step_kind=step_kind,
            shell_tool=shell_tool,
            write_tool=write_tool,
        )
        created = int(time.time())
        chunk_id = "chatcmpl-" + uuid.uuid4().hex[:16]
        if tool_call is not None:
            text = _next_delta_chunk(round_rng, 1)
            message: Dict[str, Any] = {
                "role": "assistant",
                "content": text,
                "tool_calls": [
                    {
                        "id": tool_call["id"],
                        "type": "function",
                        "function": {
                            "name": tool_call["name"],
                            "arguments": tool_call["arguments"],
                        },
                    }
                ],
            }
            finish_reason = "tool_calls"
            completion_tokens = max(8, len(text.split()) + len(tool_call["arguments"]) // 4)
        else:
            prior_deltas = sum(
                int(round(dur * max(0.0, task.rate))) for _, dur in plan[: min(round_index, len(plan))]
            )
            written = task.rel_file if (task.is_writer and task.rel_file) else None
            report = _final_report(task, prior_deltas + 1, round_index, written)
            endpoint._inc("final_reports_emitted")
            message = {"role": "assistant", "content": report}
            finish_reason = "stop"
            completion_tokens = max(16, len(report.split()))

        self._send_json(
            200,
            {
                "id": chunk_id,
                "object": "chat.completion",
                "created": created,
                "model": model_name,
                "choices": [{"index": 0, "message": message, "finish_reason": finish_reason}],
                "usage": {
                    "prompt_tokens": prompt_tokens,
                    "completion_tokens": completion_tokens,
                    "total_tokens": prompt_tokens + completion_tokens,
                },
            },
        )

    def _respond_streaming(
        self,
        *,
        endpoint: ScaleOpenAIServer,
        task: HeadTask,
        plan: Sequence[Tuple[str, float]],
        round_index: int,
        step_kind: str,
        slice_duration: float,
        shell_tool: Optional[str],
        write_tool: Optional[str],
        model_name: str,
        prompt_tokens: int,
    ) -> None:
        self.send_response(200)
        self.send_header("Content-Type", "text/event-stream")
        self.send_header("Cache-Control", "no-cache")
        self.send_header("Connection", "close")
        self.end_headers()
        self.close_connection = True

        chunk_id = "chatcmpl-" + uuid.uuid4().hex[:16]
        created = int(time.time())
        stop_event = endpoint._stop_event

        def send_sse(
            delta: Optional[Dict[str, Any]],
            finish_reason: Optional[str] = None,
            usage: Optional[Dict[str, int]] = None,
        ) -> None:
            payload: Dict[str, Any] = {
                "id": chunk_id,
                "object": "chat.completion.chunk",
                "created": created,
                "model": model_name,
                "choices": (
                    []
                    if usage is not None
                    else [{"index": 0, "delta": delta or {}, "finish_reason": finish_reason}]
                ),
            }
            if usage is not None:
                payload["usage"] = usage
            line = ("data: " + json.dumps(payload, separators=(",", ":"), ensure_ascii=False) + "\n\n").encode(
                "utf-8"
            )
            self.wfile.write(line)
            self.wfile.flush()

        round_rng = _round_rng(task, round_index)
        send_sse({"role": "assistant", "content": ""})

        # Stream deterministic 1-12 word deltas at `task.rate` deltas/s for `slice_duration`.
        rate = float(task.rate)
        delta_count = 0
        word_tokens = 0
        if slice_duration > 0.0 and rate > 0.0:
            start = time.monotonic()
            end = start + slice_duration
            interval = 1.0 / rate
            next_delta = start
            while not stop_event.is_set():
                now = time.monotonic()
                if now >= end:
                    break
                if now >= next_delta:
                    delta_count += 1
                    piece = _next_delta_chunk(round_rng, delta_count)
                    word_tokens += len(piece.split())
                    send_sse({"content": piece})
                    next_delta += interval
                    if now - next_delta > 1.0:
                        next_delta = now + interval
                else:
                    wait_s = min(end - now, next_delta - now, 0.25)
                    if wait_s > 0.0:
                        stop_event.wait(timeout=wait_s)
        elif slice_duration > 0.0:
            end = time.monotonic() + slice_duration
            while not stop_event.is_set():
                rem = end - time.monotonic()
                if rem <= 0.0:
                    break
                stop_event.wait(timeout=min(rem, 0.25))

        if stop_event.is_set():
            return

        tool_call = self._build_step_action(
            endpoint=endpoint,
            task=task,
            round_rng=round_rng,
            round_index=round_index,
            step_kind=step_kind,
            shell_tool=shell_tool,
            write_tool=write_tool,
        )

        if tool_call is not None:
            send_sse(
                {
                    "tool_calls": [
                        {
                            "index": 0,
                            "id": tool_call["id"],
                            "type": "function",
                            "function": {
                                "name": tool_call["name"],
                                "arguments": tool_call["arguments"],
                            },
                        }
                    ]
                }
            )
            send_sse({}, finish_reason="tool_calls")
            completion_tokens = max(8, word_tokens + len(tool_call["arguments"]) // 4)
        else:
            prior_deltas = sum(
                int(round(dur * max(0.0, task.rate))) for _, dur in plan[: min(round_index, len(plan))]
            )
            written = task.rel_file if (task.is_writer and task.rel_file) else None
            report = _final_report(task, prior_deltas + delta_count, round_index, written)
            endpoint._inc("final_reports_emitted")
            send_sse({"content": report})
            send_sse({}, finish_reason="stop")
            completion_tokens = max(16, word_tokens + len(report.split()))

        send_sse(
            None,
            usage={
                "prompt_tokens": prompt_tokens,
                "completion_tokens": completion_tokens,
                "total_tokens": prompt_tokens + completion_tokens,
            },
        )
        self.wfile.write(b"data: [DONE]\n\n")
        self.wfile.flush()


class ScaleOpenAIServer:
    """Loopback ThreadingHTTPServer serving fake OpenAI Chat Completions for Hydra scale runs."""

    def __init__(
        self,
        *,
        host: str = "127.0.0.1",
        port: int = 0,
        model_id: str = DEFAULT_MODEL_ID,
        config: Optional[HeadConfig] = None,
        scripts: bool = False,
    ) -> None:
        self.host = host
        self.scripts = scripts
        self._requested_port = int(port)
        self.port: int = 0
        self.model_id = model_id
        self.config = config or HeadConfig()
        self._stop_event = threading.Event()
        self._stats_lock = threading.Lock()
        self._stats: Dict[str, int] = {
            "models_requests": 0,
            "chat_requests": 0,
            "tool_calls_emitted": 0,
            "write_calls_emitted": 0,
            "script_calls_emitted": 0,
            "final_reports_emitted": 0,
            "errors": 0,
        }
        self._server: Optional[_ScaleThreadingHTTPServer] = None
        self._thread: Optional[threading.Thread] = None

    @property
    def base_url(self) -> str:
        if self.port <= 0:
            raise RuntimeError("ScaleOpenAIServer has not been started")
        return f"http://{self.host}:{self.port}/v1"

    def _inc(self, key: str, delta: int = 1) -> None:
        with self._stats_lock:
            self._stats[key] = self._stats.get(key, 0) + delta

    def stats(self) -> Dict[str, int]:
        with self._stats_lock:
            return dict(self._stats)

    def start(self) -> int:
        if self._server is not None:
            return self.port
        _raise_soft_nofile_for_server(4096)
        self._stop_event.clear()
        server = _ScaleThreadingHTTPServer((self.host, self._requested_port), _ScaleOpenAIHandler)
        server.scale_endpoint = self  # type: ignore[attr-defined]
        self._server = server
        self.port = int(server.server_port)
        self._thread = threading.Thread(
            target=server.serve_forever,
            kwargs={"poll_interval": 0.1},
            name="scale-openai-endpoint",
            daemon=True,
        )
        self._thread.start()
        return self.port

    def stop(self) -> None:
        self._stop_event.set()
        server = self._server
        thread = self._thread
        self._server = None
        self._thread = None
        if server is not None:
            try:
                server.shutdown()
            except Exception:
                pass
            try:
                server.server_close()
            except Exception:
                pass
        if thread is not None:
            thread.join(timeout=5.0)

    def __enter__(self) -> "ScaleOpenAIServer":
        self.start()
        return self

    def __exit__(self, *_exc: Any) -> None:
        self.stop()


def main(argv: Optional[Sequence[str]] = None) -> int:
    parser = argparse.ArgumentParser(
        description="Stateless loopback fake OpenAI Chat Completions endpoint for Hydra scale runs."
    )
    parser.add_argument("--host", type=str, default="127.0.0.1", help="Bind host (default: 127.0.0.1).")
    parser.add_argument("--port", type=int, default=0, help="Bind port (default: 0 for ephemeral).")
    parser.add_argument("--model-id", type=str, default=DEFAULT_MODEL_ID, help="Advertised model id (default: scale-1).")
    parser.add_argument("--seed", type=int, default=42, help="Default RNG seed (default: 42).")
    parser.add_argument("--rate", type=float, default=40.0, help="Default text deltas/sec (default: 40).")
    parser.add_argument("--duration", type=float, default=45.0, help="Default streaming duration seconds (default: 45).")
    parser.add_argument("--tool-every", type=float, default=5.0, help="Default seconds between tool calls (default: 5).")
    parser.add_argument("--tool-lines", type=int, default=20, help="Default shell output lines per tool call (default: 20).")
    args = parser.parse_args(list(argv) if argv is not None else None)

    cfg = HeadConfig(
        seed=args.seed,
        rate=args.rate,
        duration=args.duration,
        tool_every=args.tool_every,
        tool_lines=args.tool_lines,
        protocol="openai",
    )
    server = ScaleOpenAIServer(
        host=args.host,
        port=args.port,
        model_id=args.model_id,
        config=cfg,
    )
    bound_port = server.start()
    print(bound_port, flush=True)

    stop_signal = threading.Event()

    def _on_signal(_signum: int, _frame: Any) -> None:
        stop_signal.set()

    signal.signal(signal.SIGINT, _on_signal)
    signal.signal(signal.SIGTERM, _on_signal)
    try:
        while not stop_signal.is_set():
            stop_signal.wait(timeout=0.5)
    finally:
        server.stop()
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
