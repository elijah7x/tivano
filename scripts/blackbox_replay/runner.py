from __future__ import annotations

import json
import os
from pathlib import Path
import signal
import subprocess
import time
from typing import Any, Callable, Dict, List, Optional, Sequence, Tuple

from .assertions import _find_thread_head_path
from .canary import verify_replay_handshake
from .common import (
    TICKET_LINE_RE,
    HandshakeError,
    _decode_content,
    _parse_json_object,
    _ticket_string_from_outcome,
    _unwrap_enum_payload,
)


class AppRunner:
    def __init__(
        self,
        app_exec: Path,
        replay_dir: Path,
        replay_home: Path,
        socket_dir: Path,
        workspace: Path,
        log_dir: Path,
    ) -> None:
        self.app_exec = app_exec
        self.replay_dir = replay_dir
        self.replay_home = replay_home
        self.socket_dir = socket_dir
        self.workspace = workspace
        self.log_dir = log_dir
        self.proc: Optional[subprocess.Popen] = None
        self.log_file: Optional[Any] = None
        self.launch_count = 0
        self.log_paths: List[str] = []

    def start(self) -> Path:
        if self.proc is not None and self.proc.poll() is None:
            raise RuntimeError("AppRunner.start() called while a process is still running")
        self.launch_count += 1
        log_path = self.log_dir / f"tivano-dev-launch-{self.launch_count}.log"
        self.log_paths.append(str(log_path))
        self.log_file = log_path.open("w", encoding="utf-8")
        env = dict(os.environ)
        env["TIVANO_CONTROL_SOCKET_DIR"] = str(self.socket_dir)
        env["TIVANO_REPLAY_HOME"] = str(self.replay_home)
        env["HOME"] = str(self.replay_home)
        env["CFFIXED_USER_HOME"] = str(self.replay_home)
        env["PYTHONDONTWRITEBYTECODE"] = "1"
        self.proc = subprocess.Popen(
            [str(self.app_exec), "--control-replay", str(self.replay_dir)],
            cwd=str(self.workspace),
            env=env,
            stdin=subprocess.DEVNULL,
            stdout=self.log_file,
            stderr=subprocess.STDOUT,
            start_new_session=True,
        )
        return log_path

    def sigkill(self) -> int:
        if self.proc is None:
            raise RuntimeError("sigkill called with no running process")
        pid = self.proc.pid
        try:
            os.killpg(pid, signal.SIGKILL)
        except ProcessLookupError:
            pass
        try:
            self.proc.kill()
        except ProcessLookupError:
            pass
        rc = self.proc.wait(timeout=15)
        self.proc = None
        if self.log_file is not None:
            self.log_file.close()
            self.log_file = None
        return rc

    def stop(self) -> None:
        if self.proc is not None:
            if self.proc.poll() is None:
                pid = self.proc.pid
                try:
                    os.killpg(pid, signal.SIGTERM)
                except ProcessLookupError:
                    pass
                try:
                    self.proc.wait(timeout=5)
                except subprocess.TimeoutExpired:
                    try:
                        os.killpg(pid, signal.SIGKILL)
                    except ProcessLookupError:
                        pass
                    try:
                        self.proc.kill()
                    except ProcessLookupError:
                        pass
                    self.proc.wait(timeout=10)
            self.proc = None
        if self.log_file is not None:
            self.log_file.close()
            self.log_file = None


