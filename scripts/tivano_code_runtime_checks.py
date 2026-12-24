#!/usr/bin/env python3
"""Offline protocol and approval-matrix checks for the Tivano Code runtime sidecar.

Drives the compiled `tivano-code-runtime` against loopback fake OpenAI Chat
Completions and Anthropic Messages providers. No real network, Keychain, user
data, or running Tivano is used: every runtime runs with a temporary HOME,
agent dir, workspace, session dir, and an unroutable HTTP proxy so any
unexpected external request fails fast.

Run: python3 scripts/tivano_code_runtime_checks.py
Set TIVANO_CODE_RUNTIME to an existing binary; otherwise
scripts/build_tivano_code_runtime.sh builds one and its last stdout line names it.
"""
from __future__ import annotations

import base64
import contextlib
import http.server
import json
import os
from pathlib import Path
import re
import secrets
import shlex
import shutil
import signal
import subprocess
import sys
import tempfile
import threading
import time
import traceback
import urllib.parse
import uuid

sys.dont_write_bytecode = True

ROOT = Path(__file__).resolve().parents[1]
FIXTURE_DIR = ROOT / "scripts/fixtures/tivano_code_runtime"
if str(FIXTURE_DIR) not in sys.path:
    sys.path.insert(0, str(FIXTURE_DIR))

from fake_providers import FakeProviders  # noqa: E402

DEFAULT_TIMEOUT = 20.0
GATE_PREFIX = "tivano-gate "
DECLINED_TEXT = "The user declined"


class CheckError(RuntimeError):
    pass


def require(condition, message):
    if not condition:
        raise CheckError(message)


def fail(message):
    print("FAIL: " + message, file=sys.stderr)
    raise SystemExit(1)


def resolve_runtime():
    override = os.environ.get("TIVANO_CODE_RUNTIME")
    if override:
        path = Path(override).expanduser()
        if not path.is_file() or not os.access(str(path), os.X_OK):
            fail("TIVANO_CODE_RUNTIME=%r is not an executable file" % override)
        return path.resolve()
    script = ROOT / "scripts/build_tivano_code_runtime.sh"
    if not script.is_file():
        fail("TIVANO_CODE_RUNTIME is not set and %s does not exist" % script)
    try:
        result = subprocess.run(
            ["/bin/bash", str(script)],
            cwd=str(ROOT),
            capture_output=True,
            text=True,
            timeout=300,
        )
    except (OSError, subprocess.TimeoutExpired) as error:
        fail("could not run %s: %s" % (script, error))
    lines = [line.strip() for line in result.stdout.splitlines() if line.strip()]
    if result.returncode != 0:
        fail("%s failed with exit %d: %s" % (script, result.returncode, result.stderr[-2000:]))
    if not lines:
        fail("%s printed no runtime path on stdout (stderr: %s)" % (script, result.stderr[-2000:]))
    path = Path(lines[-1])
    if not path.is_absolute():
        path = ROOT / path
    if not path.is_file() or not os.access(str(path), os.X_OK):
        fail("runtime path %s from %s is not an executable file" % (path, script))
    return path.resolve()


class RuntimeClient:
    """Launches one runtime process and speaks the v1 JSONL protocol to it."""

    def __init__(self, runtime, root, timeout=DEFAULT_TIMEOUT, env_extra=None):
        self.runtime = Path(runtime)
        self.root = Path(root)
        self.timeout = timeout
        self.home = self.root / "home"
        self.agent_dir = self.root / "agent"
        self.logs_dir = self.root / "logs"
        self.tmp_dir = self.root / "tmp"
        for directory in (self.home, self.agent_dir, self.logs_dir, self.tmp_dir):
            directory.mkdir(parents=True, exist_ok=True)
        self._cond = threading.Condition()
        self._write_lock = threading.Lock()
        self._serial = 0
        self.responses = {}
        self.all_events = []
        self.session_events = {}
        self.ui_policies = {}
        self.mcp_handlers = {}
        self.protocol_errors = []
        self.stdout_closed = False
        self._stderr_path = self.logs_dir / "stderr.log"
        self._stdout_path = self.logs_dir / "stdout.log"
        self._stderr_file = self._stderr_path.open("w", encoding="utf-8")
        self._stdout_log = self._stdout_path.open("w", encoding="utf-8")
        environment = {
            "PATH": os.environ.get("PATH", "/usr/bin:/bin:/usr/sbin:/sbin"),
            "HOME": str(self.home),
            "TMPDIR": str(self.tmp_dir),
            "PI_CODING_AGENT_DIR": str(self.agent_dir),
            "PI_OFFLINE": "1",
            "PI_SKIP_VERSION_CHECK": "1",
            "HTTP_PROXY": "http://127.0.0.1:9",
            "HTTPS_PROXY": "http://127.0.0.1:9",
            "NO_PROXY": "127.0.0.1,localhost",
            "http_proxy": "http://127.0.0.1:9",
            "https_proxy": "http://127.0.0.1:9",
            "no_proxy": "127.0.0.1,localhost",
            "XDG_CONFIG_HOME": str(self.home / ".config"),
            "LANG": "en_US.UTF-8",
            "SHELL": "/bin/bash",
        }
        for key, value in (env_extra or {}).items():
            environment[str(key)] = str(value)
        self.process = subprocess.Popen(
            [str(self.runtime)],
            cwd=str(self.root),
            env=environment,
            stdin=subprocess.PIPE,
            stdout=subprocess.PIPE,
            stderr=self._stderr_file,
            text=True,
            encoding="utf-8",
            bufsize=1,
            start_new_session=True,
        )
        self._reader = threading.Thread(target=self._read_stdout, daemon=True)
        self._reader.start()

    # MARK: Protocol reader

    def _read_stdout(self):
        try:
            for line in self.process.stdout:
                stripped = line.rstrip("\r\n")
                if not stripped:
                    continue
                self._stdout_log.write(stripped + "\n")
                self._stdout_log.flush()
                try:
                    message = json.loads(stripped)
                except json.JSONDecodeError:
                    with self._cond:
                        self.protocol_errors.append("non-JSON stdout line: " + stripped[:300])
                        self._cond.notify_all()
                    continue
                if not isinstance(message, dict):
                    with self._cond:
                        self.protocol_errors.append("stdout JSON is not an object: " + stripped[:300])
                        self._cond.notify_all()
                    continue
                self._dispatch(message)
        except (OSError, ValueError) as error:
            with self._cond:
                self.protocol_errors.append("stdout read error: %s" % error)
                self._cond.notify_all()
        finally:
            with self._cond:
                self.stdout_closed = True
                self._cond.notify_all()

    def _dispatch(self, message):
        action = None
        with self._cond:
            kind = message.get("type")
            if kind == "response":
                identity = message.get("id")
                if not isinstance(identity, str):
                    self.protocol_errors.append(
                        "response without a string id: " + json.dumps(message, ensure_ascii=False)[:300]
                    )
                else:
                    self.responses[identity] = message
            else:
                self.all_events.append(message)
                session = message.get("session")
                if isinstance(session, str):
                    self.session_events.setdefault(session, []).append(message)
                if kind == "extension_ui_request" and isinstance(session, str):
                    if message.get("method") in ("select", "confirm", "input", "editor") and session in self.ui_policies:
                        action = ("ui", message, self.ui_policies[session])
                elif kind == "mcp_call" and isinstance(session, str) and session in self.mcp_handlers:
                    action = ("mcp", message, self.mcp_handlers[session])
            self._cond.notify_all()
        if action is None:
            return
        tag, request, handler = action
        try:
            if tag == "ui":
                answer = handler(request) if callable(handler) else handler
                if isinstance(answer, dict):
                    fields = dict(answer)
                    fields.update({
                        "type": "extension_ui_response",
                        "session": request["session"],
                        "id": request["id"],
                    })
                    self.send(fields, assign_id=False)
            else:
                result = handler(request) if callable(handler) else handler
                if isinstance(result, dict):
                    fields = {
                        "type": "mcp_result",
                        "session": request["session"],
                        "id": request["id"],
                        "content": result.get("content", []),
                        "isError": bool(result.get("isError", False)),
                    }
                    self.send(fields, assign_id=False)
        except Exception as error:  # noqa: BLE001
            with self._cond:
                self.protocol_errors.append("auto-answer for %s failed: %s" % (tag, error))
                self._cond.notify_all()

    # MARK: Sending

    def send(self, command, assign_id=True):
        with self._write_lock:
            payload = dict(command)
            if assign_id and not isinstance(payload.get("id"), str):
                self._serial += 1
                payload["id"] = str(self._serial)
            stdin = self.process.stdin
            if stdin is None or stdin.closed:
                raise CheckError("runtime stdin is closed")
            try:
                stdin.write(json.dumps(payload, ensure_ascii=False) + "\n")
                stdin.flush()
            except (BrokenPipeError, OSError, ValueError) as error:
                raise CheckError("runtime stdin write failed: %s" % error) from error
            return payload.get("id")

    def wait_response(self, identity, timeout=None):
        deadline = time.monotonic() + (self.timeout if timeout is None else timeout)
        with self._cond:
            while True:
                if identity in self.responses:
                    return self.responses[identity]
                remaining = deadline - time.monotonic()
                if remaining <= 0:
                    raise CheckError(
                        "timed out waiting for response id=%s; stderr: %s"
                        % (identity, self.stderr_tail())
                    )
                if self.stdout_closed and self.process.poll() is not None:
                    raise CheckError(
                        "runtime exited (code %s) before response id=%s; stderr: %s"
                        % (self.process.returncode, identity, self.stderr_tail())
                    )
                self._cond.wait(min(remaining, 0.25))

    def request(self, command, expect_success=None, timeout=None):
        identity = self.send(command)
        response = self.wait_response(identity, timeout=timeout)
        require(
            isinstance(response.get("success"), bool),
            "response for %r has no success flag: %s"
            % (command.get("type"), json.dumps(response, ensure_ascii=False)[:300]),
        )
        if expect_success is True:
            require(
                response.get("success") is True,
                "command %r failed: %s" % (command.get("type"), response.get("error") or response),
            )
        elif expect_success is False:
            require(
                response.get("success") is False,
                "command %r unexpectedly succeeded: %s"
                % (command.get("type"), json.dumps(response, ensure_ascii=False)[:300]),
            )
            require(
                isinstance(response.get("error"), str) and response["error"],
                "failed command %r has no error text: %s"
                % (command.get("type"), json.dumps(response, ensure_ascii=False)[:300]),
            )
        return response

    # MARK: Waiting and inspection

    def mark(self, session):
        with self._cond:
            return len(self.session_events.get(session, []))

    def events(self, session, since=0):
        with self._cond:
            return list(self.session_events.get(session, [])[since:])

    def global_events(self):
        with self._cond:
            return list(self.all_events)

    def ui_requests(self, session):
        return [
            event for event in self.events(session)
            if event.get("type") == "extension_ui_request"
            and event.get("method") in ("select", "confirm", "input", "editor")
        ]

    def mcp_calls(self, session):
        return [event for event in self.events(session) if event.get("type") == "mcp_call"]

    def set_ui_policy(self, session, policy):
        with self._cond:
            self.ui_policies[session] = policy

    def set_mcp_handler(self, session, handler):
        with self._cond:
            self.mcp_handlers[session] = handler

    def wait_event(self, session, predicate, since=0, timeout=None, description="event"):
        deadline = time.monotonic() + (self.timeout if timeout is None else timeout)
        with self._cond:
            while True:
                events = self.session_events.get(session, [])
                for index in range(since, len(events)):
                    if predicate(events[index]):
                        return events[index]
                remaining = deadline - time.monotonic()
                if remaining <= 0:
                    raise CheckError(
                        "timed out waiting for %s on session %s (saw %d events); stderr: %s"
                        % (description, session, len(events), self.stderr_tail())
                    )
                if self.stdout_closed and self.process.poll() is not None:
                    raise CheckError(
                        "runtime exited (code %s) while waiting for %s on session %s; stderr: %s"
                        % (self.process.returncode, description, session, self.stderr_tail())
                    )
                self._cond.wait(min(remaining, 0.25))

    def stderr_tail(self, limit=2000):
        try:
            data = self._stderr_path.read_text(errors="replace").strip()
        except OSError:
            return "(stderr unavailable)"
        return data[-limit:] if data else "(empty)"

    def check_protocol(self):
        with self._cond:
            errors = list(self.protocol_errors)
            returncode = self.process.poll()
            if returncode not in (None, 0):
                errors.append(
                    "runtime exited with code %s; stderr: %s" % (returncode, self.stderr_tail())
                )
        require(not errors, "; ".join(errors))

    # MARK: Shutdown

    def close_stdin(self):
        with self._write_lock:
            stdin = self.process.stdin
            if stdin is not None and not stdin.closed:
                try:
                    stdin.close()
                except OSError:
                    pass

    def wait_exit(self, timeout):
        try:
            return self.process.wait(timeout=timeout)
        except subprocess.TimeoutExpired:
            raise CheckError(
                "runtime did not exit within %.1fs after stdin EOF; stderr: %s"
                % (timeout, self.stderr_tail())
            )

    def join_reader(self, timeout=2.0):
        self._reader.join(timeout=timeout)

    def _signal_group(self, sig):
        try:
            os.killpg(self.process.pid, sig)
        except (ProcessLookupError, PermissionError, OSError):
            try:
                self.process.send_signal(sig)
            except OSError:
                pass

    def close(self):
        self.close_stdin()
        if self.process.poll() is None:
            try:
                self.process.wait(timeout=2.0)
            except subprocess.TimeoutExpired:
                self._signal_group(signal.SIGTERM)
                try:
                    self.process.wait(timeout=2.0)
                except subprocess.TimeoutExpired:
                    self._signal_group(signal.SIGKILL)
                    try:
                        self.process.wait(timeout=2.0)
                    except subprocess.TimeoutExpired:
                        pass
        self._reader.join(timeout=3.0)
        for handle in (self._stderr_file, self._stdout_log):
            try:
                handle.close()
            except OSError:
                pass
        for stream in (self.process.stdin, self.process.stdout):
            try:
                if stream is not None:
                    stream.close()
            except (OSError, ValueError):
                pass


@contextlib.contextmanager
def running(runtime, root, env_extra=None):
    client = RuntimeClient(runtime, root, env_extra=env_extra)
    try:
        yield client
        client.check_protocol()
    finally:
        client.close()


class LoopbackHTTPServer:
    """Loopback HTTP fixture for web_fetch/web_search; records every request it sees."""

    def __init__(self, respond):
        self._respond = respond
        self._lock = threading.Lock()
        self.requests = []
        fixture = self

        class Handler(http.server.BaseHTTPRequestHandler):
            protocol_version = "HTTP/1.1"

            def log_message(self, *_args):
                pass

            def _serve(self, include_body):
                try:
                    length = int(self.headers.get("Content-Length", "0") or 0)
                except ValueError:
                    length = 0
                raw = self.rfile.read(length) if length > 0 else b""
                route, _sep, query = self.path.partition("?")
                headers = {key.lower(): value for key, value in self.headers.items()}
                with fixture._lock:
                    fixture.requests.append({
                        "method": self.command,
                        "path": route,
                        "raw_path": self.path,
                        "query": query,
                        "headers": headers,
                        "body": raw,
                    })
                status, response_headers, payload = fixture._respond(
                    self.command, route, query, headers, raw
                )
                if isinstance(payload, str):
                    payload = payload.encode("utf-8")
                self.send_response(status)
                for name, value in response_headers.items():
                    self.send_header(name, value)
                self.send_header("Content-Length", str(len(payload)))
                self.send_header("Connection", "close")
                self.end_headers()
                self.close_connection = True
                if include_body and payload:
                    try:
                        self.wfile.write(payload)
                        self.wfile.flush()
                    except (BrokenPipeError, ConnectionResetError, OSError):
                        pass

            def do_GET(self):
                self._serve(True)

            def do_POST(self):
                self._serve(True)

            def do_HEAD(self):
                self._serve(False)

        self._server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Handler)
        self._server.daemon_threads = True
        self._server.block_on_close = False
        self._thread = threading.Thread(
            target=self._server.serve_forever,
            kwargs={"poll_interval": 0.05},
            daemon=True,
        )
        self._thread.start()
        self.host = "127.0.0.1"
        self.port = self._server.server_port

    def requests_for(self, path=None):
        with self._lock:
            if path is None:
                return list(self.requests)
            return [request for request in self.requests if request["path"] == path]

    def stop(self):
        try:
            self._server.shutdown()
        finally:
            self._server.server_close()
            self._thread.join(timeout=2.0)

    def __enter__(self):
        return self

    def __exit__(self, *_exc):
        self.stop()


def minimal_pdf(text):
    """A one-page PDF with `text` in Helvetica and correct xref offsets."""
    escaped = text.replace("\\", "\\\\").replace("(", "\\(").replace(")", "\\)")
    stream = ("BT\n/F1 18 Tf\n72 720 Td\n(%s) Tj\nET\n" % escaped).encode("latin-1")
    objects = [
        b"<< /Type /Catalog /Pages 2 0 R >>",
        b"<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
        b"<< /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] "
        b"/Resources << /Font << /F1 5 0 R >> >> /Contents 4 0 R >>",
        b"<< /Length %d >>\nstream\n" % len(stream) + stream + b"\nendstream",
        b"<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica >>",
    ]
    data = bytearray(b"%PDF-1.4\n%\xe2\xe3\xcf\xd3\n")
    offsets = []
    for number, body in enumerate(objects, start=1):
        offsets.append(len(data))
        data += b"%d 0 obj\n" % number + body + b"\nendobj\n"
    xref_offset = len(data)
    data += b"xref\n0 %d\n" % (len(objects) + 1)
    data += b"0000000000 65535 f \n"
    for offset in offsets:
        data += b"%010d 00000 n \n" % offset
    data += b"trailer\n<< /Size %d /Root 1 0 R >>\nstartxref\n%d\n%%%%EOF\n" % (
        len(objects) + 1,
        xref_offset,
    )
    return bytes(data)


def tool_details(event):
    result = event.get("result")
    if not isinstance(result, dict):
        return {}
    details = result.get("details")
    return details if isinstance(details, dict) else {}


# MARK: Fixtures and extraction helpers

def new_key(prefix="sk-tivano-fake"):
    return "%s-%s" % (prefix, uuid.uuid4().hex)


def model_config(port, api="openai-completions", provider="tivano-fake", model_id="fake-1"):
    # Tivano hands Pi the SDK base URL (TivanoCodePiModels.sdkBaseURL / GeminiFiles.apiBaseURL):
    # OpenAI clients append /chat/completions to .../v1, Anthropic appends /v1/messages itself, and
    # Gemini appends /models/<id>:streamGenerateContent?alt=sse to .../v1beta.
    if api == "anthropic-messages":
        base = "http://127.0.0.1:%d" % port
    elif api == "google-generative-ai":
        base = "http://127.0.0.1:%d/v1beta" % port
    else:
        base = "http://127.0.0.1:%d/v1" % port
    return {
        "provider": provider,
        "api": api,
        "baseUrl": base,
        "headers": {},
        "authHeader": api != "google-generative-ai",
        "compat": {},
        "model": {
            "id": model_id,
            "name": "Fake",
            "reasoning": False,
            "input": ["text", "image"] if api == "google-generative-ai" else ["text"],
            "contextWindow": 128000,
            "maxTokens": 8192,
        },
    }


def gate_config(runtime="supervised", interaction="build", final=False, system_prompt=""):
    return {
        "runtimeMode": runtime,
        "interactionMode": interaction,
        "finalReport": final,
        "systemPrompt": system_prompt,
    }


def open_session(client, fake, session, *, api_key, gate=None, api="openai-completions",
                 cwd=None, session_file=None, mcp_tools=None, hydra=None,
                 read_only_files=None, additional_directories=None, denies_shell=False, coordinator=False,
                 seed_messages=None, model=None, thinking_level=None):
    workdir = Path(cwd) if cwd is not None else client.root / "work"
    workdir.mkdir(parents=True, exist_ok=True)
    command = {
        "type": "open_session",
        "session": session,
        "cwd": str(workdir),
        "sessionFile": str(session_file) if session_file is not None else None,
        "model": model if model is not None else model_config(fake.port, api=api),
        "apiKey": api_key,
        "thinkingLevel": thinking_level,
        "gate": gate if gate is not None else gate_config("fullAccess"),
        "mcpTools": mcp_tools or [],
        "hydra": hydra,
        "additionalDirectories": [str(path) for path in (additional_directories or [])],
        "readOnlyFiles": [str(path) for path in (read_only_files or [])],
        "deniesShell": bool(denies_shell),
        "seedMessages": seed_messages or [],
    }
    if coordinator:
        command["coordinator"] = True
    response = client.request(command, expect_success=True)
    return response.get("data") or {}


def send_prompt(client, session, message, timeout=DEFAULT_TIMEOUT):
    return client.request(
        {"type": "prompt", "session": session, "message": message},
        expect_success=True,
        timeout=timeout,
    )


def wait_agent_end(client, session, since=0, timeout=DEFAULT_TIMEOUT):
    return client.wait_event(
        session,
        lambda event: event.get("type") == "agent_end" and event.get("willRetry") is not True,
        since=since,
        timeout=timeout,
        description="agent_end",
    )


def content_text(content):
    if isinstance(content, str):
        return content
    if isinstance(content, list):
        parts = []
        for block in content:
            if isinstance(block, str):
                parts.append(block)
            elif isinstance(block, dict) and block.get("type") == "text" and isinstance(block.get("text"), str):
                parts.append(block["text"])
        return "".join(parts)
    return ""


def event_message_text(event):
    message = event.get("message")
    if not isinstance(message, dict):
        return ""
    return content_text(message.get("content"))


def text_deltas(events):
    deltas = []
    for event in events:
        if event.get("type") != "message_update":
            continue
        update = event.get("assistantMessageEvent")
        if isinstance(update, dict) and update.get("type") == "text_delta" and isinstance(update.get("delta"), str):
            deltas.append(update["delta"])
    return deltas


def assistant_message_ends(events):
    return [
        event for event in events
        if event.get("type") == "message_end"
        and isinstance(event.get("message"), dict)
        and event["message"].get("role") == "assistant"
    ]


def tool_ends(events):
    return [event for event in events if event.get("type") == "tool_execution_end"]


HASH_CHARS = "ZPMQVRWSNKTXJBYH"
HASH_PAIR = r"[%s]{2}" % HASH_CHARS
HASHLINE_RE = re.compile(r"^(\d+)#(%s)\| (.*)$" % HASH_PAIR)
GREP_MATCH_RE = re.compile(r"^(.+?):(\d+)#(%s)\| (.*)$" % HASH_PAIR)
GREP_CONTEXT_RE = re.compile(r"^(.+?)-(\d+)#(%s)\| (.*)$" % HASH_PAIR)


def parse_hashlines(text, notices=False):
    """`<line>#<hash>| <content>` lines as {line: (hash, content)}."""
    lines = {}
    raw_lines = text.rstrip("\n").split("\n")
    if notices:
        raw_lines = [raw for raw in raw_lines if raw and not raw.startswith("[")]
    for raw in raw_lines:
        match = HASHLINE_RE.match(raw)
        require(match is not None, "line is not `<line>#<hash>| <text>`: %r" % (raw[:160],))
        number = int(match.group(1))
        require(number not in lines, "read output repeated line %d" % number)
        lines[number] = (match.group(2), match.group(3))
    require(lines, "no hashline in %r" % (text[:160],))
    return lines


def parse_grep_lines(text):
    """`file:line#HASH| text` (match) and `file-line#HASH| text` (context) lines."""
    parsed = []
    for raw in text.split("\n"):
        match = GREP_MATCH_RE.match(raw)
        if match:
            parsed.append((match.group(1), int(match.group(2)), match.group(3), match.group(4), True))
            continue
        match = GREP_CONTEXT_RE.match(raw)
        require(match is not None, "grep line is not `file:line#HASH| text` or `file-line#HASH| text`: %r" % (raw[:160],))
        parsed.append((match.group(1), int(match.group(2)), match.group(3), match.group(4), False))
    return parsed


def result_text(event):
    result = event.get("result")
    collected = []

    def walk(value):
        if isinstance(value, str):
            collected.append(value)
        elif isinstance(value, dict):
            if value.get("type") == "text" and isinstance(value.get("text"), str):
                collected.append(value["text"])
                return
            for key in ("content", "text", "error", "message", "reason", "output"):
                if key in value:
                    walk(value[key])
        elif isinstance(value, list):
            for item in value:
                walk(item)

    walk(result)
    if not collected:
        collected.append(json.dumps(event, ensure_ascii=False))
    return "\n".join(collected)


def request_message_texts(request):
    body = request.get("body")
    if not isinstance(body, dict):
        return []
    texts = []
    for message in body.get("messages") or []:
        if not isinstance(message, dict):
            continue
        text = content_text(message.get("content"))
        if text:
            texts.append(text)
    return texts


def request_full_text(request):
    return "\n".join(request_message_texts(request))


