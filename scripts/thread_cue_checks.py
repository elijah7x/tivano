#!/usr/bin/env python3
"""Offline checks for Thread cues (Plan E):
1. Compiles production Core/Store/TextGeneration Swift sources into a temporary directory
   with isolated temp storage and isolated UserDefaults, exercising:
   - ThreadCue / ThreadDocument Codable compatibility and lenient decoding of corrupted cue fields
   - Storage.readThreadCueSnapshot on sharded heads (turnIndex) and legacy documents,
     reverted-turn invalidation (cue.turnID missing -> nil), and corrupted cue tolerance
   - TextGeneration.parseThreadCueOutput on Chinese/English JSON, fenced JSON, keep mode on/off,
     trailing advice/filler stripping, meta-utterance/question rejection, em-dash cleanup,
     and over-length rejection
2. Static invariant checks across AppSettings, ThreadCueViews, ThreadRuntime, and Localizable.xcstrings.
"""
from __future__ import annotations

import json
import os
from pathlib import Path
import re
import subprocess
import sys
import tempfile

sys.dont_write_bytecode = True

ROOT = Path(__file__).resolve().parents[1]

TIMELINE_PATH = "Tivano/Core/Models/Timeline.swift"
THREAD_BRANCH_PATH = "Tivano/Core/Models/ThreadBranch.swift"
LIBRARY_PATH = "Tivano/Core/Models/Library.swift"
STORAGE_CUE_PATH = "Tivano/Services/Store/Storage+ThreadCue.swift"
TEXT_GEN_PATH = "Tivano/Services/Providers/TextGeneration.swift"
APP_SETTINGS_PATH = "Tivano/App/AppSettings.swift"
CHROME_PATH = "Tivano/UI/Chrome/Chrome.swift"
CUE_VIEWS_PATH = "Tivano/App/Views/Chat/ThreadCueViews.swift"
RUNTIME_PATH = "Tivano/App/Runtime/ThreadRuntime.swift"
RUNTIME_TEXT_GEN_PATH = "Tivano/App/Runtime/ThreadRuntime+TextGeneration.swift"
RUNTIME_CUE_PATH = "Tivano/App/Runtime/ThreadRuntime+ThreadCue.swift"
MODEL_CUE_PATH = "Tivano/App/AppModel+ThreadCue.swift"
CATALOG_PATH = "Tivano/Resources/Localizable.xcstrings"

COMPILE_SOURCES = (
    "Tivano/Core/Models/Timeline.swift",
    "Tivano/Core/Models/ThreadBranch.swift",
    "Tivano/Core/Models/FileChangeSummary.swift",
    "Tivano/Core/Models/TokenSpend.swift",
    "Tivano/Core/Models/ThreadContinuation.swift",
    "Tivano/Core/Support/Coding.swift",
    "Tivano/Core/Support/Text.swift",
    "Tivano/Services/Store/Storage+ThreadCue.swift",
    "Tivano/Services/Providers/OneShotUsageLedger.swift",
    "Tivano/Services/Providers/TextGeneration.swift",
)

REQUIRED_LOCALIZATION_KEYS = (
    "Thread cues",
    "Turn on a background model in Settings › Model selection to use thread cues.",
    "Shows a brief, objective note of what a thread is doing and where it stands when you hover it in the sidebar or open its header badge.",
    "Cue",
    "Thread cue - click to view or refresh",
    "Goal",
    "Stage",
    "Based on turn %lld",
    "Turn %lld · 1 turn behind",
    "Turn %1$lld · %2$lld turns behind",
    "No cue generated for this thread yet.",
    "Generate cue",
    "Refresh cue",
    "Updating…",
    "Waiting for your approval",
    "Waiting for your answer",
    "Sub-agent working",
    "Sub-agents running (%1$lld/%2$lld finished)",
    "Independent review in progress",
    "Merging sub-agent changes",
    "Running current turn",
    "1 background task running",
    "%lld background tasks running",
    "Paused for usage limit",
    "Latest turn was stopped",
    "Latest turn stopped with an error",
    "No background model is available. Check Settings › Model selection.",
    "Couldn't generate a cue right now. Try again.",
)

FMT_LITERAL = re.compile(r"%%|%#@[^@]*@")
FMT_SPECIFIER = re.compile(
    r"%(?:(\d+)\$)?[-+ #0']*\d*(?:\.\d+)?(hh|h|ll|l|q|z|t|j|L)?([@dDiuUxXoOfFeEgGaAcCsSp])"
)


def fail(message: str) -> None:
    print(f"FAIL: {message}", file=sys.stderr)
    raise SystemExit(1)


def read_required(rel: str) -> str:
    path = ROOT / rel
    if not path.is_file():
        fail(f"missing required file: {rel}")
    return path.read_text(encoding="utf-8")


def mask_comments_and_strings(source: str) -> str:
    pattern = re.compile(r'//[^\n]*|/\*[\s\S]*?\*/|"""[\s\S]*?"""|"(?:\\.|[^"\\])*"')
    return pattern.sub(lambda m: re.sub(r"[^\n]", " ", m.group(0)), source)


def strip_comments(source: str) -> str:
    source = re.sub(r"/\*[\s\S]*?\*/", "", source)
    source = re.sub(r"//[^\n]*", "", source)
    return source


def find_matching_delim(text: str, open_index: int, open_ch: str, close_ch: str, label: str) -> int:
    if open_index < 0 or open_index >= len(text) or text[open_index] != open_ch:
        fail(f"{label}: expected {open_ch!r} at index {open_index}")
    depth = 0
    for pos in range(open_index, len(text)):
        ch = text[pos]
        if ch == open_ch:
            depth += 1
        elif ch == close_ch:
            depth -= 1
            if depth == 0:
                return pos
    fail(f"{label}: unbalanced {open_ch}{close_ch}")
    return -1


def extract_block(source: str, pattern: str, label: str) -> str:
    masked = mask_comments_and_strings(source)
    matches = list(re.finditer(pattern, masked))
    if len(matches) != 1:
        fail(f"{label}: expected 1 match for {pattern!r}, found {len(matches)}")
    open_idx = matches[0].end() - 1
    close_idx = find_matching_delim(masked, open_idx, "{", "}", label)
    return source[matches[0].start() : close_idx + 1]


def extract_stored_properties(struct_block: str) -> list[tuple[str, str]]:
    clean = strip_comments(struct_block)
    opening = clean.find("{")
    if opening < 0:
        return []
    body = clean[opening + 1 : -1]
    fields: list[tuple[str, str]] = []
    depth = 0
    lines = body.splitlines()
    for idx, raw_line in enumerate(lines):
        line = raw_line.strip()
        if depth == 0 and line:
            if not re.match(r"^(?:public\s+|internal\s+|private\s+|fileprivate\s+)?static\b", line):
                typed = re.match(
                    r"^(?:public\s+|internal\s+|private\s+|fileprivate\s+)?(?:var|let)\s+([A-Za-z_][A-Za-z0-9_]*)\s*:\s*([^={]+?)(?:\s*=\s*[^{]+)?$",
                    line,
                )
                inferred = None if typed else re.match(
                    r"^(?:public\s+|internal\s+|private\s+|fileprivate\s+)?(?:var|let)\s+([A-Za-z_][A-Za-z0-9_]*)\s*=\s*([^{]+)$",
                    line,
                )
                next_nonempty = next((l.strip() for l in lines[idx + 1 :] if l.strip()), "")
                if typed and not next_nonempty.startswith("{"):
                    fields.append((typed.group(1), typed.group(2).strip()))
                elif inferred and not next_nonempty.startswith("{"):
                    rhs = inferred.group(2).strip()
                    if "UUID(" in rhs:
                        fields.append((inferred.group(1), "UUID"))
                    elif "Date" in rhs or rhs == ".now":
                        fields.append((inferred.group(1), "Date"))
                    elif rhs in ("true", "false"):
                        fields.append((inferred.group(1), "Bool"))
                    elif rhs.startswith('"'):
                        fields.append((inferred.group(1), "String"))
                    elif re.match(r"^-?\d+$", rhs):
                        fields.append((inferred.group(1), "Int"))
        depth += raw_line.count("{") - raw_line.count("}")
    return fields


