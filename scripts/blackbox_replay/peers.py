from __future__ import annotations

from dataclasses import dataclass
import json
from pathlib import Path
import subprocess
from typing import Any, Callable, Dict, Optional, Sequence, Tuple

from .common import FIXTURE_DIR, PersistenceAssertionError, _read_json_file

FAKE_CLAUDE = FIXTURE_DIR / "fake_claude.py"
FAKE_ANTIGRAVITY = FIXTURE_DIR / "fake_antigravity.py"
FAKE_PI = FIXTURE_DIR / "fake_pi.py"
FAKE_KIMI = FIXTURE_DIR / "fake_kimi.py"
FAKE_CODEX = FIXTURE_DIR / "fake_codex.py"


@dataclass(frozen=True)
class ProviderSpec:
    """Declarative specification for a fake peer provider driven by the blackbox replay harness.

    `prepare_home`, when provided, is invoked as `prepare_home(replay_home, peer_state)` before
    booting `Tivano Dev`.
    """

    provider_id: str
    binary_name: str
    fixture_script: Path
    reply_prefix: str
    assert_resumed: Callable[[Path, str, str, int], Dict[str, Any]]
    assert_unknown_resume_rejected: Callable[[Path, Path], Any]
    prepare_home: Optional[Callable[[Path, Path], None]] = None


def _assert_kimi_resumed(
    peer_state: Path,
    session_id: str,
    expected_prompt: str,
    min_resumes: int,
) -> Dict[str, Any]:
    state = _read_json_file(peer_state / "kimi_state.json")
    session = (state.get("sessions") or {}).get(session_id)
    if not isinstance(session, dict):
        raise PersistenceAssertionError(
            f"Kimi peer state missing original session {session_id!r}"
        )
    loads = int(session.get("loads", 0))
    prompts = session.get("prompts") or []
    if loads < min_resumes:
        raise PersistenceAssertionError(
            f"Expected Kimi session {session_id!r} loads >= {min_resumes}, got {loads}"
        )
    if not any(expected_prompt in str(p) for p in prompts):
        raise PersistenceAssertionError(
            f"Expected prompt {expected_prompt!r} on Kimi session {session_id!r}; got {prompts!r}"
        )
    return {"session_id": session_id, "loads": loads, "prompt_count": len(prompts)}


def _assert_codex_resumed(
    peer_state: Path,
    session_id: str,
    expected_prompt: str,
    min_resumes: int,
) -> Dict[str, Any]:
    state = _read_json_file(peer_state / "codex_state.json")
    thread = (state.get("threads") or {}).get(session_id)
    if not isinstance(thread, dict):
        raise PersistenceAssertionError(
            f"Codex peer state missing original thread {session_id!r}"
        )
    resumes = int(thread.get("resumes", 0))
    turns = thread.get("turns") or []
    if resumes < min_resumes:
        raise PersistenceAssertionError(
            f"Expected Codex thread {session_id!r} resumes >= {min_resumes}, got {resumes}"
        )
    prompts = [str(t.get("prompt", "")) for t in turns if isinstance(t, dict)]
    if not any(expected_prompt in p for p in prompts):
        raise PersistenceAssertionError(
            f"Expected prompt {expected_prompt!r} on Codex thread {session_id!r}; got {prompts!r}"
        )
    return {"session_id": session_id, "resumes": resumes, "turn_count": len(turns)}


def _assert_kimi_unknown_resume_rejected(kimi_bin: Path, _peer_state: Path) -> Any:
    kimi_req = (
        json.dumps({"jsonrpc": "2.0", "id": 1, "method": "initialize", "params": {}})
        + "\n"
        + json.dumps({"jsonrpc": "2.0", "id": 2, "method": "session/load", "params": {"sessionId": "kimi-unknown-id"}})
        + "\n"
    )
    kimi_proc = subprocess.run(
        [str(kimi_bin), "acp"],
        input=kimi_req,
        capture_output=True,
        text=True,
        timeout=15,
    )
    kimi_lines = [json.loads(line) for line in kimi_proc.stdout.splitlines() if line.strip()]
    kimi_load_reply = next((row for row in kimi_lines if row.get("id") == 2), None)
    if not isinstance(kimi_load_reply, dict) or "error" not in kimi_load_reply:
        raise RuntimeError(f"fake_kimi failed to reject unknown session/load ID: {kimi_load_reply!r}")
    return kimi_load_reply["error"]