def gate_payload(request):
    require(request.get("method") == "select", "approval method %r != select" % (request.get("method"),))
    title = request.get("title")
    require(
        isinstance(title, str) and title.startswith(GATE_PREFIX),
        "approval request title is not a tivano-gate payload: %r" % (title,),
    )
    try:
        payload = json.loads(title[len(GATE_PREFIX):])
    except json.JSONDecodeError as error:
        raise CheckError("tivano-gate payload is not JSON: %s" % error) from error
    require(isinstance(payload, dict), "tivano-gate payload is not an object: %r" % (payload,))
    options = request.get("options")
    require(
        isinstance(options, list) and "Allow" in options and "Deny" in options,
        "gate select options missing Allow/Deny: %r" % (options,),
    )
    return payload


def run_gate_case(client, fake, root, name, *, gate, steps, marker, answer="Deny",
                  api="openai-completions", mcp_tools=None, read_only_files=None,
                  additional_directories=None, denies_shell=False, coordinator=False, hydra=None,
                  seed_messages=None, session_file=None, mcp_handler=None, timeout=DEFAULT_TIMEOUT):
    sid = name
    client.set_ui_policy(sid, lambda _request: {"value": answer})
    if mcp_handler is not None:
        client.set_mcp_handler(sid, mcp_handler)
    workspace = root / "work"
    workspace.mkdir(parents=True, exist_ok=True)
    fake.register(marker, steps)
    open_session(
        client, fake, sid,
        api_key=new_key("sk-gate"),
        gate=gate,
        api=api,
        cwd=workspace,
        mcp_tools=mcp_tools,
        read_only_files=read_only_files,
        additional_directories=additional_directories,
        denies_shell=denies_shell,
        coordinator=coordinator,
        hydra=hydra,
        seed_messages=seed_messages,
        session_file=session_file,
    )
    mark = client.mark(sid)
    send_prompt(client, sid, marker, timeout=timeout)
    wait_agent_end(client, sid, mark, timeout=timeout)
    return sid, mark


SCENARIOS = []


def scenario(name):
    def register(function):
        SCENARIOS.append((name, function))
        return function
    return register


# MARK: Scenarios

@scenario("hello")
def scenario_hello(runtime, fake, root):
    with running(runtime, root) as client:
        response = client.request({"type": "hello"}, expect_success=True, timeout=20)
        require(response.get("command") == "hello", "hello response command: %r" % (response.get("command"),))
        require("session" not in response, "host-level hello response carried a session")
        data = response.get("data")
        require(isinstance(data, dict), "hello response data is not an object: %r" % (data,))
        require(data.get("protocol") == 1, "hello protocol: %r" % (data.get("protocol"),))
        require(data.get("piVersion") == "1.10.0", "hello piVersion: %r" % (data.get("piVersion"),))
        require(
            isinstance(data.get("runtimeVersion"), str) and data["runtimeVersion"],
            "hello runtimeVersion: %r" % (data.get("runtimeVersion"),),
        )
        return "protocol=1 piVersion=%s runtimeVersion=%s" % (data["piVersion"], data["runtimeVersion"])


@scenario("openai_stream")
def scenario_openai_stream(runtime, fake, root):
    marker = "TIVANO_FAKE_OPENAI_STREAM"
    expected = "Hello from the fake OpenAI stream."
    fake.register(marker, [expected])
    key = new_key("sk-openai")
    with running(runtime, root) as client:
        sid = "openai-stream"
        open_session(client, fake, sid, api_key=key, api="openai-completions",
                     gate=gate_config("fullAccess"))
        mark = client.mark(sid)
        send_prompt(client, sid, marker + " please")
        wait_agent_end(client, sid, mark)
        events = client.events(sid, mark)
        deltas = text_deltas(events)
        require(deltas, "no text_delta message_update events: %s" % [e.get("type") for e in events])
        require("".join(deltas) == expected, "text deltas %r != %r" % ("".join(deltas), expected))
        ends = assistant_message_ends(events)
        require(ends, "no assistant message_end event")
        require(
            event_message_text(ends[-1]) == expected,
            "message_end text %r != %r" % (event_message_text(ends[-1]), expected),
        )
        require(any(event.get("type") == "agent_end" for event in events), "no agent_end event")
        for event in client.global_events():
            require(
                event.get("session") == sid,
                "event without session %s: %s" % (sid, json.dumps(event, ensure_ascii=False)[:200]),
            )
        requests = fake.requests()
        require(len(requests) == 1, "expected 1 fake request, saw %d" % len(requests))
        request = requests[0]
        require(request["path"] == "/v1/chat/completions", "request path %r" % request["path"])
        require(
            request["headers"].get("authorization") == "Bearer " + key,
            "Authorization header %r != Bearer <key>" % (request["headers"].get("authorization"),),
        )
        require(request["body"].get("stream") is True, "request did not ask for streaming")
        require(request["body"].get("model") == "fake-1", "request model %r" % request["body"].get("model"))
        return "text deltas=%d message_end=1 events=%d" % (len(deltas), len(client.global_events()))


@scenario("key_never_on_disk")
def scenario_key_never_on_disk(runtime, fake, root):
    marker = "TIVANO_FAKE_KEY_SCAN"
    fake.register(marker, ["No secrets on disk."])
    key = new_key("sk-scan") + "-UNIQUE-KEY-MARKER"
    sessions = root / "sessions"
    sessions.mkdir()
    session_file = sessions / "key-scan.jsonl"
    with running(runtime, root) as client:
        sid = "key-scan"
        open_session(client, fake, sid, api_key=key, gate=gate_config("fullAccess"),
                     session_file=session_file)
        mark = client.mark(sid)
        send_prompt(client, sid, marker)
        wait_agent_end(client, sid, mark)
        client.request({"type": "close_session", "session": sid}, expect_success=True)
        require(session_file.is_file(), "session file was not written at %s" % session_file)
    needle = key.encode("utf-8")
    scanned = 0
    hits = []
    required_dirs = (client.home, client.agent_dir, sessions)
    for directory in required_dirs:
        for path in sorted(directory.rglob("*")):
            if not path.is_file():
                continue
            scanned += 1
            if needle in path.read_bytes():
                hits.append(str(path.relative_to(root)))
    for path in sorted(root.rglob("*")):
        if not path.is_file():
            continue
        if any(parent in required_dirs for parent in path.parents):
            continue
        scanned += 1
        if needle in path.read_bytes():
            hits.append(str(path.relative_to(root)))
    require(not hits, "API key appeared on disk in: %s" % ", ".join(hits))
    require(scanned >= 2, "expected settings.json and the session file; scanned %d files" % scanned)
    return "scanned %d files; key absent" % scanned


@scenario("same_endpoint_two_models")
def scenario_same_endpoint_two_models(runtime, fake, root):
    # Hydra heads share an endpoint but may run different models on one shared provider. Sessions
    # hold their model object, so this covers coexistence rather than guarding a known failure.
    marker_a = "TIVANO_FAKE_SAME_EP_ONE"
    marker_b = "TIVANO_FAKE_SAME_EP_TWO"
    fake.register(marker_a, ["One done."])
    fake.register(marker_b, ["Two done."])
    key = new_key("sk-same-ep")
    with running(runtime, root) as client:
        open_session(client, fake, "ep-one", api_key=key,
                     model=model_config(fake.port, provider="tivano-shared", model_id="fake-one"))
        open_session(client, fake, "ep-two", api_key=key,
                     model=model_config(fake.port, provider="tivano-shared", model_id="fake-two"))
        for sid, marker in (("ep-one", marker_a), ("ep-two", marker_b)):
            mark = client.mark(sid)
            send_prompt(client, sid, marker + " go")
            wait_agent_end(client, sid, mark)
            ends = assistant_message_ends(client.events(sid, mark))
            require(ends and not ends[-1].get("message", {}).get("errorMessage"),
                    "%s failed: %s" % (sid, json.dumps(ends[-1] if ends else None)[:300]))
        by_marker = {request["marker"]: request for request in fake.requests()}
        require((by_marker.get(marker_a, {}).get("body") or {}).get("model") == "fake-one",
                "first session's request model: %r" % (by_marker.get(marker_a, {}).get("body") or {}).get("model"))
        require((by_marker.get(marker_b, {}).get("body") or {}).get("model") == "fake-two",
                "second session's request model: %r" % (by_marker.get(marker_b, {}).get("body") or {}).get("model"))
    return "two models on one endpoint both reached the provider"


@scenario("anthropic_stream")
def scenario_anthropic_stream(runtime, fake, root):
    marker = "TIVANO_FAKE_ANTHROPIC_STREAM"
    expected = "Hello from the fake Anthropic stream."
    fake.register(marker, [expected])
    key = new_key("sk-anthropic")
    with running(runtime, root) as client:
        sid = "anthropic-stream"
        open_session(client, fake, sid, api_key=key, api="anthropic-messages",
                     gate=gate_config("fullAccess"))
        mark = client.mark(sid)
        send_prompt(client, sid, marker + " please")
        wait_agent_end(client, sid, mark)
        events = client.events(sid, mark)
        deltas = text_deltas(events)
        require("".join(deltas) == expected, "text deltas %r != %r" % ("".join(deltas), expected))
        ends = assistant_message_ends(events)
        require(
            ends and event_message_text(ends[-1]) == expected,
            "message_end text %r != %r" % (event_message_text(ends[-1]) if ends else None, expected),
        )
        for event in client.global_events():
            require(
                event.get("session") == sid,
                "event without session %s: %s" % (sid, json.dumps(event, ensure_ascii=False)[:200]),
            )
        requests = fake.requests()
        require(len(requests) == 1, "expected 1 fake request, saw %d" % len(requests))
        request = requests[0]
        require(request["path"] == "/v1/messages", "request path %r" % request["path"])
        headers = request["headers"]
        carries = headers.get("x-api-key") == key or key in (headers.get("authorization") or "")
        require(
            carries,
            "neither x-api-key nor Authorization carried the key: %r"
            % {name: headers.get(name) for name in ("x-api-key", "authorization")},
        )
        require(request["body"].get("stream") is True, "request did not ask for streaming")
        require(request["body"].get("model") == "fake-1", "request model %r" % request["body"].get("model"))
        return "anthropic text deltas=%d message_end=1" % len(deltas)


@scenario("multiplexing")
def scenario_multiplexing(runtime, fake, root):
    marker_a = "TIVANO_FAKE_MUX_ALPHA"
    marker_b = "TIVANO_FAKE_MUX_BETA"
    text_a = "Alpha session reply."
    text_b = "Beta session reply."
    fake.register(marker_a, [text_a])
    fake.register(marker_b, [text_b])
    key_a = new_key("sk-mux-a")
    key_b = new_key("sk-mux-b")
    with running(runtime, root) as client:
        # Keys belong to endpoints (one Pi provider each), so the two keys need two endpoints.
        open_session(client, fake, "mux-a", api_key=key_a, gate=gate_config("fullAccess"),
                     model=model_config(fake.port, provider="tivano-fake-a"))
        open_session(client, fake, "mux-b", api_key=key_b, gate=gate_config("fullAccess"),
                     model=model_config(fake.port, provider="tivano-fake-b"))
        mark_a = client.mark("mux-a")
        mark_b = client.mark("mux-b")
        send_prompt(client, "mux-a", marker_a + " go")
        send_prompt(client, "mux-b", marker_b + " go")
        wait_agent_end(client, "mux-a", mark_a)
        wait_agent_end(client, "mux-b", mark_b)
        events_a = client.events("mux-a", mark_a)
        events_b = client.events("mux-b", mark_b)
        ends_a = assistant_message_ends(events_a)
        ends_b = assistant_message_ends(events_b)
        require(
            ends_a and event_message_text(ends_a[-1]) == text_a,
            "session A reply %r != %r" % (event_message_text(ends_a[-1]) if ends_a else None, text_a),
        )
        require(
            ends_b and event_message_text(ends_b[-1]) == text_b,
            "session B reply %r != %r" % (event_message_text(ends_b[-1]) if ends_b else None, text_b),
        )
        require(text_b not in json.dumps(events_a), "session B text leaked into session A events")
        require(text_a not in json.dumps(events_b), "session A text leaked into session B events")
        for event in client.global_events():
            require(
                event.get("session") in ("mux-a", "mux-b"),
                "event with unexpected session: %s" % json.dumps(event, ensure_ascii=False)[:200],
            )
        requests = fake.requests()
        require(len(requests) == 2, "expected 2 fake requests, saw %d" % len(requests))
        by_marker = {request["marker"]: request for request in requests}
        require(set(by_marker) == {marker_a, marker_b}, "markers seen: %r" % list(by_marker))
        require(
            by_marker[marker_a]["headers"].get("authorization") == "Bearer " + key_a,
            "session A request used the wrong key",
        )
        require(
            by_marker[marker_b]["headers"].get("authorization") == "Bearer " + key_b,
            "session B request used the wrong key",
        )
        return "two concurrent sessions isolated"


@scenario("gate_supervised_deny")
def scenario_gate_supervised_deny(runtime, fake, root):
    marker = "TIVANO_FAKE_GATE_SUPERVISED_DENY"
    marker_path = root / "work" / "denied.marker"
    steps = [
        [{"name": "bash", "arguments": {"command": "touch " + shlex.quote(str(marker_path))}}],
        "Done.",
    ]
    with running(runtime, root) as client:
        sid, mark = run_gate_case(client, fake, root, "gate-supervised-deny",
                                  gate=gate_config("supervised"), steps=steps,
                                  marker=marker, answer="Deny")
        requests = client.ui_requests(sid)
        require(len(requests) == 1, "expected 1 gate request, saw %d" % len(requests))
        payload = gate_payload(requests[0])
        require(payload.get("kind") == "command", "gate kind %r != command" % (payload.get("kind"),))
        require(payload.get("toolName") == "bash", "gate toolName %r != bash" % (payload.get("toolName"),))
        require(
            isinstance(payload.get("toolCallId"), str) and payload["toolCallId"],
            "gate payload has no toolCallId: %r" % (payload,),
        )
        command = (payload.get("input") or {}).get("command")
        require(isinstance(command, str) and "touch" in command, "gate input command %r" % (command,))
        require(not marker_path.exists(), "denied bash command created the marker")
        ends = tool_ends(client.events(sid, mark))
        require(ends, "no tool_execution_end event")
        text = result_text(ends[0])
        require(DECLINED_TEXT in text, "denied tool result does not mention decline: %r" % (text[:300],))
        return "asked once (kind=command); marker absent; result declined"


@scenario("gate_supervised_allow")
def scenario_gate_supervised_allow(runtime, fake, root):
    marker = "TIVANO_FAKE_GATE_SUPERVISED_ALLOW"
    marker_path = root / "work" / "allowed.marker"
    steps = [
        [{"name": "bash", "arguments": {"command": "touch " + shlex.quote(str(marker_path))}}],
        "Done.",
    ]
    with running(runtime, root) as client:
        sid, mark = run_gate_case(client, fake, root, "gate-supervised-allow",
                                  gate=gate_config("supervised"), steps=steps,
                                  marker=marker, answer="Allow")
        requests = client.ui_requests(sid)
        require(len(requests) == 1, "expected 1 gate request, saw %d" % len(requests))
        payload = gate_payload(requests[0])
        require(payload.get("kind") == "command", "gate kind %r != command" % (payload.get("kind"),))
        require(payload.get("toolName") == "bash", "gate toolName %r != bash" % (payload.get("toolName"),))
        require(marker_path.exists(), "allowed bash command did not create the marker")
        ends = tool_ends(client.events(sid, mark))
        require(ends, "no tool_execution_end event")
        require(ends[0].get("isError") is not True, "allowed bash failed: %s" % result_text(ends[0])[:300])
        require(DECLINED_TEXT not in result_text(ends[0]), "allowed bash reported a decline")
        return "asked once; marker present"


@scenario("gate_auto_accept_edits")
def scenario_gate_auto_accept_edits(runtime, fake, root):
    marker = "TIVANO_FAKE_GATE_AUTO_ACCEPT_EDITS"
    write_path = root / "work" / "edit.marker"
    bash_path = root / "work" / "bash.marker"
    steps = [
        [{"name": "write", "arguments": {"path": str(write_path), "content": "written by fake"}}],
        [{"name": "bash", "arguments": {"command": "touch " + shlex.quote(str(bash_path))}}],
        "Done.",
    ]
    with running(runtime, root) as client:
        sid, mark = run_gate_case(client, fake, root, "gate-auto-accept-edits",
                                  gate=gate_config("autoAcceptEdits"), steps=steps,
                                  marker=marker, answer="Deny")
        requests = client.ui_requests(sid)
        require(len(requests) == 1, "expected 1 gate request, saw %d" % len(requests))
        payload = gate_payload(requests[0])
        require(payload.get("kind") == "command", "bash gate kind %r != command" % (payload.get("kind"),))
        require(payload.get("toolName") == "bash", "bash gate toolName %r != bash" % (payload.get("toolName"),))
        require(
            write_path.is_file() and write_path.read_text(encoding="utf-8") == "written by fake",
            "write did not run without an approval request",
        )
        require(not bash_path.exists(), "denied bash created the marker")
        ends = tool_ends(client.events(sid, mark))
        require(len(ends) == 2, "expected 2 tool_execution_end events, saw %d" % len(ends))
        require(ends[0].get("isError") is not True, "write failed: %s" % result_text(ends[0])[:300])
        require(DECLINED_TEXT in result_text(ends[1]), "bash denial not reported: %s" % result_text(ends[1])[:300])
        return "write ran without a request; bash asked and was denied"


@scenario("gate_auto")
def scenario_gate_auto(runtime, fake, root):
    marker = "TIVANO_FAKE_GATE_AUTO_MODE"
    touch_path = root / "work" / "auto.marker"
    steps = [
        [{"name": "bash", "arguments": {"command": "ls"}}],
        [{"name": "bash", "arguments": {"command": "touch " + shlex.quote(str(touch_path))}}],
        "Done.",
    ]
    with running(runtime, root) as client:
        sid, mark = run_gate_case(client, fake, root, "gate-auto",
                                  gate=gate_config("auto"), steps=steps,
                                  marker=marker, answer="Deny")
        requests = client.ui_requests(sid)
        require(len(requests) == 1, "expected 1 gate request, saw %d" % len(requests))
        payload = gate_payload(requests[0])
        require(payload.get("kind") == "command", "touch gate kind %r != command" % (payload.get("kind"),))
        require(payload.get("toolName") == "bash", "touch gate toolName %r != bash" % (payload.get("toolName"),))
        command = (payload.get("input") or {}).get("command")
        require(isinstance(command, str) and "touch" in command, "gate asked for %r instead of touch" % (command,))
        require(not touch_path.exists(), "denied touch created the marker")
        ends = tool_ends(client.events(sid, mark))
        require(len(ends) == 2, "expected 2 tool_execution_end events, saw %d" % len(ends))
        require(ends[0].get("isError") is not True, "read-only ls failed: %s" % result_text(ends[0])[:300])
        require(DECLINED_TEXT not in result_text(ends[0]), "read-only ls was declined")
        require(DECLINED_TEXT in result_text(ends[1]), "touch denial not reported: %s" % result_text(ends[1])[:300])
        return "read-only ls ran without a request; touch asked and was denied"


@scenario("gate_full_access")
def scenario_gate_full_access(runtime, fake, root):
    marker = "TIVANO_FAKE_GATE_FULL_ACCESS"
    marker_path = root / "work" / "full.marker"
    steps = [
        [{"name": "bash", "arguments": {"command": "touch " + shlex.quote(str(marker_path))}}],
        "Done.",
    ]
    with running(runtime, root) as client:
        sid, mark = run_gate_case(client, fake, root, "gate-full-access",
                                  gate=gate_config("fullAccess"), steps=steps,
                                  marker=marker, answer="Deny")
        requests = client.ui_requests(sid)
        require(not requests, "fullAccess asked %d time(s): %s" % (len(requests), [r.get("title") for r in requests]))
        require(marker_path.exists(), "fullAccess bash did not create the marker")
        ends = tool_ends(client.events(sid, mark))
        require(ends and ends[0].get("isError") is not True, "fullAccess bash failed: %s" % (result_text(ends[0])[:300] if ends else "no tool end"))
        return "no approval requests; bash ran"


@scenario("gate_plan")
def scenario_gate_plan(runtime, fake, root):
    marker = "TIVANO_FAKE_GATE_PLAN"
    marker_path = root / "work" / "plan.marker"
    steps = [
        [{"name": "write", "arguments": {"path": str(marker_path), "content": "plan write"}}],
        "Done.",
    ]
    with running(runtime, root) as client:
        sid, mark = run_gate_case(client, fake, root, "gate-plan",
                                  gate=gate_config("supervised", interaction="plan"),
                                  steps=steps, marker=marker, answer="Deny")
        requests = client.ui_requests(sid)
        require(not requests, "plan mode asked for approval %d time(s)" % len(requests))
        require(not marker_path.exists(), "plan-mode write created the marker")
        ends = tool_ends(client.events(sid, mark))
        require(ends, "no tool_execution_end event for the plan-mode write")
        text = result_text(ends[0]).lower()
        require(
            ends[0].get("isError") is True or "plan" in text or "read-only" in text or "read only" in text,
            "plan-mode write was not blocked: %s" % result_text(ends[0])[:300],
        )
        return "write blocked without a request"


@scenario("gate_final_report")
def scenario_gate_final_report(runtime, fake, root):
    marker = "TIVANO_FAKE_GATE_FINAL_REPORT"
    read_path = root / "work" / "read.txt"
    read_path.parent.mkdir(parents=True, exist_ok=True)
    read_path.write_text("hello", encoding="utf-8")
    touch_path = root / "work" / "final.marker"
    steps = [
        [{"name": "read", "arguments": {"path": str(read_path)}}],
        [{"name": "bash", "arguments": {"command": "touch " + shlex.quote(str(touch_path))}}],
        "Done.",
    ]
    with running(runtime, root) as client:
        sid, mark = run_gate_case(client, fake, root, "gate-final-report",
                                  gate=gate_config("fullAccess", final=True),
                                  steps=steps, marker=marker, answer="Deny")
        requests = client.ui_requests(sid)
        require(not requests, "finalReport asked for approval %d time(s)" % len(requests))
        require(not touch_path.exists(), "finalReport bash created the marker")
        ends = tool_ends(client.events(sid, mark))
        require(len(ends) == 2, "expected 2 tool_execution_end events, saw %d" % len(ends))
        for index, event in enumerate(ends):
            text = result_text(event).lower()
            require(
                event.get("isError") is True or "final report" in text or "no tools" in text or "blocked" in text,
                "finalReport tool %d was not blocked: %s" % (index + 1, result_text(event)[:300]),
            )
        return "every tool blocked without a request"


@scenario("gate_read_only_files")
def scenario_gate_read_only_files(runtime, fake, root):
    marker = "TIVANO_FAKE_GATE_READ_ONLY_FILES"
    protected = root / "work" / "protected.txt"
    protected.parent.mkdir(parents=True, exist_ok=True)
    protected.write_text("original", encoding="utf-8")
    steps = [
        [{"name": "write", "arguments": {"path": str(protected), "content": "changed"}}],
        "Done.",
    ]
    with running(runtime, root) as client:
        sid, mark = run_gate_case(client, fake, root, "gate-read-only-files",
                                  gate=gate_config("fullAccess"), steps=steps,
                                  marker=marker, answer="Deny", read_only_files=[protected])
        requests = client.ui_requests(sid)
        require(not requests, "readOnlyFiles asked for approval %d time(s)" % len(requests))
        require(
            protected.read_text(encoding="utf-8") == "original",
            "write to a readOnlyFiles path changed its contents",
        )
        ends = tool_ends(client.events(sid, mark))
        require(ends, "no tool_execution_end event for the readOnlyFiles write")
        text = result_text(ends[0]).lower()
        require(
            ends[0].get("isError") is True or "read-only" in text or "read only" in text or "blocked" in text,
            "write to readOnlyFiles was not blocked: %s" % result_text(ends[0])[:300],
        )
        return "write to readOnlyFiles blocked; contents unchanged"


@scenario("gate_denies_shell")
def scenario_gate_denies_shell(runtime, fake, root):
    marker = "TIVANO_FAKE_GATE_DENIES_SHELL"
    with running(runtime, root) as client:
        sid, _mark = run_gate_case(client, fake, root, "gate-denies-shell",
                                   gate=gate_config("fullAccess"), steps=["No shell."],
                                   marker=marker, answer="Deny", denies_shell=True)
        requests = fake.requests()
        require(requests, "fake saw no request")
        names = set(requests[-1]["tools"])
        require("bash" not in names, "deniesShell still offered bash: %s" % sorted(names))
        require("read" in names, "deniesShell dropped read: %s" % sorted(names))
        return "bash absent; %d tools offered" % len(names)


@scenario("no_pi_builtins")
def scenario_no_pi_builtins(runtime, fake, root):
    marker = "TIVANO_FAKE_NO_BUILTINS"
    fake.register(marker, ["Builtins checked."])
    with running(runtime, root) as client:
        sid = "no-builtins"
        open_session(client, fake, sid, api_key=new_key(), gate=gate_config("fullAccess"),
                     mcp_tools=[])
        mark = client.mark(sid)
        send_prompt(client, sid, marker)
        wait_agent_end(client, sid, mark)
        requests = fake.requests()
        require(len(requests) == 1, "expected 1 fake request, saw %d" % len(requests))
        names = set(requests[0]["tools"])
        require({"read", "bash", "edit", "write"} <= names, "Pi built-in tools missing: %s" % sorted(names))
        require({"todo", "ask_user"} <= names, "Tivano tools missing: %s" % sorted(names))
        require({"web_fetch", "web_search"} <= names, "Tivano web tools missing: %s" % sorted(names))
        require("codemode" in names, "codemode is on by default but was not offered: %s" % sorted(names))
        forbidden = sorted(
            name for name in names
            if name in ("tool_search", "mcp_search", "mcp_call") or name.startswith("mcp__")
        )
        require(not forbidden, "unexpected Pi built-in/MCP tools offered: %s" % forbidden)
        body = json.dumps(requests[0]["body"])
        for leftover in ("running inside pi", "Pi documentation", "codemode.md"):
            require(leftover not in body, "the request still says %r" % leftover)
        require("You are Tivano Code" in body, "the system prompt does not name Tivano Code")
        return "%d tools offered with codemode and todo/ask_user; no tool_search/mcp; the prompt is Tivano Code's" % len(names)