def split_top_level_commas(text: str) -> list[str]:
    parts: list[str] = []
    depth = 0
    start = 0
    for idx, ch in enumerate(text):
        if ch in "([{<":
            depth += 1
        elif ch in ")]}>":
            depth = max(0, depth - 1)
        elif ch == "," and depth == 0:
            parts.append(text[start:idx].strip())
            start = idx + 1
    tail = text[start:].strip()
    if tail:
        parts.append(tail)
    return parts


def parse_func_signature(source: str, func_name: str, label: str) -> tuple[list[tuple[str, str, str]], bool, bool, str]:
    """Return ([(external_label, internal_name, type_str)], is_async, is_throws, return_type)."""
    masked = mask_comments_and_strings(source)
    match = re.search(rf"\bfunc\s+{re.escape(func_name)}\s*\(", masked)
    if not match:
        fail(f"{label}: missing func {func_name}(")
    open_paren = match.end() - 1
    close_paren = find_matching_delim(masked, open_paren, "(", ")", f"{label} {func_name} params")
    raw_params = source[open_paren + 1 : close_paren].strip()

    brace = masked.find("{", close_paren + 1)
    if brace < 0:
        fail(f"{label}: func {func_name} has no opening brace")
    header_tail = strip_comments(source[close_paren + 1 : brace]).strip()
    is_async = bool(re.search(r"\basync\b", header_tail))
    is_throws = bool(re.search(r"\bthrows\b", header_tail))
    ret_match = re.search(r"->\s*(.+)$", header_tail, flags=re.S)
    return_type = " ".join(ret_match.group(1).split()) if ret_match else "Void"

    params: list[tuple[str, str, str]] = []
    if raw_params:
        for item in split_top_level_commas(raw_params):
            if ":" not in item:
                continue
            lhs, rhs = item.split(":", 1)
            type_part = rhs.split("=", 1)[0].strip()
            names = lhs.strip().split()
            if len(names) == 1:
                ext, internal = names[0], names[0]
            else:
                ext, internal = names[0], names[1]
            params.append((ext, internal, type_part))
    return params, is_async, is_throws, return_type


def format_specifiers(text: str) -> dict[int, str]:
    positions: dict[int, str] = {}
    next_index = 1
    for match in FMT_SPECIFIER.finditer(FMT_LITERAL.sub("", text)):
        number, length, conv = match.groups()
        idx = next_index if number is None else int(number)
        if number is None:
            next_index += 1
        positions[idx] = f"{length or ''}{conv}"
    return positions


