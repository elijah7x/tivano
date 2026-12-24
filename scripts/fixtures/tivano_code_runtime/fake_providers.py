#!/usr/bin/env python3
"""Loopback fake OpenAI Chat Completions, Anthropic Messages, and Gemini providers.

Python standard library only. Serves SSE on 127.0.0.1 with an ephemeral port.
A test registers a scripted list of steps under a marker string; the server
finds a registered marker in the request's user messages (the first user
message, or a newer one so a follow-up prompt can switch scripts in the same
session), takes the step at the index of the request's assistant-message count
since that user message, and streams it. Every request (path, headers, parsed
JSON body, tool names) is recorded in memory for assertions.
"""
from __future__ import annotations

import copy
import http.server
import json
import threading
import time
import urllib.parse
import uuid


def split_text(text, chunks):
    """Split text into at most `chunks` non-empty pieces whose concatenation is text."""
    if not text:
        return []
    if not chunks or chunks <= 1:
        return [text]
    count = min(chunks, len(text))
    size, remainder = divmod(len(text), count)
    parts = []
    start = 0
    for index in range(count):
        width = size + (1 if index < remainder else 0)
        parts.append(text[start:start + width])
        start += width
    return parts


def _normalize_call(call):
    if not isinstance(call, dict):
        raise ValueError("tool call steps must be objects with name/arguments")
    name = call.get("name")
    if not isinstance(name, str) or not name:
        raise ValueError("tool call step has no name")
    arguments = call.get("arguments", {})
    if isinstance(arguments, str):
        arguments_text = arguments
    else:
        arguments_text = json.dumps(arguments if arguments is not None else {}, ensure_ascii=False)
    identifier = call.get("id")
    return {
        "name": name,
        "arguments": arguments_text,
        "id": identifier if isinstance(identifier, str) and identifier else None,
    }


def normalize_step(step):
    """Turn a scripted step into {text, chunks, delay, tool_calls}.

    A step is a final-text string, a list of {name, arguments} tool calls, a
    single {name, arguments} tool call, or an object with `text` and/or
    `tool_calls` plus optional `chunks` and `delay`.
    """
    if isinstance(step, str):
        return {"text": step, "chunks": None, "delay": None, "tool_calls": []}
    if isinstance(step, list):
        return {"text": None, "chunks": None, "delay": None,
                "tool_calls": [_normalize_call(call) for call in step]}
    if isinstance(step, dict):
        if "name" in step and "tool_calls" not in step and "text" not in step:
            return {"text": None, "chunks": None, "delay": step.get("delay"),
                    "tool_calls": [_normalize_call(step)]}
        text = step.get("text")
        calls = [_normalize_call(call) for call in step.get("tool_calls", [])]
        chunks = step.get("chunks")
        delay = step.get("delay")
        if text is not None and not isinstance(text, str):
            raise ValueError("step text must be a string")
        if chunks is not None and (not isinstance(chunks, int) or chunks <= 0):
            raise ValueError("step chunks must be a positive integer")
        if delay is not None and not isinstance(delay, (int, float)):
            raise ValueError("step delay must be a number")
        if text is None and not calls:
            raise ValueError("step needs text or tool_calls")
        return {"text": text, "chunks": chunks, "delay": delay, "tool_calls": calls}
    raise ValueError("unsupported scripted step: %r" % (step,))


def _openai_message_text(message):
    content = message.get("content")
    if isinstance(content, str):
        return content
    if isinstance(content, list):
        parts = [part.get("text", "") for part in content
                 if isinstance(part, dict) and part.get("type") in ("text", "input_text")]
        return "\n".join(part for part in parts if isinstance(part, str))
    return ""


def _anthropic_message_text(message):
    content = message.get("content")
    if isinstance(content, str):
        return content
    if isinstance(content, list):
        parts = [block.get("text", "") for block in content
                 if isinstance(block, dict) and block.get("type") == "text"]
        return "\n".join(part for part in parts if isinstance(part, str))
    return ""


def _gemini_message_text(entry):
    parts = entry.get("parts")
    if not isinstance(parts, list):
        return ""
    texts = [part.get("text", "") for part in parts
             if isinstance(part, dict) and isinstance(part.get("text"), str)]
    return "\n".join(texts)


def _gemini_model_id(route, query):
    prefix = "/v1beta/models/"
    suffix = ":streamGenerateContent"
    if not (route.startswith(prefix) and route.endswith(suffix)):
        return None
    model_id = route[len(prefix):-len(suffix)]
    if not model_id or "/" in model_id:
        return None
    params = urllib.parse.parse_qs(query, keep_blank_values=True)
    if params.get("alt") != ["sse"]:
        return None
    return model_id