class ControlCLI:
    def __init__(self, cli_exec: Path, socket_dir: Path, replay_home: Path) -> None:
        self.cli_exec = cli_exec
        self.socket_dir = socket_dir
        self.replay_home = replay_home

    def _env(self) -> Dict[str, str]:
        env = dict(os.environ)
        env["TIVANO_CONTROL_SOCKET_DIR"] = str(self.socket_dir)
        env["TIVANO_REPLAY_HOME"] = str(self.replay_home)
        env["HOME"] = str(self.replay_home)
        env["CFFIXED_USER_HOME"] = str(self.replay_home)
        return env

    def raw(self, args: Sequence[str], timeout: float = 30.0) -> Tuple[int, str, str]:
        result = subprocess.run(
            [str(self.cli_exec), *args],
            env=self._env(),
            capture_output=True,
            text=True,
            timeout=timeout,
        )
        return result.returncode, result.stdout, result.stderr

    def info(self) -> Dict[str, Any]:
        rc, out, err = self.raw(["info"])
        if rc != 0:
            raise RuntimeError(f"tivano-control info failed (rc={rc}): stdout={out!r} stderr={err!r}")
        payload = _parse_json_object(out)
        if not payload:
            raise RuntimeError(f"Unparseable info JSON: {out!r}")
        return _unwrap_enum_payload(payload.get("result"), "info")

    def providers(self) -> List[Dict[str, Any]]:
        rc, out, err = self.raw(["providers"])
        if rc != 0:
            raise RuntimeError(f"tivano-control providers failed (rc={rc}): stdout={out!r} stderr={err!r}")
        payload = _parse_json_object(out)
        if not payload:
            raise RuntimeError(f"Unparseable providers JSON: {out!r}")
        result = _unwrap_enum_payload(payload.get("result"), "providers")
        if not isinstance(result, list):
            raise RuntimeError(f"Unexpected providers payload: {result!r}")
        return result

    def thread(self, thread_id: str) -> Dict[str, Any]:
        rc, out, err = self.raw(["thread", thread_id])
        if rc != 0:
            raise RuntimeError(f"tivano-control thread {thread_id} failed (rc={rc}): stderr={err!r}")
        payload = _parse_json_object(out)
        if not payload:
            raise RuntimeError(f"Unparseable thread JSON: {out!r}")
        return _unwrap_enum_payload(payload.get("result"), "thread")

    def history_all(self, thread_id: str) -> List[Dict[str, Any]]:
        entries: List[Dict[str, Any]] = []
        cursor: Optional[str] = None
        for _ in range(50):
            cmd = ["history", thread_id, "--limit", "50"]
            if cursor is not None:
                cmd.extend(["--cursor", cursor])
            rc, out, err = self.raw(cmd)
            if rc != 0:
                raise RuntimeError(f"tivano-control history {thread_id} failed (rc={rc}): stderr={err!r}")
            payload = _parse_json_object(out)
            if not payload:
                raise RuntimeError(f"Unparseable history JSON: {out!r}")
            page = _unwrap_enum_payload(payload.get("result"), "history")
            page_entries = page.get("entries") or []
            entries.extend(page_entries)
            cursor = page.get("nextCursor")
            if not cursor:
                return entries
        raise RuntimeError(f"history pagination exceeded 50 pages for thread {thread_id}")

    def operation_raw(self, ticket: str) -> Tuple[int, Optional[Dict[str, Any]], str, str]:
        rc, out, err = self.raw(["operation", ticket])
        payload = _parse_json_object(out) or _parse_json_object(err)
        outcome: Optional[Dict[str, Any]] = None
        if payload and isinstance(payload.get("result"), dict) and "operation" in payload["result"]:
            outcome = _unwrap_enum_payload(payload["result"], "operation")
        return rc, outcome, out, err

    def submit_write(self, args: Sequence[str]) -> Tuple[int, Optional[str], Optional[Dict[str, Any]], str, str]:
        rc, out, err = self.raw(args)
        payload = _parse_json_object(out) or _parse_json_object(err)
        outcome: Optional[Dict[str, Any]] = None
        if payload and isinstance(payload.get("result"), dict) and "operation" in payload["result"]:
            outcome = _unwrap_enum_payload(payload["result"], "operation")
        ticket: Optional[str] = None
        if outcome:
            ticket = _ticket_string_from_outcome(outcome)
        if ticket is None:
            match = TICKET_LINE_RE.search(err)
            if match:
                ticket = match.group(1)
        return rc, ticket, outcome, out, err

    def create_thread(self, provider: str, extra_args: Sequence[str] = ()) -> Tuple[str, str]:
        rc, ticket, outcome, out, err = self.submit_write(
            ["create", "--workspace", "local", "--provider", provider, *extra_args]
        )
        if rc != 0 or not ticket:
            raise RuntimeError(
                f"create ({provider}) failed: rc={rc} ticket={ticket!r} stdout={out!r} stderr={err!r}"
            )
        final = self.wait_operation(ticket, terminal_states=("ready", "ended"), timeout=30.0)
        thread_id = final.get("threadID")
        if not isinstance(thread_id, str) or not thread_id:
            raise RuntimeError(f"create ({provider}) operation missing threadID: {final!r}")
        return thread_id, ticket

    def replay_putback(self, thread_id: str, text: str) -> str:
        rc, ticket, outcome, out, err = self.submit_write(
            ["replay-putback", thread_id, "--text", text]
        )
        if rc != 0 or not ticket or not outcome:
            raise RuntimeError(
                f"replay-putback ({thread_id}) failed: rc={rc} ticket={ticket!r} stdout={out!r} stderr={err!r}"
            )
        final = self.wait_operation(ticket, terminal_states=("ready", "ended"), timeout=30.0)
        if final.get("state") not in ("ready", "ended"):
            raise RuntimeError(f"replay-putback ({thread_id}) unexpected outcome: {final!r}")
        return ticket

    def send_text(self, thread_id: str, text: str) -> Tuple[str, str]:
        rc, ticket, outcome, out, err = self.submit_write(["send", thread_id, "--text", text])
        if rc != 0 or not ticket or not outcome:
            raise RuntimeError(
                f"send ({thread_id}) failed: rc={rc} ticket={ticket!r} stdout={out!r} stderr={err!r}"
            )
        turn_id = outcome.get("turnID")
        if not isinstance(turn_id, str) or not turn_id:
            raise RuntimeError(f"send ({thread_id}) missing turnID: {outcome!r}")
        return ticket, turn_id

    def interrupt_turn(self, thread_id: str, turn_id: str) -> str:
        rc, ticket, _, out, err = self.submit_write(["interrupt", thread_id, "--turn", turn_id])
        if rc != 0 or not ticket:
            raise RuntimeError(
                f"interrupt ({thread_id}, {turn_id}) failed: rc={rc} ticket={ticket!r} stdout={out!r} stderr={err!r}"
            )
        return ticket

    def wait_operation(
        self,
        ticket: str,
        terminal_states: Tuple[str, ...] = ("ended",),
        allow_failed: bool = False,
        timeout: float = 45.0,
    ) -> Dict[str, Any]:
        deadline = time.monotonic() + timeout
        last_outcome: Optional[Dict[str, Any]] = None
        last_rc = -1
        last_err = ""
        while time.monotonic() < deadline:
            rc, outcome, _, err = self.operation_raw(ticket)
            last_rc, last_outcome, last_err = rc, outcome, err
            if outcome is not None:
                state = outcome.get("state")
                if state in terminal_states:
                    return outcome
                if state in ("failed", "unknown"):
                    if allow_failed:
                        return outcome
                    raise RuntimeError(
                        f"Operation {ticket} terminated with state={state!r} (rc={rc}): {outcome!r}"
                    )
            time.sleep(0.1)
        raise RuntimeError(
            f"Timed out waiting for operation {ticket} after {timeout}s; "
            f"last_rc={last_rc} last_outcome={last_outcome!r} last_err={last_err!r}"
        )