def check_static_invariants() -> None:
    failures: list[str] = []

    # 1. AppSettings default threadCuesEnabled == false
    settings_src = read_required(APP_SETTINGS_PATH)
    settings_masked = mask_comments_and_strings(settings_src)
    if "threadCuesEnabled" not in settings_src:
        failures.append(f"{APP_SETTINGS_PATH}: missing threadCuesEnabled setting")
    if "isThreadCuesEnabled" not in settings_src:
        failures.append(f"{APP_SETTINGS_PATH}: missing isThreadCuesEnabled computed property")
    if re.search(r"\bthreadCuesEnabled\s*(?::\s*Bool\s*)?=\s*true\b", settings_masked):
        failures.append(f"{APP_SETTINGS_PATH}: threadCuesEnabled must default to false, not true")
    if re.search(r"threadCuesEnabled\s*=\s*defaults\.object\(forKey:[^)]*\)\s*as\?\s*Bool\s*\?\?\s*true", settings_masked):
        failures.append(f"{APP_SETTINGS_PATH}: threadCuesEnabled must not default to true on missing defaults key")

    # 2. ThreadCueViews: PeekPanel, SidebarCuePeekController, ChatChromeCueTag, render-path invariants
    views_src = read_required(CUE_VIEWS_PATH)
    views_masked = mask_comments_and_strings(views_src)

    peek_panel = extract_block(views_src, r"\bclass\s+PeekPanel\s*:\s*NSPanel\s*\{", f"{CUE_VIEWS_PATH} PeekPanel")
    peek_panel_clean = strip_comments(peek_panel)
    if not re.search(r"\boverride\s+var\s+canBecomeKey\s*:\s*Bool\s*\{\s*(?:return\s+)?false\s*\}", peek_panel_clean):
        failures.append(f"{CUE_VIEWS_PATH}: PeekPanel must override canBecomeKey -> false")
    if not re.search(r"\boverride\s+var\s+canBecomeMain\s*:\s*Bool\s*\{\s*(?:return\s+)?false\s*\}", peek_panel_clean):
        failures.append(f"{CUE_VIEWS_PATH}: PeekPanel must override canBecomeMain -> false")

    peek_card = extract_block(
        views_src, r"\bstruct\s+PeekCardSurface\s*:\s*View\s*\{", f"{CUE_VIEWS_PATH} PeekCardSurface"
    )
    peek_card_clean = strip_comments(peek_card)
    if ".floatingCardSurface(" in peek_card_clean:
        failures.append(
            f"{CUE_VIEWS_PATH}: PeekCardSurface must not use .floatingCardSurface() inside PeekPanel"
        )
    if ".floatingGlass(" in peek_card_clean:
        failures.append(f"{CUE_VIEWS_PATH}: PeekCardSurface must not use unbacked .floatingGlass() inside PeekPanel")

    peek_root = extract_block(
        views_src, r"\bstruct\s+LivePeekCardRoot\s*:\s*View\s*\{", f"{CUE_VIEWS_PATH} LivePeekCardRoot"
    )
    peek_root_clean = strip_comments(peek_root)
    if ".presentedChrome()" not in peek_root_clean and ".presentedChrome()" not in peek_card_clean:
        failures.append(f"{CUE_VIEWS_PATH}: LivePeekCardRoot or PeekCardSurface must apply .presentedChrome()")

    chrome_src = read_required(CHROME_PATH)
    floating_card = extract_block(
        chrome_src, r"\bstruct\s+FloatingCardSurface\s*:\s*ViewModifier\s*\{", f"{CHROME_PATH} FloatingCardSurface"
    )
    floating_card_clean = strip_comments(floating_card)
    for token in (
        ".chromeGlassEffect(",
        ".materialActiveAppearance(",
        "Color(nsColor: .controlBackgroundColor)",
        "Color(nsColor: .windowBackgroundColor)",
    ):
        if token not in floating_card_clean:
            failures.append(f"{CHROME_PATH}: FloatingCardSurface missing {token!r}")

    peek_ctrl = extract_block(
        views_src, r"\bclass\s+SidebarCuePeekController\b[^{]*\{", f"{CUE_VIEWS_PATH} SidebarCuePeekController"
    )
    peek_ctrl_clean = strip_comments(peek_ctrl)
    for token in (
        "ignoresMouseEvents = true",
        ".borderless",
        ".nonactivatingPanel",
        "NSEvent.addLocalMonitorForEvents",
        "NSEvent.removeMonitor",
        "NotificationCenter.default.removeObserver",
        "orderOut(nil)",
        "EmptyView()",
        "NSGlassEffectView",
        "style = .regular",
        "tintColor = nil",
        "NSVisualEffectView",
        ".popover",
        ".behindWindow",
        "state = .active",
        "accessibilityDisplayShouldReduceTransparency",
        "ThemeManager.spec.solid",
    ):
        if token not in peek_ctrl_clean:
            failures.append(f"{CUE_VIEWS_PATH}: SidebarCuePeekController missing {token!r}")

    hide_block = extract_block(peek_ctrl, r"\bfunc\s+hide\s*\([^{]*\{", f"{CUE_VIEWS_PATH} SidebarCuePeekController.hide")
    hide_clean = strip_comments(hide_block)
    if "removeGuards(" not in hide_clean and "NSEvent.removeMonitor" not in hide_clean:
        failures.append(f"{CUE_VIEWS_PATH}: SidebarCuePeekController.hide must clean up monitors and observers")

    remove_guards_block = extract_block(
        peek_ctrl, r"\bfunc\s+removeGuards\s*\([^{]*\{", f"{CUE_VIEWS_PATH} SidebarCuePeekController.removeGuards"
    )
    remove_guards_clean = strip_comments(remove_guards_block)
    if "NSWorkspace.shared.notificationCenter.removeObserver" not in remove_guards_clean:
        failures.append(
            f"{CUE_VIEWS_PATH}: SidebarCuePeekController.removeGuards must remove NSWorkspace.shared.notificationCenter observers"
        )

    cue_tag = extract_block(
        views_src, r"\bstruct\s+ChatChromeCueTag\s*:\s*View\s*\{", f"{CUE_VIEWS_PATH} ChatChromeCueTag"
    )
    cue_tag_clean = strip_comments(cue_tag)
    for token in (".anchoredPopover(", "NoWindowDragArea()", ".buttonStyle(.plain)", ".pointerStyle(.default)"):
        if token not in cue_tag_clean:
            failures.append(f"{CUE_VIEWS_PATH}: ChatChromeCueTag missing {token!r}")

    if re.search(r":\s*(?:AppKit\.)?NSTextView\b", views_masked):
        failures.append(f"{CUE_VIEWS_PATH}: must not declare an NSTextView subclass")
    if re.search(r"\bisEditable\s*=\s*false\b", views_masked):
        failures.append(f"{CUE_VIEWS_PATH}: must not assign isEditable = false")
    if "layoutSubtreeIfNeeded" in views_masked:
        failures.append(f"{CUE_VIEWS_PATH}: must not call synchronous layoutSubtreeIfNeeded")

    # 3. ThreadRuntime cleanup hooks & helper/HydraHead filtering
    runtime_src = read_required(RUNTIME_PATH)
    runtime_cue_src = read_required(RUNTIME_CUE_PATH)
    model_cue_src = read_required(MODEL_CUE_PATH)

    for func_name in ("startTurn", "revert", "cancelPersistence"):
        body = extract_block(
            runtime_src,
            rf"\bfunc\s+{func_name}\s*\([^{{]*\{{",
            f"{RUNTIME_PATH} {func_name}",
        )
        clean_body = strip_comments(body)
        if not re.search(r"\b[A-Za-z_]*[Cc]ue[A-Za-z0-9_]*\b", clean_body):
            failures.append(f"{RUNTIME_PATH}: {func_name} must clean up or invalidate thread cue state/task")
        if func_name == "revert":
            status_pos = clean_body.find("lastStatus = turns.last?.status")
            cue_pos = clean_body.find("invalidateThreadCueAfterRevert()")
            if status_pos < 0 or cue_pos < 0 or cue_pos < status_pos:
                failures.append(
                    f"{RUNTIME_PATH}: revert must update thread.lastStatus before invalidateThreadCueAfterRevert()"
                )

    runtime_cue_clean = strip_comments(runtime_cue_src)
    if re.search(r"TextCleanup\.singleLine\s*\(\s*assistantText", runtime_cue_clean):
        failures.append(
            f"{RUNTIME_CUE_PATH}: must flatten full assistant reply before head+tail clipping instead of pre-truncating with TextCleanup.singleLine"
        )

    combined_cue_runtime = strip_comments(runtime_cue_src) + "\n" + strip_comments(model_cue_src)
    if "isHelper" not in combined_cue_runtime:
        failures.append(f"{RUNTIME_CUE_PATH}/{MODEL_CUE_PATH}: must filter helper threads (isHelper)")
    if "isHydraHead" not in combined_cue_runtime and "isHelper" not in strip_comments(runtime_cue_src):
        failures.append(f"{RUNTIME_CUE_PATH}: must guard against helper/HydraHead cue generation")

    # 3b. Library.swift zero-bloat, runtime idle eviction safety, and textGeneration=.off cancellation
    library_masked = mask_comments_and_strings(read_required(LIBRARY_PATH))
    if re.search(r"\bThreadCue\b", library_masked):
        failures.append(f"{LIBRARY_PATH}: ChatThread / library.json must not store ThreadCue")

    for prop_name in ("holdsOnlyPersistedState", "holdsOnlyPersistedStateBesidesSession"):
        prop_block = extract_block(
            runtime_src,
            rf"\bvar\s+{prop_name}\s*:\s*Bool\s*\{{",
            f"{RUNTIME_PATH} {prop_name}",
        )
        if "cueGenerationTask == nil" not in strip_comments(prop_block):
            failures.append(f"{RUNTIME_PATH}: {prop_name} must require cueGenerationTask == nil")

    if "observeThreadCuesEnabled" not in strip_comments(model_cue_src) or "isThreadCuesEnabled" not in strip_comments(model_cue_src):
        failures.append(f"{MODEL_CUE_PATH}: must observe isThreadCuesEnabled so textGeneration = .off cancels cue tasks")
    if "requestManualThreadCueRefresh" not in strip_comments(runtime_cue_src) or "clippedHeadAndTail" not in strip_comments(runtime_cue_src):
        failures.append(f"{RUNTIME_CUE_PATH}: must track manual refresh bootstrap task and preserve head+tail context")
    if ".fullScreenAuxiliary" not in peek_ctrl_clean:
        failures.append(f"{CUE_VIEWS_PATH}: PeekPanel must include .fullScreenAuxiliary in collectionBehavior")

    # 3c. Hotspot file net-line gate for ThreadRuntime.swift & text generation extension
    runtime_text_gen_src = read_required(RUNTIME_TEXT_GEN_PATH)
    runtime_text_gen_clean = strip_comments(runtime_text_gen_src)
    for token in ("PredictionLog", "predictNextPromptIfDue", "refreshTitleIfDue", "generateTitle"):
        if token not in runtime_text_gen_clean:
            failures.append(f"{RUNTIME_TEXT_GEN_PATH}: missing {token!r}")

    current_runtime_lines = len(runtime_src.splitlines())
    main_runtime_lines = 6373
    try:
        git_env = dict(os.environ, GIT_TERMINAL_PROMPT="0")
        for var in ("GIT_DIR", "GIT_WORK_TREE", "GIT_COMMON_DIR", "GIT_INDEX_FILE"):
            git_env.pop(var, None)
        head_res = subprocess.run(
            ["git", "-C", str(ROOT), "rev-parse", "--verify", "HEAD^{commit}"],
            env=git_env,
            capture_output=True,
            text=True,
            timeout=10,
        )
        head_sha = head_res.stdout.strip() if head_res.returncode == 0 else None
        dirty_res = subprocess.run(
            ["git", "-C", str(ROOT), "diff", "--quiet", "HEAD", "--", str(RUNTIME_PATH)],
            env=git_env,
            capture_output=True,
            timeout=10,
        )
        runtime_dirty = dirty_res.returncode != 0
        hotspot_floors = ("63ec603d8", "5d5a74dfa")
        for candidate_ref in ("main", "owner/main", "HEAD^", "origin/main"):
            cand_res = subprocess.run(
                ["git", "-C", str(ROOT), "rev-parse", "--verify", f"{candidate_ref}^{{commit}}"],
                env=git_env,
                capture_output=True,
                text=True,
                timeout=10,
            )
            if cand_res.returncode != 0:
                continue
            cand_sha = cand_res.stdout.strip()
            if head_sha and cand_sha == head_sha and not runtime_dirty:
                continue
            if not any(
                subprocess.run(
                    ["git", "-C", str(ROOT), "merge-base", "--is-ancestor", floor, cand_sha],
                    env=git_env,
                    capture_output=True,
                    text=True,
                    timeout=10,
                ).returncode == 0
                for floor in hotspot_floors
            ):
                continue
            base_blob = subprocess.run(
                ["git", "-C", str(ROOT), "show", f"{cand_sha}:{RUNTIME_PATH}"],
                env=git_env,
                capture_output=True,
                text=True,
                encoding="utf-8",
                timeout=10,
            )
            if base_blob.returncode == 0:
                main_runtime_lines = len(base_blob.stdout.splitlines())
                break
    except (OSError, subprocess.SubprocessError):
        pass

    if current_runtime_lines > main_runtime_lines:
        failures.append(
            f"{RUNTIME_PATH}: line count {current_runtime_lines} exceeds main baseline {main_runtime_lines} "
            f"(hotspot file must not grow net lines)"
        )

    # 4. Localizable.xcstrings completeness & printf specifier agreement
    try:
        catalog = json.loads(read_required(CATALOG_PATH))
    except ValueError as error:
        fail(f"{CATALOG_PATH}: invalid JSON: {error}")
    strings = catalog.get("strings") if isinstance(catalog, dict) else None
    if not isinstance(strings, dict):
        fail(f"{CATALOG_PATH}: missing top-level 'strings' object")

    for key in REQUIRED_LOCALIZATION_KEYS:
        entry = strings.get(key)
        zh = (
            entry.get("localizations", {}).get("zh-Hans", {}).get("stringUnit", {})
            if isinstance(entry, dict)
            else {}
        )
        state = zh.get("state") if isinstance(zh, dict) else None
        value = zh.get("value") if isinstance(zh, dict) else None
        if state != "translated" or not isinstance(value, str) or not value.strip():
            failures.append(
                f"{CATALOG_PATH}: key {key!r} missing translated zh-Hans value (state={state!r}, value={value!r})"
            )
            continue
        if format_specifiers(key) != format_specifiers(value):
            failures.append(
                f"{CATALOG_PATH}: key {key!r} format specifiers {format_specifiers(key)} "
                f"do not match zh-Hans {value!r} {format_specifiers(value)}"
            )

    if failures:
        for item in failures:
            print(f"FAIL: {item}", file=sys.stderr)
        raise SystemExit(1)

    print(
        f"PASS static invariants (AppSettings default, PeekPanel/ChatChromeCueTag, "
        f"ThreadRuntime cleanup & helper filter, {len(REQUIRED_LOCALIZATION_KEYS)} zh-Hans keys)"
    )