def _gemini_tools(body):
    names = []
    for entry in body.get("tools") or []:
        if not isinstance(entry, dict):
            continue
        for declaration in entry.get("functionDeclarations") or []:
            if isinstance(declaration, dict) and isinstance(declaration.get("name"), str):
                names.append(declaration["name"])
    return names


def _extract_turns(api, body):
    turns = []
    if api == "gemini":
        for entry in body.get("contents") or []:
            if not isinstance(entry, dict):
                continue
            role = entry.get("role")
            if role == "user":
                turns.append(("user", _gemini_message_text(entry)))
            elif role == "model":
                turns.append(("assistant", None))
        return turns
    extractor = _openai_message_text if api in ("openai", "responses") else _anthropic_message_text
    for message in body.get("input" if api == "responses" else "messages") or []:
        if not isinstance(message, dict):
            continue
        role = message.get("role")
        if role == "user":
            turns.append(("user", extractor(message)))
        elif role == "assistant":
            turns.append(("assistant", None))
    return turns


class _Handler(http.server.BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, *_args):
        pass

    def _json_error(self, status, message):
        self._json_response(status, {"error": {"message": message}})

    def _json_response(self, status, body):
        payload = json.dumps(body).encode("utf-8")
        self.send_response(status)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(payload)))
        self.send_header("Connection", "close")
        self.end_headers()
        self.close_connection = True
        try:
            self.wfile.write(payload)
            self.wfile.flush()
        except (BrokenPipeError, ConnectionResetError, OSError):
            pass

    def do_POST(self):
        fake = self.server.fake
        try:
            length = int(self.headers.get("Content-Length", "0") or 0)
        except ValueError:
            length = 0
        raw = self.rfile.read(length) if length > 0 else b""
        try:
            body = json.loads(raw.decode("utf-8")) if raw else {}
        except (UnicodeDecodeError, json.JSONDecodeError):
            body = None
        headers = {key.lower(): value for key, value in self.headers.items()}
        route, _sep, query = self.path.partition("?")
        gemini_model = _gemini_model_id(route, query)
        api = ("openai" if route == "/v1/chat/completions"
               else "responses" if route == "/v1/responses"
               else "anthropic" if route == "/v1/messages"
               else "gemini" if gemini_model is not None else "unknown")
        record = {
            "path": route,
            "raw_path": self.path,
            "headers": headers,
            "body": body,
            "timestamp": time.time(),
            "api": api,
            "marker": None,
            "assistant_count": None,
            "step": None,
            "tools": [],
            "user_texts": [],
            "error": None,
        }
        if not isinstance(body, dict):
            record["error"] = "request body is not a JSON object"
            fake.record(record)
            self._json_error(400, record["error"])
            return
        if record["api"] == "unknown":
            record["error"] = "unexpected path"
            fake.record(record)
            self._json_error(404, "unexpected path")
            return
        turns = _extract_turns(record["api"], body)
        user_texts = [text for role, text in turns if role == "user" and text]
        if record["api"] == "openai":
            tools = [entry.get("function", {}).get("name")
                     for entry in body.get("tools") or [] if isinstance(entry, dict)]
        elif record["api"] in ("anthropic", "responses"):
            tools = [entry.get("name")
                     for entry in body.get("tools") or [] if isinstance(entry, dict)]
        else:
            tools = _gemini_tools(body)
        record["user_texts"] = user_texts
        record["tools"] = [name for name in tools if isinstance(name, str)]
        marker, script = fake.resolve_script(user_texts)
        record["marker"] = marker
        if script is None:
            record["assistant_count"] = sum(1 for role, _ in turns if role == "assistant")
            record["error"] = "no registered marker in user messages"
            fake.record(record)
            self._json_error(400, record["error"])
            return
        matched_index = next(
            (index for index in range(len(turns) - 1, -1, -1)
             if turns[index][0] == "user" and marker in (turns[index][1] or "")),
            -1,
        )
        assistant_count = sum(1 for role, _ in turns[matched_index + 1:] if role == "assistant")
        record["assistant_count"] = assistant_count
        # A retry has no new assistant turn. Consume scripted HTTP failures by attempt.
        with fake.lock:
            failure = script["errors"].pop(0) if script["errors"] else None
        if failure:
            fake.record(record)
            self._json_response(*failure)
            return
        steps = script["steps"]
        if not steps:
            step = "Done."
        elif assistant_count < len(steps):
            step = steps[assistant_count]
        else:
            step = steps[-1]
        record["step"] = assistant_count
        try:
            normalized = normalize_step(step)
        except ValueError as error:
            record["error"] = str(error)
            fake.record(record)
            self._json_error(500, record["error"])
            return
        fake.record(record)
        delay = script["delay"]
        if normalized["delay"] is not None:
            delay = normalized["delay"]
        try:
            if record["api"] == "openai":
                self._stream_openai(body, normalized, delay, fake)
            elif record["api"] == "responses":
                self._stream_responses(body, normalized["text"])
            elif record["api"] == "anthropic":
                self._stream_anthropic(body, normalized, delay, fake)
            else:
                self._stream_gemini(gemini_model, normalized, delay, fake)
        except (BrokenPipeError, ConnectionResetError, OSError):
            pass

    def _start_stream(self):
        self.send_response(200)
        self.send_header("Content-Type", "text/event-stream")
        self.send_header("Cache-Control", "no-cache")
        self.send_header("Connection", "close")
        self.end_headers()
        self.close_connection = True

    def _stream_openai(self, body, step, delay, fake):
        self._start_stream()
        model = body.get("model") if isinstance(body.get("model"), str) else "fake-1"
        chunk_id = "chatcmpl-" + uuid.uuid4().hex[:16]
        created = int(time.time())

        def send(delta, finish_reason=None, usage=None):
            payload = {
                "id": chunk_id,
                "object": "chat.completion.chunk",
                "created": created,
                "model": model,
                "choices": ([] if usage is not None
                            else [{"index": 0, "delta": delta, "finish_reason": finish_reason}]),
            }
            if usage is not None:
                payload["usage"] = usage
            self.wfile.write(("data: " + json.dumps(payload, ensure_ascii=False) + "\n\n").encode("utf-8"))
            self.wfile.flush()

        send({"role": "assistant", "content": ""})
        text = step["text"]
        if text:
            for piece in split_text(text, step["chunks"]):
                if not fake.pause(delay):
                    return
                send({"content": piece})
        calls = step["tool_calls"]
        for index, call in enumerate(calls):
            if not fake.pause(delay):
                return
            call_id = call["id"] or "call_" + uuid.uuid4().hex[:16]
            send({"tool_calls": [{
                "index": index,
                "id": call_id,
                "type": "function",
                "function": {"name": call["name"], "arguments": call["arguments"]},
            }]})
        if not fake.pause(delay):
            return
        send({}, "tool_calls" if calls else "stop")
        if not fake.pause(delay):
            return
        send({}, None, usage={"prompt_tokens": 12, "completion_tokens": 8, "total_tokens": 20})
        self.wfile.write(b"data: [DONE]\n\n")
        self.wfile.flush()

    def _stream_responses(self, body, text):
        self._start_stream()
        response = {"id": "resp_fixture", "object": "response", "model": body["model"],
                    "status": "in_progress", "output": []}
        item = {"id": "msg_fixture", "type": "message", "role": "assistant",
                "content": [], "status": "in_progress"}
        part = {"type": "output_text", "text": "", "annotations": []}
        position = {"item_id": item["id"], "output_index": 0, "content_index": 0}

        def send(kind, **fields):
            data = json.dumps({"type": kind, **fields})
            self.wfile.write(("event: " + kind + "\ndata: " + data + "\n\n").encode("utf-8"))
            self.wfile.flush()

        send("response.created", response=response)
        send("response.output_item.added", output_index=0, item=item)
        send("response.content_part.added", **position, part=part)
        send("response.output_text.delta", **position, delta=text)
        part["text"] = text
        send("response.output_text.done", **position, text=text)
        send("response.content_part.done", **position, part=part)
        item.update(status="completed", content=[part])
        send("response.output_item.done", output_index=0, item=item)
        response.update(status="completed", output=[item],
                        usage={"input_tokens": 10, "output_tokens": 2, "total_tokens": 12})
        send("response.completed", response=response)

    def _stream_anthropic(self, body, step, delay, fake):
        self._start_stream()
        model = body.get("model") if isinstance(body.get("model"), str) else "fake-1"
        message_id = "msg_" + uuid.uuid4().hex[:16]

        def send(event_type, payload):
            self.wfile.write(("event: " + event_type + "\ndata: "
                              + json.dumps(payload, ensure_ascii=False) + "\n\n").encode("utf-8"))
            self.wfile.flush()

        send("message_start", {
            "type": "message_start",
            "message": {
                "id": message_id,
                "type": "message",
                "role": "assistant",
                "model": model,
                "content": [],
                "stop_reason": None,
                "stop_sequence": None,
                "usage": {"input_tokens": 12, "output_tokens": 1},
            },
        })
        index = 0
        text = step["text"]
        calls = step["tool_calls"]
        if text is not None and (text != "" or not calls):
            send("content_block_start", {
                "type": "content_block_start",
                "index": index,
                "content_block": {"type": "text", "text": ""},
            })
            for piece in split_text(text, step["chunks"]):
                if not fake.pause(delay):
                    return
                send("content_block_delta", {
                    "type": "content_block_delta",
                    "index": index,
                    "delta": {"type": "text_delta", "text": piece},
                })
            send("content_block_stop", {"type": "content_block_stop", "index": index})
            index += 1
        for call in calls:
            if not fake.pause(delay):
                return
            tool_id = call["id"] or "toolu_" + uuid.uuid4().hex[:16]
            send("content_block_start", {
                "type": "content_block_start",
                "index": index,
                "content_block": {
                    "type": "tool_use",
                    "id": tool_id,
                    "name": call["name"],
                    "input": {},
                },
            })
            send("content_block_delta", {
                "type": "content_block_delta",
                "index": index,
                "delta": {"type": "input_json_delta", "partial_json": call["arguments"]},
            })
            send("content_block_stop", {"type": "content_block_stop", "index": index})
            index += 1
        if not fake.pause(delay):
            return
        send("message_delta", {
            "type": "message_delta",
            "delta": {
                "stop_reason": "tool_use" if calls else "end_turn",
                "stop_sequence": None,
            },
            "usage": {"output_tokens": 8},
        })
        send("message_stop", {"type": "message_stop"})

    def _stream_gemini(self, model_id, step, delay, fake):
        self._start_stream()
        response_id = "resp_" + uuid.uuid4().hex[:16]

        def send(parts=None, finish_reason=None, usage=None):
            candidate = {"index": 0}
            if parts:
                candidate["content"] = {"role": "model", "parts": parts}
            if finish_reason is not None:
                candidate["finishReason"] = finish_reason
            payload = {
                "responseId": response_id,
                "modelVersion": model_id,
                "candidates": [candidate],
            }
            if usage is not None:
                payload["usageMetadata"] = usage
            self.wfile.write(("data: " + json.dumps(payload, ensure_ascii=False) + "\n\n").encode("utf-8"))
            self.wfile.flush()

        text = step["text"]
        if text:
            for piece in split_text(text, step["chunks"]):
                if not fake.pause(delay):
                    return
                send([{"text": piece}])
        calls = step["tool_calls"]
        for call in calls:
            if not fake.pause(delay):
                return
            try:
                args = json.loads(call["arguments"]) if call["arguments"] else {}
            except json.JSONDecodeError:
                args = {}
            if not isinstance(args, dict):
                args = {}
            function_call = {"name": call["name"], "args": args}
            if call["id"]:
                function_call["id"] = call["id"]
            send([{"functionCall": function_call}])
        if not fake.pause(delay):
            return
        send(
            finish_reason="STOP",
            usage={
                "promptTokenCount": 12,
                "candidatesTokenCount": 8,
                "totalTokenCount": 20,
            },
        )