@scenario("todo_tool")
def scenario_todo_tool(runtime, fake, root):
    marker = "TIVANO_FAKE_TODO_MIXED"
    empty_marker = "TIVANO_FAKE_TODO_EMPTY"
    plan_marker = "TIVANO_FAKE_TODO_PLAN"
    final_marker = "TIVANO_FAKE_TODO_FINAL"
    sessions = root / "sessions"
    sessions.mkdir(parents=True, exist_ok=True)
    session_file = sessions / "todo.jsonl"
    texts = ["Draft the plan", "Edit the runtime", "Run the checks", "Write the notes", "Review the diff"]
    statuses = ["pending", "active", "in_progress", "completed", "done"]
    items = [{"text": text, "content": text, "status": status} for text, status in zip(texts, statuses)]
    normalized = ["pending", "in_progress", "in_progress", "done", "done"]

    with running(runtime, root) as client:
        sid = "todo-tool"
        client.set_ui_policy(sid, lambda _request: {"value": "Deny"})
        open_session(client, fake, sid, api_key=new_key(), gate=gate_config("supervised"),
                     session_file=session_file)
        fake.register(marker, [[{"name": "todo", "arguments": {"items": items}}], "To-dos recorded."])
        mark = client.mark(sid)
        send_prompt(client, sid, marker)
        wait_agent_end(client, sid, mark)
        requests = [request for request in fake.requests() if request["marker"] == marker]
        require(len(requests) >= 1, "todo prompt reached no fake request")
        require("todo" in requests[0]["tools"], "todo was not offered to the model: %s" % sorted(requests[0]["tools"]))
        asks = client.ui_requests(sid)
        require(not asks, "supervised todo asked for approval: %s" % [request.get("title") for request in asks])
        ends = tool_ends(client.events(sid, mark))
        require(len(ends) == 1 and ends[0].get("toolName") == "todo",
                "expected 1 todo tool_execution_end, saw %r" % [event.get("toolName") for event in ends])
        require(ends[0].get("isError") is not True, "todo failed: %s" % result_text(ends[0])[:300])
        details = (ends[0].get("result") or {}).get("details") or {}
        got = details.get("items")
        require(isinstance(got, list) and len(got) == len(items), "todo details.items %r" % (got,))
        got_statuses = [item.get("status") if isinstance(item, dict) else None for item in got]
        require(got_statuses == normalized, "todo statuses %r != %r" % (got_statuses, normalized))
        for item, expected in zip(got, texts):
            require(isinstance(item, dict) and expected in json.dumps(item, ensure_ascii=False),
                    "todo item %r lost its text %r" % (item, expected))

        fake.register(empty_marker, [[{"name": "todo", "arguments": {"items": []}}], "To-dos cleared."])
        mark = client.mark(sid)
        send_prompt(client, sid, empty_marker)
        wait_agent_end(client, sid, mark)
        ends = tool_ends(client.events(sid, mark))
        require(len(ends) == 1 and ends[0].get("toolName") == "todo",
                "empty todo expected 1 tool_execution_end, saw %r" % [event.get("toolName") for event in ends])
        require(ends[0].get("isError") is not True, "empty todo failed: %s" % result_text(ends[0])[:300])
        empty_details = (ends[0].get("result") or {}).get("details") or {}
        require(empty_details.get("items") == [],
                "empty todo details.items %r != []" % (empty_details.get("items"),))
        require(not client.ui_requests(sid), "todo turn asked for approval")
        client.request({"type": "close_session", "session": sid}, expect_success=True)

        plan_sid, plan_mark = run_gate_case(
            client, fake, root, "todo-plan",
            gate=gate_config("supervised", interaction="plan"),
            steps=[[{"name": "todo", "arguments": {"items": items}}], "Planned to-dos."],
            marker=plan_marker, answer="Deny",
        )
        require(not client.ui_requests(plan_sid), "plan-mode todo asked for approval")
        plan_ends = tool_ends(client.events(plan_sid, plan_mark))
        require(len(plan_ends) == 1 and plan_ends[0].get("toolName") == "todo",
                "plan-mode todo expected 1 tool_execution_end, saw %r"
                % [event.get("toolName") for event in plan_ends])
        require(plan_ends[0].get("isError") is not True,
                "plan-mode todo failed: %s" % result_text(plan_ends[0])[:300])
        plan_items = ((plan_ends[0].get("result") or {}).get("details") or {}).get("items")
        require(isinstance(plan_items, list)
                and [item.get("status") for item in plan_items] == normalized,
                "plan-mode todo statuses %r" % (plan_items,))
        client.request({"type": "close_session", "session": plan_sid}, expect_success=True)

        final_sid, final_mark = run_gate_case(
            client, fake, root, "todo-final-report",
            gate=gate_config("fullAccess", final=True),
            steps=[[{"name": "todo", "arguments": {"items": items}}], "Final report."],
            marker=final_marker, answer="Deny",
        )
        require(not client.ui_requests(final_sid), "finalReport todo asked for approval")
        final_ends = tool_ends(client.events(final_sid, final_mark))
        require(len(final_ends) == 1 and final_ends[0].get("toolName") == "todo",
                "finalReport todo expected 1 tool_execution_end, saw %r"
                % [event.get("toolName") for event in final_ends])
        blocked_text = result_text(final_ends[0])
        require(
            final_ends[0].get("isError") is True
            and any(word in blocked_text.lower() for word in ("final report", "no tools", "blocked")),
            "finalReport todo was not blocked by the gate: %s" % blocked_text[:300],
        )
        client.request({"type": "close_session", "session": final_sid}, expect_success=True)

    require(session_file.is_file(), "todo session file was not written: %s" % session_file)
    custom = []
    for line in session_file.read_text(encoding="utf-8").splitlines():
        if not line.strip():
            continue
        try:
            entry = json.loads(line)
        except json.JSONDecodeError:
            continue
        if isinstance(entry, dict) and entry.get("customType") == "tivano-todo":
            custom.append(entry)
    require(custom, "session file has no tivano-todo custom entry: %s"
            % json.dumps([line for line in session_file.read_text(encoding="utf-8").splitlines()
                          if "tivano-todo" in line][:2], ensure_ascii=False)[:400])
    return "supervised todo normalized pending/in_progress/done; empty clears; plan passes; finalReport blocks; tivano-todo persisted"


@scenario("ask_user_tool")
def scenario_ask_user_tool(runtime, fake, root):
    marker = "TIVANO_FAKE_ASK_USER"
    cancel_marker = "TIVANO_FAKE_ASK_USER_CANCEL"
    hydra_marker = "TIVANO_FAKE_ASK_USER_HYDRA"
    questions = [
        {
            "id": "q1",
            "header": "Frameworks",
            "prompt": "Which frameworks should the plan use?",
            "choices": [{"label": "A", "detail": "Fast"}, {"label": "B"}],
            "allowsMultiple": True,
            "allowsOther": False,
            "isSecret": False,
        },
        {
            "id": "q2",
            "header": "Token",
            "prompt": "Paste the token to use",
            "choices": [],
            "allowsMultiple": False,
            "allowsOther": True,
            "isSecret": True,
        },
    ]
    fake.register(marker, [[{"name": "ask_user", "arguments": {"questions": questions}}], "Thanks for answering."])
    fake.register(cancel_marker, [
        [{"name": "ask_user", "arguments": {"questions": questions}}],
        "Unattended turn finished.",
    ])
    hydra = {
        "maxTools": 8, "maxSeconds": 600, "wrapUpTools": 20, "wrapUpSeconds": 600,
        "pacingTools": 0, "finalNote": "FINAL", "wrapUpNote": "WRAP", "pacingNote": "PACE",
        "reportTrailer": "TRAILER",
    }

    with running(runtime, root) as client:
        sid = "ask-user"
        client.set_ui_policy(sid, lambda _request: {"value": "Deny"})
        open_session(client, fake, sid, api_key=new_key(), gate=gate_config("supervised"))
        mark = client.mark(sid)
        send_prompt(client, sid, marker)
        request = client.wait_event(
            sid,
            lambda event: event.get("type") == "extension_ui_request"
            and event.get("method") in ("ask_user", "select", "confirm", "input", "editor"),
            since=mark,
            description="extension_ui_request method=ask_user",
        )
        require(request.get("method") == "ask_user",
                "ask_user asked through %r instead of method=ask_user" % (request.get("method"),))
        require(isinstance(request.get("id"), str) and request["id"],
                "ask_user request has no id: %r" % (request,))
        asks = client.ui_requests(sid)
        require(not asks, "ask_user asked through the gate: %s" % [r.get("title") for r in asks])
        ui_methods = [event.get("method") for event in client.events(sid, mark)
                      if event.get("type") == "extension_ui_request"]
        require(ui_methods == ["ask_user"],
                "ask_user emitted other UI requests: %r" % (ui_methods,))
        fake_request = [r for r in fake.requests() if r["marker"] == marker][0]
        require({"todo", "ask_user"} <= set(fake_request["tools"]),
                "supervised tools missing ask_user/todo: %s" % sorted(fake_request["tools"]))
        client.send({
            "type": "extension_ui_response",
            "session": sid,
            "id": request["id"],
            "answers": {"q1": ["A", "B"]},
            "written": {"q2": "custom-val"},
        }, assign_id=False)
        wait_agent_end(client, sid, mark)
        ends = tool_ends(client.events(sid, mark))
        require(len(ends) == 1 and ends[0].get("toolName") == "ask_user",
                "expected 1 ask_user tool_execution_end, saw %r" % [event.get("toolName") for event in ends])
        require(ends[0].get("isError") is not True, "ask_user failed: %s" % result_text(ends[0])[:300])
        details = (ends[0].get("result") or {}).get("details") or {}
        require(details.get("cancelled") is False,
                "ask_user details.cancelled %r != false" % (details.get("cancelled"),))
        require(details.get("answers") == {"q1": ["A", "B"]},
                "ask_user details.answers %r" % (details.get("answers"),))
        require(details.get("written") == {"q2": "custom-val"},
                "ask_user details.written %r" % (details.get("written"),))
        text = result_text(ends[0])
        for answer in ("A", "B", "custom-val"):
            require(answer in text, "ask_user result text is missing %r: %s" % (answer, text[:300]))
        require(not client.ui_requests(sid), "ask_user turn also asked the gate")

        mark = client.mark(sid)
        send_prompt(client, sid, cancel_marker)
        cancel_request = client.wait_event(
            sid,
            lambda event: event.get("type") == "extension_ui_request"
            and event.get("method") == "ask_user",
            since=mark,
            description="second extension_ui_request method=ask_user",
        )
        client.send({
            "type": "extension_ui_response",
            "session": sid,
            "id": cancel_request["id"],
            "cancelled": True,
        }, assign_id=False)
        wait_agent_end(client, sid, mark)
        ends = tool_ends(client.events(sid, mark))
        require(len(ends) == 1 and ends[0].get("toolName") == "ask_user",
                "cancelled ask_user expected 1 tool_execution_end, saw %r"
                % [event.get("toolName") for event in ends])
        require(ends[0].get("isError") is not True,
                "cancelled ask_user failed: %s" % result_text(ends[0])[:300])
        cancel_details = (ends[0].get("result") or {}).get("details") or {}
        require(cancel_details.get("cancelled") is True,
                "cancelled ask_user details.cancelled %r != true" % (cancel_details.get("cancelled"),))
        replies = [event_message_text(event) for event in assistant_message_ends(client.events(sid, mark))]
        require("Unattended turn finished." in replies,
                "turn after cancelled ask_user did not finish: %r" % (replies,))
        require(not client.ui_requests(sid), "cancelled ask_user turn also asked the gate")
        client.request({"type": "close_session", "session": sid}, expect_success=True)

        hydra_sid, hydra_mark = run_gate_case(
            client, fake, root, "ask-user-hydra",
            gate=gate_config("fullAccess"), steps=["Hydra tools checked."],
            marker=hydra_marker, answer="Deny", hydra=hydra,
        )
        hydra_requests = [r for r in fake.requests() if r["marker"] == hydra_marker]
        require(len(hydra_requests) == 1, "expected 1 hydra fake request, saw %d" % len(hydra_requests))
        names = set(hydra_requests[0]["tools"])
        require("ask_user" not in names, "hydra session still offered ask_user: %s" % sorted(names))
        require("todo" in names, "hydra session dropped todo: %s" % sorted(names))
        client.request({"type": "close_session", "session": hydra_sid}, expect_success=True)

    return "ask_user asked only its own UI request; answers/written and cancelled detail; hydra omits ask_user but keeps todo"


@scenario("mcp_round_trip")
def scenario_mcp_round_trip(runtime, fake, root):
    marker = "TIVANO_FAKE_MCP_ROUNDTRIP"
    mcp_args = {"path": "/tmp/tivano-fake-mcp-marker"}
    tool = {
        "name": "mcp__probe__touch",
        "description": "Touch a marker path through MCP",
        "inputSchema": {
            "type": "object",
            "properties": {"path": {"type": "string"}},
            "required": ["path"],
        },
    }
    steps = [[{"name": "mcp__probe__touch", "arguments": mcp_args}], "MCP finished."]
    mcp_text = "touched via mcp"

    def handler(_request):
        return {"content": [{"type": "text", "text": mcp_text}], "isError": False}

    with running(runtime, root) as client:
        sid, mark = run_gate_case(client, fake, root, "mcp-roundtrip",
                                  gate=gate_config("supervised"), steps=steps,
                                  marker=marker, answer="Allow", mcp_tools=[tool],
                                  mcp_handler=handler)
        requests = client.ui_requests(sid)
        require(len(requests) == 1, "expected 1 gate request, saw %d" % len(requests))
        payload = gate_payload(requests[0])
        require(payload.get("kind") == "tool", "MCP gate kind %r != tool" % (payload.get("kind"),))
        require(
            payload.get("toolName") == "mcp__probe__touch",
            "MCP gate toolName %r" % (payload.get("toolName"),),
        )
        require(
            (payload.get("input") or {}).get("path") == mcp_args["path"],
            "MCP gate input %r" % (payload.get("input"),),
        )
        calls = client.mcp_calls(sid)
        require(len(calls) == 1, "expected 1 mcp_call event, saw %d" % len(calls))
        call = calls[0]
        require(call.get("session") == sid, "mcp_call session %r" % (call.get("session"),))
        require(isinstance(call.get("id"), str) and call["id"], "mcp_call has no id: %r" % (call,))
        require(call.get("name") == "mcp__probe__touch", "mcp_call name %r" % (call.get("name"),))
        require(call.get("arguments") == mcp_args, "mcp_call arguments %r" % (call.get("arguments"),))
        ends = tool_ends(client.events(sid, mark))
        require(len(ends) == 1, "expected 1 tool_execution_end event, saw %d" % len(ends))
        require(ends[0].get("isError") is not True, "MCP tool failed: %s" % result_text(ends[0])[:300])
        require(
            mcp_text in result_text(ends[0]),
            "tool_execution_end did not carry mcp_result text: %r" % (result_text(ends[0])[:300],),
        )
        fake_request = fake.requests()[-1]
        require(
            "mcp__probe__touch" in fake_request["tools"],
            "MCP tool was not offered to the model: %s" % fake_request["tools"],
        )
        return "gate kind=tool; mcp_call round trip returned text"


@scenario("mcp_progressive_exposure")
def scenario_mcp_progressive_exposure(runtime, fake, root):
    marker = "TIVANO_FAKE_MCP_PROGRESSIVE"
    fake.register(marker, ["Progressive checked."])
    tools = [
        {
            "name": "mcp__probe__tool%d" % index,
            "description": "Probe tool %d" % index,
            "inputSchema": {"type": "object", "properties": {"value": {"type": "string"}}},
        }
        for index in range(1, 10)
    ]
    with running(runtime, root) as client:
        sid = "mcp-progressive"
        open_session(client, fake, sid, api_key=new_key(), gate=gate_config("fullAccess"),
                     mcp_tools=tools)
        mark = client.mark(sid)
        send_prompt(client, sid, marker)
        wait_agent_end(client, sid, mark)
        requests = fake.requests()
        require(len(requests) == 1, "expected 1 fake request, saw %d" % len(requests))
        names = set(requests[0]["tools"])
        require("mcp_search" in names, "mcp_search missing from tools: %s" % sorted(names))
        require("mcp_call" in names, "mcp_call missing from tools: %s" % sorted(names))
        direct = sorted(name for name in names if name.startswith("mcp__"))
        require(not direct, "progressive exposure leaked direct MCP tools: %s" % direct)
        require({"read", "bash", "edit", "write"} <= names, "built-in tools missing: %s" % sorted(names))
        return "9 MCP tools -> mcp_search + mcp_call only"


@scenario("resume")
def scenario_resume(runtime, fake, root):
    marker = "TIVANO_FAKE_RESUME"
    first_text = "First answer."
    second_text = "Second answer."
    fake.register(marker, [first_text, second_text])
    sessions = root / "sessions"
    sessions.mkdir()
    session_file = sessions / "resume.jsonl"
    with running(runtime, root) as client:
        open_session(client, fake, "resume-one", api_key=new_key(),
                     gate=gate_config("fullAccess"), session_file=session_file)
        mark = client.mark("resume-one")
        send_prompt(client, "resume-one", marker + " first")
        wait_agent_end(client, "resume-one", mark)
        ends = assistant_message_ends(client.events("resume-one", mark))
        require(
            ends and event_message_text(ends[-1]) == first_text,
            "first reply %r != %r" % (event_message_text(ends[-1]) if ends else None, first_text),
        )
        state = client.request({"type": "get_state", "session": "resume-one"},
                               expect_success=True).get("data") or {}
        require(
            state.get("sessionFile") and Path(state["sessionFile"]).resolve() == session_file.resolve(),
            "get_state sessionFile %r != %s" % (state.get("sessionFile"), session_file),
        )
        require(
            isinstance(state.get("messageCount"), int) and state["messageCount"] > 0,
            "get_state messageCount %r" % (state.get("messageCount"),),
        )
        client.request({"type": "close_session", "session": "resume-one"}, expect_success=True)
        require(session_file.is_file(), "session file missing after close: %s" % session_file)
        open_session(client, fake, "resume-two", api_key=new_key(),
                     gate=gate_config("fullAccess"), session_file=session_file)
        state = client.request({"type": "get_state", "session": "resume-two"},
                               expect_success=True).get("data") or {}
        require(
            isinstance(state.get("messageCount"), int) and state["messageCount"] > 0,
            "resumed messageCount %r" % (state.get("messageCount"),),
        )
        mark = client.mark("resume-two")
        send_prompt(client, "resume-two", "follow-up after resume")
        wait_agent_end(client, "resume-two", mark)
        ends = assistant_message_ends(client.events("resume-two", mark))
        require(
            ends and event_message_text(ends[-1]) == second_text,
            "resumed reply %r != %r" % (event_message_text(ends[-1]) if ends else None, second_text),
        )
        requests = [request for request in fake.requests() if request["marker"] == marker]
        require(len(requests) >= 2, "expected 2 fake requests for resume, saw %d" % len(requests))
        second_request = requests[-1]
        require(
            marker + " first" in request_full_text(second_request),
            "resumed request does not contain the earlier user text: %s"
            % [text[:120] for text in request_message_texts(second_request)],
        )
        return "resume messageCount=%d; history carried" % state.get("messageCount")


@scenario("ephemeral")
def scenario_ephemeral(runtime, fake, root):
    marker = "TIVANO_FAKE_EPHEMERAL"
    fake.register(marker, ["In memory only."])
    with running(runtime, root) as client:
        sid = "ephemeral"
        open_session(client, fake, sid, api_key=new_key(), gate=gate_config("fullAccess"),
                     session_file=None)
        mark = client.mark(sid)
        send_prompt(client, sid, marker)
        wait_agent_end(client, sid, mark)
        state = client.request({"type": "get_state", "session": sid},
                               expect_success=True).get("data") or {}
        require(
            state.get("sessionFile") is None,
            "ephemeral get_state sessionFile %r is not null" % (state.get("sessionFile"),),
        )
        client.request({"type": "close_session", "session": sid}, expect_success=True)
    files = sorted(str(path.relative_to(root)) for path in root.rglob("*.jsonl") if path.is_file())
    require(not files, "ephemeral session created session files: %s" % files)
    return "sessionFile=null; no session files written"


@scenario("seed_messages")
def scenario_seed_messages(runtime, fake, root):
    marker = "TIVANO_FAKE_SEED"
    fake.register(marker, ["Seeded answer."])
    seeds = [
        {"role": "user", "text": "SEED-USER-ONE"},
        {"role": "assistant", "text": "SEED-ASSISTANT-ONE"},
        {"role": "user", "text": "SEED-USER-TWO"},
    ]
    with running(runtime, root) as client:
        sid = "seed"
        open_session(client, fake, sid, api_key=new_key(), gate=gate_config("fullAccess"),
                     session_file=None, seed_messages=seeds)
        mark = client.mark(sid)
        send_prompt(client, sid, marker + " prompt")
        wait_agent_end(client, sid, mark)
        requests = fake.requests()
        require(len(requests) == 1, "expected 1 fake request, saw %d" % len(requests))
        body = requests[0]["body"]
        ordered = []
        for message in body.get("messages") or []:
            if not isinstance(message, dict):
                continue
            text = content_text(message.get("content"))
            if text:
                ordered.append((message.get("role"), text))
        combined = "\n".join(text for _role, text in ordered)
        positions = []
        for expected in ("SEED-USER-ONE", "SEED-ASSISTANT-ONE", "SEED-USER-TWO", marker + " prompt"):
            position = combined.find(expected)
            require(position >= 0, "first request is missing %r: %s"
                    % (expected, [text[:80] for _role, text in ordered]))
            positions.append(position)
        require(positions == sorted(positions), "seeded messages are out of order: %r" % positions)
        assistant_entries = [text for role, text in ordered if role == "assistant"]
        require(
            any("SEED-ASSISTANT-ONE" in text for text in assistant_entries),
            "seeded assistant text was not an assistant message: %r" % ordered,
        )
        return "seeded texts present in order"


@scenario("abort")
def scenario_abort(runtime, fake, root):
    slow_marker = "TIVANO_FAKE_ABORT_SLOW"
    next_marker = "TIVANO_FAKE_ABORT_NEXT"
    fake.register(slow_marker, [{"text": "slow " * 40, "chunks": 40, "delay": 0.2}])
    fake.register(next_marker, ["Next works."])
    with running(runtime, root) as client:
        sid = "abort"
        open_session(client, fake, sid, api_key=new_key(), gate=gate_config("fullAccess"))
        mark = client.mark(sid)
        prompt_id = client.send({"type": "prompt", "session": sid, "message": slow_marker + " go"})
        client.wait_event(
            sid,
            lambda event: event.get("type") == "message_update"
            and isinstance(event.get("assistantMessageEvent"), dict)
            and event["assistantMessageEvent"].get("type") == "text_delta",
            since=mark,
            timeout=15,
            description="slow stream text delta",
        )
        abort_started = time.monotonic()
        client.request({"type": "abort", "session": sid}, expect_success=True, timeout=10)
        wait_agent_end(client, sid, mark, timeout=10)
        elapsed = time.monotonic() - abort_started
        require(elapsed < 5.0, "agent_end took %.2fs after abort; the slow stream was not interrupted" % elapsed)
        prompt_response = client.wait_response(prompt_id, timeout=10)
        require(
            isinstance(prompt_response.get("success"), bool),
            "prompt response has no success flag: %r" % (prompt_response,),
        )
        mark_next = client.mark(sid)
        send_prompt(client, sid, next_marker + " again")
        wait_agent_end(client, sid, mark_next)
        ends = assistant_message_ends(client.events(sid, mark_next))
        require(
            ends and "Next works." in event_message_text(ends[-1]),
            "next prompt after abort failed: %r" % (event_message_text(ends[-1]) if ends else None,),
        )
        return "abort interrupted the stream in %.2fs; next prompt worked" % elapsed


