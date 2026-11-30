from __future__ import annotations

import os
from pathlib import Path
import stat
from typing import Any, Callable, Dict, List, Optional, Tuple

from .common import HOST_CANARY_PATHS, HandshakeError, PersistenceAssertionError, _is_inside


def verify_replay_handshake(
    info: Dict[str, Any], replay_dir: Path, storage_dir: Path
) -> Dict[str, Any]:
    """Verify `tivano-control info` proves the connected instance is this run's replay instance."""
    if not isinstance(info, dict):
        raise HandshakeError(f"Replay handshake failed: invalid info payload {info!r}")
    if info.get("controlReplay") is not True:
        raise HandshakeError(
            f"Replay handshake failed: expected controlReplay=True, got {info.get('controlReplay')!r} "
            f"(instance={info.get('instance')!r})"
        )
    raw_storage_root = info.get("storageRoot")
    if not isinstance(raw_storage_root, str) or not raw_storage_root.strip():
        raise HandshakeError(
            f"Replay handshake failed: missing/empty storageRoot in info: {raw_storage_root!r}"
        )
    expected_replay = replay_dir.resolve()
    expected_storage = storage_dir.resolve()
    try:
        resolved = Path(raw_storage_root).resolve()
    except OSError as exc:
        raise HandshakeError(
            f"Replay handshake failed: unreadable storageRoot {raw_storage_root!r}: {exc}"
        ) from exc
    if resolved != expected_storage or not _is_inside(resolved, expected_replay):
        raise HandshakeError(
            f"Replay handshake failed: storageRoot {resolved} (raw={raw_storage_root!r}) "
            f"does not match expected {expected_storage} inside {expected_replay}"
        )
    return {
        "instance": info.get("instance"),
        "edition": info.get("edition"),
        "controlReplay": True,
        "storageRoot": str(resolved),
        "rawStorageRoot": raw_storage_root,
    }


def _snapshot_symlink_target(link_path: Path, visited_real: frozenset) -> Dict[str, Any]:
    try:
        st_target = os.stat(link_path)
    except (FileNotFoundError, NotADirectoryError):
        return {"exists": False}
    except OSError as exc:
        return {"exists": False, "error": exc.__class__.__name__}
    real_key = (st_target.st_dev, st_target.st_ino)
    if real_key in visited_real:
        return {"exists": True, "kind": "cycle"}
    try:
        resolved = link_path.resolve()
    except OSError as exc:
        return {"exists": False, "error": exc.__class__.__name__}
    return _snapshot_canary_path(resolved, visited_real)


def _snapshot_canary_path(path: Path, visited_real: frozenset = frozenset()) -> Dict[str, Any]:
    try:
        st = os.lstat(path)
    except (FileNotFoundError, NotADirectoryError):
        return {"exists": False}

    mode = st.st_mode
    if stat.S_ISLNK(mode):
        return {
            "exists": True,
            "kind": "symlink",
            "target": os.readlink(path),
            "mtime_ns": st.st_mtime_ns,
            "target_snapshot": _snapshot_symlink_target(path, visited_real),
        }
    if stat.S_ISREG(mode):
        return {
            "exists": True,
            "kind": "file",
            "size": st.st_size,
            "mtime_ns": st.st_mtime_ns,
        }
    if stat.S_ISDIR(mode):
        dir_key = (st.st_dev, st.st_ino)
        if dir_key in visited_real:
            return {"exists": True, "kind": "cycle"}
        dir_visited = visited_real | {dir_key}
        seen_subdirs = {dir_key}
        entries: List[Tuple[str, str, Any, int, Any]] = []
        stack: List[Path] = [path]
        while stack:
            current = stack.pop()
            with os.scandir(current) as it:
                for dirent in it:
                    child_path = Path(dirent.path)
                    cst = os.lstat(child_path)
                    cmode = cst.st_mode
                    rel = child_path.relative_to(path).as_posix()
                    if stat.S_ISLNK(cmode):
                        entries.append(
                            (
                                rel,
                                "symlink",
                                os.readlink(child_path),
                                cst.st_mtime_ns,
                                _snapshot_symlink_target(child_path, dir_visited),
                            )
                        )
                    elif stat.S_ISDIR(cmode):
                        sub_key = (cst.st_dev, cst.st_ino)
                        entries.append((rel, "dir", None, cst.st_mtime_ns, None))
                        if sub_key not in seen_subdirs:
                            seen_subdirs.add(sub_key)
                            stack.append(child_path)
                    elif stat.S_ISREG(cmode):
                        entries.append((rel, "file", cst.st_size, cst.st_mtime_ns, None))
                    else:
                        entries.append(
                            (rel, f"other:{stat.S_IFMT(cmode)}", cst.st_size, cst.st_mtime_ns, None)
                        )
        entries.sort(key=lambda row: row[0])
        return {
            "exists": True,
            "kind": "dir",
            "mtime_ns": st.st_mtime_ns,
            "entries": entries,
        }
    return {
        "exists": True,
        "kind": f"other:{stat.S_IFMT(mode)}",
        "size": st.st_size,
        "mtime_ns": st.st_mtime_ns,
    }


def snapshot_host_canaries(real_home: Path) -> Dict[str, Any]:
    """Capture lstat-based snapshots of host Dev paths and any symlink targets under real_home."""
    base = real_home.resolve()
    return {name: _snapshot_canary_path(base / rel_path) for name, rel_path in HOST_CANARY_PATHS}


