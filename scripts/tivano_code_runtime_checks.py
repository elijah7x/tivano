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

import contextlib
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

    def __init__(self, runtime, root, timeout=DEFAULT_TIMEOUT):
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
def running(runtime, root):
    client = RuntimeClient(runtime, root)
    try:
        yield client
        client.check_protocol()
    finally:
        client.close()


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
                 read_only_files=None, additional_directories=None, denies_shell=False, seed_messages=None, model=None,
                 thinking_level=None):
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
                  additional_directories=None, denies_shell=False, hydra=None, seed_messages=None, session_file=None,
                  mcp_handler=None, timeout=DEFAULT_TIMEOUT):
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
        return "%d tools offered with codemode; no tool_search/mcp; the prompt is Tivano Code's" % len(names)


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
    ]
    marker = "TIVANO_FAKE_SEARCH_TOOLS"
    with running(runtime, root) as client:
        sid, mark = run_gate_case(client, fake, root, "search-tools", gate=gate_config("supervised"),
                                  steps=[[call] for call in calls] + ["Done."], marker=marker, answer="Deny", denies_shell=True)
        require(not client.ui_requests(sid), "searching the project asked for approval")
        ends = tool_ends(client.events(sid, mark))
        require(len(ends) == len(calls), "expected %d tool ends, saw %d" % (len(calls), len(ends)))
        results = [result_text(end).strip() for end in ends]
        expected = [
            "src/a.ts:2: needle 12\nsrc/deep/b.md:1: needle deep",
            "src/a.ts-1- one\nsrc/a.ts:2: needle 12\nsrc/a.ts-3- three",
            "c.ts:1: needle ignored",
            None,
            "src/a.ts",
            "src/a.ts\nsrc/deep/\nsrc/deep/b.md",
        ]
        for call, result, wanted in zip(calls, results, expected):
            require(wanted is None or result == wanted, "%s returned %r" % (call, result))
        require(ends[3].get("isError") is True and "Invalid search" in results[3], "a broken pattern: %r" % results[3])
        require("src/" in results[6] and ".gitignore" in results[6], "ls returned %r" % results[6])
    return "grep, find and ls work without a shell, ripgrep or fd, follow .gitignore and never a link out"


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