def _assert_codex_unknown_resume_rejected(codex_bin: Path, _peer_state: Path) -> Any:
    codex_req = (
        json.dumps({"id": 1, "method": "initialize", "params": {}})
        + "\n"
        + json.dumps({"id": 2, "method": "thread/resume", "params": {"threadId": "codex-unknown-id"}})
        + "\n"
    )
    codex_proc = subprocess.run(
        [str(codex_bin), "app-server"],
        input=codex_req,
        capture_output=True,
        text=True,
        timeout=15,
    )
    codex_lines = [json.loads(line) for line in codex_proc.stdout.splitlines() if line.strip()]
    codex_resume_reply = next((row for row in codex_lines if row.get("id") == 2), None)
    if not isinstance(codex_resume_reply, dict) or "error" not in codex_resume_reply:
        raise RuntimeError(f"fake_codex failed to reject unknown thread/resume ID: {codex_resume_reply!r}")
    return codex_resume_reply["error"]


def _assert_claude_resumed(
    peer_state: Path,
    session_id: str,
    expected_prompt: str,
    min_resumes: int,
) -> Dict[str, Any]:
    state = _read_json_file(peer_state / "claude_state.json")
    session = (state.get("sessions") or {}).get(session_id)
    if not isinstance(session, dict):
        raise PersistenceAssertionError(
            f"Claude peer state missing original session {session_id!r}"
        )
    resumes = int(session.get("resumes", 0))
    prompts = session.get("prompts") or []
    if resumes < min_resumes:
        raise PersistenceAssertionError(
            f"Expected Claude session {session_id!r} resumes >= {min_resumes}, got {resumes}"
        )
    if not any(expected_prompt in str(p) for p in prompts):
        raise PersistenceAssertionError(
            f"Expected prompt {expected_prompt!r} on Claude session {session_id!r}; got {prompts!r}"
        )
    return {"session_id": session_id, "resumes": resumes, "prompt_count": len(prompts)}


def _assert_claude_unknown_resume_rejected(claude_bin: Path, _peer_state: Path) -> Any:
    proc = subprocess.run(
        [
            str(claude_bin),
            "-p",
            "--input-format",
            "stream-json",
            "--output-format",
            "stream-json",
            "--resume",
            "claude-unknown-id",
        ],
        input="",
        capture_output=True,
        text=True,
        timeout=15,
    )
    lines = [json.loads(line) for line in proc.stdout.splitlines() if line.strip()]
    err_row = next((row for row in lines if row.get("type") == "result" and row.get("is_error") is True), None)
    if proc.returncode == 0 or not isinstance(err_row, dict):
        raise RuntimeError(
            f"fake_claude failed to reject unknown --resume ID: rc={proc.returncode} stdout={proc.stdout!r}"
        )
    return {"exit_code": proc.returncode, "errors": err_row.get("errors")}


def _assert_antigravity_resumed(
    peer_state: Path,
    session_id: str,
    expected_prompt: str,
    min_resumes: int,
) -> Dict[str, Any]:
    state = _read_json_file(peer_state / "antigravity_state.json")
    session = (state.get("sessions") or {}).get(session_id)
    if not isinstance(session, dict):
        raise PersistenceAssertionError(
            f"Antigravity peer state missing original session {session_id!r}"
        )
    resumes = int(session.get("resumes", 0))
    prompts = session.get("prompts") or []
    if resumes < min_resumes:
        raise PersistenceAssertionError(
            f"Expected Antigravity session {session_id!r} resumes >= {min_resumes}, got {resumes}"
        )
    if not any(expected_prompt in str(p) for p in prompts):
        raise PersistenceAssertionError(
            f"Expected prompt {expected_prompt!r} on Antigravity session {session_id!r}; got {prompts!r}"
        )
    return {"session_id": session_id, "resumes": resumes, "prompt_count": len(prompts)}


def _assert_antigravity_unknown_resume_rejected(agy_bin: Path, _peer_state: Path) -> Any:
    agy_req = (
        json.dumps({"jsonrpc": "2.0", "id": 1, "method": "initialize", "params": {}})
        + "\n"
        + json.dumps({"jsonrpc": "2.0", "id": 2, "method": "session/resume", "params": {"sessionId": "agy-unknown-id"}})
        + "\n"
    )
    proc = subprocess.run(
        [str(agy_bin), "acp"],
        input=agy_req,
        capture_output=True,
        text=True,
        timeout=15,
    )
    lines = [json.loads(line) for line in proc.stdout.splitlines() if line.strip()]
    reply = next((row for row in lines if row.get("id") == 2), None)
    if not isinstance(reply, dict) or "error" not in reply:
        raise RuntimeError(f"fake_antigravity failed to reject unknown session/resume ID: {reply!r}")
    return reply["error"]


