#!/usr/bin/env python3
"""Fixture peer emitting exact-size newline-delimited JSON-RPC notifications."""
from __future__ import annotations

import argparse
import json
import signal
import sys
import time

sys.dont_write_bytecode = True


def handle_term(signum: int, frame: object) -> None:
    raise SystemExit(0)


def make_padded_frame(
    template: dict[str, object],
    pad_holder: dict[str, object],
    size: int,
) -> bytes:
    pad_holder["pad"] = ""
    base = json.dumps(template, separators=(",", ":")).encode("utf-8")
    pad_len = size - len(base)
    if pad_len < 0:
        raise ValueError(f"requested frame size {size} is smaller than minimum frame size {len(base)}")
    pad_holder["pad"] = "x" * pad_len
    payload = json.dumps(template, separators=(",", ":")).encode("utf-8")
    if len(payload) != size:
        raise RuntimeError(f"constructed frame size {len(payload)} != requested {size}")
    return payload


def make_frame(seq: int, size: int, method: str = "fixture/flood") -> bytes:
    params: dict[str, object] = {"seq": seq, "pad": ""}
    template: dict[str, object] = {
        "jsonrpc": "2.0",
        "method": method,
        "params": params,
    }
    return make_padded_frame(template, params, size)


def read_request_id() -> object:
    line = sys.stdin.buffer.readline()
    if not line:
        return None
    try:
        message = json.loads(line.decode("utf-8"))
    except (UnicodeDecodeError, ValueError):
        return None
    if isinstance(message, dict):
        return message.get("id")
    return None


def wait_for_stdin_eof() -> None:
    try:
        while sys.stdin.buffer.read(4096):
            pass
    except OSError:
        pass


def emit_notifications(
    out: object,
    count: int,
    size: int,
    delay_seconds: float,
    method: str = "fixture/flood",
) -> None:
    for seq in range(count):
        frame = make_frame(seq, size, method=method)
        out.write(frame + b"\n")  # type: ignore[attr-defined]
        out.flush()  # type: ignore[attr-defined]
        if delay_seconds > 0.0 and seq + 1 < count:
            time.sleep(delay_seconds)


def main() -> int:
    signal.signal(signal.SIGTERM, handle_term)
    parser = argparse.ArgumentParser(description="Emit newline-delimited JSON-RPC flood notifications.")
    parser.add_argument(
        "--mode",
        choices=("flood", "turn-exit", "turn-overflow", "turn-rpc-error", "mixed-frames"),
        default="flood",
        help="Peer behavior mode.",
    )
    parser.add_argument("--size", type=int, required=True, help="Exact byte length of each JSON line (excluding newline).")
    parser.add_argument("--count", type=int, default=0, help="Number of notification frames to emit.")
    parser.add_argument("--delay-ms", type=float, default=0.0, help="Delay in milliseconds between frames.")
    parser.add_argument("--stay-open", action="store_true", help="Keep stdout open until stdin reaches EOF or SIGTERM.")
    args = parser.parse_args()

    if args.count < 0:
        print("count must be >= 0", file=sys.stderr)
        return 2

    out = sys.stdout.buffer
    delay_seconds = max(0.0, args.delay_ms) / 1000.0
    try:
        if args.mode == "flood":
            emit_notifications(out, args.count, args.size, delay_seconds, method="fixture/flood")
            if args.stay_open:
                wait_for_stdin_eof()
            return 0

        request_id = read_request_id()
        if request_id is None:
            return 0

        if args.mode == "turn-exit":
            sys.stderr.write("peer exited mid-turn\n")
            sys.stderr.flush()
            emit_notifications(out, args.count, args.size, delay_seconds, method="fixture/delta")
            return 1

        if args.mode == "turn-overflow":
            emit_notifications(out, args.count, args.size, delay_seconds, method="fixture/delta")
            wait_for_stdin_eof()
            return 0

        if args.mode == "turn-rpc-error":
            emit_notifications(out, args.count, args.size, delay_seconds, method="fixture/delta")
            error_reply = json.dumps(
                {
                    "jsonrpc": "2.0",
                    "id": request_id,
                    "error": {"code": -32603, "message": "fixture turn error"},
                },
                separators=(",", ":"),
            ).encode("utf-8")
            out.write(error_reply + b"\n")
            out.flush()
            wait_for_stdin_eof()
            return 0

        if args.mode == "mixed-frames":
            held_params: dict[str, object] = {"pad": ""}
            unclaimed_req_params: dict[str, object] = {"pad": ""}
            unclaimed_notif_params: dict[str, object] = {"pad": ""}
            matched_result: dict[str, object] = {"pad": ""}
            unmatched_result: dict[str, object] = {"pad": ""}
            marker_params: dict[str, object] = {"pad": ""}
            frames = [
                make_padded_frame(
                    {
                        "jsonrpc": "2.0",
                        "id": "srv-held",
                        "method": "fixture/held_request",
                        "params": held_params,
                    },
                    held_params,
                    args.size,
                ),
                make_padded_frame(
                    {
                        "jsonrpc": "2.0",
                        "id": "srv-unclaimed",
                        "method": "fixture/unclaimed_request",
                        "params": unclaimed_req_params,
                    },
                    unclaimed_req_params,
                    args.size,
                ),
                make_padded_frame(
                    {
                        "jsonrpc": "2.0",
                        "method": "fixture/unclaimed_notification",
                        "params": unclaimed_notif_params,
                    },
                    unclaimed_notif_params,
                    args.size,
                ),
                make_padded_frame(
                    {
                        "jsonrpc": "2.0",
                        "id": request_id,
                        "result": matched_result,
                    },
                    matched_result,
                    args.size,
                ),
                make_padded_frame(
                    {
                        "jsonrpc": "2.0",
                        "id": 99999,
                        "result": unmatched_result,
                    },
                    unmatched_result,
                    args.size,
                ),
                make_padded_frame(
                    {
                        "jsonrpc": "2.0",
                        "method": "fixture/marker",
                        "params": marker_params,
                    },
                    marker_params,
                    args.size,
                ),
            ]
            for frame in frames:
                out.write(frame + b"\n")
                out.flush()
            wait_for_stdin_eof()
            return 0
    except (BrokenPipeError, OSError):
        return 0
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