def _poll_until(
    description: str,
    predicate: Callable[[], Any],
    timeout: float,
    interval: float = 0.1,
) -> Any:
    deadline = time.monotonic() + timeout
    last_error: Optional[Exception] = None
    while time.monotonic() < deadline:
        try:
            value = predicate()
            if value:
                return value
        except HandshakeError:
            raise
        except Exception as exc:
            last_error = exc
        time.sleep(interval)
    detail = f" (last error: {last_error})" if last_error else ""
    raise RuntimeError(f"Timed out after {timeout}s waiting for: {description}{detail}")


def _wait_library_last_status(storage_dir: Path, thread_id: str, expected_status: str, timeout: float = 10.0) -> None:
    def _check() -> bool:
        lib_path = storage_dir / "library.json"
        if not lib_path.is_file():
            return False
        data = json.loads(lib_path.read_text(encoding="utf-8"))
        for row in data.get("threads", []):
            if isinstance(row, dict) and str(row.get("id", "")).lower() == thread_id.lower():
                return row.get("lastStatus") == expected_status
        return False

    _poll_until(f"library.json lastStatus=={expected_status!r} for {thread_id}", _check, timeout=timeout, interval=0.05)


def _wait_for_disk_running_partial(
    storage_dir: Path, thread_id: str, turn_id: str, partial_needle: str, timeout: float = 15.0
) -> Dict[str, Any]:
    """Poll threads/<tid>.json (up to 15s for ~5s running throttle) until running turn + partial text hit disk."""

    def _check() -> Optional[Dict[str, Any]]:
        head_path = _find_thread_head_path(storage_dir, thread_id)
        if not head_path.is_file():
            return None
        head = json.loads(head_path.read_text(encoding="utf-8"))
        turns = head.get("turns") or []
        matching_turn = None
        for turn in turns:
            if (
                isinstance(turn, dict)
                and str(turn.get("id", "")).lower() == turn_id.lower()
                and turn.get("status") == "running"
            ):
                matching_turn = turn
                break
        if matching_turn is None:
            return None
        items = head.get("items") or []
        assistant_texts: List[str] = []
        for item in items:
            if not isinstance(item, dict) or str(item.get("turnID", "")).lower() != turn_id.lower():
                continue
            kind, payload = _decode_content(item)
            if kind == "assistant" and isinstance(payload, dict):
                assistant_texts.append(str(payload.get("text", "")))
        joined = "".join(assistant_texts)
        if partial_needle not in joined:
            return None
        # Also ensure library.json has persisted providerSessionID and lastStatus='running' before SIGKILL.
        lib_path = storage_dir / "library.json"
        if not lib_path.is_file():
            return None
        lib = json.loads(lib_path.read_text(encoding="utf-8"))
        lib_thread = None
        for row in lib.get("threads", []):
            if isinstance(row, dict) and str(row.get("id", "")).lower() == thread_id.lower():
                lib_thread = row
                break
        if not lib_thread or not lib_thread.get("providerSessionID"):
            return None
        if lib_thread.get("lastStatus") != "running":
            return None
        return {
            "head_path": str(head_path),
            "turn_status": matching_turn.get("status"),
            "partial_text": joined,
            "provider_session_id": lib_thread.get("providerSessionID"),
        }

    return _poll_until(
        f"disk running turn {turn_id} with partial text {partial_needle!r} in threads/{thread_id}.json",
        _check,
        timeout=timeout,
        interval=0.2,
    )