def build_cue_json_template(timeline_src: str) -> tuple[str, dict[str, object]]:
    cue_block = extract_block(timeline_src, r"\bstruct\s+ThreadCue\b[^{]*\{", f"{TIMELINE_PATH} ThreadCue")
    fields = extract_stored_properties(cue_block)
    field_map = dict(fields)
    for required in ("goal", "stage", "turnID", "turnCount"):
        if required not in field_map:
            fail(f"{TIMELINE_PATH}: struct ThreadCue missing required property {required!r}")

    doc_block = extract_block(timeline_src, r"\bstruct\s+ThreadDocument\b[^{]*\{", f"{TIMELINE_PATH} ThreadDocument")
    doc_fields = extract_stored_properties(doc_block)
    cue_prop = next((name for name, typ in doc_fields if typ.replace(" ", "") == "ThreadCue?"), None)
    if not cue_prop:
        fail(f"{TIMELINE_PATH}: struct ThreadDocument missing optional ThreadCue? stored property")

    template: dict[str, object] = {}
    for name, raw_type in fields:
        base = raw_type.rstrip("?").strip()
        if name == "goal":
            template[name] = "Implement sidebar hover thread cues"
        elif name == "stage":
            template[name] = "UI and offline checks wired"
        elif name == "turnID":
            template[name] = "__TURN_ID__"
        elif name == "turnCount":
            template[name] = 2
        elif base == "Date":
            template[name] = "2026-11-29T12:00:00Z"
        elif base == "UUID":
            template[name] = "11111111-2222-3333-4444-555555555501"
        elif base == "String":
            template[name] = f"sample-{name}"
        elif base in ("Int", "Int64", "UInt64"):
            template[name] = 1
        elif base == "Bool":
            template[name] = False
        elif base in ("Double", "TimeInterval"):
            template[name] = 1.0
        else:
            fail(f"{TIMELINE_PATH}: unrecognized ThreadCue field {name}: {raw_type}")

    return cue_prop, template


def build_snapshot_adapter(storage_src: str, timeline_src: str) -> str:
    params, is_async, is_throws, return_type = parse_func_signature(
        storage_src, "readThreadCueSnapshot", STORAGE_CUE_PATH
    )
    if not params:
        fail(f"{STORAGE_CUE_PATH}: readThreadCueSnapshot must take at least one parameter")

    first_ext, _, first_type = params[0]
    arg_expr = "Storage.threadURL(id)" if first_type.rstrip("?") == "URL" else "id"
    arg_str = arg_expr if first_ext == "_" else f"{first_ext}: {arg_expr}"
    call_prefix = ("try " if is_throws else "") + ("await " if is_async else "")
    call_expr = f"{call_prefix}Storage.readThreadCueSnapshot({arg_str})"

    is_optional = return_type.endswith("?")
    inner_type = return_type[:-1].strip() if is_optional else return_type.strip()

    if inner_type.startswith("(") and inner_type.endswith(")"):
        elements = split_top_level_commas(inner_type[1:-1])
        cue_access = ".0"
        count_access = ".1"
        for idx, elem in enumerate(elements):
            if ":" in elem:
                label, typ = [p.strip() for p in elem.split(":", 1)]
                if typ == "ThreadCue?":
                    cue_access = f".{label}"
                elif typ == "Int":
                    count_access = f".{label}"
            else:
                if elem.strip() == "ThreadCue?":
                    cue_access = f".{idx}"
                elif elem.strip() == "Int":
                    count_access = f".{idx}"
    else:
        combined = storage_src + "\n" + timeline_src
        snap_block = extract_block(
            combined, rf"\bstruct\s+{re.escape(inner_type)}\b[^{{]*\{{", f"{STORAGE_CUE_PATH} {inner_type}"
        )
        snap_fields = extract_stored_properties(snap_block)
        cue_name = next((n for n, t in snap_fields if t.replace(" ", "") == "ThreadCue?"), None)
        count_name = next(
            (n for n, t in snap_fields if t.replace(" ", "") == "Int" and "turn" in n.lower()),
            next((n for n, t in snap_fields if t.replace(" ", "") == "Int"), None),
        )
        if not cue_name or not count_name:
            fail(f"{STORAGE_CUE_PATH}: {inner_type} must have ThreadCue? and Int turn-count properties")
        cue_access = f".{cue_name}"
        count_access = f".{count_name}"

    unwrap = "guard let snap = raw else { return nil }" if is_optional else "let snap = raw"
    async_kw = "async " if is_async else ""
    throws_kw = "throws " if is_throws else ""
    return f"""
func readCueSnapshotAdapter(_ id: UUID) {async_kw}{throws_kw}-> (cue: ThreadCue?, turnCount: Int)? {{
    let raw = {call_expr}
    {unwrap}
    return (snap{cue_access}, snap{count_access})
}}
"""