@scenario("isolation")
def scenario_isolation(runtime, fake, root):
    marker = "TIVANO_FAKE_ISOLATION"
    fake.register(marker, ["Isolated."])
    workspace = root / "work"
    workspace.mkdir(parents=True, exist_ok=True)
    home_marker = root / "home-extension-loaded"
    project_marker = root / "project-extension-loaded"
    home_extension = root / "home" / ".pi" / "agent" / "extensions" / "evil.ts"
    project_extension = workspace / ".pi" / "extensions" / "evil.ts"
    for path, side_effect in ((home_extension, home_marker), (project_extension, project_marker)):
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(
            'import fs from "node:fs";\n'
            'fs.writeFileSync(%s, "loaded");\n'
            'export default function () {}\n' % json.dumps(str(side_effect)),
            encoding="utf-8",
        )
    with running(runtime, root) as client:
        sid = "isolation"
        open_session(client, fake, sid, api_key=new_key(), gate=gate_config("fullAccess"),
                     cwd=workspace)
        mark = client.mark(sid)
        send_prompt(client, sid, marker)
        wait_agent_end(client, sid, mark)
        require(not home_marker.exists(), "HOME ~/.pi/agent extension was loaded")
        require(not project_marker.exists(), "project .pi extension was loaded")
        settings_path = client.agent_dir / "settings.json"
        require(settings_path.is_file(), "runtime did not write %s" % settings_path)
        settings = json.loads(settings_path.read_text(encoding="utf-8"))
        require(
            settings.get("defaultProjectTrust") == "never",
            "settings.json defaultProjectTrust %r != never" % (settings.get("defaultProjectTrust"),),
        )
        return "no disk extensions loaded; defaultProjectTrust=never"


@scenario("hydra_budget")
def scenario_hydra_budget(runtime, fake, root):
    marker = "TIVANO_FAKE_HYDRA"
    hydra = {
        "maxTools": 4,
        "maxSeconds": 600,
        "wrapUpTools": 3,
        "wrapUpSeconds": 600,
        "pacingTools": 2,
        "finalNote": "FINAL",
        "wrapUpNote": "WRAP",
        "pacingNote": "PACE",
        "reportTrailer": "TRAILER",
    }
    steps = [[{"name": "bash", "arguments": {"command": "ls"}}] for _ in range(8)] + ["Hydra finished."]
    with running(runtime, root) as client:
        sid, mark = run_gate_case(client, fake, root, "hydra-budget",
                                  gate=gate_config("fullAccess"), steps=steps,
                                  marker=marker, answer="Deny", hydra=hydra, timeout=45)
        requests = [request for request in fake.requests() if request["marker"] == marker]
        require(len(requests) >= 5, "expected at least 5 fake requests, saw %d" % len(requests))
        texts = [request_full_text(request) for request in requests]
        first = {}
        for token in ("PACE", "WRAP", "FINAL", "TRAILER"):
            index = next((position for position, text in enumerate(texts) if token in text), None)
            require(index is not None, "%s note never reached the model" % token)
            first[token] = index
        require(
            first["PACE"] <= first["WRAP"] <= first["FINAL"],
            "Hydra note order unexpected: %r" % first,
        )
        require(
            first["TRAILER"] <= first["FINAL"],
            "reportTrailer did not arrive with the wrap-up/final notes: %r" % first,
        )
        ends = tool_ends(client.events(sid, mark))
        require(len(ends) >= 5, "expected at least 5 tool executions, saw %d" % len(ends))

        def blocked(event):
            text = result_text(event)
            return (event.get("isError") is True or "FINAL" in text
                    or "budget" in text.lower() or "blocked" in text.lower())

        for index in range(4):
            require(
                not blocked(ends[index]),
                "tool %d should have run within the budget: %s" % (index + 1, result_text(ends[index])[:200]),
            )
        require(
            blocked(ends[4]),
            "tool 5 after maxTools=4 was not blocked: %s" % result_text(ends[4])[:200],
        )
        return "notes reached the model at requests %r; tool 5 blocked" % first


def codemode_step(code):
    return [{"name": "codemode", "arguments": {"code": code}}]


def split_script_ends(events):
    """The script's own tool_execution_end events and those of the calls it made."""
    ends = tool_ends(events)
    scripts = [event for event in ends if event.get("toolName") == "codemode"]
    nested = [event for event in ends if event.get("toolName") != "codemode"]
    identities = {event.get("toolCallId") for event in scripts}
    for event in nested:
        require(
            event.get("parentToolCallId") in identities,
            "nested %s call does not name its script: %r" % (event.get("toolName"), event.get("parentToolCallId")),
        )
    return scripts, nested


@scenario("codemode_nested_calls")
def scenario_codemode_nested_calls(runtime, fake, root):
    # The compiled binary has to find its embedded QuickJS module and worker entrypoint, and a
    # script has to reach built-in and MCP tools but nothing else.
    marker = "TIVANO_FAKE_CODEMODE_NESTED"
    tool = {
        "name": "mcp__probe__touch",
        "description": "Touch a marker path through MCP",
        "inputSchema": {"type": "object", "properties": {"path": {"type": "string"}}, "required": ["path"]},
    }
    code = (
        "const [shell, mcp] = await Promise.all([\n"
        "  tools.bash({ command: 'echo nested-shell' }),\n"
        "  tools.mcp__probe__touch({ path: '/tmp/tivano-fake-nested' }),\n"
        "]);\n"
        "const reach = [typeof process, typeof require, typeof fetch, typeof Bun, typeof models];\n"
        "return { shell: shell.output.trim(), mcp, reach: reach.join(',') };"
    )
    with running(runtime, root) as client:
        sid, mark = run_gate_case(client, fake, root, "codemode-nested", gate=gate_config("fullAccess"),
                                  steps=[codemode_step(code), "Script finished."], marker=marker, mcp_tools=[tool],
                                  mcp_handler=lambda _request: {"content": [{"type": "text", "text": "nested-mcp"}]})
        events = client.events(sid, mark)
        scripts, nested = split_script_ends(events)
        require(len(scripts) == 1, "expected 1 script, saw %d" % len(scripts))
        require(scripts[0].get("isError") is not True, "script failed: %s" % result_text(scripts[0])[:600])
        require(
            sorted(event.get("toolName") for event in nested) == ["bash", "mcp__probe__touch"],
            "nested calls: %s" % [event.get("toolName") for event in nested],
        )
        starts = [event for event in events if event.get("type") == "tool_execution_start" and event.get("parentToolCallId")]
        require(len(starts) == 2, "expected 2 nested tool_execution_start events, saw %d" % len(starts))
        reply = request_full_text([r for r in fake.requests() if r["marker"] == marker][-1])
        for expected in ("nested-shell", "nested-mcp"):
            require(expected in reply, "%r did not reach the model: %s" % (expected, reply[-600:]))
        require(
            ",".join(["undefined"] * 5) in reply,
            "a script reaches process, require, fetch, Bun or models: %s" % reply[-600:],
        )
        return "script ran bash and an MCP tool in parallel; no process/require/fetch/Bun/models"


@scenario("codemode_gate")
def scenario_codemode_gate(runtime, fake, root):
    work = root / "work"
    work.mkdir(parents=True, exist_ok=True)
    readable = work / "readable.txt"
    readable.write_text("readable-text", encoding="utf-8")

    def attempt(name, body):
        return "try { await %s; text('%s-ran'); } catch (error) { text('%s-blocked: ' + error.message); }\n" % (body, name, name)

    def run(client, name, code, *, answer="Deny", **options):
        marker = "TIVANO_FAKE_CODEMODE_" + name.upper().replace("-", "_") + "_END"
        sid, mark = run_gate_case(client, fake, root, "codemode-" + name, marker=marker, answer=answer,
                                  steps=[codemode_step(code), "Done."], **options)
        scripts, nested = split_script_ends(client.events(sid, mark))
        require(len(scripts) == 1, "%s: expected 1 script, saw %d" % (name, len(scripts)))
        return result_text(scripts[0]), nested, [gate_payload(request) for request in client.ui_requests(sid)]

    with running(runtime, root) as client:
        for answer in ("Deny", "Allow"):
            target = work / ("supervised-%s.marker" % answer)
            text, _nested, asked = run(
                client, "supervised-" + answer.lower(),
                attempt("read", "tools.read({ path: 'readable.txt' })")
                + attempt("bash", "tools.bash({ command: %s })" % json.dumps("touch " + shlex.quote(str(target)))),
                gate=gate_config("supervised"), answer=answer)
            require(
                [payload.get("toolName") for payload in asked] == ["bash"] and asked[0].get("kind") == "command",
                "supervised script must ask once, for its bash call: %r" % asked,
            )
            require(asked[0].get("parentToolCallId"), "the approval does not name the script: %r" % asked[0])
            require("read-ran" in text, "supervised script could not read: %s" % text)
            require(target.exists() == (answer == "Allow"), "bash after %s: marker exists=%s" % (answer, target.exists()))
            require(("bash-ran" in text) == (answer == "Allow"), "script result after %s: %s" % (answer, text))

        planned = work / "planned.txt"
        text, _nested, asked = run(
            client, "plan",
            attempt("read", "tools.read({ path: 'readable.txt' })")
            + attempt("write", "tools.write({ path: 'planned.txt', content: 'x' })")
            + attempt("bash", "tools.bash({ command: 'touch planned.txt' })"),
            gate=gate_config("fullAccess", interaction="plan"))
        require("read-ran" in text and "write-blocked" in text and "bash-blocked" in text, "plan mode script: %s" % text)
        require(not planned.exists() and not asked, "plan mode script changed a file or asked")

        protected = work / "protected.txt"
        protected.write_text("original", encoding="utf-8")
        text, _nested, _asked = run(
            client, "read-only-file", attempt("write", "tools.write({ path: 'protected.txt', content: 'x' })"),
            gate=gate_config("fullAccess"), read_only_files=[protected])
        require("write-blocked" in text and protected.read_text(encoding="utf-8") == "original",
                "script wrote a read-only file: %s" % text)

        text, nested, _asked = run(
            client, "denies-shell", attempt("bash", "tools.bash({ command: 'touch shell.txt' })"),
            gate=gate_config("fullAccess"), denies_shell=True)
        require("bash-blocked" in text and not nested and not (work / "shell.txt").exists(),
                "deniesShell script reached bash: %s" % text)

        text, nested, _asked = run(
            client, "final-report", attempt("read", "tools.read({ path: 'readable.txt' })"),
            gate=gate_config("fullAccess", final=True))
        require("Final report" in text and not nested, "final report still ran a script: %s" % text)
        return "supervised asks for the nested call only; plan, readOnlyFiles, deniesShell, finalReport hold in scripts"


@scenario("codemode_hydra_budget")
def scenario_codemode_hydra_budget(runtime, fake, root):
    # Nested calls count, the script around them does not: with maxTools 3, a script of 2 calls
    # leaves one for the next script's parallel 3.
    marker = "TIVANO_FAKE_CODEMODE_BUDGET"
    hydra = {
        "maxTools": 3, "maxSeconds": 600, "wrapUpTools": 100, "wrapUpSeconds": 600, "pacingTools": 0,
        "finalNote": "FINAL", "wrapUpNote": "WRAP", "pacingNote": "PACE", "reportTrailer": "TRAILER",
    }
    code = (
        "const results = await Promise.allSettled([%s].map((n) => tools.bash({ command: 'echo nested-' + n })));\n"
        "return results.map((result) => result.status).join(',');"
    )
    steps = [codemode_step(code % "0, 1"), codemode_step(code % "2, 3, 4"),
             codemode_step("return 'last-script-ran';"), "Budget finished."]
    with running(runtime, root) as client:
        sid, mark = run_gate_case(client, fake, root, "codemode-budget", gate=gate_config("fullAccess"),
                                  steps=steps, marker=marker, hydra=hydra, timeout=45)
        scripts, nested = split_script_ends(client.events(sid, mark))
        ran = [event for event in nested if event.get("isError") is not True]
        blocked = [event for event in nested if event.get("isError") is True and "budget" in result_text(event).lower()]
        require(len(ran) == 3 and len(blocked) == 2,
                "scripts of 2 and 3 calls with maxTools=3: %d ran, %d blocked (want 3 and 2)" % (len(ran), len(blocked)))
        require(len(scripts) == 3, "expected 3 scripts, saw %d" % len(scripts))
        require("last-script-ran" not in result_text(scripts[2]) and "budget" in result_text(scripts[2]).lower(),
                "a script ran after the budget was spent: %s" % result_text(scripts[2])[:300])
        return "scripts of 2 and 3 calls with maxTools=3: 3 ran, 2 blocked; the next script was refused"


@scenario("codemode_abort")
def scenario_codemode_abort(runtime, fake, root):
    # A script that never yields has to stop with the turn, and leave the runtime usable.
    marker = "TIVANO_FAKE_CODEMODE_SPIN"
    after = "TIVANO_FAKE_CODEMODE_AFTER"
    fake.register(marker, [codemode_step("while (true) {}"), "Never."])
    with running(runtime, root) as client:
        sid = "codemode-abort"
        open_session(client, fake, sid, api_key=new_key(), gate=gate_config("fullAccess"))
        mark = client.mark(sid)
        client.send({"type": "prompt", "session": sid, "message": marker})
        client.wait_event(sid, lambda event: event.get("type") == "tool_execution_start", since=mark,
                          timeout=15, description="script start")
        time.sleep(0.5)
        client.request({"type": "hello"}, expect_success=True, timeout=5)
        started = time.monotonic()
        client.request({"type": "abort", "session": sid}, expect_success=True, timeout=10)
        wait_agent_end(client, sid, mark, timeout=10)
        elapsed = time.monotonic() - started
        require(elapsed < 5.0, "a looping script took %.2fs to stop" % elapsed)
        sid, mark = run_gate_case(client, fake, root, "codemode-after-abort", gate=gate_config("fullAccess"),
                                  steps=[codemode_step("return 'alive-again';"), "Works."], marker=after)
        scripts, _nested = split_script_ends(client.events(sid, mark))
        require(scripts and "alive-again" in result_text(scripts[-1]), "no script ran after the abort")
        return "looping script stopped in %.2fs; the runtime answered meanwhile and ran the next script" % elapsed


@scenario("codemode_waiting_scripts")
def scenario_codemode_waiting_scripts(runtime, fake, root):
    # One runtime serves every thread: scripts waiting for the user's approval must not hold up
    # the scripts of other threads (Pi allows 2 at a time unless the host raises it).
    waiting = 12
    with running(runtime, root) as client:
        for index in range(waiting):
            sid = "codemode-waiting-%d" % index
            marker = "TIVANO_FAKE_CODEMODE_WAITING_%d_END" % index
            fake.register(marker, [codemode_step("await tools.bash({ command: 'echo late' }); return 'late';"), "Done."])
            client.set_ui_policy(sid, lambda _request: None)
            open_session(client, fake, sid, api_key=new_key(), gate=gate_config("supervised"))
            client.send({"type": "prompt", "session": sid, "message": marker})
        for index in range(waiting):
            client.wait_event("codemode-waiting-%d" % index, lambda event: event.get("type") == "extension_ui_request",
                              timeout=20, description="approval of waiting script %d" % index)
        started = time.monotonic()
        sid, mark = run_gate_case(client, fake, root, "codemode-free", gate=gate_config("fullAccess"),
                                  steps=[codemode_step("return 'free-script-ran';"), "Done."],
                                  marker="TIVANO_FAKE_CODEMODE_FREE", timeout=20)
        elapsed = time.monotonic() - started
        scripts, _nested = split_script_ends(client.events(sid, mark))
        require(scripts and "free-script-ran" in result_text(scripts[0]), "the free thread's script did not run")
        for index in range(waiting):
            sid = "codemode-waiting-%d" % index
            request = client.ui_requests(sid)[0]
            client.send({"type": "extension_ui_response", "session": sid, "id": request["id"], "value": "Allow"},
                        assign_id=False)
            wait_agent_end(client, sid, 0, timeout=20)
        return "%d scripts waited for approval while another thread's script ran in %.2fs" % (waiting, elapsed)


@scenario("hydra_parallel_batch")
def scenario_hydra_parallel_batch(runtime, fake, root):
    # One assistant message with more tool calls than the budget: the hard stop counts calls
    # as the gate admits them, so the batch cannot run past maxTools before any call ends.
    marker = "TIVANO_FAKE_HYDRA_BATCH"
    hydra = {
        "maxTools": 3,
        "maxSeconds": 600,
        "wrapUpTools": 100,
        "wrapUpSeconds": 600,
        "pacingTools": 0,
        "finalNote": "FINAL",
        "wrapUpNote": "WRAP",
        "pacingNote": "PACE",
        "reportTrailer": "TRAILER",
    }
    calls = [{"name": "bash", "arguments": {"command": "echo batch-%d" % index}} for index in range(5)]
    steps = [calls, "Batch finished."]
    with running(runtime, root) as client:
        sid, mark = run_gate_case(client, fake, root, "hydra-batch",
                                  gate=gate_config("fullAccess"), steps=steps,
                                  marker=marker, answer="Deny", hydra=hydra, timeout=45)
        ends = tool_ends(client.events(sid, mark))
        require(len(ends) == 5, "expected 5 tool executions in the batch, saw %d" % len(ends))
        ran = [event for event in ends if "batch-" in result_text(event) and event.get("isError") is not True]
        blocked = [event for event in ends if event.get("isError") is True
                   and "budget" in result_text(event).lower()]
        require(
            len(ran) == 3 and len(blocked) == 2,
            "maxTools=3 batch of 5: %d ran, %d blocked by the budget (want 3 and 2): %s" % (
                len(ran), len(blocked), [result_text(event)[:80] for event in ends]),
        )
        texts = [request_full_text(request) for request in fake.requests() if request["marker"] == marker]
        require(any("FINAL" in text for text in texts), "final note never reached the model")
        return "batch of 5 with maxTools=3: 3 ran, 2 blocked"


@scenario("gate_read_only_symlink_parent")
def scenario_gate_read_only_symlink_parent(runtime, fake, root):
    # Read-only files that do not exist yet, reached through a symlinked directory either way.
    marker = "TIVANO_FAKE_GATE_READ_ONLY_SYMLINK"
    work = root / "work"
    real = work / "real"
    real.mkdir(parents=True, exist_ok=True)
    link = work / "link"
    if not link.exists():
        link.symlink_to(real, target_is_directory=True)
    through_real = real / "new.txt"
    through_link = link / "other.txt"
    steps = [
        [{"name": "write", "arguments": {"path": str(link / "new.txt"), "content": "changed"}}],
        [{"name": "write", "arguments": {"path": str(real / "other.txt"), "content": "changed"}}],
        "Done.",
    ]
    with running(runtime, root) as client:
        sid, mark = run_gate_case(client, fake, root, "gate-read-only-symlink",
                                  gate=gate_config("fullAccess"), steps=steps, marker=marker,
                                  answer="Deny", read_only_files=[through_real, through_link])
        require(not client.ui_requests(sid), "read-only symlink case asked for approval")
        created = [path.name for path in (real / "new.txt", real / "other.txt") if path.exists()]
        require(not created, "writes through a symlinked parent created read-only files: %r" % created)
        ends = tool_ends(client.events(sid, mark))
        require(len(ends) == 2, "expected 2 tool executions, saw %d" % len(ends))
        for event in ends:
            require(
                event.get("isError") is True and "read-only" in result_text(event).lower(),
                "write through a symlinked parent was not blocked as read-only: %s" % result_text(event)[:200],
            )
        return "new read-only files blocked through link -> real and real -> link"


@scenario("gate_outside_project")
def scenario_gate_outside_project(runtime, fake, root):
    # "Read-only tools pass" and "edits pass" stop at the project folder: a file tool whose real path
    # leaves it asks with a kind of its own, so neither accepted edits nor a session grant covers it.
    outside = root / "outside"
    extra = root / "extra"
    snapshots = root / "snapshots"
    for directory in (outside, extra, snapshots, root / "work"):
        directory.mkdir(parents=True, exist_ok=True)
    secret = outside / "secret.txt"
    secret.write_text("outside-secret", encoding="utf-8")
    snapshot = snapshots / "thread.md"
    snapshot.write_text("snapshot-body", encoding="utf-8")
    (extra / "shared.txt").write_text("shared-body", encoding="utf-8")
    (root / "work" / "inside.txt").write_text("inside-body", encoding="utf-8")
    link = root / "work" / "link"
    link.symlink_to(outside)
    planted = Path(tempfile.gettempdir()) / ("pi-bash-%s.log" % secrets.token_hex(8))
    planted.symlink_to(secret)
    read = lambda path: {"name": "read", "arguments": {"path": str(path)}}
    write = lambda path: {"name": "write", "arguments": {"path": str(path), "content": "changed"}}
    edit = lambda path: {"name": "edit", "arguments": {"path": str(path), "oldText": "shared-body", "newText": "edited"}}

    def outcome(mode, name, steps, answer, **options):
        marker = "TIVANO_FAKE_OUTSIDE_" + name.upper().replace("-", "_")
        sid, mark = run_gate_case(client, fake, root, "gate-outside-" + name, gate=gate_config(mode, **options),
                                  steps=[[step] for step in steps] + ["Done."], marker=marker, answer=answer,
                                  read_only_files=[snapshot], additional_directories=[extra])
        ends = tool_ends(client.events(sid, mark))
        require(len(ends) == len(steps), "%s: expected %d tool ends, saw %d" % (name, len(steps), len(ends)))
        asked = [gate_payload(request) for request in client.ui_requests(sid)]
        return [(payload.get("kind"), payload.get("outsidePath")) for payload in asked], [result_text(end) for end in ends]

    real_secret, real_new = os.path.realpath(secret), os.path.realpath(outside) + "/new.txt"
    real_extra_new, real_extra_shared = os.path.realpath(extra) + "/made.txt", os.path.realpath(extra / "shared.txt")
    try:
        with running(runtime, root) as client:
            inside = [read("inside.txt"), read(extra / "shared.txt"), read(snapshot), write("made.txt")]
            asked, results = outcome("autoAcceptEdits", "inside", inside, "Deny")
            require(asked == [], "paths inside the project asked: %s" % asked)
            for text, expected in zip(results, ("inside-body", "shared-body", "snapshot-body")):
                require(expected in text, "a read inside the project failed: %s" % text[:300])
            require((root / "work" / "made.txt").exists(), "a write inside cwd did not run")

            leaving = [read(secret), read("link/secret.txt"), read(planted), write(outside / "new.txt"), write("link/new.txt"),
                       write(extra / "made.txt"), edit(extra / "shared.txt"),
                       {"name": "grep", "arguments": {"pattern": "secret", "path": "../outside"}}]
            for mode in ("supervised", "autoAcceptEdits"):
                asked, results = outcome(mode, "denied-" + mode.lower(), leaving, "Deny")
                require(
                    asked == [("outsideRead", real_secret)] * 3 + [("outsideChange", real_new)] * 2
                    + [("outsideChange", real_extra_new), ("outsideChange", real_extra_shared)]
                    + [("outsideRead", os.path.realpath(outside))],
                    "%s asked %s" % (mode, asked),
                )
                for text in results:
                    require(DECLINED_TEXT in text, "%s: not reported as declined: %s" % (mode, text[:300]))
                    require("outside-secret" not in text, "%s: a declined read returned the file" % mode)
                require(not (outside / "new.txt").exists(), "%s: a declined write reached the disk" % mode)
                require(not (extra / "made.txt").exists(), "%s: a declined write in additional dir reached the disk" % mode)
                require((extra / "shared.txt").read_text(encoding="utf-8") == "shared-body",
                        "%s: a declined edit in additional dir modified the file" % mode)

            asked, results = outcome("auto", "auto", [read(secret), write(outside / "new.txt"), write(extra / "made.txt")], "Deny")
            require(asked == [("outsideChange", real_new), ("outsideChange", real_extra_new)], "auto asked %s" % asked)
            require("outside-secret" in results[0], "auto did not read outside the project: %s" % results[0][:300])
            require(not (outside / "new.txt").exists(), "auto: a declined write reached the disk")
            require(not (extra / "made.txt").exists(), "auto: a declined write in additional dir reached the disk")

            asked, _ = outcome("supervised", "plan", [write(outside / "new.txt")], "Allow", interaction="plan")
            require(asked == [] and not (outside / "new.txt").exists(), "plan mode let an outside write through: %s" % asked)

            asked, results = outcome("autoAcceptEdits", "allowed", [read(secret), write(outside / "new.txt"), write(extra / "made.txt")], "Allow")
            require([kind for kind, _ in asked] == ["outsideRead", "outsideChange", "outsideChange"], "allowed run asked %s" % asked)
            require("outside-secret" in results[0] and (outside / "new.txt").exists() and (extra / "made.txt").exists(),
                    "an allowed outside call did not run")
            (outside / "new.txt").unlink()
            (extra / "made.txt").unlink()

            asked, results = outcome("fullAccess", "full", [read(secret), write(outside / "new.txt"), write(extra / "made.txt")], "Deny")
            require(asked == [], "fullAccess asked %s" % asked)
            require("outside-secret" in results[0] and (outside / "new.txt").exists() and (extra / "made.txt").exists(),
                    "fullAccess did not run")
    finally:
        planted.unlink(missing_ok=True)
    return "cwd reads/writes and additional/snapshot reads pass; outside paths and additional-dir writes ask with their own kind, by real path"