def _wait_app_ready(
    cli: ControlCLI,
    runner: AppRunner,
    replay_dir: Path,
    storage_dir: Path,
    previous_instance: Optional[str] = None,
) -> Tuple[str, Dict[str, Any]]:
    def _check_info() -> Optional[Dict[str, Any]]:
        if runner.proc is not None and runner.proc.poll() is not None:
            raise RuntimeError(
                f"Tivano Dev exited prematurely with code {runner.proc.returncode} (see {runner.log_paths[-1]})"
            )
        info = cli.info()
        inst = info.get("instance")
        if not isinstance(inst, str) or not inst:
            return None
        if previous_instance is not None and inst == previous_instance:
            return None
        return info

    info = _poll_until("tivano-control info ready", _check_info, timeout=30.0, interval=0.2)
    try:
        handshake = verify_replay_handshake(info, replay_dir, storage_dir)
    except HandshakeError:
        runner.stop()
        raise
    return str(info["instance"]), handshake


def _wait_providers_ready(
    cli: ControlCLI, required: Sequence[str] = ("kimi", "codex")
) -> Dict[str, Any]:
    def _check() -> Optional[Dict[str, Any]]:
        rows = cli.providers()
        by_id = {row.get("id"): row for row in rows if isinstance(row, dict)}
        ready: Dict[str, Any] = {}
        for pid in required:
            row = by_id.get(pid)
            if not row:
                return None
            if (
                row.get("installed") is not True
                or row.get("authentication") != "signedIn"
                or not row.get("models")
            ):
                return None
            ready[pid] = {
                "installed": row.get("installed"),
                "authentication": row.get("authentication"),
                "enabled": row.get("enabled"),
                "models": row.get("models"),
            }
        return ready

    label = " & ".join(required)
    return _poll_until(f"providers {label} installed + signedIn", _check, timeout=45.0, interval=0.25)