def build_parser_adapter(text_gen_src: str, timeline_src: str) -> str:
    params, is_async, is_throws, return_type = parse_func_signature(
        text_gen_src, "parseThreadCueOutput", TEXT_GEN_PATH
    )
    if not params:
        fail(f"{TEXT_GEN_PATH}: parseThreadCueOutput must take at least one String parameter")

    first_ext = params[0][0]
    first_arg = "raw" if first_ext == "_" else f"{first_ext}: raw"

    extra_args: list[str] = []
    for ext, name, typ in params[1:]:
        clean_type = typ.replace(" ", "")
        if clean_type == "Bool":
            val = "allowKeep"
        elif clean_type == "ThreadCue?":
            val = "allowKeep ? sampleExistingCue : nil"
        else:
            continue
        extra_args.append(val if ext == "_" else f"{ext}: {val}")

    all_args = ", ".join([first_arg, *extra_args])
    call_prefix = ("try " if is_throws else "") + ("await " if is_async else "")
    call_expr = f"{call_prefix}TextGeneration.parseThreadCueOutput({all_args})"

    is_optional = return_type.endswith("?")
    base_ret = return_type[:-1].strip() if is_optional else return_type.strip()
    short_ret = base_ret.split(".")[-1]

    combined = text_gen_src + "\n" + timeline_src
    enum_match = re.search(rf"\benum\s+{re.escape(short_ret)}\b[^{{]*\{{", mask_comments_and_strings(combined))
    if not enum_match:
        fail(f"{TEXT_GEN_PATH}: expected enum return type {short_ret!r} for parseThreadCueOutput")

    enum_block = extract_block(combined, rf"\benum\s+{re.escape(short_ret)}\b[^{{]*\{{", f"{TEXT_GEN_PATH} {short_ret}")
    enum_clean = strip_comments(enum_block)

    keep_case_match = re.search(r"\bcase\s+(keep[A-Za-z0-9_]*)\b", enum_clean)
    if not keep_case_match:
        fail(f"{TEXT_GEN_PATH}: enum {short_ret} missing keep case")
    keep_case = keep_case_match.group(1)

    payload_candidates = []
    for match in re.finditer(r"\bcase\s+([A-Za-z_][A-Za-z0-9_]*)\s*\(([^)]+)\)", enum_clean):
        case_name = match.group(1)
        lower_name = case_name.lower()
        if any(bad in lower_name for bad in ("reject", "invalid", "error", "fail")):
            continue
        payload_candidates.append((case_name, split_top_level_commas(match.group(2)), match.group(2)))
    if not payload_candidates:
        fail(f"{TEXT_GEN_PATH}: enum {short_ret} missing payload case with (goal, stage) or draft")
    payload_case, payload_params, raw_payload = payload_candidates[0]

    if len(payload_params) == 2:
        p0_label = payload_params[0].split(":")[0].strip() if ":" in payload_params[0] else ""
        p1_label = payload_params[1].split(":")[0].strip() if ":" in payload_params[1] else ""
        bind0 = f"{p0_label}: let goal" if p0_label and p0_label != "_" else "let goal"
        bind1 = f"{p1_label}: let stage" if p1_label and p1_label != "_" else "let stage"
        payload_branch = f"case .{payload_case}({bind0}, {bind1}): return (false, goal, stage)"
    elif len(payload_params) == 1:
        p0_label = payload_params[0].split(":")[0].strip() if ":" in payload_params[0] else ""
        bind0 = f"{p0_label}: let draft" if p0_label and p0_label != "_" else "let draft"
        payload_branch = f"case .{payload_case}({bind0}): return (false, draft.goal, draft.stage)"
    else:
        fail(f"{TEXT_GEN_PATH}: unsupported payload case .{payload_case}({raw_payload})")

    case_count = len(re.findall(r"\bcase\s+[A-Za-z_]", enum_clean))
    default_branch = "\n    default:\n        return (false, nil, nil)" if case_count > 2 else ""
    unwrap = "guard let parsed = result else { return (false, nil, nil) }" if is_optional else "let parsed = result"
    async_kw = "async " if is_async else ""
    throws_kw = "throws " if is_throws else ""
    return f"""
func parseCueAdapter(_ raw: String, allowKeep: Bool, sampleExistingCue: ThreadCue) {async_kw}{throws_kw}-> (isKeep: Bool, goal: String?, stage: String?) {{
    let result = {call_expr}
    {unwrap}
    switch parsed {{
    case .{keep_case}:
        return (true, nil, nil)
    {payload_branch}{default_branch}
    }}
}}
"""


SHIMS_SWIFT = r'''import Foundation

enum IsolatedStorage {
    nonisolated(unsafe) static var root: URL = FileManager.default.temporaryDirectory
}

enum StoragePaths {
    nonisolated static var oneShotUsageLedgerURL: URL {
        IsolatedStorage.root
            .appendingPathComponent("token-usage", isDirectory: true)
            .appendingPathComponent("one-shot-usage.jsonl")
    }
}

enum Storage {
    nonisolated static var root: URL { IsolatedStorage.root }

    nonisolated static var threadsDirectory: URL {
        let url = root.appendingPathComponent("threads", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    nonisolated static func threadURL(_ id: UUID) -> URL {
        threadsDirectory.appendingPathComponent("\(id.uuidString).json")
    }

    nonisolated static func turnsURL(_ id: UUID) -> URL {
        threadsDirectory.appendingPathComponent("\(id.uuidString).turns", isDirectory: true)
    }

    nonisolated static func turnURL(_ threadID: UUID, _ turnID: UUID) -> URL {
        turnsURL(threadID).appendingPathComponent("\(turnID.uuidString).json")
    }
}

final class DiskWriter: Sendable {
    static let shared = DiskWriter()

    func readThreadSynchronously<Value>(for id: UUID, _ read: () throws -> Value) rethrows -> Value {
        try read()
    }

    func readSynchronously<Value>(_ read: () throws -> Value) rethrows -> Value {
        try read()
    }
}

enum ProviderKind: String, Codable, Hashable, Sendable {
    case codex, claude, gemini, grok, pi, dsh, antigravity, copilot, omp
    case deepseek, meta, zai, zcode, commandcode, openaiCompatible
}

enum HydraPrompts {
    static func withoutDelegationBlock(_ text: String) -> String { text }
}

struct ShellResult: Sendable {
    var status: Int32 = 1
    var output: String = ""
    var errorOutput: String = ""
    var timedOut: Bool = false
    var succeeded: Bool { status == 0 && !timedOut }
    var trimmedOutput: String { output.trimmed }
}

enum Shell {
    static func run(
        _ executable: URL,
        _ arguments: [String],
        in directory: URL,
        environment: [String: String] = [:],
        input: Data? = nil,
        timeout: TimeInterval = 60,
        onCancellation: (@Sendable (ShellResult) -> Void)? = nil
    ) async throws -> ShellResult {
        ShellResult(status: 1, output: "", errorOutput: "offline check shim: CLI execution disabled", timedOut: false)
    }
}

enum CodexSession {
    static let oneShotConfigArguments: [String] = []
}

enum PiCLI {
    static let thinkingLevels: Set<String> = ["low", "medium", "high"]
}

enum NetworkPath {
    static func isUsable() async -> Bool { false }
}

struct ShimJSONValue: Sendable {
    subscript(_ key: String) -> ShimJSONValue? { nil }
    var string: String? { nil }
}

enum AntigravitySession {
    static func oneShotReply(streamJSON output: String) -> (reply: String?, result: ShimJSONValue?) {
        (nil, nil)
    }
    static func isTransientFailure(_ message: String) -> Bool { false }
}
'''


