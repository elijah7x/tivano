#!/usr/bin/env python3
"""Offline fake ACP peer (JSON-RPC 2.0 over stdio) for ACPSession MCP-probe, config-option, and elicitation checks."""
from __future__ import annotations

import json
import os
from pathlib import Path
import sys
from typing import Any, Dict, List, Optional, Tuple

ACP_FIX_ELICITATION = os.environ.get("ACP_FIX_ELICITATION", "none")


def _parse_fast_value(raw: str) -> Any:
    if raw == "bool:true":
        return True
    if raw == "bool:false":
        return False
    if raw == "str:true":
        return "true"
    if raw == "str:false":
        return "false"
    return None


def _format_fast_value(value: bool, form: str) -> Any:
    if form == "bool":
        return bool(value)
    return "true" if value else "false"


class FakeACPConfigPeer:
    def __init__(self) -> None:
        raw_root = os.environ.get("ACP_FIX_ROOT")
        self._root: Optional[Path] = Path(raw_root) if raw_root else None
        self._fast_type = os.environ.get("ACP_FIX_FAST_TYPE", "none")
        self._fast_current: Any = _parse_fast_value(os.environ.get("ACP_FIX_FAST_CURRENT", "omit"))
        default_echo = "bool" if self._fast_type == "boolean" else "str"
        self._fast_echo_form = os.environ.get("ACP_FIX_FAST_ECHO_FORM", default_echo)
        self._elicitation = os.environ.get("ACP_FIX_ELICITATION", ACP_FIX_ELICITATION)
        self._client_capabilities: Dict[str, Any] = {}
        self._pending_prompt: Optional[Tuple[Any, str]] = None

    def _record_wire(self, message: Dict[str, Any]) -> None:
        if self._root is None:
            return
        self._root.mkdir(parents=True, exist_ok=True)
        with (self._root / "wire.jsonl").open("a", encoding="utf-8") as handle:
            handle.write(json.dumps(message, sort_keys=True) + "\n")
            handle.flush()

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

    def _send_error(self, req_id: Any, code: int, message: str) -> None:
        self._send({"id": req_id, "error": {"code": code, "message": message}})

    def _config_options(self) -> List[Dict[str, Any]]:
        if self._fast_type == "none":
            return []
        if self._fast_type == "boolean":
            option: Dict[str, Any] = {
                "id": "fast",
                "name": "Fast",
                "category": "model_config",
                "type": "boolean",
            }
            if self._fast_current is not None:
                option["currentValue"] = self._fast_current
            return [option]
        option = {
            "id": "fast",
            "name": "Fast",
            "category": "model_config",
            "type": "select",
            "options": [
                {"value": "false", "name": "Standard"},
                {"value": "true", "name": "Fast"},
            ],
        }
        if self._fast_current is not None:
            option["currentValue"] = self._fast_current
        return [option]

    def _session_payload(self, sid: str) -> Dict[str, Any]:
        payload: Dict[str, Any] = {
            "sessionId": sid,
            "models": {
                "currentModelId": "fixture-model",
                "availableModels": [
                    {"modelId": "fixture-model", "name": "Fixture Model"},
                ],
            },
            "modes": {
                "currentModeId": "default",
                "availableModes": [
                    {"id": "default", "name": "Default"},
                    {"id": "accept-edits", "name": "Accept Edits"},
                    {"id": "auto", "name": "Auto"},
                    {"id": "plan", "name": "Plan"},
                ],
            },
        }
        options = self._config_options()
        if options:
            payload["configOptions"] = options
        return payload

    def _complete_prompt(self, req_id: Any, sid: str) -> None:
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
        self._send_result(req_id, {"stopReason": "end_turn"})

    def _has_form_elicitation_capability(self) -> bool:
        elicitation = self._client_capabilities.get("elicitation")
        return isinstance(elicitation, dict) and isinstance(elicitation.get("form"), dict)

    def _handle_message(self, message: Dict[str, Any]) -> None:
        self._record_wire(message)
        method = message.get("method")
        req_id = message.get("id")
        params = message.get("params")
        if not isinstance(params, dict):
            params = {}

        if method is None:
            if message.get("id") == "elicit-agy-1" and "result" in message:
                if self._pending_prompt is not None:
                    prompt_id, prompt_sid = self._pending_prompt
                    self._pending_prompt = None
                    self._complete_prompt(prompt_id, prompt_sid)
            elif message.get("id") == "elicit-agy-1" and "error" in message:
                if self._pending_prompt is not None:
                    prompt_id, _ = self._pending_prompt
                    self._pending_prompt = None
                    self._send_error(prompt_id, -32602, "Client rejected elicitation")
            return

        if method == "initialize":
            raw_caps = params.get("clientCapabilities")
            if not isinstance(raw_caps, dict):
                raw_caps = params.get("capabilities")
            self._client_capabilities = raw_caps if isinstance(raw_caps, dict) else {}
            self._send_result(
                req_id,
                {
                    "protocolVersion": 1,
                    "agentInfo": {"name": "acp-config-fixture", "version": "1.0.0"},
                    "agentCapabilities": {
                        "loadSession": True,
                        "sessionCapabilities": {"resume": {}},
                        "mcpCapabilities": {"http": False},
                    },
                    "authMethods": [],
                },
            )
            return

        if method == "authenticate":
            self._send_result(req_id, {})
            return

        if method == "session/new":
            self._send_result(req_id, self._session_payload("acp-fix-session-1"))
            return

        if method in ("session/load", "session/resume"):
            sid = params.get("sessionId")
            if not isinstance(sid, str) or not sid:
                self._send_error(req_id, -32602, "Missing sessionId")
                return
            self._send_result(req_id, self._session_payload(sid))
            return

        if method == "session/set_config_option":
            config_id = params.get("configId")
            opt_type = params.get("type")
            value = params.get("value")
            if config_id == "fast" and self._fast_type == "boolean":
                if opt_type != "boolean" or not isinstance(value, bool):
                    self._send_error(
                        req_id,
                        -32602,
                        "Boolean config option requires type='boolean' and JSON boolean value",
                    )
                    return
                self._fast_current = _format_fast_value(value, self._fast_echo_form)
                self._send_result(req_id, {"configOptions": self._config_options()})
                return
            if config_id == "fast" and self._fast_type == "select":
                if opt_type == "boolean" or not isinstance(value, str) or value not in ("true", "false"):
                    self._send_error(
                        req_id,
                        -32602,
                        "Select config option requires string value id without type='boolean'",
                    )
                    return
                self._fast_current = _format_fast_value(value == "true", self._fast_echo_form)
                self._send_result(req_id, {"configOptions": self._config_options()})
                return
            self._send_result(req_id, {})
            return

        if method in ("session/set_mode", "session/set_model"):
            self._send_result(req_id, {})
            return

        if method == "session/cancel":
            return

        if method == "session/prompt":
            sid = params.get("sessionId")
            if not isinstance(sid, str) or not sid:
                self._send_error(req_id, -32602, "Missing sessionId")
                return
            if self._elicitation == "antigravity-multi":
                if not self._has_form_elicitation_capability():
                    self._send_error(req_id, -32602, "Client did not advertise capabilities.elicitation.form")
                    return
                self._pending_prompt = (req_id, sid)
                self._send(
                    {
                        "id": "elicit-agy-1",
                        "method": "elicitation/create",
                        "params": {
                            "sessionId": sid,
                            "mode": "form",
                            "message": "The agent has 2 questions.",
                            "requestedSchema": {
                                "type": "object",
                                "properties": {
                                    "q1": {
                                        "type": "string",
                                        "title": "你要留档的「两套方案」具体指哪两组？",
                                        "oneOf": [
                                            {"const": "1", "title": "方案 A (Recommended)"},
                                            {"const": "2", "title": "方案 B"},
                                            {"const": "3", "title": "方案 C"},
                                        ],
                                    },
                                    "q1_other": {
                                        "type": "string",
                                        "title": "Other",
                                        "description": "Optional free-form answer to: 你要留档的「两套方案」具体指哪两组？",
                                    },
                                    "q2": {
                                        "type": "array",
                                        "title": "你希望采用哪种留档方式？",
                                        "items": {
                                            "anyOf": [
                                                {"const": "1", "title": "写入文档"},
                                                {"const": "2", "title": "写入记忆"},
                                            ]
                                        },
                                    },
                                    "q2_other": {
                                        "type": "string",
                                        "title": "Other",
                                        "description": "Optional free-form answer to: 你希望采用哪种留档方式？",
                                    },
                                },
                            },
                        },
                    }
                )
                return
            self._complete_prompt(req_id, sid)
            return

        if req_id is not None:
            self._send_result(req_id, {})

    def run(self) -> int:
        if self._root is not None:
            self._root.mkdir(parents=True, exist_ok=True)
            (self._root / "peer.pid").write_text(str(os.getpid()), encoding="utf-8")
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
        return 0


def main() -> int:
    return FakeACPConfigPeer().run()


if __name__ == "__main__":
    raise SystemExit(main())