def _describe_canary_diff(
    name: str,
    rel_path: Path,
    before: Optional[Dict[str, Any]],
    after: Optional[Dict[str, Any]],
) -> Optional[str]:
    if before == after:
        return None
    label = f"{name} ({rel_path.as_posix()})"
    if before is None or after is None:
        return f"{label}: snapshot entry missing (before={before is not None}, after={after is not None})"
    b_exists = bool(before.get("exists"))
    a_exists = bool(after.get("exists"))
    if b_exists != a_exists:
        if not b_exists:
            return f"{label}: appeared (kind={after.get('kind')!r})"
        return f"{label}: disappeared (was kind={before.get('kind')!r})"
    if not b_exists:
        return f"{label}: target error changed ({before!r} -> {after!r})"
    b_kind = before.get("kind")
    a_kind = after.get("kind")
    if b_kind != a_kind:
        return f"{label}: kind changed {b_kind!r} -> {a_kind!r}"
    if b_kind == "symlink":
        parts: List[str] = []
        if before.get("target") != after.get("target"):
            parts.append(f"target {before.get('target')!r} -> {after.get('target')!r}")
        if before.get("mtime_ns") != after.get("mtime_ns"):
            parts.append(f"mtime_ns {before.get('mtime_ns')} -> {after.get('mtime_ns')}")
        target_diff = _describe_canary_diff(
            f"{name}->target",
            rel_path,
            before.get("target_snapshot"),
            after.get("target_snapshot"),
        )
        if target_diff is not None:
            parts.append(f"target_content ({target_diff})")
        return f"{label}: symlink changed ({', '.join(parts)})"
    if b_kind == "file":
        parts = []
        if before.get("size") != after.get("size"):
            parts.append(f"size {before.get('size')} -> {after.get('size')}")
        if before.get("mtime_ns") != after.get("mtime_ns"):
            parts.append(f"mtime_ns {before.get('mtime_ns')} -> {after.get('mtime_ns')}")
        return f"{label}: file changed ({', '.join(parts)})"
    if b_kind == "dir":
        parts = []
        if before.get("mtime_ns") != after.get("mtime_ns"):
            parts.append(f"dir mtime_ns {before.get('mtime_ns')} -> {after.get('mtime_ns')}")
        b_map = {row[0]: tuple(row[1:]) for row in (before.get("entries") or [])}
        a_map = {row[0]: tuple(row[1:]) for row in (after.get("entries") or [])}
        added = sorted(set(a_map) - set(b_map))
        removed = sorted(set(b_map) - set(a_map))
        modified = sorted(k for k in (set(a_map) & set(b_map)) if a_map[k] != b_map[k])
        if added:
            parts.append(f"added({len(added)}): {added[:5]}")
        if removed:
            parts.append(f"removed({len(removed)}): {removed[:5]}")
        if modified:
            parts.append(f"modified({len(modified)}): {modified[:5]}")
        return f"{label}: directory changed ({'; '.join(parts)})"
    return f"{label}: changed {before!r} -> {after!r}"


def assert_host_canaries_unchanged(
    before: Dict[str, Any], after: Dict[str, Any]
) -> Dict[str, Any]:
    """Assert that none of the 4 host Dev canary paths changed between pre and post snapshots."""
    diffs: List[str] = []
    for name, rel_path in HOST_CANARY_PATHS:
        diff = _describe_canary_diff(name, rel_path, before.get(name), after.get(name))
        if diff is not None:
            diffs.append(diff)
    if diffs:
        raise PersistenceAssertionError(
            "Host Dev canary mutation detected: " + " | ".join(diffs)
        )
    canaries_summary: Dict[str, Any] = {}
    for name, rel_path in HOST_CANARY_PATHS:
        snap = after[name]
        entry: Dict[str, Any] = {
            "relative_path": rel_path.as_posix(),
            "exists": bool(snap.get("exists")),
        }
        if snap.get("exists"):
            entry["kind"] = snap.get("kind")
            entry["mtime_ns"] = snap.get("mtime_ns")
            if snap.get("kind") == "dir":
                entry["entry_count"] = len(snap.get("entries") or [])
            elif snap.get("kind") == "file":
                entry["size"] = snap.get("size")
            elif snap.get("kind") == "symlink":
                entry["target"] = snap.get("target")
        canaries_summary[name] = entry
    return {"unchanged": True, "canaries": canaries_summary}


def evaluate_post_run_canary(
    pre_canary: Dict[str, Any],
    post_canary_fn: Callable[[], Dict[str, Any]],
    record_step_fn: Callable[[str, Callable[[], Dict[str, Any]]], Dict[str, Any]],
    primary_error: Optional[BaseException],
) -> Tuple[Dict[str, Any], Optional[str]]:
    """Always compare host canaries after stopping the app, preserving both primary and canary errors."""
    canary_exc: Optional[Exception] = None
    try:
        canary_result = record_step_fn(
            "verify_host_canaries_unchanged",
            lambda: assert_host_canaries_unchanged(pre_canary, post_canary_fn()),
        )
    except Exception as exc:
        canary_exc = exc
        canary_result = {"unchanged": False, "error": str(exc)}

    if primary_error is not None and canary_exc is not None:
        return canary_result, f"{primary_error} [host canary ALSO failed: {canary_exc}]"
    if primary_error is not None:
        return canary_result, str(primary_error)
    if canary_exc is not None:
        return canary_result, str(canary_exc)
    return canary_result, None