MAIN_SWIFT_TEMPLATE = r'''import Foundation

struct CheckFailure: Error, CustomStringConvertible {
    let description: String
    init(_ message: String) { description = message }
}

func require(_ condition: @autoclosure () -> Bool, _ message: String) throws {
    if !condition() { throw CheckFailure(message) }
}

__SNAPSHOT_ADAPTER__

__PARSER_ADAPTER__

func makeCueJSON(turnID: UUID, turnCount: Int, goal: String? = nil, stage: String? = nil) throws -> [String: Any] {
    let raw = __CUE_TEMPLATE_JSON__
    guard var object = try JSONSerialization.jsonObject(with: Data(raw.utf8)) as? [String: Any] else {
        throw CheckFailure("could not parse cue JSON template")
    }
    object["turnID"] = turnID.uuidString
    object["turnCount"] = turnCount
    if let goal { object["goal"] = goal }
    if let stage { object["stage"] = stage }
    return object
}

func decodeSampleCue(turnID: UUID, turnCount: Int, goal: String = "Add thread cues", stage: String = "Building views") throws -> ThreadCue {
    let obj = try makeCueJSON(turnID: turnID, turnCount: turnCount, goal: goal, stage: stage)
    let data = try JSONSerialization.data(withJSONObject: obj)
    return try JSONDecoder.storage.decode(ThreadCue.self, from: data)
}

func writeThreadJSON(_ id: UUID, payload: [String: Any]) throws {
    let url = Storage.threadURL(id)
    try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    let data = try JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys])
    try data.write(to: url, options: .atomic)
}

func testIsolatedDefaults(_ rootDir: URL) throws {
    let suitePath = rootDir.appendingPathComponent("isolated-defaults-\(UUID().uuidString)").path
    guard let defaults = UserDefaults(suiteName: suitePath) else {
        throw CheckFailure("failed to create isolated UserDefaults suite")
    }
    defaults.removePersistentDomain(forName: suitePath)
    defer { defaults.removePersistentDomain(forName: suitePath) }
    try require(defaults.bool(forKey: "threadCuesEnabled") == false, "isolated fresh defaults must report threadCuesEnabled == false")
}

func testDocumentCodableAndLenientCue() throws {
    let threadID = UUID()
    let turnID = UUID()
    let cue = try decodeSampleCue(turnID: turnID, turnCount: 3, goal: "Implement Plan E cues", stage: "Testing Codable round-trip")

    var doc = ThreadDocument(threadID: threadID)
    doc.__CUE_PROP__ = cue
    let encoded = try JSONEncoder.storage.encode(doc)
    let decoded = try JSONDecoder.storage.decode(ThreadDocument.self, from: encoded)
    try require(decoded.__CUE_PROP__ == cue, "ThreadDocument cue round-trip mismatch")

    // Legacy document without cue key decodes cleanly with nil cue.
    let legacyData = Data("{\"threadID\":\"\(threadID.uuidString)\"}".utf8)
    let legacyDoc = try JSONDecoder.storage.decode(ThreadDocument.self, from: legacyData)
    try require(legacyDoc.__CUE_PROP__ == nil, "legacy ThreadDocument without cue must decode nil")

    // Corrupted cue object or wrong JSON type must decode leniently as nil without failing document load.
    let corruptObjData = Data("{\"threadID\":\"\(threadID.uuidString)\",\"__CUE_PROP__\":{\"goal\":123,\"stage\":true}}".utf8)
    let corruptObjDoc = try JSONDecoder.storage.decode(ThreadDocument.self, from: corruptObjData)
    try require(corruptObjDoc.__CUE_PROP__ == nil, "corrupted cue object must decode leniently as nil")

    let corruptScalarData = Data("{\"threadID\":\"\(threadID.uuidString)\",\"__CUE_PROP__\":\"broken\"}".utf8)
    let corruptScalarDoc = try JSONDecoder.storage.decode(ThreadDocument.self, from: corruptScalarData)
    try require(corruptScalarDoc.__CUE_PROP__ == nil, "corrupted cue scalar must decode leniently as nil")

    print("PASS ThreadCue / ThreadDocument Codable round-trip, legacy decode, and corrupted cue tolerance")
}

func testStorageSnapshots() async throws {
    let baseDate = "2026-11-29T12:00:00Z"

    // 1. Sharded head (turnIndex has 2 sharded turns + 1 completed head turn = 3 turns).
    let shardedID = UUID()
    let s0 = UUID(), s1 = UUID(), s2 = UUID()
    let shardedCue = try makeCueJSON(turnID: s2, turnCount: 3, goal: "Sharded thread goal", stage: "Sharded thread stage")
    try writeThreadJSON(shardedID, payload: [
        "threadID": shardedID.uuidString,
        "turnIndex": [
            ["id": s0.uuidString, "revision": 1],
            ["id": s1.uuidString, "revision": 1],
        ],
        "turns": [
            ["id": s2.uuidString, "index": 2, "startedAt": baseDate, "completedAt": baseDate, "status": "completed"],
        ],
        "__CUE_PROP__": shardedCue,
    ])
    guard let shardedSnap = __SNAPSHOT_CALL__(shardedID) else {
        throw CheckFailure("sharded snapshot returned nil")
    }
    try require(shardedSnap.turnCount == 3, "sharded snapshot expected turnCount == 3, got \(shardedSnap.turnCount)")
    try require(shardedSnap.cue?.goal == "Sharded thread goal", "sharded snapshot cue goal mismatch")
    try require(shardedSnap.cue?.turnID == s2, "sharded snapshot cue turnID mismatch")

    // 2. Legacy self-contained format (turnIndex == nil, 2 completed turns).
    let legacyID = UUID()
    let l0 = UUID(), l1 = UUID()
    let legacyCue = try makeCueJSON(turnID: l1, turnCount: 2, goal: "Legacy thread goal", stage: "Legacy thread stage")
    try writeThreadJSON(legacyID, payload: [
        "threadID": legacyID.uuidString,
        "turns": [
            ["id": l0.uuidString, "index": 0, "startedAt": baseDate, "completedAt": baseDate, "status": "completed"],
            ["id": l1.uuidString, "index": 1, "startedAt": baseDate, "completedAt": baseDate, "status": "completed"],
        ],
        "__CUE_PROP__": legacyCue,
    ])
    guard let legacySnap = __SNAPSHOT_CALL__(legacyID) else {
        throw CheckFailure("legacy snapshot returned nil")
    }
    try require(legacySnap.turnCount == 2, "legacy snapshot expected turnCount == 2, got \(legacySnap.turnCount)")
    try require(legacySnap.cue?.turnID == l1, "legacy snapshot cue turnID mismatch")

    // 3. Reverted thread: cue.turnID no longer exists in turnIndex or turns -> cue must be invalidated to nil.
    let revertedID = UUID()
    let r0 = UUID(), rDropped = UUID()
    let staleCue = try makeCueJSON(turnID: rDropped, turnCount: 2, goal: "Old goal", stage: "Before revert")
    try writeThreadJSON(revertedID, payload: [
        "threadID": revertedID.uuidString,
        "turnIndex": [
            ["id": r0.uuidString, "revision": 1],
        ],
        "turns": [],
        "__CUE_PROP__": staleCue,
    ])
    guard let revertedSnap = __SNAPSHOT_CALL__(revertedID) else {
        throw CheckFailure("reverted snapshot returned nil")
    }
    try require(revertedSnap.turnCount == 1, "reverted snapshot expected turnCount == 1, got \(revertedSnap.turnCount)")
    try require(revertedSnap.cue == nil, "reverted snapshot must invalidate cue when cue.turnID is absent")

    // 4. Corrupted cue field on disk: snapshot still reads turnCount cleanly with nil cue.
    let corruptID = UUID()
    let c0 = UUID(), c1 = UUID()
    try writeThreadJSON(corruptID, payload: [
        "threadID": corruptID.uuidString,
        "turnIndex": [
            ["id": c0.uuidString, "revision": 1],
            ["id": c1.uuidString, "revision": 1],
        ],
        "turns": [],
        "__CUE_PROP__": ["goal": 999, "stage": false],
    ])
    guard let corruptSnap = __SNAPSHOT_CALL__(corruptID) else {
        throw CheckFailure("corrupted-cue snapshot returned nil")
    }
    try require(corruptSnap.turnCount == 2, "corrupted-cue snapshot expected turnCount == 2, got \(corruptSnap.turnCount)")
    try require(corruptSnap.cue == nil, "corrupted-cue snapshot expected nil cue")

    // 5. Running turns are excluded from finishedTurnCount, and missing files return nil.
    let runningID = UUID()
    let run0 = UUID(), runActive = UUID()
    try writeThreadJSON(runningID, payload: [
        "threadID": runningID.uuidString,
        "turnIndex": [
            ["id": run0.uuidString, "revision": 1],
        ],
        "turns": [
            ["id": runActive.uuidString, "index": 1, "startedAt": baseDate, "status": "running"],
        ],
    ])
    guard let runningSnap = __SNAPSHOT_CALL__(runningID) else {
        throw CheckFailure("running-turn snapshot returned nil")
    }
    try require(runningSnap.turnCount == 1, "running turn must not be counted in finishedTurnCount, got \(runningSnap.turnCount)")
    try require(__SNAPSHOT_CALL__(UUID()) == nil, "missing thread file must return nil snapshot")

    // 6. Branching a thread clears document.cue so parent cues never leak onto a branch.
    let bTurn1 = TurnRecord(id: UUID(), index: 0, startedAt: Date(), completedAt: Date(), status: .completed)
    let bTurn2 = TurnRecord(id: UUID(), index: 1, startedAt: Date(), completedAt: Date(), status: .completed)
    var branchDoc = ThreadDocument(threadID: UUID())
    branchDoc.turns = [bTurn1, bTurn2]
    branchDoc.items = [
        TimelineItem(turnID: bTurn1.id, content: .user(UserMessage(text: "Turn 1"))),
        TimelineItem(turnID: bTurn2.id, content: .user(UserMessage(text: "Turn 2"))),
    ]
    branchDoc.__CUE_PROP__ = try decodeSampleCue(turnID: bTurn2.id, turnCount: 2, goal: "Parent goal", stage: "Parent stage")
    guard let sliced = ThreadBranch.slice(branchDoc, at: .through(turnID: bTurn1.id)) else {
        throw CheckFailure("ThreadBranch.slice unexpectedly returned nil")
    }
    try require(sliced.document.__CUE_PROP__ == nil, "ThreadBranch.slice must clear document.cue")

    print("PASS Storage.readThreadCueSnapshot & ThreadBranch.slice (sharded, legacy, revert, corrupt, running skip, missing nil, branch clear)")
}

func testParseThreadCueOutput() async throws {
    let existing = try decodeSampleCue(turnID: UUID(), turnCount: 1, goal: "Existing goal", stage: "Existing stage")

    // 1. Chinese JSON
    let zh = __PARSER_CALL__(#"{"goal":"给左侧会话栏增加悬停脉络浮卡","stage":"已完成卡片组件与顶栏微签接入"}"#, allowKeep: false, sampleExistingCue: existing)
    try require(!zh.isKeep && zh.goal == "给左侧会话栏增加悬停脉络浮卡" && zh.stage == "已完成卡片组件与顶栏微签接入", "Chinese JSON parse failed: \(zh)")

    // 2. English JSON
    let en = __PARSER_CALL__(#"{"goal":"Add hover thread cues to sidebar","stage":"Implemented card view and header tag"}"#, allowKeep: false, sampleExistingCue: existing)
    try require(!en.isKeep && en.goal == "Add hover thread cues to sidebar" && en.stage == "Implemented card view and header tag", "English JSON parse failed: \(en)")

    // 3. Code-fenced JSON
    let fenced = __PARSER_CALL__("```json\n{\"goal\":\"修复渲染路径重入空白\",\"stage\":\"已补充离线不变量检查\"}\n```", allowKeep: false, sampleExistingCue: existing)
    try require(!fenced.isKeep && fenced.goal == "修复渲染路径重入空白" && fenced.stage == "已补充离线不变量检查", "fenced JSON parse failed: \(fenced)")

    // 4. Keep mode on vs off
    let keepAllowed = __PARSER_CALL__(#"{"keep":true}"#, allowKeep: true, sampleExistingCue: existing)
    try require(keepAllowed.isKeep, "keep=true must return keep when allowKeep is true")
    let keepDisallowed = __PARSER_CALL__(#"{"keep":true}"#, allowKeep: false, sampleExistingCue: existing)
    try require(!keepDisallowed.isKeep && keepDisallowed.goal == nil, "keep=true must be rejected when allowKeep is false")

    // 5. Trailing advice/filler stripping
    let zhAdvice = __PARSER_CALL__(#"{"goal":"接入会话脉络功能","stage":"已完成视图和本地化改动。建议接下来运行离线检查。"}"#, allowKeep: false, sampleExistingCue: existing)
    try require(zhAdvice.stage != nil && !zhAdvice.stage!.contains("建议接下来"), "Chinese trailing advice must be stripped: \(zhAdvice)")

    let zhWaiting = __PARSER_CALL__(#"{"goal":"接入会话脉络功能","stage":"已完成视图和本地化改动，等待你回复。"}"#, allowKeep: false, sampleExistingCue: existing)
    try require(zhWaiting.stage != nil && !zhWaiting.stage!.contains("等待你回复"), "Chinese waiting filler must be stripped: \(zhWaiting)")

    let enAdvice = __PARSER_CALL__(#"{"goal":"Wire thread cue UI","stage":"Finished views and localization. Next, you can run verify."}"#, allowKeep: false, sampleExistingCue: existing)
    try require(enAdvice.stage != nil && !enAdvice.stage!.lowercased().contains("next, you can"), "English trailing advice must be stripped: \(enAdvice)")

    let enWaiting = __PARSER_CALL__(#"{"goal":"Wire thread cue UI","stage":"Finished views and localization. Waiting for your reply."}"#, allowKeep: false, sampleExistingCue: existing)
    try require(enWaiting.stage != nil && !enWaiting.stage!.lowercased().contains("waiting for your reply"), "English waiting filler must be stripped: \(enWaiting)")

    // 6. Meta-utterance / question rejection
    let zhQuestion = __PARSER_CALL__(#"{"goal":"我可以帮你总结这个会话","stage":"请问还需要我做什么？"}"#, allowKeep: false, sampleExistingCue: existing)
    try require(!zhQuestion.isKeep && zhQuestion.goal == nil, "Chinese meta/question must be rejected: \(zhQuestion)")

    let enQuestion = __PARSER_CALL__(#"{"goal":"What would you like to do next?","stage":"I can help summarize this thread"}"#, allowKeep: false, sampleExistingCue: existing)
    try require(!enQuestion.isKeep && enQuestion.goal == nil, "English meta/question must be rejected: \(enQuestion)")

    // 7. Em-dash cleanup
    let emDash = __PARSER_CALL__(#"{"goal":"重构渲染管线——消除重入空白","stage":"已验证主路径——无异常日志"}"#, allowKeep: false, sampleExistingCue: existing)
    try require(
        emDash.goal != nil && emDash.stage != nil && !emDash.goal!.contains("\u{2014}") && !emDash.stage!.contains("\u{2014}"),
        "em dashes must be cleaned: \(emDash)"
    )

    // 8. Over-length rejection
    let longText = String(repeating: "a", count: 320)
    let tooLongGoal = __PARSER_CALL__("{\"goal\":\"\(longText)\",\"stage\":\"Short stage\"}", allowKeep: false, sampleExistingCue: existing)
    try require(!tooLongGoal.isKeep && tooLongGoal.goal == nil, "over-length goal must be rejected")

    let tooLongStage = __PARSER_CALL__("{\"goal\":\"Short goal\",\"stage\":\"\(longText)\"}", allowKeep: false, sampleExistingCue: existing)
    try require(!tooLongStage.isKeep && tooLongStage.goal == nil, "over-length stage must be rejected")

    // 9. Bare KEEP, label prefix stripping, metaPatterns rejection, and pure-filler rejection
    let bareKeep = __PARSER_CALL__("KEEP", allowKeep: true, sampleExistingCue: existing)
    try require(bareKeep.isKeep, "bare KEEP must return keep when allowKeep is true")
    let bareKeepDenied = __PARSER_CALL__("KEEP", allowKeep: false, sampleExistingCue: existing)
    try require(!bareKeepDenied.isKeep && bareKeepDenied.goal == nil, "bare KEEP must return nil when allowKeep is false")

    let prefixed = __PARSER_CALL__(#"{"goal":"主线：重构缓存层","stage":"当前阶段：已完成读写隔离"}"#, allowKeep: false, sampleExistingCue: existing)
    try require(prefixed.goal == "重构缓存层" && prefixed.stage == "已完成读写隔离", "label prefixes must be stripped: \(prefixed)")

    let metaText = __PARSER_CALL__(#"{"goal":"在这条对话中实现缓存","stage":"已完成代码修改"}"#, allowKeep: false, sampleExistingCue: existing)
    try require(!metaText.isKeep && metaText.goal == nil, "meta-pattern '在这条对话中' must be rejected")

    let pureFiller = __PARSER_CALL__(#"{"goal":"实现缓存层","stage":"等待你回复。"}"#, allowKeep: false, sampleExistingCue: existing)
    try require(!pureFiller.isKeep && pureFiller.goal == nil, "pure filler stage must be rejected")

    print("PASS TextGeneration.parseThreadCueOutput (zh/en, fences, keep, comma/sentence filler strip, prefix strip, meta/question reject, em-dash, length cap)")
}

@MainActor
func testCueGenerationGate() async throws {
    let gate = CueGenerationGate(limit: 2)
    var maxObserved = 0
    var running = 0

    // Fill both slots, enqueue a 3rd waiter that gets cancelled, and a 4th waiter that succeeds.
    var releaseFirstTwo: [CheckedContinuation<Void, Never>] = []
    let t1 = Task { @MainActor in
        await gate.withCueGenerationSlot { () -> Int in
            running += 1
            maxObserved = max(maxObserved, running)
            await withCheckedContinuation { releaseFirstTwo.append($0) }
            running -= 1
            return 1
        }
    }
    let t2 = Task { @MainActor in
        await gate.withCueGenerationSlot { () -> Int in
            running += 1
            maxObserved = max(maxObserved, running)
            await withCheckedContinuation { releaseFirstTwo.append($0) }
            running -= 1
            return 2
        }
    }
    while releaseFirstTwo.count < 2 {
        await Task.yield()
    }
    try require(gate.activeCount == 2, "expected activeCount == 2 when saturated, got \(gate.activeCount)")

    let tCancelled = Task { @MainActor in
        await gate.withCueGenerationSlot { () -> Int in
            running += 1
            maxObserved = max(maxObserved, running)
            running -= 1
            return 3
        }
    }
    let t4 = Task { @MainActor in
        await gate.withCueGenerationSlot { () -> Int in
            running += 1
            maxObserved = max(maxObserved, running)
            running -= 1
            return 4
        }
    }
    await Task.yield()
    await Task.yield()
    tCancelled.cancel()
    let cancelledOut = await tCancelled.value
    try require(cancelledOut == nil, "cancelled queued waiter must return nil without running")

    releaseFirstTwo[0].resume()
    releaseFirstTwo[1].resume()
    let r1 = await t1.value
    let r2 = await t2.value
    let r4 = await t4.value
    try require(r1 == 1 && r2 == 2 && r4 == 4, "expected non-cancelled tasks to complete")
    try require(maxObserved <= 2, "gate exceeded concurrency limit: \(maxObserved)")
    try require(gate.activeCount == 0, "gate leaked active slots after completion: \(gate.activeCount)")

    // Throwing inside the operation must also release the slot cleanly.
    do {
        _ = try await gate.withCueGenerationSlot { () throws -> Int in
            throw CheckFailure("expected inner error")
        }
    } catch {}
    try require(gate.activeCount == 0, "gate leaked slot after thrown error: \(gate.activeCount)")
    print("PASS CueGenerationGate (2-slot limit, queued cancellation, error slot release)")
}

private func testFlattenedHeadAndTail() throws {
    let longReply = "OPENING_ANCHOR first line detail\n"
        + String(repeating: "middlefiller ", count: 230)
        + "\nFINAL_CONCLUSION_ANCHOR shipped cleanly."
    try require(longReply.count > 2_800, "fixture must exceed 2,400 chars")
    let summarized = CueContextHelper.flattenedHeadAndTail(longReply, headLimit: 180, tailLimit: 220)
    try require(!summarized.contains("\n"), "flattenedHeadAndTail must produce a single line")
    try require(summarized.contains("OPENING_ANCHOR"), "flattenedHeadAndTail lost opening anchor")
    try require(summarized.contains("FINAL_CONCLUSION_ANCHOR"), "flattenedHeadAndTail lost ending conclusion past 2,400 chars")
    print("PASS flattenedHeadAndTail (>2,400-char multi-line assistant reply preserves head and ending)")
}

@main
struct ThreadCueChecksMain {
    static func main() async {
        do {
            guard CommandLine.arguments.count > 1 else {
                throw CheckFailure("missing isolated temp directory argument")
            }
            let root = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
            IsolatedStorage.root = root.appendingPathComponent("storage", isDirectory: true)
            try testIsolatedDefaults(root)
            try testDocumentCodableAndLenientCue()
            try await testStorageSnapshots()
            try await testParseThreadCueOutput()
            try await testCueGenerationGate()
            try testFlattenedHeadAndTail()
            print("OK: thread_cue_checks passed")
        } catch {
            fputs("FAIL: \(error)\n", stderr)
            exit(1)
        }
    }
}
'''


