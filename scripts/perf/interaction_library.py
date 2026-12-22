#!/usr/bin/env python3
"""Synthetic Tivano library for scripts/perf/interaction_bench.py.

Writes the partitioned library (`library.json` + `library-cold.json`), the thread
documents (`threads/<ID>.json`, `threads/<ID>.turns/<TURN>.json`), small Git
repositories for the projects (`repos/<slug>`) and `bench-manifest.json`, which names
the chats the benchmark opens. The shape follows the owner's counts, the content is
made up. The same seed gives the same library apart from the dates, which are
relative to the moment of generation.

Field names follow Tivano/Core/Models/{Library,Timeline,Hydra,FileChangeSummary}.swift
and Tivano/Services/Store/{Storage,LibraryPartitionStore}.swift.

Python 3.9, stdlib only (plus the `git` command for the project folders).
"""
from __future__ import annotations

import argparse
from datetime import datetime, timedelta, timezone
import json
import math
import os
from pathlib import Path
import random
import re
import subprocess
import sys
from typing import Any, Dict, List, Optional, Sequence, Tuple
import uuid


MANIFEST_NAME = "bench-manifest.json"
MANIFEST_KIND = "tivano-interaction-bench-library"
MANIFEST_VERSION = 1

UUID_UPPER_RE = re.compile(
    r"^[0-9A-F]{8}-[0-9A-F]{4}-[0-9A-F]{4}-[0-9A-F]{4}-[0-9A-F]{12}$"
)
ISO8601_UTC_RE = re.compile(r"^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}Z$")

VALID_PROVIDERS = {
    "codex", "claude", "opencode", "grok", "tivanoCode", "devin",
    "antigravity", "copilot", "commandcode", "pi", "kimi", "omp",
    "dsh", "minimaxCode", "zcode",
}
VALID_RUNTIME_MODES = {"supervised", "autoAcceptEdits", "auto", "fullAccess"}
VALID_INTERACTION_MODES = {"build", "plan"}
VALID_TURN_STATUSES = {"running", "completed", "interrupted", "failed"}
VALID_TOOL_KINDS = {"command", "read", "edit", "search", "web", "mcp", "agent", "other"}
VALID_TOOL_STATUSES = {"running", "completed", "failed", "declined"}

PROJECTS: List[Tuple[str, str]] = [
    ("Halley", "halley"), ("Kepler", "kepler"), ("Voyager", "voyager"),
    ("Cassini", "cassini"), ("Rosetta", "rosetta"), ("Galileo", "galileo"),
    ("Hubble", "hubble"), ("Juno", "juno"), ("Orion", "orion"),
]

SHORT_TURNS, MEDIUM_TURNS, LONG_TURNS = 10, 40, 120

# Live leads per project, in sidebar order (newest `createdAt` first). The short chats
# share the first project, so what the app builds ahead of a click at launch (the top
# sidebar rows) and around the cached switches never touches a medium or long chat. A
# long chat's only neighbour is a medium one that the bench does not open.
LEAD_LAYOUT: List[List[str]] = [
    ["short"] * 6,
    ["long", "mediumBuffer", "medium"],
    ["long", "mediumBuffer", "medium"],
    ["long", "mediumBuffer", "medium"],
    ["long", "mediumBuffer", "medium"],
    ["long", "mediumBuffer", "medium"],
    ["long", "mediumBuffer", "medium"],
    ["tiny"],
    ["tiny"],  # the collapsed project
]

# (provider, model, effort). The short chats all use tivanoCode: typing in a chat of a CLI
# provider starts that CLI ahead of the first send (`ThreadRuntime.warmSession`).
API_MODEL = ("tivanoCode", "deepseek/deepseek-v4-pro", "high")
MODELS: List[Tuple[str, str, str]] = [
    ("claude", "opus", "high"), ("claude", "sonnet", "medium"),
    ("codex", "gpt-6.1-sol", "high"), ("codex", "gpt-5.6-sol", "medium"),
    ("antigravity", "gemini-3.8-flash", "high"), API_MODEL,
]

# Sub-agents per live lead; scaled to the requested total (sums to 550).
HEAD_WEIGHTS = [60, 48, 44, 40, 36, 34, 30, 28, 26, 24, 22, 20, 18,
                16, 14, 13, 12, 11, 10, 9, 8, 7, 6, 5, 5, 4]

TITLES = [
    "Trace slow list diffing in the sidebar", "排查归档时的主线程停顿",
    "Tighten retry rules for uploads", "整理导出流程的错误提示",
    "Split the parser into two passes", "核对离线缓存的过期策略",
    "Review the release checklist", "优化长列表的滚动与测量",
    "Rename the settings sections", "定位偶发的重复通知",
    "Add paging to the search results", "梳理项目模板的默认值",
    "Measure cold start on older Macs", "统一日期与时区的显示",
]

