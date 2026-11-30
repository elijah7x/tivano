from __future__ import annotations

from dataclasses import dataclass
from datetime import datetime, timezone
import json
import os
from pathlib import Path
import pwd
import re
import subprocess
from typing import Any, Dict, List, Optional, Tuple

ROOT = Path(__file__).resolve().parents[2]
FIXTURE_DIR = ROOT / "scripts" / "fixtures" / "blackbox_replay"
REAL_USER_HOME = Path(pwd.getpwuid(os.getuid()).pw_dir).resolve()

TICKET_LINE_RE = re.compile(r"([0-9A-Fa-f-]{36}/[0-9A-Fa-f-]{36}/\d+)")

HOST_CANARY_PATHS: Tuple[Tuple[str, Path], ...] = (
    ("app_support_dev", Path("Library") / "Application Support" / "Tivano Dev"),
    ("dot_tivano_dev", Path(".tivano-dev")),
    ("dev_preferences_plist", Path("Library") / "Preferences" / "dev.tivano.Tivano.dev.plist"),
    ("local_bin_tivano", Path(".local") / "bin" / "tivano"),
)


class PersistenceAssertionError(AssertionError):
    """Raised when CLI or on-disk persistence invariants fail."""


class HandshakeError(RuntimeError):
    """Raised when a connected Tivano instance fails the replay isolation handshake."""


@dataclass(frozen=True)
class ExpectedTurn:
    turn_id: Optional[str]
    status: str
    user_contains: str
    assistant_contains: Optional[str]
    require_turn_end: bool = True
    require_sharded: bool = False


def _now_iso() -> str:
    return datetime.now(timezone.utc).isoformat()


def _clean_git_env() -> Dict[str, str]:
    env = dict(os.environ, GIT_TERMINAL_PROMPT="0")
    for name in ("GIT_DIR", "GIT_WORK_TREE", "GIT_COMMON_DIR", "GIT_INDEX_FILE"):
        env.pop(name, None)
    return env


def _source_roots() -> Tuple[Path, ...]:
    roots: List[Path] = [ROOT.resolve()]
    try:
        common = subprocess.check_output(
            ["git", "-C", str(ROOT), "rev-parse", "--path-format=absolute", "--git-common-dir"],
            env=_clean_git_env(),
            stderr=subprocess.PIPE,
            text=True,
            timeout=10,
        ).strip()
        if common:
            parent = Path(common).resolve().parent
            if parent not in roots:
                roots.append(parent)
    except (OSError, subprocess.SubprocessError):
        pass
    return tuple(roots)


def _is_inside(path: Path, ancestor: Path) -> bool:
    try:
        path.relative_to(ancestor)
        return True
    except ValueError:
        return False


def _unwrap_enum_payload(container: Any, key: str) -> Any:
    if not isinstance(container, dict) or key not in container:
        raise PersistenceAssertionError(f"Missing expected key {key!r} in payload: {container!r}")
    inner = container[key]
    if isinstance(inner, dict) and "_0" in inner:
        return inner["_0"]
    return inner


def _ticket_string_from_outcome(outcome: Dict[str, Any]) -> Optional[str]:
    ticket = outcome.get("ticket")
    if isinstance(ticket, dict):
        inst = ticket.get("instance")
        tid = ticket.get("id")
        ms = ticket.get("issuedAtMilliseconds")
        if isinstance(inst, str) and isinstance(tid, str) and isinstance(ms, int):
            return f"{inst}/{tid}/{ms}"
    return None


def _parse_json_object(raw: str) -> Optional[Dict[str, Any]]:
    text = raw.strip()
    if not text:
        return None
    for candidate in (text, text.splitlines()[0]):
        try:
            obj = json.loads(candidate)
            if isinstance(obj, dict):
                return obj
        except json.JSONDecodeError:
            continue
    return None


def _decode_content(item: Dict[str, Any]) -> Tuple[str, Any]:
    content = item.get("content")
    if not isinstance(content, dict) or len(content) != 1:
        raise PersistenceAssertionError(f"Malformed TimelineItem.content: {content!r}")
    kind = next(iter(content.keys()))
    payload = content[kind]
    if isinstance(payload, dict) and "_0" in payload:
        payload = payload["_0"]
    return kind, payload


def _read_json_file(path: Path) -> Dict[str, Any]:
    if not path.is_file():
        raise PersistenceAssertionError(f"Expected persisted file missing: {path}")
    try:
        data = json.loads(path.read_text(encoding="utf-8"))
    except (OSError, json.JSONDecodeError) as exc:
        raise PersistenceAssertionError(f"Unreadable JSON at {path}: {exc}") from exc
    if not isinstance(data, dict):
        raise PersistenceAssertionError(f"Expected JSON object at {path}, got {type(data).__name__}")
    return data