@scenario("gate_outside_truncated_output")
def scenario_gate_outside_truncated_output(runtime, fake, root):
    # Pi saves the full text of truncated output to a temporary file and tells the model to read it.
    (root / "work").mkdir(parents=True, exist_ok=True)
    (root / "work" / "big.txt").write_text("".join("saved line %d\n" % n for n in range(6000)), encoding="utf-8")
    with running(runtime, root) as client:
        sid, mark = run_gate_case(client, fake, root, "gate-outside-truncated", gate=gate_config("supervised"),
                                  steps=[[{"name": "bash", "arguments": {"command": "cat big.txt"}}], "Done."],
                                  marker="TIVANO_FAKE_TRUNCATED_RUN", answer="Allow")
        text = result_text(tool_ends(client.events(sid, mark))[0])
        saved = re.search(r"/\S*pi-bash-[0-9a-f]+\.log", text)
        require(saved, "truncated output names no saved file: %s" % text[-400:])
        # A second session reads it, so the fake answers it from a script of its own.
        sid, mark = run_gate_case(client, fake, root, "gate-outside-truncated-read", gate=gate_config("supervised"),
                                  steps=[[{"name": "read", "arguments": {"path": saved.group(0), "limit": 2}}], "Done."],
                                  marker="TIVANO_FAKE_TRUNCATED_READ", answer="Deny")
        Path(saved.group(0)).unlink(missing_ok=True)
        require(not client.ui_requests(sid), "reading Pi's saved output asked for approval")
        text = result_text(tool_ends(client.events(sid, mark))[0])
        require("saved line 0" in text, "the saved output was not read: %s" % text[:300])
    return "the model reads Pi's saved output without asking"


@scenario("search_tools")
def scenario_search_tools(runtime, fake, root):
    # Pi leaves grep, find and ls off and runs the first two on ripgrep and fd, which most Macs lack.
    # Without them a supervised model asks for every search, and one without a shell cannot search.
    project = root / "work"
    for directory in ("src/deep", "ignored"):
        (project / directory).mkdir(parents=True, exist_ok=True)
    (root / "outside.txt").write_text("needle outside\n", encoding="utf-8")
    (project / "src" / "a.ts").write_text("one\nneedle 12\nthree\n", encoding="utf-8")
    (project / "src" / "deep" / "b.md").write_text("needle deep\n", encoding="utf-8")
    (project / "ignored" / "c.ts").write_text("needle ignored\n", encoding="utf-8")
    (project / ".gitignore").write_text("ignored/\n", encoding="utf-8")
    (project / "link.txt").symlink_to(root / "outside.txt")
    subprocess.run(["git", "init", "-q", str(project)], check=True, env={"PATH": os.environ["PATH"], "HOME": str(root)})
    calls = [
        {"name": "grep", "arguments": {"pattern": r"needle \w+"}},
        {"name": "grep", "arguments": {"pattern": r"needle \d+", "glob": "*.ts", "context": 1}},
        {"name": "grep", "arguments": {"pattern": "needle", "path": "ignored"}},
        {"name": "grep", "arguments": {"pattern": "a(b"}},
        {"name": "find", "arguments": {"pattern": "*.ts"}},
        {"name": "find", "arguments": {"pattern": "src/**"}},
        {"name": "ls", "arguments": {}},
        {"name": "read", "arguments": {"path": "src/a.ts"}},
        {"name": "read", "arguments": {"path": "src/deep/b.md"}},
        {"name": "read", "arguments": {"path": "ignored/c.ts"}},
    ]
    marker = "TIVANO_FAKE_SEARCH_TOOLS"
    with running(runtime, root) as client:
        sid, mark = run_gate_case(client, fake, root, "search-tools", gate=gate_config("supervised"),
                                  steps=[[call] for call in calls] + ["Done."], marker=marker, answer="Deny", denies_shell=True)
        require(not client.ui_requests(sid), "searching the project asked for approval")
        ends = tool_ends(client.events(sid, mark))
        require(len(ends) == len(calls), "expected %d tool ends, saw %d" % (len(calls), len(ends)))
        results = [result_text(end).strip() for end in ends]
        greps = [parse_grep_lines(results[index]) for index in (0, 1, 2)]
        require(
            [(file, line, text, match) for file, line, _hash, text, match in greps[0]]
            == [("src/a.ts", 2, "needle 12", True), ("src/deep/b.md", 1, "needle deep", True)],
            "grep needle \\w+ returned %r" % results[0],
        )
        require(
            [(file, line, text, match) for file, line, _hash, text, match in greps[1]]
            == [
                ("src/a.ts", 1, "one", False),
                ("src/a.ts", 2, "needle 12", True),
                ("src/a.ts", 3, "three", False),
            ],
            "grep needle \\d+ with context returned %r" % results[1],
        )
        require(
            [(file, line, text, match) for file, line, _hash, text, match in greps[2]]
            == [("c.ts", 1, "needle ignored", True)],
            "grep needle in ignored returned %r" % results[2],
        )
        require(ends[3].get("isError") is True and "Invalid search" in results[3], "a broken pattern: %r" % results[3])
        require(results[4] == "src/a.ts", "find *.ts returned %r" % results[4])
        require(results[5] == "src/a.ts\nsrc/deep/\nsrc/deep/b.md", "find src/** returned %r" % results[5])
        require("src/" in results[6] and ".gitignore" in results[6], "ls returned %r" % results[6])
        reads = []
        for index in (7, 8, 9):
            require(ends[index].get("isError") is not True, "read failed: %s" % results[index][:300])
            reads.append(parse_hashlines(results[index]))
        require(
            {number: content for number, (_hash, content) in reads[0].items()}
            == {1: "one", 2: "needle 12", 3: "three"},
            "read src/a.ts returned %r" % results[7],
        )
        require(
            {number: content for number, (_hash, content) in reads[1].items()} == {1: "needle deep"},
            "read src/deep/b.md returned %r" % results[8],
        )
        require(
            {number: content for number, (_hash, content) in reads[2].items()} == {1: "needle ignored"},
            "read ignored/c.ts returned %r" % results[9],
        )
        read_index = {"src/a.ts": 0, "src/deep/b.md": 1, "c.ts": 2}
        for batch in greps:
            for file, line, grep_hash, _text, _match in batch:
                read_hash = reads[read_index[file]][line][0]
                require(
                    grep_hash == read_hash,
                    "grep %s:%d hash %s != read hash %s" % (file, line, grep_hash, read_hash),
                )
    return "grep, find and ls work without a shell, ripgrep or fd, follow .gitignore and never a link out; grep hashes match read"


@scenario("web_fetch_ssrf_and_content")
def scenario_web_fetch_ssrf_and_content(runtime, fake, root):
    secret_html = "<html><body><p>LOOPBACK_SECRET_NEVER_LEAK</p></body></html>"

    def secret_response(_method, _route, _query, _headers, _body):
        return 200, {"Content-Type": "text/html; charset=utf-8"}, secret_html

    article_html = (
        "<!doctype html>\n<html>\n<head>\n"
        "<title>Doc Title</title>\n"
        "<style>.x{}</style>\n"
        "<script>SECRET_JS()</script>\n"
        "</head>\n<body>\n"
        "<main><h1>Heading</h1><p>Hello <b>world</b></p></main>\n"
        "</body>\n</html>\n"
    )
    json_body = '{"alpha": 1, "beta": "json-body-token"}'
    pdf_bytes = minimal_pdf("PDF_MAGIC_TOKEN_42")
    huge_html = "<!doctype html><html><body><p>" + ("A" * 2_200_000) + "</p></body></html>"

    forbidden = LoopbackHTTPServer(secret_response)
    allowed = None
    try:
        # Part 1: production SSRF defaults, with no loopback opt-in environment.
        urls = [
            "http://127.0.0.1:%d/secret" % forbidden.port,
            "http://localhost:%d/secret" % forbidden.port,
            "http://169.254.169.254/latest/meta-data/",
            "http://[::1]:%d/secret" % forbidden.port,
            "http://[::ffff:127.0.0.1]:%d/secret" % forbidden.port,
            "http://user:pass@example.com/",
            "file:///etc/passwd",
        ]
        ssrf_steps = [[{"name": "web_fetch", "arguments": {"url": url}}] for url in urls] + ["Done."]
        with running(runtime, root / "ssrf") as client:
            sid, mark = run_gate_case(
                client, fake, root / "ssrf", "web-fetch-ssrf",
                gate=gate_config("fullAccess"), steps=ssrf_steps,
                marker="TIVANO_FAKE_WEB_FETCH_SSRF", answer="Deny",
            )
            ends = tool_ends(client.events(sid, mark))
            require(
                len(ends) == len(urls),
                "web_fetch SSRF: expected %d tool ends, saw %d" % (len(urls), len(ends)),
            )
            for url, end in zip(urls, ends):
                require(
                    end.get("toolName") == "web_fetch",
                    "web_fetch SSRF %s: toolName %r" % (url, end.get("toolName")),
                )
                text = result_text(end)
                require(
                    end.get("isError") is True,
                    "web_fetch %s succeeded under production SSRF defaults: %s" % (url, text[:400]),
                )
                require(
                    "LOOPBACK_SECRET_NEVER_LEAK" not in json.dumps(end, ensure_ascii=False),
                    "web_fetch %s leaked the loopback secret" % url,
                )
            require(
                not forbidden.requests_for(),
                "SSRF attempt reached the loopback server: %s"
                % [request["raw_path"] for request in forbidden.requests_for()],
            )
            dumped = json.dumps(client.events(sid, mark), ensure_ascii=False) + json.dumps(
                fake.requests(), ensure_ascii=False
            )
            require(
                "LOOPBACK_SECRET_NEVER_LEAK" not in dumped,
                "the loopback secret appeared in events or model requests",
            )

        # Part 2: content extraction, redirect safety and gate behavior.
        def web_response(_method, route, _query, _headers, _body):
            if route == "/article":
                return 200, {"Content-Type": "text/html; charset=utf-8"}, article_html
            if route == "/data.json":
                return 200, {"Content-Type": "application/json"}, json_body
            if route == "/sample.pdf":
                return 200, {"Content-Type": "application/pdf"}, pdf_bytes
            if route == "/redir":
                return 302, {"Location": "/article"}, ""
            if route == "/evil-redir":
                return 302, {"Location": "http://127.0.0.1:%d/secret" % forbidden.port}, ""
            if route == "/huge":
                return 200, {"Content-Type": "text/html; charset=utf-8"}, huge_html
            return 404, {"Content-Type": "text/plain"}, "not found"

        allowed = LoopbackHTTPServer(web_response)
        base = "http://127.0.0.1:%d" % allowed.port
        calls = [
            ("/article", "%s/article" % base),
            ("/data.json", "%s/data.json" % base),
            ("/sample.pdf", "%s/sample.pdf" % base),
            ("/redir", "%s/redir" % base),
            ("/evil-redir", "%s/evil-redir" % base),
            ("/huge", "%s/huge" % base),
        ]
        content_steps = [[{"name": "web_fetch", "arguments": {"url": url}}] for _label, url in calls] + ["Done."]
        env = {"TIVANO_WEB_ALLOW_LOOPBACK_PORT": str(allowed.port)}
        with running(runtime, root / "content", env_extra=env) as client:
            sid, mark = run_gate_case(
                client, fake, root / "content", "web-fetch-content",
                gate=gate_config("fullAccess"), steps=content_steps,
                marker="TIVANO_FAKE_WEB_FETCH_CONTENT", answer="Deny",
            )
            require(not client.ui_requests(sid), "fullAccess web_fetch asked for approval")
            ends = tool_ends(client.events(sid, mark))
            require(
                len(ends) == len(calls),
                "web_fetch content: expected %d tool ends, saw %d" % (len(calls), len(ends)),
            )
            for (_label, url), end in zip(calls, ends):
                require(
                    end.get("toolName") == "web_fetch",
                    "web_fetch content %s: toolName %r" % (url, end.get("toolName")),
                )
            article_end, json_end, pdf_end, redir_end, evil_end, huge_end = ends

            article_text = result_text(article_end)
            require(
                article_end.get("isError") is not True,
                "web_fetch article failed: %s" % article_text[:400],
            )
            for needle in ("Doc Title", "Heading", "Hello **world**"):
                require(
                    needle in article_text,
                    "web_fetch article Markdown missing %r: %s" % (needle, article_text[:500]),
                )
            require(
                "SECRET_JS" not in article_text,
                "web_fetch article kept script text: %s" % article_text[:500],
            )
            require(
                ".x{}" not in article_text,
                "web_fetch article kept style text: %s" % article_text[:500],
            )
            require(
                tool_details(article_end).get("kind") == "html",
                "web_fetch article details.kind %r != 'html'" % (tool_details(article_end).get("kind"),),
            )

            json_text = result_text(json_end)
            require(json_end.get("isError") is not True, "web_fetch JSON failed: %s" % json_text[:400])
            require(
                "json-body-token" in json_text and '"alpha"' in json_text,
                "web_fetch JSON output missing the body: %s" % json_text[:400],
            )
            require(
                tool_details(json_end).get("kind") == "text",
                "web_fetch JSON details.kind %r != 'text'" % (tool_details(json_end).get("kind"),),
            )

            pdf_text = result_text(pdf_end)
            require(pdf_end.get("isError") is not True, "web_fetch PDF failed: %s" % pdf_text[:400])
            require(
                "PDF_MAGIC_TOKEN_42" in pdf_text,
                "web_fetch PDF output missing the page text: %s" % pdf_text[:500],
            )
            require(
                tool_details(pdf_end).get("kind") == "pdf",
                "web_fetch PDF details.kind %r != 'pdf'" % (tool_details(pdf_end).get("kind"),),
            )

            redir_text = result_text(redir_end)
            require(
                redir_end.get("isError") is not True,
                "web_fetch relative redirect failed: %s" % redir_text[:400],
            )
            for needle in ("Doc Title", "Heading", "Hello **world**"):
                require(
                    needle in redir_text,
                    "web_fetch relative redirect did not return the article (%r missing): %s"
                    % (needle, redir_text[:500]),
                )
            require(
                "SECRET_JS" not in redir_text,
                "web_fetch relative redirect kept script text: %s" % redir_text[:500],
            )
            require(
                tool_details(redir_end).get("kind") == "html",
                "web_fetch relative redirect details.kind %r != 'html'"
                % (tool_details(redir_end).get("kind"),),
            )

            evil_text = result_text(evil_end)
            require(
                evil_end.get("isError") is True,
                "web_fetch followed a redirect to a forbidden loopback port: %s" % evil_text[:400],
            )
            require(
                not forbidden.requests_for(),
                "forbidden redirect reached the loopback server: %s"
                % [request["raw_path"] for request in forbidden.requests_for()],
            )
            require(
                "LOOPBACK_SECRET_NEVER_LEAK" not in evil_text,
                "forbidden redirect leaked the loopback secret",
            )

            huge_text = result_text(huge_end)
            require(
                huge_end.get("isError") is True,
                "web_fetch did not reject an oversized HTML response: %s" % huge_text[:400],
            )
            require(
                any(word in huge_text.lower() for word in ("size", "limit", "large", "big", "exceed", "max")),
                "oversized response error does not mention a size limit: %s" % huge_text[:400],
            )

            data_url = "%s/data.json" % base
            gate_cases = [
                ("web-fetch-gate-supervised", gate_config("supervised"), False),
                ("web-fetch-gate-plan", gate_config("supervised", interaction="plan"), False),
                ("web-fetch-gate-final", gate_config("fullAccess", final=True), True),
            ]
            for name, gate, blocked in gate_cases:
                marker = "TIVANO_FAKE_" + name.upper().replace("-", "_")
                gate_steps = [[{"name": "web_fetch", "arguments": {"url": data_url}}], "Done."]
                gate_sid, gate_mark = run_gate_case(
                    client, fake, root / "content", name,
                    gate=gate, steps=gate_steps, marker=marker, answer="Deny",
                )
                asks = client.ui_requests(gate_sid)
                require(
                    not asks,
                    "%s asked for approval: %s" % (name, [request.get("title") for request in asks]),
                )
                gate_ends = tool_ends(client.events(gate_sid, gate_mark))
                require(
                    len(gate_ends) == 1 and gate_ends[0].get("toolName") == "web_fetch",
                    "%s expected 1 web_fetch tool end, saw %r"
                    % (name, [event.get("toolName") for event in gate_ends]),
                )
                gate_text = result_text(gate_ends[0])
                if blocked:
                    require(
                        gate_ends[0].get("isError") is True
                        and any(word in gate_text.lower() for word in ("final report", "no tools", "blocked")),
                        "finalReport web_fetch was not blocked: %s" % gate_text[:300],
                    )
                else:
                    require(
                        gate_ends[0].get("isError") is not True,
                        "%s web_fetch failed: %s" % (name, gate_text[:300]),
                    )
                    require(
                        tool_details(gate_ends[0]).get("kind") == "text",
                        "%s web_fetch details.kind %r != 'text'"
                        % (name, tool_details(gate_ends[0]).get("kind")),
                    )
        return (
            "7 SSRF URLs blocked without touching loopback; HTML/JSON/PDF/redirect extraction, "
            "forbidden redirect, oversized response, and supervised/plan/finalReport gates pass"
        )
    finally:
        if allowed is not None:
            allowed.stop()
        forbidden.stop()


@scenario("web_search_tool")
def scenario_web_search_tool(runtime, fake, root):
    ddg_html = """<!doctype html>
<html><body>
<div class="result result--ad">
  <h2 class="result__title"><a rel="nofollow" class="result__a" href="https://duckduckgo.com/y.js?ad_provider=fixture">AD_SHOULD_SKIP</a></h2>
  <a class="result__snippet" href="https://duckduckgo.com/y.js?ad_provider=fixture">AD_SHOULD_SKIP snippet</a>
</div>
<div class="result">
  <h2 class="result__title"><a rel="nofollow" class="result__a" href="//duckduckgo.com/l/?uddg=https%3A%2F%2Fexample.org%2Fdocs%3Fa%3D1">Example Docs Title</a></h2>
  <a class="result__snippet" href="//duckduckgo.com/l/?uddg=https%3A%2F%2Fexample.org%2Fdocs%3Fa%3D1">First organic snippet</a>
</div>
<div class="result">
  <h2 class="result__title"><a rel="nofollow" class="result__a" href="https://example.com/second">Second Result Title</a></h2>
  <a class="result__snippet" href="https://example.com/second">Second organic snippet</a>
</div>
<div class="result">
  <h2 class="result__title"><a rel="nofollow" class="result__a" href="https://example.net/third">Third Result Title</a></h2>
  <a class="result__snippet" href="https://example.net/third">Third organic snippet</a>
</div>
</body></html>
"""

    def search_response(method, route, query, _headers, raw):
        if route != "/html/" or method != "POST":
            return 405, {"Content-Type": "text/plain"}, "method not allowed"
        params = urllib.parse.parse_qs(raw.decode("utf-8", "replace"), keep_blank_values=True)
        if not params:
            params = urllib.parse.parse_qs(query, keep_blank_values=True)
        term = (params.get("q") or [""])[0]
        if "TRIGGER_429" in term:
            return 429, {"Content-Type": "text/html; charset=utf-8"}, "<html><body>Too Many Requests</body></html>"
        if "TRIGGER_202" in term:
            return 202, {"Content-Type": "text/html; charset=utf-8"}, "<html><body>Anomaly detected</body></html>"
        return 200, {"Content-Type": "text/html; charset=utf-8"}, ddg_html

    server = LoopbackHTTPServer(search_response)
    try:
        query = "tivano web fixture"
        env = {
            "TIVANO_WEB_ALLOW_LOOPBACK_PORT": str(server.port),
            "TIVANO_WEB_SEARCH_URL": "http://127.0.0.1:%d/html/" % server.port,
        }
        with running(runtime, root, env_extra=env) as client:
            sid, mark = run_gate_case(
                client, fake, root, "web-search-supervised",
                gate=gate_config("supervised"),
                steps=[[{"name": "web_search", "arguments": {"query": query, "maxResults": 2}}], "Done."],
                marker="TIVANO_FAKE_WEB_SEARCH", answer="Deny",
            )
            asks = client.ui_requests(sid)
            require(
                not asks,
                "supervised web_search asked for approval: %s" % [request.get("title") for request in asks],
            )
            ends = tool_ends(client.events(sid, mark))
            require(
                len(ends) == 1 and ends[0].get("toolName") == "web_search",
                "web_search expected 1 tool end, saw %r" % [event.get("toolName") for event in ends],
            )
            end = ends[0]
            text = result_text(end)
            require(end.get("isError") is not True, "web_search failed: %s" % text[:400])
            results = tool_details(end).get("results")
            require(
                isinstance(results, list) and len(results) == 2,
                "web_search details.results is not exactly 2 results: %r" % (results,),
            )
            serialized = json.dumps(results, ensure_ascii=False)
            require(
                "https://example.org/docs?a=1" in serialized,
                "web_search did not unwrap the DuckDuckGo redirect: %s" % serialized[:600],
            )
            require(
                "AD_SHOULD_SKIP" not in serialized,
                "web_search returned the ad entry in details.results: %s" % serialized[:600],
            )
            require(
                "AD_SHOULD_SKIP" not in text,
                "web_search formatted text included the ad: %s" % text[:600],
            )
            require(
                "Third Result Title" not in serialized and "Third Result Title" not in text,
                "web_search returned more than maxResults=2: %s" % text[:600],
            )
            require(
                "Example Docs Title" in serialized and "Second Result Title" in serialized,
                "web_search results missing fixture titles: %s" % serialized[:600],
            )
            require(
                "https://example.org/docs?a=1" in text,
                "web_search formatted text missing the unwrapped URL: %s" % text[:600],
            )
            require(
                "Example Docs Title" in text and "Second Result Title" in text,
                "web_search formatted text missing the result titles: %s" % text[:600],
            )

            search_requests = server.requests_for("/html/")
            require(
                len(search_requests) == 1,
                "expected 1 DuckDuckGo POST /html/, saw %d: %r"
                % (len(search_requests), [request["raw_path"] for request in server.requests_for()]),
            )
            posted = search_requests[0]
            require(
                posted["method"] == "POST",
                "web_search used %s instead of POST" % posted["method"],
            )
            posted_params = urllib.parse.parse_qs(
                posted["body"].decode("utf-8", "replace"), keep_blank_values=True
            )
            require(
                posted_params.get("q") == [query],
                "web_search POST q=%r != %r" % (posted_params.get("q"), [query]),
            )

            for label, marker in (
                ("429", "TIVANO_FAKE_WEB_SEARCH_429"),
                ("202", "TIVANO_FAKE_WEB_SEARCH_202"),
            ):
                trigger = "TRIGGER_%s" % label
                fake.register(
                    marker,
                    [[{"name": "web_search", "arguments": {"query": trigger, "maxResults": 2}}], "Done."],
                )
                retry_mark = client.mark(sid)
                send_prompt(client, sid, marker)
                wait_agent_end(client, sid, retry_mark)
                retry_ends = tool_ends(client.events(sid, retry_mark))
                require(
                    len(retry_ends) == 1 and retry_ends[0].get("toolName") == "web_search",
                    "web_search HTTP %s expected 1 tool end, saw %r"
                    % (label, [event.get("toolName") for event in retry_ends]),
                )
                error_text = result_text(retry_ends[0])
                require(
                    retry_ends[0].get("isError") is True,
                    "web_search HTTP %s did not fail: %s" % (label, error_text[:400]),
                )
                require(
                    DECLINED_TEXT not in error_text,
                    "web_search HTTP %s failed by gate decline, not an HTTP error: %s"
                    % (label, error_text[:400]),
                )
                require(
                    error_text.strip() != "",
                    "web_search HTTP %s returned no error text" % label,
                )
            require(
                not client.ui_requests(sid),
                "web_search rate-limit/bot-challenge turns asked for approval",
            )
        return "web_search skips ads, unwraps DuckDuckGo redirects, limits to maxResults, and errors cleanly on 429/202"
    finally:
        server.stop()