EN_PARAGRAPHS = [
    "The slow part is not the write itself. Every change rebuilds the whole index, and the list then compares every row again, even though one row moved.",
    "I checked the call sites first. Three of them only need the identifiers, so they can read the smaller cell and stop depending on each child's fields.",
    "This keeps the old behaviour for documents saved by earlier builds. A missing key still falls back to its default, and nothing is rewritten until the next save.",
    "Two paths lead here: the toolbar button and the menu command. Both now go through the same function, so the animation and the saved state cannot drift apart.",
    "The numbers moved in the right direction, but one run is not enough. Alternate the two builds at least twice before drawing a conclusion from them.",
    "There is one risk left. If the folder disappears between the check and the read, the user sees an empty panel instead of a message, so I added a clear error.",
    "I left the public names alone. Changing them would touch every caller for no visible gain, and the shorter name reads worse where it is used most.",
]
ZH_PARAGRAPHS = [
    "真正耗时的不是写入本身，而是每次变更都会重建整份索引，列表随后又把所有行重新比较一遍，哪怕只有一行移动了位置。",
    "我先核对了所有调用点，其中三处只需要标识符，改为读取更小的单元后，就不会再依赖每个子项的全部字段。",
    "旧版本保存的文档仍然可以正常读取：缺失的键会回退到默认值，在下一次保存之前不会改写任何内容。",
    "这里有两条入口，工具栏按钮和菜单命令。现在两者走同一个函数，动画和保存的状态不会再出现不一致。",
    "从目前的数据看方向是对的，但单次结果说明不了问题，建议两个版本交替跑至少两轮，再判断差异是否超出噪声。",
    "还剩一个风险：如果目录在检查之后、读取之前被删除，用户会看到空白面板而不是提示，所以我补充了明确的错误信息。",
    "公开的命名我没有动。改名会影响所有调用方，却没有看得见的收益，而且更短的名字在最常用的位置反而更难读。",
]
EN_ITEMS = [
    "**Index**: rebuild only the project that changed.", "**Rows**: compare by identifier and date.",
    "**Saves**: wait 400 ms and take every change along.", "Keep the fallback for older files.",
    "Log the elapsed time once per action.", "Skip the refresh while the pane is hidden.",
]
ZH_ITEMS = [
    "**索引**：只重建发生变化的项目。", "**列表行**：按标识符和日期比较。",
    "**保存**：等待 400 毫秒并合并期间的变更。", "保留旧文件的回退逻辑。",
    "每个操作只记录一次耗时。", "面板隐藏时跳过刷新。",
]
CODE_BLOCKS = [
    ("swift", "func rebuild(_ rows: [Row], changed: Set<Row.ID>) -> [Row] {\n    var next: [Row] = []\n    next.reserveCapacity(rows.count)\n    for row in rows where !row.isHidden {\n        next.append(changed.contains(row.id) ? row.refreshed() : row)\n    }\n    return next\n}"),
    ("python", "def median(values: list) -> float:\n    ordered = sorted(values)\n    middle = len(ordered) // 2\n    if len(ordered) % 2:\n        return ordered[middle]\n    return (ordered[middle - 1] + ordered[middle]) / 2"),
    ("bash", "set -euo pipefail\nfor name in alpha beta gamma; do\n  printf '%s\\n' \"checking $name\"\n  ./scripts/check.sh --name \"$name\" --strict\ndone"),
    ("json", "{\n  \"name\": \"sample\",\n  \"retries\": 3,\n  \"paths\": [\"Sources/Store\", \"Sources/Views\"],\n  \"strict\": true\n}"),
]
TABLES = [
    "| Step | Before | After |\n| --- | ---: | ---: |\n| Index | 41 ms | 9 ms |\n| Rows | 63 ms | 18 ms |\n| Layout | 22 ms | 21 ms |",
    "| 步骤 | 修改前 | 修改后 |\n| --- | ---: | ---: |\n| 索引 | 41 毫秒 | 9 毫秒 |\n| 列表行 | 63 毫秒 | 18 毫秒 |\n| 布局 | 22 毫秒 | 21 毫秒 |",
]
PATHS = [
    "Sources/Store/Library.swift", "Sources/Store/DiskWriter.swift", "Sources/Views/ListView.swift",
    "Sources/Views/Toolbar.swift", "Sources/Model/Row.swift", "Tests/LibraryTests.swift", "docs/notes.md",
]
PROMPTS = [
    "Why does the list pause when I move one row? Start with `{path}` and tell me where the time goes.",
    "看一下 `{path}`，切换的时候主线程会卡一下，先定位原因再改。",
    "Make the smaller change you described in `{path}`, and keep older files readable.",
    "把 `{path}` 里重复的分支合并掉，行为保持不变，改完列一下风险。",
    "Compare both approaches for `{path}` in a table, then pick one.",
    "继续，把剩下的部分也处理完，最后总结一下 `{path}` 的变化。",
]