def _prepare_pi_home(replay_home: Path, _peer_state: Path) -> None:
    agent_dir = replay_home / ".pi" / "agent"
    agent_dir.mkdir(parents=True, mode=0o700, exist_ok=True)
    auth_file = agent_dir / "auth.json"
    auth_file.write_text(
        json.dumps({"anthropic": {"type": "api_key", "key": "fake-replay-key"}}, indent=2) + "\n",
        encoding="utf-8",
    )
    auth_file.chmod(0o600)


def _assert_pi_resumed(
    peer_state: Path,
    session_id: str,
    expected_prompt: str,
    min_resumes: int,
) -> Dict[str, Any]:
    state = _read_json_file(peer_state / "pi_state.json")
    session = (state.get("sessions") or {}).get(session_id)
    if not isinstance(session, dict):
        raise PersistenceAssertionError(
            f"Pi peer state missing original session {session_id!r}"
        )
    resumes = int(session.get("resumes", 0))
    prompts = session.get("prompts") or []
    if resumes < min_resumes:
        raise PersistenceAssertionError(
            f"Expected Pi session {session_id!r} resumes >= {min_resumes}, got {resumes}"
        )
    if not any(expected_prompt in str(p) for p in prompts):
        raise PersistenceAssertionError(
            f"Expected prompt {expected_prompt!r} on Pi session {session_id!r}; got {prompts!r}"
        )
    return {"session_id": session_id, "resumes": resumes, "prompt_count": len(prompts)}


def _assert_pi_unknown_resume_rejected(pi_bin: Path, peer_state: Path) -> Any:
    unknown_path = peer_state / "unknown-pi-session.jsonl"
    proc = subprocess.run(
        [str(pi_bin), "--mode", "rpc", "--session", str(unknown_path)],
        input="",
        capture_output=True,
        text=True,
        timeout=15,
    )
    if proc.returncode == 0 or "Unknown Pi session" not in proc.stderr:
        raise RuntimeError(
            f"fake_pi failed to reject unknown --session path: rc={proc.returncode} stderr={proc.stderr!r}"
        )
    return {"exit_code": proc.returncode, "stderr": proc.stderr.strip()}


PROVIDERS: Tuple[ProviderSpec, ...] = (
    ProviderSpec(
        provider_id="claude",
        binary_name="claude",
        fixture_script=FAKE_CLAUDE,
        reply_prefix="Claude",
        assert_resumed=_assert_claude_resumed,
        assert_unknown_resume_rejected=_assert_claude_unknown_resume_rejected,
    ),
    ProviderSpec(
        provider_id="antigravity",
        binary_name="agy",
        fixture_script=FAKE_ANTIGRAVITY,
        reply_prefix="Antigravity",
        assert_resumed=_assert_antigravity_resumed,
        assert_unknown_resume_rejected=_assert_antigravity_unknown_resume_rejected,
    ),
    ProviderSpec(
        provider_id="pi",
        binary_name="pi",
        fixture_script=FAKE_PI,
        reply_prefix="Pi",
        assert_resumed=_assert_pi_resumed,
        assert_unknown_resume_rejected=_assert_pi_unknown_resume_rejected,
        prepare_home=_prepare_pi_home,
    ),
    ProviderSpec(
        provider_id="kimi",
        binary_name="kimi",
        fixture_script=FAKE_KIMI,
        reply_prefix="Kimi",
        assert_resumed=_assert_kimi_resumed,
        assert_unknown_resume_rejected=_assert_kimi_unknown_resume_rejected,
    ),
    ProviderSpec(
        provider_id="codex",
        binary_name="codex",
        fixture_script=FAKE_CODEX,
        reply_prefix="Codex",
        assert_resumed=_assert_codex_resumed,
        assert_unknown_resume_rejected=_assert_codex_unknown_resume_rejected,
    ),
)

_UNKNOWN_RESUME_SUMMARY_KEYS: Dict[str, str] = {
    "kimi": "kimi_unknown_session_error",
    "codex": "codex_unknown_thread_error",
}


def assert_all_unknown_resumes_rejected(
    bins: Dict[str, Path],
    peer_state: Path,
    providers: Sequence[ProviderSpec] = PROVIDERS,
) -> Dict[str, Any]:
    results: Dict[str, Any] = {}
    for spec in providers:
        if spec.provider_id not in bins:
            raise RuntimeError(f"Missing wrapper binary for provider {spec.provider_id!r}")
        key = _UNKNOWN_RESUME_SUMMARY_KEYS.get(
            spec.provider_id, f"{spec.provider_id}_unknown_session_error"
        )
        results[key] = spec.assert_unknown_resume_rejected(bins[spec.provider_id], peer_state)
    return results