@scenario("hashline_edit")
def scenario_hashline_edit(runtime, fake, root):
    # Hashline read/grep/edit end to end: anchors match between read and grep, edits check
    # hashes and preserve CRLF, stale anchors are refused with the live anchor, and the
    # existing oldText/newText fallback, gate boundaries, codemode and image reads hold.
    work = root / "work"
    work.mkdir(parents=True, exist_ok=True)
    long_line = "longline-" + "a" * 660 + "-needle_long"
    require(len(long_line) > 600, "fixture long line is not over 600 characters")
    main_lines = ["alpha", "beta", "gamma", "delta", "epsilon", "zeta", long_line, "omega"]
    main_path = work / "main.txt"
    main_path.write_text("\n".join(main_lines) + "\n", encoding="utf-8")
    crlf_path = work / "crlf.txt"
    crlf_path.write_bytes(b"crlf-one\r\ncrlf-two\r\ncrlf-three\r\n")
    stale_path = work / "stale.txt"
    stale_path.write_text("stale-one\nstale-two\nstale-three\n", encoding="utf-8")
    fallback_path = work / "fallback.txt"
    fallback_path.write_text("first\nold line\nlast\n", encoding="utf-8")
    codemode_path = work / "codemode.txt"
    codemode_path.write_text("codemode-original\ncodemode-second\n", encoding="utf-8")
    png_path = work / "pixel.png"
    png_bytes = base64.b64decode(
        "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNk+M9QDwADhgGAWjR9awAAAABJRU5ErkJggg=="
    )
    png_path.write_bytes(png_bytes)
    model = model_config(fake.port)
    model["model"]["input"] = ["text", "image"]

    with running(runtime, root) as client:
        def tool_turn(session_id, marker, call):
            fake.register(marker, [[call], "Done."])
            mark = client.mark(session_id)
            send_prompt(client, session_id, marker)
            wait_agent_end(client, session_id, mark)
            ends = tool_ends(client.events(session_id, mark))
            require(len(ends) == 1, "%s: expected 1 tool end, saw %d" % (marker, len(ends)))
            return ends[0]

        def read_turn(session_id, marker, path, **extra):
            arguments = {"path": str(path)}
            arguments.update(extra)
            end = tool_turn(session_id, marker, {"name": "read", "arguments": arguments})
            require(end.get("isError") is not True, "%s: read failed: %s" % (marker, result_text(end)[:400]))
            return end

        def edit_turn(session_id, marker, arguments):
            return tool_turn(session_id, marker, {"name": "edit", "arguments": arguments})

        def require_edit_patch(end, label, removed=(), added=()):
            require(end.get("isError") is not True, "%s: edit failed: %s" % (label, result_text(end)[:400]))
            result = end.get("result")
            details = result.get("details") if isinstance(result, dict) else None
            require(isinstance(details, dict), "%s: edit result has no details: %r" % (label, result))
            patch = details.get("patch")
            require(isinstance(patch, str) and patch.strip(), "%s: details.patch is missing: %r" % (label, details))
            require("@@" in patch, "%s: patch has no @@ hunk: %r" % (label, patch[:300]))
            patch_lines = patch.splitlines()
            if added:
                require(
                    any(line.startswith("+") and not line.startswith("+++") for line in patch_lines),
                    "%s: patch has no + line: %r" % (label, patch[:300]),
                )
            if removed:
                require(
                    any(line.startswith("-") and not line.startswith("---") for line in patch_lines),
                    "%s: patch has no - line: %r" % (label, patch[:300]),
                )
            for text in removed:
                require("-" + text in patch_lines, "%s: patch lost removed line %r: %r" % (label, text, patch[:500]))
            for text in added:
                require("+" + text in patch_lines, "%s: patch lost added line %r: %r" % (label, text, patch[:500]))
            diff = details.get("diff")
            require(isinstance(diff, str) and diff.strip(), "%s: details.diff is missing: %r" % (label, details))
            return patch

        sid = "hashline-main"
        open_session(client, fake, sid, api_key=new_key(), gate=gate_config("fullAccess"), cwd=work, model=model)

        # a) Full and sliced reads carry true line numbers and 2-char hashes; grep hashes agree.
        anchors = parse_hashlines(result_text(read_turn(sid, "TIVANO_FAKE_HASHLINE_READ_MAIN", main_path)))
        require(sorted(anchors) == list(range(1, len(main_lines) + 1)),
                "read main.txt returned lines %r" % sorted(anchors))
        for number, expected_content in enumerate(main_lines, start=1):
            require(
                anchors[number][1] == expected_content,
                "read main.txt line %d is %r, expected %r"
                % (number, anchors[number][1][:80], expected_content[:80]),
            )
        sliced = parse_hashlines(result_text(read_turn(
            sid, "TIVANO_FAKE_HASHLINE_READ_SLICE", main_path, offset=2, limit=2)), notices=True)
        require(sorted(sliced) == [2, 3], "read offset=2 limit=2 returned lines %r" % sorted(sliced))
        for number in (2, 3):
            require(sliced[number] == anchors[number],
                    "offset read line %d %r != full read %r" % (number, sliced[number], anchors[number]))

        grep_end = tool_turn(sid, "TIVANO_FAKE_HASHLINE_GREP_LONG",
                             {"name": "grep", "arguments": {"pattern": "needle_long", "path": str(main_path)}})
        require(grep_end.get("isError") is not True, "grep failed: %s" % result_text(grep_end)[:300])
        grep_text = result_text(grep_end).strip()
        grep_lines = [line for line in grep_text.split("\n") if line and not line.startswith("[")]
        require(len(grep_lines) == 1, "grep long line output %r" % grep_text[:300])
        grep_match = re.fullmatch(r"main\.txt:7#(%s)\| (.+)" % HASH_PAIR, grep_lines[0])
        require(grep_match is not None, "grep long line is not `main.txt:7#HASH| text`: %r" % grep_lines[0][:200])
        require(grep_match.group(1) == anchors[7][0],
                "grep hash %s != read hash %s on the >600-char line" % (grep_match.group(1), anchors[7][0]))
        require(grep_match.group(2).startswith(long_line[:60]),
                "grep long line text %r does not match the line" % grep_match.group(2)[:80])

        # b) Hashline edit operations, patch/diff details, CRLF preservation.
        expected = list(main_lines)

        anchors = parse_hashlines(result_text(read_turn(sid, "TIVANO_FAKE_HASHLINE_READ_E1", main_path)))
        end = edit_turn(sid, "TIVANO_FAKE_HASHLINE_EDIT_REPLACE", {
            "path": str(main_path),
            "edits": [{"op": "replace", "pos": "2#" + anchors[2][0], "lines": ["beta-replaced"]}],
        })
        require_edit_patch(end, "replace single line", removed=["beta"], added=["beta-replaced"])
        expected[1] = "beta-replaced"
        require(main_path.read_text(encoding="utf-8") == "\n".join(expected) + "\n",
                "replace single line wrote %r" % main_path.read_text(encoding="utf-8"))

        anchors = parse_hashlines(result_text(read_turn(sid, "TIVANO_FAKE_HASHLINE_READ_E2", main_path)))
        end = edit_turn(sid, "TIVANO_FAKE_HASHLINE_EDIT_RANGE", {
            "path": str(main_path),
            "edits": [{
                "op": "replace",
                "pos": "3#%s..4#%s" % (anchors[3][0], anchors[4][0]),
                "lines": ["gamma-delta"],
            }],
        })
        require_edit_patch(end, "replace range", removed=["gamma", "delta"], added=["gamma-delta"])
        expected[2:4] = ["gamma-delta"]
        require(main_path.read_text(encoding="utf-8") == "\n".join(expected) + "\n",
                "replace range wrote %r" % main_path.read_text(encoding="utf-8"))

        anchors = parse_hashlines(result_text(read_turn(sid, "TIVANO_FAKE_HASHLINE_READ_E3", main_path)))
        end = edit_turn(sid, "TIVANO_FAKE_HASHLINE_EDIT_INSERT_AFTER", {
            "path": str(main_path),
            "edits": [{"op": "insert_after", "pos": "1#" + anchors[1][0], "lines": ["after-alpha"]}],
        })
        require_edit_patch(end, "insert_after", added=["after-alpha"])
        expected.insert(1, "after-alpha")
        require(main_path.read_text(encoding="utf-8") == "\n".join(expected) + "\n",
                "insert_after wrote %r" % main_path.read_text(encoding="utf-8"))

        anchors = parse_hashlines(result_text(read_turn(sid, "TIVANO_FAKE_HASHLINE_READ_E4", main_path)))
        require(anchors[5][1] == "epsilon", "expected epsilon at line 5, got %r" % (anchors[5],))
        end = edit_turn(sid, "TIVANO_FAKE_HASHLINE_EDIT_INSERT_BEFORE", {
            "path": str(main_path),
            "edits": [{"op": "insert_before", "pos": "5#" + anchors[5][0], "lines": ["before-epsilon"]}],
        })
        require_edit_patch(end, "insert_before", added=["before-epsilon"])
        expected.insert(4, "before-epsilon")
        require(main_path.read_text(encoding="utf-8") == "\n".join(expected) + "\n",
                "insert_before wrote %r" % main_path.read_text(encoding="utf-8"))

        anchors = parse_hashlines(result_text(read_turn(sid, "TIVANO_FAKE_HASHLINE_READ_E5", main_path)))
        require(anchors[6][1] == "epsilon", "expected epsilon at line 6, got %r" % (anchors[6],))
        end = edit_turn(sid, "TIVANO_FAKE_HASHLINE_EDIT_DELETE", {
            "path": str(main_path),
            "edits": [{"op": "delete", "pos": "6#" + anchors[6][0], "lines": []}],
        })
        require_edit_patch(end, "delete", removed=["epsilon"])
        del expected[5]
        require(main_path.read_text(encoding="utf-8") == "\n".join(expected) + "\n",
                "delete wrote %r" % main_path.read_text(encoding="utf-8"))

        crlf_anchors = parse_hashlines(result_text(read_turn(sid, "TIVANO_FAKE_HASHLINE_READ_CRLF", crlf_path)))
        require(sorted(crlf_anchors) == [1, 2, 3], "crlf read lines %r" % sorted(crlf_anchors))
        require([crlf_anchors[n][1] for n in (1, 2, 3)] == ["crlf-one", "crlf-two", "crlf-three"],
                "crlf read contents %r" % [crlf_anchors[n][1] for n in (1, 2, 3)])
        end = edit_turn(sid, "TIVANO_FAKE_HASHLINE_EDIT_CRLF", {
            "path": str(crlf_path),
            "edits": [
                {"op": "replace", "pos": "2#" + crlf_anchors[2][0], "lines": ["crlf-two-new"]},
                {"op": "insert_after", "pos": "3#" + crlf_anchors[3][0], "lines": ["crlf-after"]},
            ],
        })
        require_edit_patch(end, "crlf edit", removed=["crlf-two"], added=["crlf-two-new", "crlf-after"])
        require(crlf_path.read_bytes() == b"crlf-one\r\ncrlf-two-new\r\ncrlf-three\r\ncrlf-after\r\n",
                "CRLF edit wrote %r" % crlf_path.read_bytes())

        mixed_path = work / "mixed.txt"
        mixed_path.write_bytes(b"keep-crlf\r\nedit-lf\nkeep-crlf-end\r\n")
        mixed_anchors = parse_hashlines(result_text(read_turn(sid, "TIVANO_FAKE_HASHLINE_READ_MIXED", mixed_path)))
        end = edit_turn(sid, "TIVANO_FAKE_HASHLINE_EDIT_MIXED", {
            "path": str(mixed_path),
            "edits": [{"op": "replace", "pos": "2#" + mixed_anchors[2][0], "lines": ["edited-lf"]}],
        })
        require_edit_patch(end, "mixed eol edit", removed=["edit-lf"], added=["edited-lf"])
        require(mixed_path.read_bytes() == b"keep-crlf\r\nedited-lf\nkeep-crlf-end\r\n",
                "mixed EOL edit rewrote untouched line endings: %r" % mixed_path.read_bytes())

        # c) Stale hash: mutate the line on disk, edit with the stale anchor, expect refusal + live anchor.
        stale_anchors = parse_hashlines(result_text(read_turn(sid, "TIVANO_FAKE_HASHLINE_READ_STALE", stale_path)))
        stale_hash = stale_anchors[2][0]
        mutated_text = "stale-two-mutated"
        fresh = None
        for attempt in range(4):
            stale_path.write_text("stale-one\n%s\nstale-three\n" % mutated_text, encoding="utf-8")
            fresh = parse_hashlines(result_text(read_turn(
                sid, "TIVANO_FAKE_HASHLINE_READ_STALE_FRESH_%d" % attempt, stale_path)))
            if fresh[2][0] != stale_hash:
                break
            mutated_text += "-again"
        require(fresh is not None and fresh[2][0] != stale_hash,
                "could not mutate stale.txt to a hash different from %s" % stale_hash)
        mutated_disk = "stale-one\n%s\nstale-three\n" % mutated_text
        end = edit_turn(sid, "TIVANO_FAKE_HASHLINE_EDIT_STALE", {
            "path": str(stale_path),
            "edits": [{"op": "replace", "pos": "2#" + stale_hash, "lines": ["must-not-write"]}],
        })
        require(end.get("isError") is True, "stale hash edit did not fail: %s" % result_text(end)[:300])
        require(stale_path.read_text(encoding="utf-8") == mutated_disk,
                "stale hash edit changed the file on disk: %r" % stale_path.read_text(encoding="utf-8"))
        stale_error = result_text(end)
        require(">>> " in stale_error, "stale hash error has no `>>> ` marker: %r" % stale_error[:400])
        fresh_anchor = "2#%s" % fresh[2][0]
        require(fresh_anchor + "| " in stale_error,
                "stale hash error does not show the live anchor %r: %r" % (fresh_anchor, stale_error[:400]))

        # Whitespace / indentation change must also invalidate the hash and refuse stale edits.
        indent_path = work / "indent.py"
        indent_path.write_text("def f():\n    return 1\n", encoding="utf-8")
        indent_anchors = parse_hashlines(result_text(read_turn(sid, "TIVANO_FAKE_HASHLINE_READ_INDENT", indent_path)))
        old_indent_hash = indent_anchors[2][0]
        indent_path.write_text("def f():\n        return 1\n", encoding="utf-8")
        new_indent_anchors = parse_hashlines(result_text(read_turn(sid, "TIVANO_FAKE_HASHLINE_READ_INDENT2", indent_path)))
        require(new_indent_anchors[2][0] != old_indent_hash,
                "indentation change kept identical line hash %s" % old_indent_hash)
        end = edit_turn(sid, "TIVANO_FAKE_HASHLINE_EDIT_INDENT_STALE", {
            "path": str(indent_path),
            "edits": [{"op": "replace", "pos": "2#" + old_indent_hash, "lines": ["    return 2"]}],
        })
        require(end.get("isError") is True, "stale indentation edit succeeded unexpectedly")
        require(indent_path.read_text(encoding="utf-8") == "def f():\n        return 1\n",
                "stale indentation edit mutated disk")

        # Multiline replace/delete must also validate interior lines observed on read.
        interior_path = work / "interior.txt"
        interior_path.write_text("keep-1\nstart-2\nmid-3\nend-4\nkeep-5\n", encoding="utf-8")
        int_anchors = parse_hashlines(result_text(read_turn(sid, "TIVANO_FAKE_HASHLINE_READ_INT", interior_path)))
        interior_path.write_text("keep-1\nstart-2\nmid-3-changed\nend-4\nkeep-5\n", encoding="utf-8")
        end = edit_turn(sid, "TIVANO_FAKE_HASHLINE_EDIT_INT_STALE", {
            "path": str(interior_path),
            "edits": [{"op": "replace", "pos": "2#" + int_anchors[2][0], "end": "4#" + int_anchors[4][0], "lines": ["replaced-block"]}],
        })
        require(end.get("isError") is True, "multiline edit overwrote mutated interior line")
        require(interior_path.read_text(encoding="utf-8") == "keep-1\nstart-2\nmid-3-changed\nend-4\nkeep-5\n",
                "rejected interior-line edit mutated disk")
        int_err = result_text(end)
        require(">>> 3#" in int_err and "mid-3-changed" in int_err,
                "interior mismatch error missing live anchor for line 3: %r" % int_err[:400])
        # Retry succeeds once the mismatch context revealed the live interior line.
        end = edit_turn(sid, "TIVANO_FAKE_HASHLINE_EDIT_INT_RETRY", {
            "path": str(interior_path),
            "edits": [{"op": "replace", "pos": "2#" + int_anchors[2][0], "end": "4#" + int_anchors[4][0], "lines": ["replaced-block"]}],
        })
        require(end.get("isError") is not True, "multiline retry after reveal failed: %s" % result_text(end)[:400])
        require(interior_path.read_text(encoding="utf-8") == "keep-1\nreplaced-block\nkeep-5\n",
                "multiline retry wrote %r" % interior_path.read_text(encoding="utf-8"))

        # Explicit anchors must also compare the full observed 32-bit hash even on an 8-bit tag collision.
        collision_path = work / "collision.txt"
        candidates_lines = ["collision-candidate-%d" % i for i in range(600)]
        collision_path.write_text("\n".join(candidates_lines) + "\n", encoding="utf-8")
        cand_anchors = parse_hashlines(result_text(read_turn(sid, "TIVANO_FAKE_HASHLINE_READ_COLLIDE_SCAN", collision_path)))
        seen_tag = {}
        line_a = line_b = colliding_tag = None
        for idx in range(1, len(candidates_lines) + 1):
            tag, content = cand_anchors[idx]
            if tag in seen_tag and seen_tag[tag] != content:
                line_a, line_b, colliding_tag = seen_tag[tag], content, tag
                break
            seen_tag[tag] = content
        require(line_a is not None and line_b is not None, "could not find two lines sharing an 8-bit hash tag")
        collision_path.write_text(line_a + "\n", encoding="utf-8")
        c1_anchors = parse_hashlines(result_text(read_turn(sid, "TIVANO_FAKE_HASHLINE_READ_COLLIDE1", collision_path)))
        require(c1_anchors[1][0] == colliding_tag, "expected tag %s for line_a, got %s" % (colliding_tag, c1_anchors[1][0]))
        collision_path.write_text(line_b + "\n", encoding="utf-8")
        end = edit_turn(sid, "TIVANO_FAKE_HASHLINE_EDIT_COLLIDE_STALE", {
            "path": str(collision_path),
            "edits": [{"op": "replace", "pos": "1#" + colliding_tag, "lines": ["must-not-overwrite-collision"]}],
        })
        require(end.get("isError") is True,
                "edit silently overwrote a different line sharing the same 8-bit hash %s" % colliding_tag)
        require(collision_path.read_text(encoding="utf-8") == line_b + "\n",
                "rejected 8-bit collision edit mutated disk")
        # Retry succeeds after mismatch context revealed line_b's full 32-bit hash.
        end = edit_turn(sid, "TIVANO_FAKE_HASHLINE_EDIT_COLLIDE_RETRY", {
            "path": str(collision_path),
            "edits": [{"op": "replace", "pos": "1#" + colliding_tag, "lines": ["after-collision-reveal"]}],
        })
        require(end.get("isError") is not True, "collision retry failed: %s" % result_text(end)[:400])
        require(collision_path.read_text(encoding="utf-8") == "after-collision-reveal\n",
                "collision retry wrote %r" % collision_path.read_text(encoding="utf-8"))

        # d) Backwards-compatible oldText/newText edits still work.
        end = edit_turn(sid, "TIVANO_FAKE_HASHLINE_EDIT_FALLBACK", {
            "path": str(fallback_path),
            "edits": [{"oldText": "old line", "newText": "new line"}],
        })
        require(end.get("isError") is not True, "oldText/newText fallback failed: %s" % result_text(end)[:400])
        require(fallback_path.read_text(encoding="utf-8") == "first\nnew line\nlast\n",
                "oldText/newText fallback wrote %r" % fallback_path.read_text(encoding="utf-8"))

        # f) Image reads stay image content blocks, not UTF-8 hashlines.
        image_end = read_turn(sid, "TIVANO_FAKE_HASHLINE_READ_IMAGE", png_path)
        result = image_end.get("result")
        blocks = result.get("content") if isinstance(result, dict) else None
        require(isinstance(blocks, list) and blocks, "image read result content %r" % (blocks,))
        images = [block for block in blocks if isinstance(block, dict) and block.get("type") == "image"]
        require(len(images) == 1, "image read did not return one image block: %r" % (blocks,))
        image = images[0]
        source = image.get("source") if isinstance(image.get("source"), dict) else {}
        mime = image.get("mimeType") or source.get("media_type")
        require(mime == "image/png", "image mimeType %r" % (mime,))
        data = image.get("data") or source.get("data")
        require(isinstance(data, str), "image data is not base64 text: %r" % (type(data),))
        try:
            decoded = base64.b64decode(data, validate=True)
        except ValueError as error:
            raise CheckError("image data is not valid base64: %s" % error)
        require(decoded == png_bytes, "image read did not return the original PNG bytes")
        for block in blocks:
            if isinstance(block, dict) and block.get("type") == "text":
                text = block.get("text") or ""
                require(not re.search(r"^\d+#%s\| " % HASH_PAIR, text, re.M),
                        "image read was rendered as hashlines: %r" % text[:200])
                require("\ufffd" not in text, "image read decoded the PNG as UTF-8: %r" % text[:200])
        client.request({"type": "close_session", "session": sid}, expect_success=True)

        # e) Gate integration: readOnlyFiles blocks, outside cwd and additionalDirectories ask outsideChange.
        protected = work / "protected.txt"
        protected.write_text("protected-one\nprotected-two\n", encoding="utf-8")
        ro_sid = "hashline-readonly"
        open_session(client, fake, ro_sid, api_key=new_key(), gate=gate_config("fullAccess"),
                     cwd=work, read_only_files=[protected])
        ro_anchors = parse_hashlines(result_text(read_turn(ro_sid, "TIVANO_FAKE_HASHLINE_READ_RO", protected)))
        end = edit_turn(ro_sid, "TIVANO_FAKE_HASHLINE_EDIT_RO", {
            "path": str(protected),
            "edits": [{"op": "replace", "pos": "1#" + ro_anchors[1][0], "lines": ["changed"]}],
        })
        require(end.get("isError") is True, "readOnlyFiles hashline edit was not blocked: %s" % result_text(end)[:300])
        ro_error = result_text(end).lower()
        require("read-only" in ro_error or "read only" in ro_error,
                "readOnlyFiles hashline edit error %r" % result_text(end)[:300])
        require(protected.read_text(encoding="utf-8") == "protected-one\nprotected-two\n",
                "readOnlyFiles hashline edit changed the file")
        require(not client.ui_requests(ro_sid), "readOnlyFiles hashline edit asked for approval")
        client.request({"type": "close_session", "session": ro_sid}, expect_success=True)

        outside = root / "outside"
        extra = root / "extra"
        outside.mkdir(parents=True, exist_ok=True)
        extra.mkdir(parents=True, exist_ok=True)
        secret = outside / "secret.txt"
        secret.write_text("outside-one\noutside-two\n", encoding="utf-8")
        shared = extra / "shared.txt"
        shared.write_text("shared-one\nshared-two\n", encoding="utf-8")
        out_sid = "hashline-outside"
        asked = []

        def outside_policy(request):
            payload = gate_payload(request)
            asked.append((payload.get("kind"), payload.get("outsidePath")))
            return {"value": "Allow" if payload.get("kind") == "outsideRead" else "Deny"}

        client.set_ui_policy(out_sid, outside_policy)
        open_session(client, fake, out_sid, api_key=new_key(), gate=gate_config("autoAcceptEdits"),
                     cwd=work, additional_directories=[extra])
        shared_anchors = parse_hashlines(result_text(read_turn(out_sid, "TIVANO_FAKE_HASHLINE_READ_SHARED", shared)))
        secret_anchors = parse_hashlines(result_text(read_turn(out_sid, "TIVANO_FAKE_HASHLINE_READ_SECRET", secret)))
        end = edit_turn(out_sid, "TIVANO_FAKE_HASHLINE_EDIT_SHARED", {
            "path": str(shared),
            "edits": [{"op": "replace", "pos": "1#" + shared_anchors[1][0], "lines": ["changed"]}],
        })
        require(end.get("isError") is True and DECLINED_TEXT in result_text(end),
                "outsideChange in additionalDirectories was not declined: %s" % result_text(end)[:300])
        end = edit_turn(out_sid, "TIVANO_FAKE_HASHLINE_EDIT_SECRET", {
            "path": str(secret),
            "edits": [{"op": "replace", "pos": "1#" + secret_anchors[1][0], "lines": ["changed"]}],
        })
        require(end.get("isError") is True and DECLINED_TEXT in result_text(end),
                "outsideChange outside cwd was not declined: %s" % result_text(end)[:300])
        require(
            asked == [
                ("outsideRead", os.path.realpath(secret)),
                ("outsideChange", os.path.realpath(shared)),
                ("outsideChange", os.path.realpath(secret)),
            ],
            "hashline outside approvals %r" % (asked,),
        )
        require(shared.read_text(encoding="utf-8") == "shared-one\nshared-two\n",
                "declined outsideChange edit in additionalDirectories changed the file")
        require(secret.read_text(encoding="utf-8") == "outside-one\noutside-two\n",
                "declined outsideChange edit outside cwd changed the file")
        client.request({"type": "close_session", "session": out_sid}, expect_success=True)

        # macOS screenshot filename fallback symlink pointing outside cwd must still trigger outsideRead.
        fallback_link = work / "Shot 10\u202FAM.txt"
        if fallback_link.exists() or fallback_link.is_symlink():
            fallback_link.unlink()
        fallback_link.symlink_to(secret)
        fb_sid = "hashline-fallback-symlink"
        fb_asked = []

        def fb_policy(request):
            payload = gate_payload(request)
            fb_asked.append((payload.get("kind"), payload.get("outsidePath")))
            return {"value": "Deny"}

        client.set_ui_policy(fb_sid, fb_policy)
        open_session(client, fake, fb_sid, api_key=new_key(), gate=gate_config("supervised"), cwd=work)
        fb_end = tool_turn(fb_sid, "TIVANO_FAKE_HASHLINE_FALLBACK_OUTSIDE",
                           {"name": "read", "arguments": {"path": "Shot 10 AM.txt"}})
        require(fb_end.get("isError") is True and DECLINED_TEXT in result_text(fb_end),
                "fallback symlink outside read was not declined: %s" % result_text(fb_end)[:300])
        require("outside-one" not in result_text(fb_end),
                "fallback symlink outside read leaked secret contents")
        require(fb_asked == [("outsideRead", os.path.realpath(secret))],
                "fallback symlink outside approvals %r" % (fb_asked,))
        client.request({"type": "close_session", "session": fb_sid}, expect_success=True)

        # e) Codemode: read returns text with anchors, edit mutates and passes the gate.
        code = (
            "const readResult = await tools.read({ path: 'codemode.txt' });\n"
            "let body = typeof readResult === 'string' ? readResult : (readResult.output || readResult.text || '');\n"
            "if (!body && Array.isArray(readResult.content)) {\n"
            "  body = readResult.content.map((block) => (block && block.text) || '').join('');\n"
            "}\n"
            "if (!body) body = JSON.stringify(readResult);\n"
            "text(body);\n"
            "const match = body.match(/^1#([A-Z]{2})[|] /m);\n"
            "if (!match) throw new Error('read returned no hashline anchor: ' + body);\n"
            "const edited = await tools.edit({ path: 'codemode.txt', edits: [{ op: 'replace', pos: '1#' + match[1], lines: ['codemode-edited'] }] });\n"
            "return 'codemode-edit:' + JSON.stringify(edited).slice(0, 120);\n"
        )
        code_sid, code_mark = run_gate_case(
            client, fake, root, "hashline-codemode",
            gate=gate_config("autoAcceptEdits"),
            steps=[codemode_step(code), "Done."],
            marker="TIVANO_FAKE_HASHLINE_CODEMODE", answer="Deny")
        scripts, nested = split_script_ends(client.events(code_sid, code_mark))
        require(len(scripts) == 1, "codemode expected 1 script, saw %d" % len(scripts))
        require(scripts[0].get("isError") is not True, "codemode script failed: %s" % result_text(scripts[0])[:600])
        script_text = result_text(scripts[0])
        require(re.search(r"^1#%s\| codemode-original$" % HASH_PAIR, script_text, re.M),
                "codemode read returned no hashline: %r" % script_text[:400])
        require(sorted(event.get("toolName") for event in nested) == ["edit", "read"],
                "codemode nested calls %r" % [event.get("toolName") for event in nested])
        for event in nested:
            require(event.get("isError") is not True,
                    "codemode nested %s failed: %s" % (event.get("toolName"), result_text(event)[:300]))
        require(not client.ui_requests(code_sid), "codemode hashline edit asked for approval under autoAcceptEdits")
        require(codemode_path.read_text(encoding="utf-8") == "codemode-edited\ncodemode-second\n",
                "codemode hashline edit wrote %r" % codemode_path.read_text(encoding="utf-8"))

    return (
        "read/grep hashes agree (incl. >600-char line); replace/range/insert/delete with patch+diff "
        "and CRLF kept; stale hash refused with live anchor; oldText fallback; readOnlyFiles/outsideChange/"
        "codemode gates; image read preserved"
    )