class FakeProviders:
    """Threaded loopback server serving the fake provider APIs."""

    def __init__(self, host="127.0.0.1"):
        self.lock = threading.Lock()
        self.scripts = {}
        self._requests = []
        self._stop = threading.Event()
        self._server = http.server.ThreadingHTTPServer((host, 0), _Handler)
        self._server.daemon_threads = True
        self._server.block_on_close = False
        self._server.fake = self
        self._thread = threading.Thread(
            target=self._server.serve_forever,
            kwargs={"poll_interval": 0.05},
            daemon=True,
        )
        self._thread.start()
        self.host = host
        self.port = self._server.server_port
        self.base_url = "http://%s:%d/v1" % (host, self.port)

    def register(self, marker, steps, delay=0.0, *, errors=()):
        if not isinstance(marker, str) or not marker:
            raise ValueError("marker must be a non-empty string")
        if not isinstance(steps, list):
            raise ValueError("steps must be a list")
        with self.lock:
            self.scripts[marker] = {"steps": copy.deepcopy(steps), "delay": float(delay or 0.0),
                                    "errors": list(errors)}

    def resolve_script(self, user_texts):
        with self.lock:
            scripts = sorted(self.scripts.items(), key=lambda item: len(item[0]), reverse=True)
        for text in reversed(user_texts):
            if not isinstance(text, str):
                continue
            for marker, script in scripts:
                if marker in text:
                    return marker, script
        return None, None

    def record(self, record):
        with self.lock:
            record["index"] = len(self._requests)
            self._requests.append(record)

    def requests(self):
        with self.lock:
            return copy.deepcopy(self._requests)

    def clear_requests(self):
        with self.lock:
            self._requests.clear()

    def pause(self, delay):
        if self._stop.is_set():
            return False
        if not delay or delay <= 0:
            return True
        return not self._stop.wait(delay)

    def stop(self):
        self._stop.set()
        try:
            self._server.shutdown()
        finally:
            self._server.server_close()
            self._thread.join(timeout=2.0)

    def __enter__(self):
        return self

    def __exit__(self, *_exc):
        self.stop()
