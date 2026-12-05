#!/usr/bin/env python3
"""Offline fake Copilot CLI peer (Content-Length JSON-RPC) that stays alive and never answers ping."""
from __future__ import annotations

import json
import os
from pathlib import Path
import sys
import time
from typing import Any, BinaryIO, Dict, Optional


def _record_pid(root: Path) -> None:
    root.mkdir(parents=True, exist_ok=True)
    tmp = root / f"peer.pid.{os.getpid()}.tmp"
    tmp.write_text(f"{os.getpid()}\n", encoding="utf-8")
    os.replace(tmp, root / "peer.pid")


def _record_wire(root: Path, message: Dict[str, Any]) -> None:
    root.mkdir(parents=True, exist_ok=True)
    with (root / "wire.jsonl").open("a", encoding="utf-8") as handle:
        handle.write(json.dumps(message, sort_keys=True) + "\n")
        handle.flush()


def _read_framed_message(stream: BinaryIO) -> Optional[Dict[str, Any]]:
    content_length: Optional[int] = None
    saw_header = False
    while True:
        line = stream.readline()
        if not line:
            return None
        if line in (b"\r\n", b"\n"):
            if saw_header:
                break
            continue
        saw_header = True
        decoded = line.decode("utf-8", errors="replace").strip()
        if ":" in decoded:
            key, value = decoded.split(":", 1)
            if key.strip().lower() == "content-length":
                try:
                    content_length = int(value.strip())
                except ValueError:
                    content_length = None
    if content_length is None or content_length < 0:
        return None
    body = bytearray()
    while len(body) < content_length:
        chunk = stream.read(content_length - len(body))
        if not chunk:
            return None
        body.extend(chunk)
    try:
        parsed = json.loads(body.decode("utf-8"))
    except (UnicodeDecodeError, json.JSONDecodeError):
        return None
    return parsed if isinstance(parsed, dict) else None


def main() -> int:
    raw_root = os.environ.get("COPILOT_SILENT_ROOT")
    root: Optional[Path] = Path(raw_root) if raw_root else None
    if root is not None:
        _record_pid(root)

    stream = sys.stdin.buffer
    while True:
        message = _read_framed_message(stream)
        if message is None:
            break
        if root is not None:
            _record_wire(root, message)
        # Intentionally stay silent and never answer ping or any other request.

    # Stay alive even after stdin reaches EOF (e.g. if an unclosed StdioProcess is
    # deallocated without terminating the child), exiting only on signal.
    deadline = time.monotonic() + 120.0
    while time.monotonic() < deadline:
        time.sleep(0.1)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