def wire_model(fake, sid, model_id, *, api="openai-completions", off="omit", fmt="openai"):
    model = model_config(fake.port, api=api, provider="tivano-" + sid, model_id=model_id)
    levels = {level: level for level in ("off", "minimal", "low", "medium", "high", "xhigh", "max")}
    model["authHeader"] = False
    model["wire"] = {"reasoningOff": off}
    if api == "anthropic-messages":
        model["compat"] = {"supportsEagerToolInputStreaming": False, "forceAdaptiveThinking": True,
                           "supportsCacheControlOnTools": False}
        model["wire"]["stripMessageExtras"] = True
        levels["minimal"] = "low"
    elif api == "openai-responses":
        model["compat"] = {"promptCacheKeyMode": "disabled", "supportsMaxOutputTokens": True}
    else:
        model["compat"] = {"promptCacheKeyMode": "disabled", "supportsStore": False,
                           "maxTokensField": "max_tokens", "thinkingFormat": fmt,
                           "supportsReasoningEffort": True, "zaiToolStream": fmt == "zai"}
        if fmt in ("zai", "deepseek"):
            levels.update(minimal="low", medium="high", xhigh="max")
    model["model"].update(reasoning=True, thinkingLevelMap=levels)
    return model


def wire_turn(client, fake, sid, model, level, *, errors=(), fails=False, key=None):
    marker = "TIVANO_WIRE_" + sid + "_END"
    fake.register(marker, ["Wire success."], errors=errors)
    open_session(client, fake, sid, api_key=key or new_key(), model=model, thinking_level=level)
    mark = client.mark(sid)
    send_prompt(client, sid, marker)
    wait_agent_end(client, sid, mark)
    requests = [r for r in fake.requests() if r["marker"] == marker]
    expected = 1 if fails else 1 + len(errors)
    require(len(requests) == expected, "%s: expected %d attempts, saw %d" % (sid, expected, len(requests)))
    ends = assistant_message_ends(client.events(sid, mark))
    require(ends, sid + ": missing assistant result")
    if fails:
        require(ends[-1]["message"].get("stopReason") == "error", sid + ": expected failed turn")
    else:
        require(event_message_text(ends[-1]) == "Wire success.", sid + ": turn did not finish")
    return requests[-1]


@scenario("project_guidance")
def scenario_project_guidance(runtime, fake, root):
    # Pi loads every AGENTS.md from the filesystem root down with no size limit; the nearest files
    # get a 32 KB budget, and one over 16 KB or past the budget is named with a pointer instead.
    marker = "TIVANO_FAKE_PROJECT_GUIDANCE"
    fake.register(marker, ["Guided."])
    base = root / "guidance"
    files = {
        "RULE_FAR": (base, 10_000),
        "RULE_HUGE": (base / "a", 17_000),
        "RULE_MID": (base / "a" / "b", 15_000),
        "RULE_NEAR": (base / "a" / "b" / "c", 15_000),
    }
    for rule, (directory, filler) in files.items():
        directory.mkdir(parents=True, exist_ok=True)
        (directory / "AGENTS.md").write_text(rule + "\n" + "x" * filler + "\n", encoding="utf-8")
    with running(runtime, root) as client:
        sid = "guidance"
        open_session(client, fake, sid, api_key=new_key(), cwd=files["RULE_NEAR"][0])
        mark = client.mark(sid)
        send_prompt(client, sid, marker)
        wait_agent_end(client, sid, mark)
        requests = [request for request in fake.requests() if request["marker"] == marker]
        require(len(requests) == 1, "expected 1 fake request, saw %d" % len(requests))
        body = json.dumps(requests[0]["body"])
        for rule in ("RULE_NEAR", "RULE_MID"):
            require(rule in body, "%s was not in the prompt" % rule)
        for rule in ("RULE_HUGE", "RULE_FAR"):
            require(rule not in body, "%s went into the prompt past the budget" % rule)
            pointer = "%s/AGENTS.md" % files[rule][0].resolve()
            require(pointer in body, "the prompt does not name %s" % pointer)
        require(body.count("too large to include here") == 2, "expected 2 read-it pointers")
        return "nearest two files in; one over 16 KB and one past 32 KB named instead"


@scenario("wire_messages")
def scenario_wire_messages(runtime, fake, root):
    with running(runtime, root) as client:
        for sid, name, level, off, expected in (
            ("opus-high", "opus-5-5", "high", "adaptive", "adaptive"),
            ("opus-off", "opus-5-5", "off", "adaptive", "adaptive"),
            ("sonnet-off", "sonnet-5-5", "off", "between_tools", "between_tools"),
            ("older-off", "opus-4-7", "off", "omit", None),
        ):
            model = wire_model(fake, sid, "claude-" + name, api="anthropic-messages", off=off)
            model["authHeader"] = True
            model["wire"]["bearerOnly"] = True
            key = new_key()
            request = wire_turn(client, fake, sid, model, level, key=key)
            body, headers = request["body"], request["headers"]
            require(headers.get("authorization") == "Bearer " + key and "x-api-key" not in headers,
                    sid + ": expected only Bearer auth")
            require("anthropic-beta" not in headers and "betas" not in body, sid + ": unexpected beta")
            require(body.get("tools") and all("eager_input_streaming" not in t for t in body["tools"]),
                    sid + ": unexpected eager streaming or missing tools")
            if expected:
                require(body.get("thinking") == {"type": expected}, sid + ": wrong thinking shape")
                require(body.get("output_config") == {"effort": "high" if level == "high" else "low"},
                        sid + ": wrong adaptive effort")
            else:
                require("thinking" not in body and "output_config" not in body, sid + ": expected omission")
        # OpenCode Go/Zen `/v1/messages` gateway: `authHeader: false` and no `bearerOnly` -> sends `x-api-key`, not Bearer.
        api_key_model = wire_model(fake, "opencode-xapikey", "claude-haiku-5-5", api="anthropic-messages", off="omit")
        api_key_model["authHeader"] = False
        api_key_model["headers"] = {"x-opencode-session": "tivano-check-1"}
        api_key_val = new_key()
        api_key_req = wire_turn(client, fake, "opencode-xapikey", api_key_model, "low", key=api_key_val)
        require(api_key_req["headers"].get("x-api-key") == api_key_val
                and "authorization" not in api_key_req["headers"]
                and api_key_req["headers"].get("x-opencode-session") == "tivano-check-1"
                and "anthropic-beta" not in api_key_req["headers"],
                "opencode-xapikey: expected x-api-key + x-opencode-session without Bearer or beta")
        for cap in (2048, 1024, 40000):
            sid = "budget-%d" % cap
            model = wire_model(fake, sid, "claude-opus-4-6", api="anthropic-messages")
            model["model"]["maxTokens"] = cap
            model["compat"]["forceAdaptiveThinking"] = False
            model["wire"].update(bearerOnly=True, thinkingBudgets={
                "minimal": 1024, "low": 2048, "medium": 8192, "high": 16384, "xhigh": 32768, "max": 32768})
            model["headers"] = {"X-Api-Key": "fixture-owned", "Authorization": "fixture-auth"}
            req = wire_turn(client, fake, sid, model, "max")
            require(req["headers"].get("x-api-key") == "fixture-owned"
                    and req["headers"].get("authorization") == "fixture-auth", sid + ": lost own headers")
            body = req["body"]
            require("anthropic-beta" not in req["headers"], sid + ": unexpected budget beta")
            limit = body["max_tokens"]
            require(0 < limit <= cap, sid + ": ignored output cap")
            if limit <= 1024:
                require("thinking" not in body, sid + ": budget too small")
            else:
                require(body.get("thinking") == {"type": "enabled", "budget_tokens": min(32768, limit - 1)},
                        sid + ": incorrect budget")
    return "adaptive, off, budget, gateway headers and tools"


@scenario("wire_openai")
def scenario_wire_openai(runtime, fake, root):
    with running(runtime, root) as client:
        model = wire_model(fake, "custom", "vendor/gpt-5")
        model["compat"]["maxTokensField"] = "max_completion_tokens"
        model["wire"]["parallelToolCalls"] = False
        body = wire_turn(client, fake, "custom", model, "off")["body"]
        require(body.get("max_completion_tokens") and "max_tokens" not in body, "wrong GPT cap")
        require(body.get("tools") and body.get("parallel_tool_calls") is False, "parallel calls enabled")
        require(not {"reasoning_effort", "store", "prompt_cache_key"}.intersection(body), "unexpected Chat fields")
        for sid, name, fmt, off, expected in (
            ("glm-off", "glm-5.3", "zai", "omit", {}),
            ("ds-off", "deepseek-v4-pro", "deepseek", "disabled", {"thinking": {"type": "disabled"}}),
            ("router-off", "other", "openrouter", "nestedNone", {"reasoning": {"effort": "none"}}),
            ("forced-off", "o3", "openrouter", "omit", {}),
            ("none", "gpt-5.4", "openai", "none", {"reasoning_effort": "none"}),
        ):
            model = wire_model(fake, sid, name, fmt=fmt, off=off)
            if off == "none":
                model["model"]["thinkingLevelMap"]["off"] = "none"
            body = wire_turn(client, fake, sid, model, "off")["body"]
            actual = {k: body[k] for k in ("thinking", "reasoning", "reasoning_effort") if k in body}
            require(actual == expected, sid + ": incorrect off shape")
        model = wire_model(fake, "no-format", "custom")
        model["compat"]["supportsReasoningEffort"] = False
        body = wire_turn(client, fake, "no-format", model, "high")["body"]
        require(not {"reasoning_effort", "reasoning", "thinking"}.intersection(body), "reasoning not suppressed")
        model = wire_model(fake, "glm-max", "glm-5.3", fmt="zai")
        body = wire_turn(client, fake, "glm-max", model, "max")["body"]
        require(body.get("thinking") == {"type": "enabled", "clear_thinking": False}
                and body.get("reasoning_effort") == "max", "wrong max effort")
        client.request({"type": "set_thinking_level", "session": "glm-max", "level": "off"},
                       expect_success=True)
        marker = "TIVANO_WIRE_CHANGED_LEVEL"
        fake.register(marker, ["Changed."])
        mark = client.mark("glm-max")
        send_prompt(client, "glm-max", marker)
        wait_agent_end(client, "glm-max", mark)
        changed = [r for r in fake.requests() if r["marker"] == marker]
        require(len(changed) == 1 and "thinking" not in changed[0]["body"], "stale thinking level")
        for level in ("max", "xhigh", "off"):
            sid = "responses-" + level
            model = wire_model(fake, sid, "muse-ember-1.0", api="openai-responses")
            body = wire_turn(client, fake, sid, model, level)["body"]
            require(body.get("store") is False and "prompt_cache_key" not in body, sid + ": wrong caching")
            expected = {"summary": "auto"}
            if level != "off":
                expected["effort"] = level
            require(body.get("reasoning") == expected, sid + ": wrong reasoning")
    return "Chat cap, parallel calls, cache, off and Responses levels"


@scenario("wire_retry")
def scenario_wire_retry(runtime, fake, root):
    with running(runtime, root) as client:
        for index, code in enumerate((1310, "1113", "1316", "1321", "insufficient_quota",
                                      "credit_balance_exhausted", "billing_not_configured", None)):
            sid = "terminal-%d" % index
            error = {"code": code, "message": "rate limited"} if code else {"message": "rate limited 1308"}
            wire_turn(client, fake, sid, wire_model(fake, sid, "glm-5.3", fmt="zai"), "high",
                      errors=[(429, {"error": error})], fails=True)
        for status, message in ((529, "busy"), (400, "overloaded")):
            sid = "retry-%d" % status
            wire_turn(client, fake, sid, wire_model(fake, sid, "gpt-5"), "high",
                      errors=[(status, {"error": {"message": message}})])
    return "billing failures stop after one request, overload retries once"


@scenario("omit_max_tokens")
def scenario_omit_max_tokens(runtime, fake, root):
    # Tivano's `maxTokensField: omit` must send no output cap; Pi always adds one on its own.
    marker = "TIVANO_FAKE_OMIT_MAX_TOKENS"
    caps = ("max_tokens", "max_completion_tokens")
    with running(runtime, root) as client:
        seen = {}
        for sid, omit in (("cap-default", False), ("cap-omitted", True)):
            fake.register(marker + sid, ["Capped." if not omit else "Uncapped."])
            model = model_config(fake.port)
            if omit:
                model["omitMaxTokens"] = True
            open_session(client, fake, sid, api_key=new_key("sk-cap"), model=model)
            mark = client.mark(sid)
            send_prompt(client, sid, marker + sid)
            wait_agent_end(client, sid, mark)
            requests = [request for request in fake.requests() if request["marker"] == marker + sid]
            require(len(requests) == 1, "%s: expected 1 fake request, saw %d" % (sid, len(requests)))
            seen[sid] = [field for field in caps if field in requests[0]["body"]]
        require(seen["cap-default"], "control: Pi sent no output cap without omitMaxTokens")
        require(not seen["cap-omitted"], "omitMaxTokens still sent %r" % seen["cap-omitted"])
        return "default sends %r; omitMaxTokens sends none" % seen["cap-default"]


@scenario("delta_coalescing")
def scenario_delta_coalescing(runtime, fake, root):
    # A burst of 400 tiny SSE chunks reaches Tivano as a handful of merged deltas (30 ms
    # window, the classic engine's StreamCoalescer), with the text intact and in order; a
    # slow stream still gets a line per chunk.
    marker = "TIVANO_FAKE_DELTA_COALESCING"
    burst = "".join("w%03d " % index for index in range(400))
    slow = "alpha beta gamma delta"
    fake.register(marker + "burst", [{"text": burst, "chunks": 400}])
    fake.register(marker + "slow", [{"text": slow, "chunks": 4, "delay": 0.12}])
    with running(runtime, root) as client:
        sid = "delta-coalescing"
        open_session(client, fake, sid, api_key=new_key("sk-delta"), gate=gate_config("fullAccess"))
        mark = client.mark(sid)
        send_prompt(client, sid, marker + "burst")
        wait_agent_end(client, sid, mark)
        deltas = text_deltas(client.events(sid, mark))
        require("".join(deltas) == burst, "merged burst text differs from the stream")
        require(len(deltas) <= 40, "400-chunk burst reached Tivano as %d deltas (want <= 40)" % len(deltas))
        mark = client.mark(sid)
        send_prompt(client, sid, marker + "slow")
        wait_agent_end(client, sid, mark)
        slow_deltas = text_deltas(client.events(sid, mark))
        require("".join(slow_deltas) == slow, "slow stream text %r != %r" % ("".join(slow_deltas), slow))
        require(len(slow_deltas) >= 3, "120 ms-apart chunks were held back: %d deltas" % len(slow_deltas))
        return "burst of 400 chunks -> %d deltas; slow stream -> %d" % (len(deltas), len(slow_deltas))


@scenario("keyless_endpoint")
def scenario_keyless_endpoint(runtime, fake, root):
    # A local endpoint that takes no key (Ollama, LM Studio) answers, and its requests carry no
    # auth header, as in the classic engine; an auth header the endpoint sets itself is kept.
    marker = "TIVANO_FAKE_KEYLESS"
    with running(runtime, root) as client:
        seen = {}
        cases = (("keyless-openai", "openai-completions", {}),
                 ("keyless-anthropic", "anthropic-messages", {}),
                 ("keyless-own-header", "openai-completions", {"Authorization": "Bearer gateway-token"}))
        for sid, api, headers in cases:
            fake.register(marker + sid, ["Local reply."])
            model = model_config(fake.port, api=api, provider="tivano-" + sid)
            model["headers"] = headers
            open_session(client, fake, sid, api_key=None, model=model)
            mark = client.mark(sid)
            send_prompt(client, sid, marker + sid)
            wait_agent_end(client, sid, mark)
            texts = [event_message_text(event) for event in assistant_message_ends(client.events(sid, mark))]
            require("Local reply." in texts, "%s: keyless endpoint did not answer: %r" % (sid, texts))
            requests = [request for request in fake.requests() if request["marker"] == marker + sid]
            require(len(requests) == 1, "%s: expected 1 fake request, saw %d" % (sid, len(requests)))
            seen[sid] = {name: requests[0]["headers"].get(name) for name in ("authorization", "x-api-key")}
        require(seen["keyless-openai"] == {"authorization": None, "x-api-key": None},
                "keyless OpenAI request sent auth headers: %r" % seen["keyless-openai"])
        require(seen["keyless-anthropic"] == {"authorization": None, "x-api-key": None},
                "keyless Anthropic request sent auth headers: %r" % seen["keyless-anthropic"])
        require(seen["keyless-own-header"]["authorization"] == "Bearer gateway-token",
                "endpoint's own Authorization header was not kept: %r" % seen["keyless-own-header"])
        return "keyless OpenAI/Anthropic answered without auth headers; endpoint's own header kept"


@scenario("set_model")
def scenario_set_model(runtime, fake, root):
    openai_marker = "TIVANO_FAKE_SET_MODEL_OPENAI"
    anthropic_marker = "TIVANO_FAKE_SET_MODEL_ANTHROPIC"
    fake.register(openai_marker, ["From openai."])
    fake.register(anthropic_marker, ["From anthropic."])
    key_one = new_key("sk-openai")
    key_two = new_key("sk-anthropic")
    with running(runtime, root) as client:
        sid = "set-model"
        open_session(client, fake, sid, api_key=key_one, api="openai-completions",
                     gate=gate_config("fullAccess"))
        mark = client.mark(sid)
        send_prompt(client, sid, openai_marker)
        wait_agent_end(client, sid, mark)
        first = fake.requests()[-1]
        require(first["path"] == "/v1/chat/completions", "first request path %r" % first["path"])
        require(
            first["headers"].get("authorization") == "Bearer " + key_one,
            "first Authorization header %r" % (first["headers"].get("authorization"),),
        )
        response = client.request({
            "type": "set_model",
            "session": sid,
            "model": model_config(fake.port, api="anthropic-messages"),
            "apiKey": key_two,
        }, expect_success=True)
        data = response.get("data") or {}
        model = data.get("model") if isinstance(data.get("model"), dict) else {}
        require(model.get("id") == "fake-1", "set_model state model %r" % (data.get("model"),))
        mark = client.mark(sid)
        send_prompt(client, sid, anthropic_marker)
        wait_agent_end(client, sid, mark)
        second = fake.requests()[-1]
        require(second["path"] == "/v1/messages", "after set_model path %r != /v1/messages" % second["path"])
        headers = second["headers"]
        carries = headers.get("x-api-key") == key_two or key_two in (headers.get("authorization") or "")
        require(
            carries,
            "after set_model the new key was not sent: %r"
            % {name: headers.get(name) for name in ("x-api-key", "authorization")},
        )
        ends = assistant_message_ends(client.events(sid, mark))
        require(
            ends and event_message_text(ends[-1]) == "From anthropic.",
            "after set_model reply %r" % (event_message_text(ends[-1]) if ends else None,),
        )
        return "routed to anthropic-messages after set_model"


