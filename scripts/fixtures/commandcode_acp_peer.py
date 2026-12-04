#!/usr/bin/env python3
"""Offline scripted fake `cmd acp` peer (JSON-RPC 2.0 over stdio) for Command Code ACP checks."""
from __future__ import annotations

import json
import os
from pathlib import Path
import signal
import sys
from typing import Any, Dict, List, Optional, Tuple

sys.dont_write_bytecode = True

INVALID_PARAMS = -32602
SERVER_ERROR = -32000

DEFAULT_USAGE: Dict[str, int] = {
    "totalTokens": 1500,
    "inputTokens": 1200,
    "outputTokens": 300,
    "cachedReadTokens": 100,
    "cachedWriteTokens": 50,
}


class FakeCommandCodeACPPeer:
    def __init__(self) -> None:
        raw_root = os.environ.get("CMD_ACP_ROOT")
        self._root: Optional[Path] = Path(raw_root) if raw_root else None
        self._case = os.environ.get("CMD_ACP_CASE", "default")
        default_version = "1.73.9" if self._case == "old-version" else "1.94.0"
        self._version = os.environ.get("CMD_ACP_VERSION", default_version)
        self._current_mode = os.environ.get("CMD_ACP_INITIAL_MODE", "bypass")
        self._current_model = os.environ.get("CMD_ACP_INITIAL_MODEL", "m1")
        self._current_effort = os.environ.get("CMD_ACP_INITIAL_EFFORT", "medium")
        self._rate_limit_message = os.environ.get(
            "CMD_ACP_RATE_LIMIT_MESSAGE",
            "Rate limit exceeded for the current window.",
        )
        self._permission_command: Optional[str] = (
            None
            if os.environ.get("CMD_ACP_OMIT_COMMAND") == "1"
            else os.environ.get("CMD_ACP_COMMAND", "git status")
        )
        self._session_counter = 0
        self._session_id: Optional[str] = None
        self._recorded_modes: List[str] = []
        self._pending_prompt: Optional[Tuple[Any, str]] = None
        self._pending_permission_id: Optional[str] = None
        self._cancel_seen = False

    def _write_json(self, name: str, payload: Any) -> None:
        if self._root is None:
            return
        self._root.mkdir(parents=True, exist_ok=True)
        (self._root / name).write_text(json.dumps(payload, indent=2, sort_keys=True) + "\n", encoding="utf-8")

    def _record_wire(self, method: str, params: Any, req_id: Any) -> None:
        if self._root is None:
            return
        self._root.mkdir(parents=True, exist_ok=True)
        entry: Dict[str, Any] = {"method": method, "params": params}
        if req_id is not None:
            entry["id"] = req_id
        with (self._root / "wire.jsonl").open("a", encoding="utf-8") as handle:
            handle.write(json.dumps(entry, sort_keys=True) + "\n")
            handle.flush()

    def _mark_exited(self, code: int = 0) -> None:
        if self._root is None:
            return
        try:
            self._root.mkdir(parents=True, exist_ok=True)
            (self._root / "peer.exited").write_text(f"{code}\n", encoding="utf-8")
        except OSError:
            pass

    def _send(self, message: Dict[str, Any]) -> None:
        frame = {"jsonrpc": "2.0", **message}
        line = json.dumps(frame, separators=(",", ":")) + "\n"
        try:
            sys.stdout.write(line)
            sys.stdout.flush()
        except BrokenPipeError:
            pass

    def _send_result(self, req_id: Any, result: Any) -> None:
        self._send({"id": req_id, "result": result})

    def _send_error(
        self,
        req_id: Any,
        code: int,
        message: str,
        data: Optional[Dict[str, Any]] = None,
    ) -> None:
        err: Dict[str, Any] = {"code": code, "message": message}
        if data is not None:
            err["data"] = data
        self._send({"id": req_id, "error": err})

    def _available_modes(self) -> List[Dict[str, str]]:
        modes = [
            {"id": "default", "name": "Standard", "description": "Ask before running tools that change anything."},
            {"id": "auto-accept", "name": "Accept Edits", "description": "Auto-accept file edits; still ask for riskier actions."},
            {"id": "plan", "name": "Plan", "description": "Research and plan only - no edits or commands."},
            {"id": "dont-ask", "name": "Don't Ask", "description": "Run without prompting, keeping the safety rails on."},
            {"id": "bypass", "name": "Bypass Permissions", "description": "Skip every permission check (use with care)."},
        ]
        if self._case == "missing-mode":
            modes = [m for m in modes if m["id"] != "auto-accept"]
        return modes

    def _efforts_for_model(self, model_id: str) -> List[Tuple[str, str]]:
        if model_id == "m2":
            return [("low", "Low"), ("high", "High")]
        return [("low", "Low"), ("medium", "Medium"), ("high", "High")]

    def _config_options(self) -> List[Dict[str, Any]]:
        efforts = self._efforts_for_model(self._current_model)
        allowed_values = [val for val, _ in efforts]
        if self._current_effort not in allowed_values:
            self._current_effort = allowed_values[0]
        return [
            {
                "id": "model",
                "name": "Model",
                "category": "model",
                "type": "select",
                "currentValue": self._current_model,
                "options": [
                    {"value": "m1", "name": "Model 1"},
                    {"value": "m2", "name": "Model 2"},
                ],
            },
            {
                "id": "effort",
                "name": "Effort",
                "description": "Reasoning effort for the current model",
                "category": "thought_level",
                "type": "select",
                "currentValue": self._current_effort,
                "options": [{"value": val, "name": label} for val, label in efforts],
            },
        ]

    def _session_payload(self, sid: str) -> Dict[str, Any]:
        return {
            "sessionId": sid,
            "modes": {
                "currentModeId": self._current_mode,
                "availableModes": self._available_modes(),
            },
            "configOptions": self._config_options(),
        }

    def _complete_prompt(self, req_id: Any, sid: str, cancelled: bool = False) -> None:
        if cancelled:
            self._send_result(req_id, {"stopReason": "cancelled"})
            return
        self._send(
            {
                "method": "session/update",
                "params": {
                    "sessionId": sid,
                    "update": {
                        "sessionUpdate": "agent_message_chunk",
                        "content": {"type": "text", "text": "ok"},
                    },
                },
            }
        )
        if self._case == "no-usage":
            self._send_result(req_id, {"stopReason": "end_turn"})
            return
        self._send_result(
            req_id,
            {
                "stopReason": "end_turn",
                "usage": dict(DEFAULT_USAGE),
                "_meta": {"sessionUsage": dict(DEFAULT_USAGE)},
            },
        )

    def _handle_client_response(self, message: Dict[str, Any]) -> None:
        resp_id = message.get("id")
        if self._pending_permission_id is None or resp_id != self._pending_permission_id:
            return
        self._pending_permission_id = None
        result = message.get("result")
        outcome_kind: Optional[str] = None
        option_id: Optional[str] = None
        if isinstance(result, dict):
            outcome = result.get("outcome")
            if isinstance(outcome, dict):
                raw_kind = outcome.get("outcome")
                raw_opt = outcome.get("optionId")
                if isinstance(raw_kind, str):
                    outcome_kind = raw_kind
                if isinstance(raw_opt, str):
                    option_id = raw_opt
        self._write_json(
            "permission.json",
            {
                "outcome": outcome_kind,
                "optionId": option_id,
                "cancelled": outcome_kind == "cancelled",
                "result": result,
            },
        )
        if self._pending_prompt is not None:
            prompt_req_id, sid = self._pending_prompt
            self._pending_prompt = None
            cancelled = outcome_kind == "cancelled" and self._cancel_seen
            self._complete_prompt(prompt_req_id, sid, cancelled=cancelled)

    def _handle_message(self, message: Dict[str, Any]) -> None:
        method = message.get("method")
        if not isinstance(method, str):
            self._handle_client_response(message)
            return

        req_id = message.get("id")
        params = message.get("params")
        if not isinstance(params, dict):
            params = {}
        self._record_wire(method, params, req_id)

        if method == "initialize":
            client_ver = params.get("protocolVersion")
            proto = min(client_ver, 1) if isinstance(client_ver, int) and client_ver > 0 else 1
            self._send_result(
                req_id,
                {
                    "protocolVersion": proto,
                    "agentCapabilities": {
                        "loadSession": True,
                        "promptCapabilities": {
                            "audio": False,
                            "image": True,
                            "embeddedContext": True,
                        },
                        "mcpCapabilities": {
                            "http": True,
                            "sse": False,
                        },
                        "sessionCapabilities": {
                            "list": {},
                            "resume": {},
                            "close": {},
                        },
                    },
                    "authMethods": [
                        {
                            "id": "command-code-cli",
                            "name": "Command Code CLI login",
                            "description": "Sign in once with `cmd login` in a terminal; this session reuses that account.",
                        }
                    ],
                    "agentInfo": {
                        "name": "Command Code",
                        "version": self._version,
                    },
                },
            )
            return

        if method == "authenticate":
            if self._case == "unauthenticated":
                self._send_error(
                    req_id,
                    SERVER_ERROR,
                    "Not authenticated. Run `cmd login` in a terminal, then retry.",
                    data={"code": "AUTH_REQUIRED"},
                )
                return
            self._send_result(req_id, {})
            return

        if method in ("session/new", "session/resume", "session/load"):
            if self._case == "unauthenticated":
                self._send_error(
                    req_id,
                    SERVER_ERROR,
                    "Not authenticated. Run `cmd login` in a terminal first.",
                )
                return
            cwd = params.get("cwd")
            if not isinstance(cwd, str) or not cwd.startswith("/"):
                self._send_error(req_id, INVALID_PARAMS, "cwd must be an absolute path")
                return
            mcp_servers = params.get("mcpServers")
            if not isinstance(mcp_servers, list):
                self._send_error(req_id, INVALID_PARAMS, "mcpServers must be an array")
                return
            if method == "session/new":
                self._session_counter += 1
                sid = f"cmd-session-{self._session_counter}"
            else:
                raw_sid = params.get("sessionId")
                if not isinstance(raw_sid, str) or not raw_sid:
                    self._send_error(req_id, INVALID_PARAMS, "Missing sessionId")
                    return
                sid = raw_sid
            self._session_id = sid
            self._send_result(req_id, self._session_payload(sid))
            return

        if method == "session/set_mode":
            sid = params.get("sessionId")
            mode_id = params.get("modeId")
            valid_ids = {m["id"] for m in self._available_modes()}
            if not isinstance(sid, str) or sid != self._session_id:
                self._send_error(req_id, INVALID_PARAMS, "Invalid sessionId")
                return
            if type(mode_id) is not str or mode_id not in valid_ids:
                self._send_error(req_id, INVALID_PARAMS, f"Unknown mode: {mode_id}")
                return
            self._current_mode = mode_id
            self._recorded_modes.append(mode_id)
            self._write_json(
                "modes.json",
                {"currentModeId": self._current_mode, "recordedModes": list(self._recorded_modes)},
            )
            self._send_result(req_id, {})
            return

        if method == "session/set_config_option":
            sid = params.get("sessionId")
            config_id = params.get("configId")
            value = params.get("value")
            if not isinstance(sid, str) or sid != self._session_id:
                self._send_error(req_id, INVALID_PARAMS, "Invalid sessionId")
                return
            if "type" in params or type(value) is not str:
                self._send_error(req_id, INVALID_PARAMS, "Config option requires a string value")
                return
            if config_id == "model":
                if value not in ("m1", "m2"):
                    self._send_error(req_id, INVALID_PARAMS, f"Unknown model: {value}")
                    return
                self._current_model = value
                allowed = [val for val, _ in self._efforts_for_model(self._current_model)]
                if self._current_effort not in allowed:
                    self._current_effort = allowed[0]
                self._send_result(req_id, {"configOptions": self._config_options()})
                return
            if config_id == "effort":
                allowed = [val for val, _ in self._efforts_for_model(self._current_model)]
                if value not in allowed:
                    self._send_error(req_id, INVALID_PARAMS, f"Unknown effort: {value}")
                    return
                self._current_effort = value
                self._send_result(req_id, {"configOptions": self._config_options()})
                return
            self._send_error(req_id, INVALID_PARAMS, f"Unknown configId: {config_id}")
            return

        if method == "session/set_model":
            sid = params.get("sessionId")
            model_id = params.get("modelId")
            if not isinstance(sid, str) or sid != self._session_id or model_id not in ("m1", "m2"):
                self._send_error(req_id, INVALID_PARAMS, f"Unknown model: {model_id}")
                return
            self._current_model = model_id
            self._send_result(req_id, {})
            return

        if method == "session/cancel":
            self._cancel_seen = True
            if self._pending_prompt is not None and self._pending_permission_id is None:
                prompt_req_id, sid = self._pending_prompt
                self._pending_prompt = None
                self._complete_prompt(prompt_req_id, sid, cancelled=True)
            return

        if method == "session/prompt":
            sid = params.get("sessionId")
            if not isinstance(sid, str) or sid != self._session_id:
                self._send_error(req_id, INVALID_PARAMS, "Missing or invalid sessionId")
                return
            if self._case == "usage-limit":
                self._send_error(
                    req_id,
                    SERVER_ERROR,
                    "Usage limit reached",
                    data={
                        "status": 429,
                        "code": "usage_limit",
                        "kind": "usage_limit",
                        "resetsAt": "2026-12-05T08:00:00Z",
                    },
                )
                return
            if self._case == "rate-limit-text":
                self._send_error(req_id, SERVER_ERROR, self._rate_limit_message)
                return
            if self._case == "permission":
                self._pending_prompt = (req_id, sid)
                perm_id = "perm-1"
                self._pending_permission_id = perm_id
                raw_input: Dict[str, Any] = {}
                if self._permission_command is not None:
                    raw_input["command"] = self._permission_command
                self._send(
                    {
                        "id": perm_id,
                        "method": "session/request_permission",
                        "params": {
                            "sessionId": sid,
                            "toolCall": {
                                "toolCallId": "call-1",
                                "title": "shell_command",
                                "kind": "execute",
                                "rawInput": raw_input,
                            },
                            "options": [
                                {"optionId": "allow_once", "name": "Allow once", "kind": "allow_once"},
                                {"optionId": "allow_always", "name": "Always allow", "kind": "allow_always"},
                                {"optionId": "reject_once", "name": "Reject", "kind": "reject_once"},
                                {"optionId": "reject_always", "name": "Always reject", "kind": "reject_always"},
                            ],
                        },
                    }
                )
                return
            self._complete_prompt(req_id, sid)
            return

        if req_id is not None:
            self._send_result(req_id, {})

    def run(self) -> int:
        def _handle_sigterm(_signum: int, _frame: Any) -> None:
            signal.signal(signal.SIGTERM, signal.SIG_IGN)
            self._mark_exited(0)
            raise SystemExit(0)

        signal.signal(signal.SIGTERM, _handle_sigterm)
        if self._root is not None:
            self._root.mkdir(parents=True, exist_ok=True)
            (self._root / "peer.pid").write_text(str(os.getpid()), encoding="utf-8")
            self._write_json("argv.json", sys.argv[1:])
        try:
            for raw_line in sys.stdin:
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
            self._mark_exited(0)
        return 0


def main() -> int:
    return FakeCommandCodeACPPeer().run()


if __name__ == "__main__":
    raise SystemExit(main())