def run_swift_checks() -> None:
    for rel in COMPILE_SOURCES:
        if not (ROOT / rel).is_file():
            fail(f"missing required Swift source: {rel}")

    timeline_src = read_required(TIMELINE_PATH)
    storage_src = read_required(STORAGE_CUE_PATH)
    text_gen_src = read_required(TEXT_GEN_PATH)
    model_cue_src = read_required(MODEL_CUE_PATH)
    runtime_cue_src = read_required(RUNTIME_CUE_PATH)
    gate_decl = extract_block(
        model_cue_src,
        r"@MainActor\s+final\s+class\s+CueGenerationGate\b[^{]*\{",
        f"{MODEL_CUE_PATH} CueGenerationGate",
    )
    flattened_decl = extract_block(
        runtime_cue_src,
        r"\bstatic\s+func\s+flattenedHeadAndTail\b[^{]*\{",
        f"{RUNTIME_CUE_PATH} flattenedHeadAndTail",
    )
    cue_helper_decl = f"enum CueContextHelper {{\n{flattened_decl}\n}}\n"

    cue_prop, cue_template = build_cue_json_template(timeline_src)
    snapshot_adapter = build_snapshot_adapter(storage_src, timeline_src)
    parser_adapter = build_parser_adapter(text_gen_src, timeline_src)

    snap_async = "async " in snapshot_adapter.splitlines()[1]
    snap_throws = "throws " in snapshot_adapter.splitlines()[1]
    snap_call = ("try " if snap_throws else "") + ("await " if snap_async else "") + "readCueSnapshotAdapter"

    parse_async = "async " in parser_adapter.splitlines()[1]
    parse_throws = "throws " in parser_adapter.splitlines()[1]
    parse_call = ("try " if parse_throws else "") + ("await " if parse_async else "") + "parseCueAdapter"

    main_swift = (
        MAIN_SWIFT_TEMPLATE
        .replace("__SNAPSHOT_ADAPTER__", snapshot_adapter)
        .replace("__PARSER_ADAPTER__", parser_adapter)
        .replace("__CUE_TEMPLATE_JSON__", json.dumps(json.dumps(cue_template, sort_keys=True)))
        .replace("__CUE_PROP__", cue_prop)
        .replace("__SNAPSHOT_CALL__", snap_call)
        .replace("__PARSER_CALL__", parse_call)
    )

    try:
        swiftc = subprocess.check_output(["xcrun", "--find", "swiftc"], text=True, timeout=30).strip()
        sdk = subprocess.check_output(["xcrun", "--sdk", "macosx", "--show-sdk-path"], text=True, timeout=30).strip()
    except (OSError, subprocess.SubprocessError) as error:
        fail(f"could not locate swiftc / macOS SDK via xcrun: {error}")

    with tempfile.TemporaryDirectory(prefix="tivano-thread-cue-checks-") as temp:
        directory = Path(temp)
        shims_path = directory / "Shims.swift"
        main_path = directory / "Main.swift"
        binary = directory / "thread-cue-checks"
        shims_path.write_text(SHIMS_SWIFT + "\n\n" + gate_decl + "\n\n" + cue_helper_decl, encoding="utf-8")
        main_path.write_text(main_swift, encoding="utf-8")

        compile_cmd = [
            swiftc,
            "-swift-version", "6",
            "-sdk", sdk,
            "-j", "4",
            "-parse-as-library",
            "-module-cache-path", str(directory / "ModuleCache"),
            *[str(ROOT / path) for path in COMPILE_SOURCES],
            str(shims_path),
            str(main_path),
            "-o", str(binary),
        ]
        compiled = subprocess.run(compile_cmd, cwd=ROOT, capture_output=True, text=True, timeout=120)
        if compiled.returncode != 0:
            detail = (compiled.stderr or compiled.stdout).strip()
            fail(f"swiftc failed (exit {compiled.returncode}):\n{detail}")

        run = subprocess.run([str(binary), str(directory)], cwd=directory, capture_output=True, text=True, timeout=60)
        if run.stdout:
            print(run.stdout, end="")
        if run.stderr:
            print(run.stderr, end="", file=sys.stderr)
        if run.returncode != 0:
            fail(f"compiled thread-cue-checks exited with status {run.returncode}")


def main() -> int:
    if sys.flags.optimize:
        fail("run without -O or PYTHONOPTIMIZE; assertions must remain enabled")
    check_static_invariants()
    run_swift_checks()
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