# ---------------------------------------------------------------------------
# Encoding helpers
# ---------------------------------------------------------------------------


def make_uuid(rng: random.Random) -> str:
    return str(uuid.UUID(int=rng.getrandbits(128), version=4)).upper()


def iso(moment: datetime) -> str:
    """`JSONEncoder.DateEncodingStrategy.iso8601`: whole seconds, UTC."""
    return moment.astimezone(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")


def write_json(path: Path, value: Any) -> None:
    data = json.dumps(value, sort_keys=True, separators=(",", ":"), ensure_ascii=False)
    path.write_bytes(data.encode("utf-8"))


def spread(total: int, weights: Sequence[int]) -> List[int]:
    """Whole numbers in proportion to `weights` that add up to `total`."""
    whole = sum(weights)
    if total <= 0 or whole <= 0:
        return [0] * len(weights)
    exact = [total * weight / whole for weight in weights]
    counts = [int(value) for value in exact]
    by_remainder = sorted(range(len(weights)), key=lambda i: (counts[i] - exact[i], i))
    for index in by_remainder[: total - sum(counts)]:
        counts[index] += 1
    return counts


# ---------------------------------------------------------------------------
# Text
# ---------------------------------------------------------------------------


def answer_text(rng: random.Random) -> str:
    chinese = rng.random() < 0.5
    paragraphs = ZH_PARAGRAPHS if chinese else EN_PARAGRAPHS
    items = ZH_ITEMS if chinese else EN_ITEMS
    path = rng.choice(PATHS)
    parts = [
        ("### 结论" if chinese else "### What I found") if rng.random() < 0.4 else "",
        rng.choice(paragraphs),
        ("相关文件：`%s`。" if chinese else "The change is in `%s`.") % path,
    ]
    if rng.random() < 0.55:
        chosen = rng.sample(items, rng.randint(3, 5))
        numbered = rng.random() < 0.4
        parts.append("\n".join(
            ("%d. %s" % (i + 1, text)) if numbered else "- %s" % text for i, text in enumerate(chosen)))
    if rng.random() < 0.40:
        language, code = rng.choice(CODE_BLOCKS)
        parts.append("```%s\n%s\n```" % (language, code))
    if rng.random() < 0.18:
        parts.append(TABLES[1 if chinese else 0])
    if rng.random() < 0.6:
        parts.append(rng.choice(paragraphs))
    return "\n\n".join(part for part in parts if part)


def task_text(rng: random.Random, target_bytes: int = 1300) -> str:
    """A sub-agent's brief of about `target_bytes` UTF-8 bytes (~1.3 KB)."""
    lines = [
        "## Task: %s" % rng.choice(TITLES),
        "Read `%s` first. Edit only the files listed here." % rng.choice(PATHS),
    ]
    byte_count = sum(len(line.encode("utf-8")) + 1 for line in lines)
    number = 1
    while byte_count < target_bytes:
        pool = ZH_PARAGRAPHS + ZH_ITEMS if rng.random() < 0.3 else EN_PARAGRAPHS + EN_ITEMS
        line = "%d. %s" % (number, rng.choice(pool))
        line_bytes = len(line.encode("utf-8")) + 1
        if byte_count > target_bytes - 160 and byte_count + line_bytes > target_bytes + 180:
            break
        lines.append(line)
        byte_count += line_bytes
        number += 1
    return "\n".join(lines)


def edit_diff(rng: random.Random) -> Tuple[str, int, int]:
    """A bare unified hunk, as `FileEdit.diff` holds it, with its counts."""
    start = rng.randint(8, 400)
    context = ["    let rows = visibleRows", "    guard !rows.isEmpty else { return }"]
    removed = ["    refresh(rows[%d])" % i for i in range(rng.randint(1, 8))]
    added = ["    refresh(rows[%d], animated: false)" % i for i in range(rng.randint(2, 16))]
    old_count, new_count = len(context) + len(removed), len(context) + len(added)
    lines = ["@@ -%d,%d +%d,%d @@" % (start, old_count, start, new_count), " " + context[0]]
    lines += ["-" + line for line in removed] + ["+" + line for line in added] + [" " + context[1]]
    return "\n".join(lines) + "\n", len(added), len(removed)


# ---------------------------------------------------------------------------
# Thread documents
# ---------------------------------------------------------------------------


def make_item(rng: random.Random, turn_id: str, moment: datetime, case: str, payload: Any) -> Dict[str, Any]:
    return {"id": make_uuid(rng), "turnID": turn_id, "date": iso(moment), "content": {case: {"_0": payload}}}


def make_tool(rng: random.Random, moment: datetime) -> Dict[str, Any]:
    kind = rng.choice(["read", "search", "command", "edit", "edit"])
    path = rng.choice(PATHS)
    tool: Dict[str, Any] = {
        "kind": kind, "detail": path, "output": "", "status": "completed", "edits": [],
        "startedAt": iso(moment), "finishedAt": iso(moment + timedelta(seconds=2)),
    }
    if kind == "read":
        tool.update(title="Read", output="\n".join("%d\t%s" % (i + 1, line) for i, line in enumerate(
            rng.choice(CODE_BLOCKS)[1].split("\n") * rng.randint(1, 5))))
    elif kind == "search":
        tool.update(title="Search", detail="refresh(rows", output="\n".join(
            "%s:%d: refresh(rows[0])" % (rng.choice(PATHS), rng.randint(5, 500)) for _ in range(rng.randint(2, 14))))
    elif kind == "command":
        tool.update(title="Run", detail="./scripts/check.sh --strict", exitCode=0, output="\n".join(
            "ok %d - %s" % (i + 1, rng.choice(PATHS)) for i in range(rng.randint(3, 30))))
    else:
        diff, additions, deletions = edit_diff(rng)
        tool.update(title="Edit", output="Applied 1 edit.", edits=[
            {"path": path, "diff": diff, "additions": additions, "deletions": deletions}])
    return tool


def make_turn(rng: random.Random, index: int, start: datetime, seconds: int) -> Tuple[Dict[str, Any], List[Dict[str, Any]]]:
    turn_id = make_uuid(rng)
    end = start + timedelta(seconds=seconds)
    user = make_item(rng, turn_id, start, "user", {
        "text": rng.choice(PROMPTS).format(path=rng.choice(PATHS)), "attachments": []})
    items = [user]
    if rng.random() < 0.35:
        items.append(make_item(rng, turn_id, start + timedelta(seconds=1), "reasoning", {
            "text": rng.choice(EN_PARAGRAPHS), "isStreaming": False}))
    changed: Dict[str, List[int]] = {}
    for step in range(rng.randint(0, 5)):
        moment = start + timedelta(seconds=2 + step * 3)
        tool = make_tool(rng, moment)
        for edit in tool["edits"]:
            counts = changed.setdefault(edit["path"], [0, 0])
            counts[0] += edit["additions"]
            counts[1] += edit["deletions"]
        items.append(make_item(rng, turn_id, moment, "tool", tool))
    items.append(make_item(rng, turn_id, end - timedelta(seconds=1), "assistant", {
        "text": answer_text(rng), "isStreaming": False}))
    files = [{"path": path, "additions": c[0], "deletions": c[1], "isBinary": False} for path, c in sorted(changed.items())]
    additions, deletions = sum(f["additions"] for f in files), sum(f["deletions"] for f in files)
    items.append(make_item(rng, turn_id, end, "turnEnd", {
        "turnID": turn_id, "status": "completed", "duration": float(seconds), "filesChanged": len(files),
        "additions": additions, "deletions": deletions,
        "changes": {"files": files, "additions": additions, "deletions": deletions}}))
    turn = {
        "id": turn_id, "index": index, "startedAt": iso(start), "completedAt": iso(end), "status": "completed",
        "userItemID": user["id"], "touchedPaths": [f["path"] for f in files], "hydraMerged": False,
    }
    return turn, items


def write_history(threads: Path, thread_id: str, turns: int, updated: datetime, rng: random.Random) -> None:
    """A split document: a head naming its turns, and one file per turn."""
    folder = threads / ("%s.turns" % thread_id)
    folder.mkdir()
    lengths = [rng.randint(25, 90) for _ in range(turns)]
    gaps = [rng.randint(20, 240) for _ in range(turns)]
    cursor = updated - timedelta(seconds=sum(lengths) + sum(gaps[1:]))
    references = []
    position = 0
    for index in range(turns):
        if index:
            cursor += timedelta(seconds=gaps[index])
        turn, items = make_turn(rng, index, cursor, lengths[index])
        cursor += timedelta(seconds=lengths[index])
        positions = {}
        for item in items:
            positions[item["id"]] = float(position)
            position += 1
        write_json(folder / ("%s.json" % turn["id"]), {
            "revisions": {"1": {"turn": turn, "items": items, "itemPositions": positions}}})
        references.append({"id": turn["id"], "revision": 1})
    write_json(threads / ("%s.json" % thread_id), {
        "threadID": thread_id, "turnIndex": references, "itemPositions": {}, "items": [], "turns": [],
        "usage": {"usedTokens": min(190000, 1500 * turns), "windowTokens": 200000},
        "followUps": [], "hydraMerges": [],
    })


def write_tiny(threads: Path, thread_id: str, updated: datetime, rng: random.Random, brief: Optional[str] = None) -> None:
    """A one-turn, self-contained document."""
    turn_id = make_uuid(rng)
    start = updated - timedelta(seconds=60)
    message: Dict[str, Any] = {"text": brief or rng.choice(PROMPTS).format(path=rng.choice(PATHS)), "attachments": []}
    if brief:
        message["hydraBrief"] = True
    user = make_item(rng, turn_id, start, "user", message)
    items = [
        user,
        make_item(rng, turn_id, start + timedelta(seconds=40), "assistant", {
            "text": rng.choice(EN_PARAGRAPHS), "isStreaming": False}),
        make_item(rng, turn_id, updated, "turnEnd", {
            "turnID": turn_id, "status": "completed", "duration": 60.0, "filesChanged": 0, "additions": 0, "deletions": 0}),
    ]
    write_json(threads / ("%s.json" % thread_id), {
        "threadID": thread_id, "items": items, "followUps": [], "hydraMerges": [],
        "turns": [{"id": turn_id, "index": 0, "startedAt": iso(start), "completedAt": iso(updated),
                   "status": "completed", "userItemID": user["id"], "hydraMerged": False}],
    })


# ---------------------------------------------------------------------------
# Library records
# ---------------------------------------------------------------------------


def make_thread(rng: random.Random, project_id: str, title: str, model: Tuple[str, str, str],
                created: datetime, updated: datetime, archived: bool) -> Dict[str, Any]:
    thread: Dict[str, Any] = {
        "id": make_uuid(rng), "projectID": project_id, "title": title, "hasCustomTitle": True,
        "createdAt": iso(created), "updatedAt": iso(updated), "hasStartedTurn": True,
        "provider": model[0], "model": model[1], "effort": model[2], "fastMode": False,
        "runtimeMode": "supervised", "interactionMode": "build", "branch": "main",
        "providerForkPending": False, "isPinned": False, "isArchived": archived, "hasUnread": False,
        "lastStatus": "completed", "isInPanel": False, "isVoiceSession": False, "expandsHelpers": False,
        "chimeraEnabled": False, "chimeraLastPicks": {}, "hydraEnabled": True, "hydraEnabledIsExplicit": True,
        "cursorChatHandoffPending": False, "hydraSpawnCount": 0, "hydraJobs": [],
    }
    if model[0] == "claude":
        thread["claudeUsesDefaultAccount"] = True
    return thread


def make_head(rng: random.Random, lead: Dict[str, Any], index: int, lead_updated: datetime) -> Tuple[Dict[str, Any], datetime]:
    finished = lead_updated - timedelta(minutes=3 + index * 7)
    started = finished - timedelta(minutes=rng.randint(2, 25))
    title = rng.choice(TITLES)
    head = make_thread(rng, lead["projectID"], title, rng.choice(MODELS), started, finished, lead["isArchived"])
    head["parentThreadID"] = lead["id"]
    head["hydra"] = {
        "index": index, "task": task_text(rng), "kind": "tivano", "origin": "delegated", "status": "completed",
        "summary": "%s\n\n%s\n\nDeviations: none\nUnfinished: none\nUncertain: none" % (
            rng.choice(EN_PARAGRAPHS), rng.choice(ZH_PARAGRAPHS)),
        "toolCalls": rng.randint(4, 90), "tokens": rng.randint(8000, 400000),
        "startedAt": iso(started), "finishedAt": iso(finished),
        "executionStartedAt": iso(started), "executionFinishedAt": iso(finished),
        "canStop": True, "isBackground": True, "tracksProviderHistory": False, "codexHistoryArchived": False,
    }
    return head, finished


def make_repository(folder: Path) -> None:
    folder.mkdir(parents=True)
    for index, path in enumerate(PATHS):
        target = folder / path
        target.parent.mkdir(parents=True, exist_ok=True)
        target.write_text(CODE_BLOCKS[index % len(CODE_BLOCKS)][1] + "\n", encoding="utf-8")
    env = {key: value for key, value in os.environ.items() if not key.startswith("GIT_")}
    env.update({
        "GIT_CONFIG_GLOBAL": "/dev/null", "GIT_CONFIG_NOSYSTEM": "1",
        "GIT_AUTHOR_NAME": "Bench", "GIT_AUTHOR_EMAIL": "bench@example.invalid",
        "GIT_COMMITTER_NAME": "Bench", "GIT_COMMITTER_EMAIL": "bench@example.invalid",
        "GIT_AUTHOR_DATE": "2026-01-01T00:00:00Z", "GIT_COMMITTER_DATE": "2026-01-01T00:00:00Z",
    })
    for arguments in (["init", "-q", "-b", "main"], ["add", "-A"], ["commit", "-q", "-m", "Initial import"]):
        subprocess.run(["git"] + arguments, cwd=str(folder), env=env, check=True,
                       stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)


def generate(out: Path, seed: int = 1117, live_heads: int = 550,
             archived_leads: int = 230, archived_heads: int = 2530) -> Dict[str, Any]:
    """Writes the library into `out`, which must be missing or empty. Returns the manifest."""
    out = out.expanduser().resolve()
    if out.exists() and (not out.is_dir() or any(out.iterdir())):
        raise RuntimeError("Library folder is not empty: %s" % out)
    threads = out / "threads"
    threads.mkdir(parents=True)
    (out / "attachments").mkdir(exist_ok=True)
    rng = random.Random(seed)
    now = datetime.now(timezone.utc).replace(microsecond=0)

    projects: List[Dict[str, Any]] = []
    for index, (name, slug) in enumerate(PROJECTS):
        folder = out / "repos" / slug
        make_repository(folder)
        projects.append({
            "id": make_uuid(rng), "name": name, "path": str(folder), "addedAt": iso(now - timedelta(days=60 + index)),
            "isExpanded": index != len(PROJECTS) - 1, "isShelved": False, "scripts": [],
        })

    slots = [(p, kind) for p, kinds in enumerate(LEAD_LAYOUT) for kind in kinds]
    lead_count = len(slots)
    # Twelve leads fall in the last 24 hours, none closer than four hours to its edge.
    recency = list(range(lead_count))
    rng.shuffle(recency)
    head_counts = spread(live_heads, HEAD_WEIGHTS)
    rng.shuffle(head_counts)
    # The team that is folded and unfolded sits near the top of the list.
    if head_counts[1] < 20:
        big = min((i for i, count in enumerate(head_counts) if count >= 20), key=lambda i: head_counts[i], default=1)
        head_counts[1], head_counts[big] = head_counts[big], head_counts[1]

    hot: List[Dict[str, Any]] = []
    cold: List[Dict[str, Any]] = []
    manifest: Dict[str, Any] = {
        "kind": MANIFEST_KIND, "version": MANIFEST_VERSION, "seed": seed, "generatedAt": now.timestamp(),
        "projects": [project["id"] for project in projects],
        "short": [], "medium": [], "mediumBuffer": [], "long": [], "tiny": [],
    }

    def add_heads(lead: Dict[str, Any], count: int, updated: datetime, into: List[Dict[str, Any]]) -> None:
        lead["hydraSpawnCount"] = count
        for index in range(count):
            head, finished = make_head(rng, lead, index, updated)
            into.append(head)
            write_tiny(threads, head["id"], finished, rng, brief=head["hydra"]["task"])

    turns_by_kind = {"short": SHORT_TURNS, "medium": MEDIUM_TURNS, "mediumBuffer": MEDIUM_TURNS, "long": LONG_TURNS}
    for index, (project_index, kind) in enumerate(slots):
        rank = recency[index]
        hours = 0.4 + rank * 1.7 if rank < 12 else 30 + (rank - 12) * 11
        updated = now - timedelta(hours=hours)
        created = now - timedelta(days=20, hours=index)
        model = API_MODEL if kind == "short" else MODELS[index % len(MODELS)]
        lead = make_thread(rng, projects[project_index]["id"], "%s #%d" % (TITLES[index % len(TITLES)], index + 1),
                           model, created, updated, archived=False)
        manifest[kind].append(lead["id"])
        hot.append(lead)
        if kind in turns_by_kind:
            write_history(threads, lead["id"], turns_by_kind[kind], updated, rng)
        else:
            write_tiny(threads, lead["id"], updated, rng)
        add_heads(lead, head_counts[index], updated, hot)

    if len(manifest["short"]) > 1:
        manifest["helpersLead"] = manifest["short"][1]

    archived_counts = spread(archived_heads, [rng.randint(1, 21) for _ in range(archived_leads)])
    for index, count in enumerate(archived_counts):
        updated = now - timedelta(days=9 + index * 0.4)
        lead = make_thread(rng, projects[index % len(projects)]["id"],
                           "%s (%d)" % (TITLES[index % len(TITLES)], index + 1), MODELS[index % len(MODELS)],
                           updated - timedelta(days=2), updated, archived=True)
        cold.append(lead)
        write_tiny(threads, lead["id"], updated, rng)
        add_heads(lead, count, updated, cold)

    # The order `LibraryPartitionStore.writePartitioned` uses: cold file first, then hot.
    write_json(out / "library-cold.json", {
        "threads": cold, "writeGeneration": 1,
        "knownProjectIDs": [project["id"] for project in projects],
        "knownHotThreadIDs": [thread["id"] for thread in hot],
    })
    write_json(out / "library.json", {
        "projects": projects, "threads": hot, "writeGeneration": 2, "hasColdPartition": True})
    manifest["counts"] = {
        "projects": len(projects), "expandedProjects": sum(1 for p in projects if p["isExpanded"]),
        "liveLeads": lead_count, "liveHeads": len(hot) - lead_count,
        "archivedLeads": archived_leads, "archivedHeads": len(cold) - archived_leads,
    }
    validate(out, manifest)
    # Last: a folder with a manifest is a finished library.
    write_json(out / MANIFEST_NAME, manifest)
    return manifest


def validate(out: Path, manifest: Dict[str, Any]) -> None:
    """Reads the files back and checks what the app's strict decoders need."""
    def expect(condition: bool, message: str) -> None:
        if not condition:
            raise RuntimeError("Generated library is invalid: %s" % message)

    def expect_uuid(value: Any, label: str) -> None:
        expect(isinstance(value, str) and bool(UUID_UPPER_RE.match(value)), "%s invalid UUID: %r" % (label, value))

    def expect_iso(value: Any, label: str) -> None:
        expect(isinstance(value, str) and bool(ISO8601_UTC_RE.match(value)), "%s invalid ISO8601: %r" % (label, value))

    hot = json.loads((out / "library.json").read_text(encoding="utf-8"))
    cold = json.loads((out / "library-cold.json").read_text(encoding="utf-8"))
    expect(isinstance(hot.get("writeGeneration"), int) and hot.get("hasColdPartition") is True,
           "library.json missing partition metadata")
    expect(isinstance(cold.get("writeGeneration"), int)
           and isinstance(cold.get("knownProjectIDs"), list)
           and isinstance(cold.get("knownHotThreadIDs"), list),
           "library-cold.json missing partition metadata")

    projects = set()
    for project in hot["projects"]:
        expect_uuid(project.get("id"), "project.id")
        expect_iso(project.get("addedAt"), "project.addedAt")
        expect(isinstance(project.get("path"), str) and Path(project["path"]).is_dir(),
               "project path missing: %r" % (project.get("path"),))
        projects.add(project["id"])
    expect(len(projects) == len(hot["projects"]), "duplicate project ids")

    records = hot["threads"] + cold["threads"]
    ids = {thread["id"] for thread in records}
    expect(len(ids) == len(records), "duplicate thread ids")
    expect(not any(t["isArchived"] for t in hot["threads"]), "archived thread in library.json")
    expect(all(t["isArchived"] for t in cold["threads"]), "live thread in library-cold.json")
    day_ago = iso(datetime.fromtimestamp(manifest["generatedAt"], timezone.utc) - timedelta(hours=24))
    recent = [t for t in hot["threads"] if "hydra" not in t and t["updatedAt"] >= day_ago]
    expect(len(recent) == 12, "%d leads in the last 24 hours" % len(recent))

    payload_keys = {
        "user": {"text", "attachments"},
        "assistant": {"text", "isStreaming"},
        "reasoning": {"text", "isStreaming"},
        "tool": {"kind", "title", "output", "status", "edits", "startedAt"},
        "turnEnd": {"turnID", "status", "duration", "filesChanged", "additions", "deletions"},
    }
    hydra_keys = {
        "index", "task", "kind", "origin", "status", "toolCalls", "tokens",
        "startedAt", "canStop", "isBackground", "tracksProviderHistory", "codexHistoryArchived",
    }

    def check_items(items: List[Dict[str, Any]], turn_ids: Sequence[str], where: str) -> None:
        turn_id_set = set(turn_ids)
        for item in items:
            expect_iso(item.get("date"), "%s item.date" % where)
            case, wrapped = next(iter(item["content"].items()))
            payload = wrapped["_0"]
            expect(payload_keys[case] <= set(payload), "%s: incomplete %s item" % (where, case))
            expect(item["turnID"] in turn_id_set, "%s: item outside its turn" % where)
            if case == "tool":
                expect(payload["kind"] in VALID_TOOL_KINDS, "%s: invalid tool kind" % where)
                expect(payload["status"] in VALID_TOOL_STATUSES, "%s: invalid tool status" % where)
                expect_iso(payload["startedAt"], "%s: tool.startedAt" % where)
                for edit in payload["edits"]:
                    expect({"path", "additions", "deletions"} <= set(edit), "%s: incomplete FileEdit" % where)
            elif case == "turnEnd":
                expect(payload["status"] in VALID_TURN_STATUSES, "%s: invalid turnEnd status" % where)
                if "changes" in payload and payload["changes"] is not None:
                    changes = payload["changes"]
                    expect({"files", "additions", "deletions"} <= set(changes), "%s: incomplete FileChangeSummary" % where)

    for thread in records:
        expect_uuid(thread.get("id"), "thread.id")
        expect(thread["projectID"] in projects, "unknown project")
        expect(thread["provider"] in VALID_PROVIDERS, "unknown provider %r" % (thread.get("provider"),))
        expect(thread["runtimeMode"] in VALID_RUNTIME_MODES, "invalid runtimeMode")
        expect(thread["interactionMode"] in VALID_INTERACTION_MODES, "invalid interactionMode")
        expect_iso(thread["createdAt"], "thread.createdAt")
        expect_iso(thread["updatedAt"], "thread.updatedAt")
        expect(thread["createdAt"] <= thread["updatedAt"], "createdAt after updatedAt")
        expect(("hydra" in thread) == ("parentThreadID" in thread), "head without a parent")
        expect(thread.get("parentThreadID", thread["id"]) in ids, "unknown parent")
        if "hydra" in thread:
            hydra = thread["hydra"]
            expect(hydra_keys <= set(hydra), "incomplete HydraHeadInfo on %s" % thread["id"])
            expect_iso(hydra["startedAt"], "hydra.startedAt")
            if hydra.get("finishedAt") is not None:
                expect_iso(hydra["finishedAt"], "hydra.finishedAt")
        document = json.loads((out / "threads" / ("%s.json" % thread["id"])).read_text(encoding="utf-8"))
        expect(document["threadID"] == thread["id"], "document id mismatch")
        check_items(document["items"], [turn["id"] for turn in document["turns"]], thread["id"])
        for reference in document.get("turnIndex", []):
            expect_uuid(reference.get("id"), "turnIndex.id")
            path = out / "threads" / ("%s.turns" % thread["id"]) / ("%s.json" % reference["id"])
            stored = json.loads(path.read_text(encoding="utf-8"))["revisions"][str(reference["revision"])]
            expect(stored["turn"]["id"] == reference["id"], "turn id mismatch")
            expect(stored["turn"]["status"] in VALID_TURN_STATUSES, "invalid turn status")
            expect_iso(stored["turn"]["startedAt"], "turn.startedAt")
            positions = stored["itemPositions"]
            expect({item["id"] for item in stored["items"]} == set(positions), "item positions mismatch")
            for pos in positions.values():
                expect(isinstance(pos, (int, float)) and math.isfinite(pos), "non-finite item position")
            check_items(stored["items"], [reference["id"]], path.name)


def read_manifest(library: Path) -> Optional[Dict[str, Any]]:
    """The manifest of a finished library of this generator, else None."""
    try:
        manifest = json.loads((library / MANIFEST_NAME).read_text(encoding="utf-8"))
    except (OSError, ValueError):
        return None
    if not isinstance(manifest, dict) or manifest.get("kind") != MANIFEST_KIND:
        return None
    return manifest


def main(argv: Optional[Sequence[str]] = None) -> int:
    parser = argparse.ArgumentParser(description=(__doc__ or "").split("\n")[0])
    parser.add_argument("--out", type=Path, required=True, help="missing or empty folder to write")
    parser.add_argument("--seed", type=int, default=1117)
    parser.add_argument("--live-heads", type=int, default=550)
    parser.add_argument("--archived-leads", type=int, default=230)
    parser.add_argument("--archived-heads", type=int, default=2530)
    args = parser.parse_args(argv)
    try:
        manifest = generate(args.out, args.seed, args.live_heads, args.archived_leads, args.archived_heads)
    except (RuntimeError, OSError, subprocess.CalledProcessError) as error:
        print("interaction_library: %s" % error, file=sys.stderr)
        return 1
    print(json.dumps(manifest["counts"], sort_keys=True))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