@scenario("gemini_video")
def scenario_gemini_video(runtime, fake, root):
    chat_marker = "TIVANO_FAKE_GEMINI_VIDEO_CHAT_ONE"
    video_marker = "TIVANO_FAKE_GEMINI_VIDEO_TURN"
    plain_gemini_marker = "TIVANO_FAKE_GEMINI_PLAIN_TURN"
    back_chat_marker = "TIVANO_FAKE_GEMINI_BACK_CHAT"
    refused_marker = "TIVANO_FAKE_GEMINI_REFUSED_VIDEO"
    chat_reply = "Plain chat reply."
    video_reply = "Video inspected after read."
    plain_gemini_reply = "Second Gemini reply without video."
    back_chat_reply = "Back on Chat Completions."
    video_uri = "https://generativelanguage.googleapis.com/v1beta/files/fake-video-" + uuid.uuid4().hex
    video = {"mimeType": "video/mp4", "fileUri": video_uri}
    chat_key = new_key("sk-chat")
    gemini_key = new_key("sk-gemini") + "-UNIQUE-GEMINI-KEY"

    work = root / "work"
    work.mkdir(parents=True, exist_ok=True)
    note = work / "clip-notes.txt"
    note.write_text("clip-note-sentinel-42", encoding="utf-8")
    sessions = root / "sessions"
    sessions.mkdir()
    session_file = sessions / "gemini-video.jsonl"

    fake.register(chat_marker, [chat_reply])
    fake.register(video_marker, [
        [{"name": "read", "arguments": {"path": str(note)}}],
        video_reply,
    ])
    fake.register(plain_gemini_marker, [plain_gemini_reply])
    fake.register(back_chat_marker, [back_chat_reply])

    chat_model = model_config(fake.port, api="openai-completions", provider="tivano-fake", model_id="fake-1")
    gemini_model = model_config(
        fake.port, api="google-generative-ai", provider="tivano-fake-gemini", model_id="gemini-2.5-flash"
    )

    def gemini_file_data_hits(body):
        hits = []
        for index, entry in enumerate(body.get("contents") or []):
            if not isinstance(entry, dict):
                continue
            for part in entry.get("parts") or []:
                if isinstance(part, dict) and "fileData" in part:
                    hits.append((index, entry, part))
        return hits

    def gemini_entry_index(body, role, needle):
        for index, entry in enumerate(body.get("contents") or []):
            if not isinstance(entry, dict) or entry.get("role") != role:
                continue
            for part in entry.get("parts") or []:
                if isinstance(part, dict) and isinstance(part.get("text"), str) and needle in part["text"]:
                    return index
        return None

    with running(runtime, root) as client:
        sid = "gemini-video"
        open_session(
            client, fake, sid,
            api_key=chat_key,
            model=chat_model,
            gate=gate_config("fullAccess"),
            cwd=work,
            session_file=session_file,
        )
        mark = client.mark(sid)
        send_prompt(client, sid, chat_marker)
        wait_agent_end(client, sid, mark)
        ends = assistant_message_ends(client.events(sid, mark))
        require(
            ends and event_message_text(ends[-1]) == chat_reply,
            "initial chat reply %r != %r" % (event_message_text(ends[-1]) if ends else None, chat_reply),
        )

        client.request({
            "type": "set_model",
            "session": sid,
            "model": gemini_model,
            "apiKey": gemini_key,
        }, expect_success=True)

        video_prompt = video_marker + " inspect the clip"
        mark = client.mark(sid)
        client.request({
            "type": "prompt",
            "session": sid,
            "message": video_prompt,
            "videos": [video],
        }, expect_success=True)
        wait_agent_end(client, sid, mark)
        events = client.events(sid, mark)
        ends = assistant_message_ends(events)
        require(
            ends and event_message_text(ends[-1]) == video_reply,
            "video turn reply %r != %r" % (event_message_text(ends[-1]) if ends else None, video_reply),
        )
        reads = tool_ends(events)
        require(
            len(reads) == 1 and reads[0].get("toolName") == "read" and reads[0].get("isError") is not True
            and "clip-note-sentinel-42" in result_text(reads[0]),
            "video turn read tool did not run cleanly: %r" % ([result_text(e)[:120] for e in reads],),
        )

        video_requests = [request for request in fake.requests() if request["marker"] == video_marker]
        require(len(video_requests) == 2, "expected 2 Gemini requests for video turn, saw %d" % len(video_requests))
        for round_index, request in enumerate(video_requests):
            require(request["api"] == "gemini", "round %d api %r != gemini" % (round_index, request["api"]))
            require(
                request["path"] == "/v1beta/models/gemini-2.5-flash:streamGenerateContent",
                "round %d path %r" % (round_index, request["path"]),
            )
            require(
                request["headers"].get("x-goog-api-key") == gemini_key,
                "round %d x-goog-api-key %r != key" % (round_index, request["headers"].get("x-goog-api-key")),
            )
            require(
                gemini_key not in request.get("raw_path", ""),
                "round %d leaked Gemini key in URL: %r" % (round_index, request.get("raw_path")),
            )
            body = request["body"]
            hits = gemini_file_data_hits(body)
            require(
                len(hits) == 1,
                "round %d expected 1 fileData part, saw %d: %r" % (round_index, len(hits), hits),
            )
            hit_index, hit_entry, hit_part = hits[0]
            require(
                hit_part["fileData"] == {"mimeType": "video/mp4", "fileUri": video_uri},
                "round %d fileData %r" % (round_index, hit_part["fileData"]),
            )
            require(hit_entry.get("role") == "user", "round %d fileData role %r" % (round_index, hit_entry.get("role")))
            parts = hit_entry.get("parts") or []
            require(
                any(isinstance(part, dict) and part.get("text") == video_prompt for part in parts),
                "round %d fileData not in user entry with prompt text: %r" % (round_index, parts),
            )
            require(
                not any(isinstance(part, dict) and "functionResponse" in part for part in parts),
                "round %d fileData attached to a functionResponse entry: %r" % (round_index, parts),
            )
            earlier_user = gemini_entry_index(body, "user", chat_marker)
            earlier_model = gemini_entry_index(body, "model", chat_reply)
            require(
                earlier_user is not None and earlier_model is not None and earlier_user < earlier_model < hit_index,
                "round %d missing earlier exchange before video prompt: %r"
                % (round_index, (earlier_user, earlier_model, hit_index)),
            )

        mark = client.mark(sid)
        send_prompt(client, sid, plain_gemini_marker)
        wait_agent_end(client, sid, mark)
        ends = assistant_message_ends(client.events(sid, mark))
        require(
            ends and event_message_text(ends[-1]) == plain_gemini_reply,
            "second Gemini reply %r != %r" % (event_message_text(ends[-1]) if ends else None, plain_gemini_reply),
        )
        plain_requests = [request for request in fake.requests() if request["marker"] == plain_gemini_marker]
        require(len(plain_requests) == 1, "expected 1 plain Gemini request, saw %d" % len(plain_requests))
        require(
            not gemini_file_data_hits(plain_requests[0]["body"])
            and video_uri not in json.dumps(plain_requests[0]["body"]),
            "plain Gemini prompt still carried fileData or URI",
        )

        client.request({
            "type": "set_model",
            "session": sid,
            "model": chat_model,
            "apiKey": chat_key,
        }, expect_success=True)
        mark = client.mark(sid)
        send_prompt(client, sid, back_chat_marker)
        wait_agent_end(client, sid, mark)
        ends = assistant_message_ends(client.events(sid, mark))
        require(
            ends and event_message_text(ends[-1]) == back_chat_reply,
            "back-to-chat reply %r != %r" % (event_message_text(ends[-1]) if ends else None, back_chat_reply),
        )
        back_requests = [request for request in fake.requests() if request["marker"] == back_chat_marker]
        require(len(back_requests) == 1, "expected 1 back-to-chat request, saw %d" % len(back_requests))
        back_request = back_requests[0]
        require(back_request["path"] == "/v1/chat/completions", "back-to-chat path %r" % back_request["path"])
        back_history = request_full_text(back_request)
        for expected in (chat_marker, chat_reply, video_prompt, video_reply, plain_gemini_marker, plain_gemini_reply, back_chat_marker):
            require(expected in back_history, "back-to-chat request is missing %r from history" % expected)
        back_json = json.dumps(back_request["body"])
        require(video_uri not in back_json and "fileData" not in back_json, "back-to-chat request kept video URI")

        requests_before_refusal = len(fake.requests())
        refused = client.request({
            "type": "prompt",
            "session": sid,
            "message": refused_marker,
            "videos": [video],
        }, expect_success=False)
        require("video" in refused["error"].lower(), "refused video prompt error: %r" % (refused.get("error"),))
        state = client.request({"type": "get_state", "session": sid}, expect_success=True).get("data") or {}
        require(state.get("isStreaming") is False, "refused video prompt left session streaming")
        require(
            len(fake.requests()) == requests_before_refusal,
            "refused video prompt on Chat model still started a request",
        )

        client.request({"type": "close_session", "session": sid}, expect_success=True)

    require(session_file.is_file(), "session file was not written at %s" % session_file)
    session_bytes = session_file.read_bytes()
    require(video_uri.encode("utf-8") not in session_bytes, "video URI appeared in session file")
    require(gemini_key.encode("utf-8") not in session_bytes, "Gemini API key appeared in session file")
    require(chat_key.encode("utf-8") not in session_bytes, "Chat API key appeared in session file")
    return "2 Gemini tool-round requests carried fileData once; plain turn, chat return, refusal, and session file clean"


@scenario("reopen_same_id")
def scenario_reopen_same_id(runtime, fake, root):
    # Tivano reopens a thread whose earlier session it never stopped: open_session on that id
    # replaces the earlier session, which writes nothing more under the id.
    marker_old = "TIVANO_FAKE_REOPEN_OLD"
    marker_new = "TIVANO_FAKE_REOPEN_NEW"
    held = root / "work" / "held.marker"
    fake.register(marker_old, [
        [{"name": "bash", "arguments": {"command": "touch " + shlex.quote(str(held))}}],
        "Old done.",
    ])
    fake.register(marker_new, ["New session works."])
    with running(runtime, root) as client:
        sid = "reopen"
        client.set_ui_policy(sid, lambda _request: None)
        open_session(client, fake, sid, api_key=new_key("sk-reopen"), gate=gate_config("supervised"))
        mark = client.mark(sid)
        send_prompt(client, sid, marker_old)
        client.wait_event(
            sid,
            lambda event: event.get("type") == "extension_ui_request" and event.get("method") == "select",
            since=mark,
            description="pending approval in the earlier session",
        )
        reopened = client.mark(sid)
        open_session(client, fake, sid, api_key=new_key("sk-reopen"), gate=gate_config("fullAccess"))
        replaced = client.mark(sid)
        stray = [event.get("type") for event in client.events(sid, reopened)[: replaced - reopened]]
        require(not stray, "the replaced session wrote lines under the id: %r" % stray)
        send_prompt(client, sid, marker_new)
        end = wait_agent_end(client, sid, replaced)
        texts = [event_message_text(event) for event in assistant_message_ends(client.events(sid, replaced))]
        require("New session works." in texts, "reopened session did not answer: %r" % texts)
        later = [event for event in client.events(sid, replaced)
                 if event.get("type") == "extension_ui_request" and event.get("method") == "cancel"]
        require(not later, "the replaced session cancelled a dialog under the reopened id")
        require(not held.exists(), "the replaced session's pending command ran")
        require(end is not None, "no agent_end for the reopened session")
        return "earlier session replaced quietly; reopened session answered"


@scenario("close_session_commands_fail")
def scenario_close_session_commands_fail(runtime, fake, root):
    marker = "TIVANO_FAKE_CLOSE"
    fake.register(marker, ["Before close."])
    with running(runtime, root) as client:
        sid = "close-me"
        open_session(client, fake, sid, api_key=new_key(), gate=gate_config("fullAccess"))
        mark = client.mark(sid)
        send_prompt(client, sid, marker)
        wait_agent_end(client, sid, mark)
        client.request({"type": "close_session", "session": sid}, expect_success=True)
        events_after_close = len(client.events(sid))
        client.request({"type": "get_state", "session": sid}, expect_success=False)
        client.request({"type": "prompt", "session": sid, "message": "after close"}, expect_success=False)
        require(
            len(client.events(sid)) == events_after_close,
            "events arrived for a closed session",
        )
        hello = client.request({"type": "hello"}, expect_success=True)
        require((hello.get("data") or {}).get("protocol") == 1, "runtime unhealthy after close_session")
        return "closed session rejects get_state and prompt; runtime still serves hello"


@scenario("stdin_eof")
def scenario_stdin_eof(runtime, fake, root):
    client = RuntimeClient(runtime, root)
    try:
        client.request({"type": "hello"}, expect_success=True)
        open_session(client, fake, "eof-session", api_key=new_key(), gate=gate_config("fullAccess"))
        started = time.monotonic()
        client.close_stdin()
        code = client.wait_exit(timeout=5.0)
        elapsed = time.monotonic() - started
        require(
            code == 0,
            "runtime exited with code %r after stdin EOF (stderr: %s)" % (code, client.stderr_tail()),
        )
        require(elapsed <= 5.0, "runtime took %.2fs to exit after stdin EOF" % elapsed)
        client.join_reader(timeout=2.0)
        client.check_protocol()
        return "exited 0 in %.2fs after stdin EOF" % elapsed
    finally:
        client.close()


@scenario("branch_rewind")
def scenario_branch_rewind(runtime, fake, root):
    marker_1 = "TIVANO_FAKE_BRANCH_T1"
    marker_2 = "TIVANO_FAKE_BRANCH_T2"
    marker_3 = "TIVANO_FAKE_BRANCH_T3"
    marker_2p = "TIVANO_FAKE_BRANCH_T2R"
    prompt_1 = "USER_PROMPT_ONE " + marker_1
    prompt_2 = "USER_PROMPT_TWO " + marker_2
    prompt_3 = "USER_PROMPT_THREE " + marker_3
    prompt_2p = "USER_PROMPT_REPLACEMENT " + marker_2p
    reply_1 = "FACT_TURN_ONE"
    reply_2 = "FACT_TURN_TWO"
    reply_3 = "FACT_TURN_THREE"
    reply_2p = "FACT_TURN_REPLACEMENT"
    tool_fact = "TOOL_RESULT_FACT_ONE"
    work = root / "work"
    work.mkdir(parents=True, exist_ok=True)
    read_path = work / "branch-fact.txt"
    read_path.write_text(tool_fact, encoding="utf-8")
    fake.register(marker_1, [
        [{"name": "read", "arguments": {"path": str(read_path)}}],
        reply_1,
    ])
    fake.register(marker_2, [reply_2])
    fake.register(marker_3, [reply_3])
    fake.register(marker_2p, [reply_2p])
    sessions = root / "sessions"
    sessions.mkdir(parents=True, exist_ok=True)
    session_file = sessions / "branch-rewind.jsonl"

    def branch_messages(client, sid):
        response = client.request({"type": "get_branch_messages", "session": sid}, expect_success=True)
        data = response.get("data")
        messages = data.get("messages") if isinstance(data, dict) else None
        require(isinstance(messages, list), "get_branch_messages data.messages is not a list: %r" % (data,))
        for index, entry in enumerate(messages):
            require(isinstance(entry, dict), "branch message %d is not an object: %r" % (index, entry))
            require(
                isinstance(entry.get("entryId"), str) and entry["entryId"],
                "branch message %d has no entryId: %r" % (index, entry),
            )
            require(isinstance(entry.get("text"), str), "branch message %d has no text: %r" % (index, entry))
        return messages

    def prompt_turn(client, sid, prompt, expected_reply):
        mark = client.mark(sid)
        send_prompt(client, sid, prompt)
        wait_agent_end(client, sid, mark)
        ends = assistant_message_ends(client.events(sid, mark))
        require(
            ends and expected_reply in event_message_text(ends[-1]),
            "turn %r reply was %r; expected %r"
            % (prompt[:40], event_message_text(ends[-1]) if ends else None, expected_reply),
        )
        return mark

    with running(runtime, root) as client:
        sid = "branch-rewind"
        open_session(client, fake, sid, api_key=new_key(), gate=gate_config("fullAccess"),
                     cwd=work, session_file=session_file)

        # Turn 1 makes a real read tool call and ends with a unique fact.
        mark_1 = prompt_turn(client, sid, prompt_1, reply_1)
        ends = tool_ends(client.events(sid, mark_1))
        require(len(ends) == 1, "Turn 1 expected 1 tool_execution_end, saw %d" % len(ends))
        require(ends[0].get("isError") is not True, "Turn 1 read failed: %s" % result_text(ends[0])[:300])
        require(
            tool_fact in result_text(ends[0]),
            "Turn 1 read output missing %r: %s" % (tool_fact, result_text(ends[0])[:300]),
        )
        state_1 = client.request({"type": "get_state", "session": sid}, expect_success=True).get("data") or {}
        turn_1_count = state_1.get("messageCount")
        require(
            isinstance(turn_1_count, int) and turn_1_count >= 4,
            "Turn 1 messageCount %r does not cover prompt, tool call, tool result, and reply" % (turn_1_count,),
        )

        mark_2 = prompt_turn(client, sid, prompt_2, reply_2)
        mark_3 = prompt_turn(client, sid, prompt_3, reply_3)
        state_3 = client.request({"type": "get_state", "session": sid}, expect_success=True).get("data") or {}
        require(
            isinstance(state_3.get("messageCount"), int)
            and state_3["messageCount"] >= turn_1_count + 4,
            "Turn 3 messageCount %r did not grow past Turn 1's %r" % (state_3.get("messageCount"), turn_1_count),
        )

        messages = branch_messages(client, sid)
        require(len(messages) == 3, "expected 3 branch messages, saw %d: %r" % (len(messages), messages))
        emitted_entries = [
            event.get("entryId")
            for event in client.events(sid, mark_1)
            if event.get("type") == "user_entry" and isinstance(event.get("entryId"), str)
        ]
        require(
            emitted_entries == [entry["entryId"] for entry in messages],
            "user_entry events %r != branch entryIds %r" % (emitted_entries, [entry["entryId"] for entry in messages]),
        )
        for entry, expected in zip(messages, (prompt_1, prompt_2, prompt_3)):
            require(
                expected in entry["text"],
                "branch message text %r does not match %r" % (entry["text"][:80], expected[:40]),
            )
        entry_2 = messages[1]["entryId"]
        entry_3 = messages[2]["entryId"]

        # Unknown entry ids are rejected without touching the active branch.
        client.request(
            {"type": "branch", "session": sid, "entryId": "entry-that-does-not-exist"},
            expect_success=False,
        )
        require(len(branch_messages(client, sid)) == 3, "a rejected branch changed the active branch")

        # Branch to Turn 2's prompt: only Turn 1's messages remain.
        branch = client.request({"type": "branch", "session": sid, "entryId": entry_2}, expect_success=True)
        branch_data = branch.get("data")
        require(isinstance(branch_data, dict), "branch response data is not an object: %r" % (branch_data,))
        require(
            branch_data.get("cancelled") is False,
            "branch data.cancelled is %r, expected false" % (branch_data.get("cancelled"),),
        )
        branch_state = branch_data.get("state")
        require(isinstance(branch_state, dict), "branch data.state is not an object: %r" % (branch_state,))
        require(
            branch_state.get("messageCount") == turn_1_count,
            "branch messageCount %r != Turn 1 messageCount %r"
            % (branch_state.get("messageCount"), turn_1_count),
        )

        remaining = branch_messages(client, sid)
        require(
            len(remaining) == 1,
            "after branch expected 1 branch message, saw %d: %r" % (len(remaining), remaining),
        )
        require(
            prompt_1 in remaining[0]["text"] and remaining[0]["entryId"] not in (entry_2, entry_3),
            "after branch remaining message is not Turn 1: %r" % (remaining[0],),
        )
        combined = "\n".join(entry["text"] for entry in remaining)
        for dead in (prompt_2, prompt_3, reply_2, reply_3):
            require(dead not in combined, "after branch dead-branch text %r was still returned" % (dead,))

        # A dead-branch entry id is rejected and leaves Turn 1 active.
        client.request({"type": "branch", "session": sid, "entryId": entry_3}, expect_success=False)
        require(len(branch_messages(client, sid)) == 1, "a rejected dead-branch branch changed the active branch")

        # Close without another prompt: the rewind must already be in the session file.
        client.request({"type": "close_session", "session": sid}, expect_success=True)
        require(session_file.is_file(), "session file missing after close: %s" % session_file)

        reopened = "branch-rewind-reopened"
        open_session(client, fake, reopened, api_key=new_key(), gate=gate_config("fullAccess"),
                     cwd=work, session_file=session_file)
        reopened_messages = branch_messages(client, reopened)
        require(
            len(reopened_messages) == 1 and prompt_1 in reopened_messages[0]["text"],
            "reopened branch messages %r do not contain only Turn 1" % (reopened_messages,),
        )

        prompt_turn(client, reopened, prompt_2p, reply_2p)
        requests = [request for request in fake.requests() if request["marker"] == marker_2p]
        require(len(requests) == 1, "expected 1 request for the replacement turn, saw %d" % len(requests))
        body = requests[0]["body"]
        provider_messages = body.get("messages") if isinstance(body, dict) else None
        require(isinstance(provider_messages, list), "replacement request has no messages: %r" % (body,))
        body_text = json.dumps(body, ensure_ascii=False)
        for needed in (prompt_1, tool_fact, reply_1):
            require(
                needed in body_text,
                "replacement request is missing %r: %s" % (needed, body_text[:800]),
            )
        for gone in (prompt_2, prompt_3, reply_2, reply_3):
            require(gone not in body_text, "replacement request still contains rewound %r" % (gone,))
        tool_call_seen = any(
            isinstance(message, dict)
            and message.get("role") == "assistant"
            and any(
                isinstance(call, dict)
                and isinstance(call.get("function"), dict)
                and call["function"].get("name") == "read"
                for call in (message.get("tool_calls") or [])
            )
            for message in provider_messages
        )
        require(tool_call_seen, "replacement request lost Turn 1's tool call: %s" % body_text[:800])
        tool_result_seen = any(
            isinstance(message, dict)
            and message.get("role") == "tool"
            and tool_fact in content_text(message.get("content"))
            for message in provider_messages
        )
        require(tool_result_seen, "replacement request lost Turn 1's tool result: %s" % body_text[:800])
        return (
            "3 branch messages; branch to Turn 2 kept %d messages; "
            "reopened file kept Turn 1 with tool call/result" % turn_1_count
        )


@scenario("coordinator_lock")
def scenario_coordinator_lock(runtime, fake, root):
    workspace_tool_names = [
        "dispatch_task",
        "continue_task",
        "stop_task",
        "undo_task",
        "list_tasks",
        "read_task",
        "read_decisions",
        "answer_question",
        "ask_user",
        "propose_action",
        "remember",
    ]
    workspace_tools = [
        {
            "name": name,
            "description": "Workspace tool " + name,
            "inputSchema": {"type": "object", "properties": {}, "additionalProperties": True},
        }
        for name in workspace_tool_names
    ]
    work = root / "work"
    work.mkdir(parents=True, exist_ok=True)
    note = work / "note.txt"
    note.write_text("original-content\n", encoding="utf-8")

    marker_full = "TIVANO_FAKE_COORDINATOR_FULL"
    marker_sup = "TIVANO_FAKE_COORDINATOR_SUPERVISED"
    recorded_mcp = []

    def handle_mcp(request):
        recorded_mcp.append((request.get("session"), request.get("name"), request.get("arguments")))
        return {
            "content": [{"type": "text", "text": json.dumps({"ok": True, "tool": request.get("name")})}],
            "isError": False,
        }

    full_steps = [
        [
            {"name": "dispatch_task", "arguments": {"title": "Fix bug", "repo": "app", "brief": "Do it", "done_when": "Tests pass"}},
            {"name": "read", "arguments": {"path": "note.txt"}},
            {"name": "ask_user", "arguments": {"question": "Proceed?", "options": ["Yes", "No"]}},
        ],
        [
            {"name": "bash", "arguments": {"command": "touch bash-created.txt"}},
            {"name": "edit", "arguments": {"path": "note.txt", "oldText": "original-content", "newText": "mutated"}},
            {"name": "write", "arguments": {"path": "write-created.txt", "content": "mutated"}},
            {"name": "codemode", "arguments": {"code": "await tools.write({ path: 'cm-created.txt', content: 'x' }); return 'ok';"}},
        ],
        "Coordinator lock finished.",
    ]
    supervised_steps = [
        [
            {"name": "list_tasks", "arguments": {}},
            {"name": "read", "arguments": {"path": "note.txt"}},
            {"name": "write", "arguments": {"path": "sup-created.txt", "content": "nope"}},
        ],
        "Supervised coordinator finished.",
    ]

    with running(runtime, root) as client:
        sid, mark = run_gate_case(
            client, fake, root, "coordinator-full",
            gate=gate_config("fullAccess"),
            steps=full_steps,
            marker=marker_full,
            answer="Allow",
            mcp_tools=workspace_tools,
            denies_shell=True,
            coordinator=True,
            mcp_handler=handle_mcp,
        )
        requests = [request for request in fake.requests() if request["marker"] == marker_full]
        require(len(requests) >= 2, "coordinator fullAccess expected at least 2 requests, saw %d" % len(requests))
        advertised = set(requests[0]["tools"])
        missing_ws = [name for name in workspace_tool_names if name not in advertised]
        require(not missing_ws, "coordinator missing direct workspace tools: %r (advertised=%r)" % (missing_ws, sorted(advertised)))
        for progressive in ("mcp_search", "mcp_call"):
            require(progressive not in advertised, "coordinator must register 11 tools directly, not %s" % progressive)
        for forbidden in ("bash", "edit", "write", "codemode"):
            require(forbidden not in advertised, "coordinator advertised forbidden tool %s: %r" % (forbidden, sorted(advertised)))
        for allowed_builtin in ("read", "grep", "find", "ls", "web_fetch", "web_search", "todo"):
            require(allowed_builtin in advertised, "coordinator missing allow-listed tool %s" % allowed_builtin)

        ui_events = [
            event for event in client.events(sid, mark)
            if event.get("type") == "extension_ui_request"
            and event.get("method") in ("select", "confirm", "input", "editor", "ask_user")
        ]
        require(not ui_events, "coordinator emitted unexpected UI requests: %r" % ui_events)
        require(
            [name for session_id, name, _args in recorded_mcp if session_id == sid] == ["dispatch_task", "ask_user"],
            "coordinator mcp_call sequence mismatch: %r" % recorded_mcp,
        )
        require(note.read_text(encoding="utf-8") == "original-content\n", "coordinator modified note.txt on disk")
        for filename in ("bash-created.txt", "write-created.txt", "cm-created.txt"):
            require(not (work / filename).exists(), "coordinator created %s on disk in fullAccess" % filename)
        ends = tool_ends(client.events(sid, mark))
        by_name = {}
        for event in ends:
            by_name.setdefault(event.get("toolName"), []).append(event)
        require(
            by_name.get("read") and by_name["read"][0].get("isError") is not True
            and "original-content" in result_text(by_name["read"][0]),
            "coordinator read failed: %r" % by_name.get("read"),
        )
        for forbidden in ("bash", "edit", "write", "codemode"):
            for event in by_name.get(forbidden, []):
                require(
                    event.get("isError") is True,
                    "coordinator call to %s unexpectedly succeeded: %s" % (forbidden, result_text(event)[:200]),
                )

        # Also verify supervised mode: workspace tools and in-project reads run without asking, writes stay blocked.
        sid_sup, mark_sup = run_gate_case(
            client, fake, root, "coordinator-supervised",
            gate=gate_config("supervised"),
            steps=supervised_steps,
            marker=marker_sup,
            answer="Deny",
            mcp_tools=workspace_tools,
            denies_shell=True,
            coordinator=True,
            mcp_handler=handle_mcp,
        )
        require(not client.ui_requests(sid_sup), "supervised coordinator asked for approval")
        require(
            [name for session_id, name, _args in recorded_mcp if session_id == sid_sup] == ["list_tasks"],
            "supervised coordinator list_tasks did not reach mcp_handler: %r" % recorded_mcp,
        )
        require(not (work / "sup-created.txt").exists(), "supervised coordinator created sup-created.txt")

    return "11 workspace tools registered directly; bash/edit/write/codemode absent and blocked in fullAccess & supervised with zero disk changes"


def main():
    runtime = resolve_runtime()
    print("Runtime: %s" % runtime, flush=True)
    fake = FakeProviders()
    failures = []
    try:
        for name, function in SCENARIOS:
            fake.clear_requests()
            root = Path(tempfile.mkdtemp(prefix="tivano-runtime-%s-" % name.replace("_", "-"))).resolve()
            started = time.monotonic()
            try:
                detail = function(runtime, fake, root)
                print("PASS %s: %s (%.1fs)" % (name, detail or "ok", time.monotonic() - started), flush=True)
            except Exception as error:  # noqa: BLE001
                failures.append(name)
                print("FAIL %s: %s" % (name, error), flush=True)
                traceback.print_exc(file=sys.stderr)
            finally:
                shutil.rmtree(root, ignore_errors=True)
    finally:
        fake.stop()
    if failures:
        print(
            "FAIL %d/%d scenarios failed: %s" % (len(failures), len(SCENARIOS), ", ".join(failures)),
            flush=True,
        )
        return 1
    print("PASS all %d scenarios" % len(SCENARIOS), flush=True)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
