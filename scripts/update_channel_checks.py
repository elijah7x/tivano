#!/usr/bin/env python3
"""Offline checks for update stability channels, version eligibility, release selection,
static feed validation, fallback/reconciliation, What's New filtering, and localization.

Extracts production Swift declarations from Tivano/App/UpdateChecker.swift and
Tivano/App/WhatsNew.swift with brace-balanced parsing and compiles them with
Tivano/Core/Support/ISO8601.swift and minimal shims in a TemporaryDirectory using
`xcrun swiftc -swift-version 6`. No App launch, network, Keychain, or user data is touched.
"""
from __future__ import annotations

import json
import os
from pathlib import Path
import re
import subprocess
import sys
import tempfile

ROOT = Path(__file__).resolve().parents[1]
UPDATE_CHECKER_SOURCE = ROOT / "Tivano/App/UpdateChecker.swift"
UPDATE_CHANNEL_DISPLAY_SOURCE = ROOT / "Tivano/App/UpdateChannel+Display.swift"
APP_UPDATER_SOURCE = ROOT / "Tivano/App/AppUpdater.swift"
APP_ICON_MANAGER_SOURCE = ROOT / "Tivano/App/AppIconManager.swift"
WHATS_NEW_SOURCE = ROOT / "Tivano/App/WhatsNew.swift"
VERSION_SETTINGS_SOURCE = ROOT / "Tivano/App/Views/Settings/VersionSettingsPage.swift"
ISO8601_SOURCE = ROOT / "Tivano/Core/Support/ISO8601.swift"
CATALOG_SOURCE = ROOT / "Tivano/Resources/Localizable.xcstrings"
ALIYUN_LOCATIONS_SOURCE = ROOT / "scripts/deploy/aliyun/tivano-locations.conf"

SKIP_PROPERTY_TOKENS = ("symbol", "icon", "image", "asset", "color", "tint")
SKIP_PROPERTY_EXACT = frozenset({"id", "rawvalue"})


def fail(message: str) -> None:
    print(f"FAIL: {message}", file=sys.stderr)
    raise SystemExit(1)


def read_required(path: Path) -> str:
    if not path.is_file():
        fail(f"missing required source file: {path.relative_to(ROOT)}")
    return path.read_text(encoding="utf-8")


def mask_swift_comments_and_strings(source: str, *, mask_strings: bool = True) -> str:
    """Replace Swift comments (and optionally string contents) with spaces, keeping newlines and indices."""
    out = list(source)
    length = len(source)
    i = 0
    # Stack entries: ("string",), ("multiline",), or ("interp", paren_depth)
    stack: list[tuple[str, int]] = []

    def blank(start: int, end: int) -> None:
        for pos in range(start, end):
            if out[pos] != "\n":
                out[pos] = " "

    while i < length:
        ch = source[i]
        nxt = source[i + 1] if i + 1 < length else ""
        top = stack[-1][0] if stack else "code"

        if top in ("code", "interp"):
            if ch == "/" and nxt == "/":
                start = i
                i += 2
                while i < length and source[i] != "\n":
                    i += 1
                blank(start, i)
                continue
            if ch == "/" and nxt == "*":
                start = i
                depth = 1
                i += 2
                while i < length and depth > 0:
                    if source[i] == "/" and i + 1 < length and source[i + 1] == "*":
                        depth += 1
                        i += 2
                    elif source[i] == "*" and i + 1 < length and source[i + 1] == "/":
                        depth -= 1
                        i += 2
                    else:
                        i += 1
                blank(start, i)
                continue
            if source[i : i + 3] == '"""':
                if mask_strings:
                    blank(i, i + 3)
                stack.append(("multiline", 0))
                i += 3
                continue
            if ch == '"':
                if mask_strings:
                    blank(i, i + 1)
                stack.append(("string", 0))
                i += 1
                continue
            if top == "interp":
                if ch == "(":
                    stack[-1] = ("interp", stack[-1][1] + 1)
                elif ch == ")":
                    if stack[-1][1] == 0:
                        stack.pop()
                        if mask_strings:
                            blank(i, i + 1)
                    else:
                        stack[-1] = ("interp", stack[-1][1] - 1)
            i += 1
            continue

        if top == "string":
            if ch == "\\" and nxt == "(":
                if mask_strings:
                    blank(i, i + 2)
                stack.append(("interp", 0))
                i += 2
                continue
            if ch == "\\":
                end = min(i + 2, length)
                if mask_strings:
                    blank(i, end)
                i = end
                continue
            if ch == '"':
                if mask_strings:
                    blank(i, i + 1)
                stack.pop()
                i += 1
                continue
            if mask_strings:
                blank(i, i + 1)
            i += 1
            continue

        # top == "multiline"
        if ch == "\\" and nxt == "(":
            if mask_strings:
                blank(i, i + 2)
            stack.append(("interp", 0))
            i += 2
            continue
        if ch == "\\":
            end = min(i + 2, length)
            if mask_strings:
                blank(i, end)
            i = end
            continue
        if source[i : i + 3] == '"""':
            if mask_strings:
                blank(i, i + 3)
            stack.pop()
            i += 3
            continue
        if mask_strings:
            blank(i, i + 1)
        i += 1

    return "".join(out)


def find_matching_brace(masked: str, open_idx: int, label: str) -> int:
    if open_idx < 0 or open_idx >= len(masked) or masked[open_idx] != "{":
        fail(f"{label}: expected '{{' at index {open_idx}")
    depth = 0
    for pos in range(open_idx, len(masked)):
        ch = masked[pos]
        if ch == "{":
            depth += 1
        elif ch == "}":
            depth -= 1
            if depth == 0:
                return pos
    fail(f"{label}: unbalanced braces")
    return -1


def extract_declaration(
    source: str,
    masked: str,
    pattern: str,
    label: str,
    *,
    strip_private_header: bool = False,
) -> str:
    matches = list(re.finditer(pattern, masked, re.MULTILINE))
    if len(matches) != 1:
        fail(f"{label}: expected 1 match for {pattern!r}, found {len(matches)}")
    start = matches[0].start()
    open_idx = masked.find("{", matches[0].end())
    if open_idx < 0:
        fail(f"{label}: missing opening brace after {pattern!r}")
    close_idx = find_matching_brace(masked, open_idx, label)
    block = source[start : close_idx + 1]
    if strip_private_header:
        rel_open = open_idx - start
        header = re.sub(r"\b(?:private|fileprivate)\s+", "", block[:rel_open])
        block = header + block[rel_open:]
    return block


def split_top_level(text: str, sep: str = ",") -> list[str]:
    parts: list[str] = []
    depth_paren = 0
    depth_bracket = 0
    depth_angle = 0
    start = 0
    for idx, ch in enumerate(text):
        if ch == "(":
            depth_paren += 1
        elif ch == ")":
            depth_paren -= 1
        elif ch == "[":
            depth_bracket += 1
        elif ch == "]":
            depth_bracket -= 1
        elif ch == "<":
            depth_angle += 1
        elif ch == ">":
            depth_angle = max(0, depth_angle - 1)
        elif ch == sep and depth_paren == 0 and depth_bracket == 0 and depth_angle == 0:
            parts.append(text[start:idx])
            start = idx + 1
    parts.append(text[start:])
    return [p.strip() for p in parts if p.strip()]


def parse_func_signature(func_source: str, func_name: str, label: str) -> tuple[bool, list[tuple[str, str, str]], str]:
    """Return (is_static, [(external_label, internal_name, type_str), ...], return_type)."""
    masked = mask_swift_comments_and_strings(func_source)
    match = re.search(r"\bfunc\s+" + re.escape(func_name) + r"\s*\(", masked)
    if match is None:
        fail(f"{label}: could not locate signature for func {func_name}")
    prefix = masked[: match.start()]
    is_static = bool(re.search(r"\bstatic\b", prefix))
    open_paren = match.end() - 1
    depth = 0
    close_paren = -1
    for pos in range(open_paren, len(masked)):
        if masked[pos] == "(":
            depth += 1
        elif masked[pos] == ")":
            depth -= 1
            if depth == 0:
                close_paren = pos
                break
    if close_paren < 0:
        fail(f"{label}: unbalanced parentheses in signature for func {func_name}")
    params_text = func_source[open_paren + 1 : close_paren]
    params: list[tuple[str, str, str]] = []
    for chunk in split_top_level(params_text, ","):
        # Strip default value after top-level '='
        no_default = split_top_level(chunk, "=")[0].strip()
        colon = no_default.find(":")
        if colon < 0:
            fail(f"{label}: malformed parameter {chunk!r} in func {func_name}")
        names = no_default[:colon].split()
        type_part = no_default[colon + 1 :].strip()
        type_part = re.sub(r"^(?:inout\s+|borrowing\s+|consuming\s+)+", "", type_part).strip()
        if len(names) == 1:
            ext, internal = names[0], names[0]
        elif len(names) == 2:
            ext, internal = names[0], names[1]
        else:
            fail(f"{label}: unexpected parameter names {names!r} in func {func_name}")
        params.append((ext, internal, type_part))
    body_open = masked.find("{", close_paren)
    tail = masked[close_paren + 1 : body_open if body_open >= 0 else len(masked)]
    ret_match = re.search(r"->\s*(.+?)\s*$", tail.strip())
    ret_type = ret_match.group(1).strip() if ret_match else "Void"
    return is_static, params, ret_type


def format_arg(external_label: str, expr: str) -> str:
    return expr if external_label == "_" else f"{external_label}: {expr}"


def build_channel_includes_bridge(app_version_block: str) -> str:
    masked = mask_swift_comments_and_strings(app_version_block)
    matches = list(re.finditer(r"^[ \t]*(?:(?:public|internal|nonisolated|static)[ \t]+)*func\s+includes\s*\(", masked, re.MULTILINE))
    if len(matches) != 1:
        fail(f"AppVersion.Channel.includes: expected 1 declaration, found {len(matches)}")
    decl = app_version_block[matches[0].start() :]
    is_static, params, ret_type = parse_func_signature(decl, "includes", "AppVersion.Channel.includes")
    if is_static or ret_type != "Bool" or len(params) != 1:
        fail(f"AppVersion.Channel.includes: unexpected signature static={is_static} params={params!r} -> {ret_type!r}")
    ext, _, ptype = params[0]
    if ptype not in ("Channel", "AppVersion.Channel", "UpdateChannel", "Self"):
        fail(f"AppVersion.Channel.includes: unexpected parameter type {ptype!r}")
    arg = format_arg(ext, "release")
    return (
        "func callChannelIncludes(_ selected: UpdateChannel, _ release: UpdateChannel) -> Bool {\n"
        f"    selected.includes({arg})\n"
        "}\n"
    )


def build_is_eligible_update_bridge(app_version_block: str) -> str:
    masked = mask_swift_comments_and_strings(app_version_block)
    matches = list(re.finditer(r"^[ \t]*(?:(?:public|internal|nonisolated|static)[ \t]+)*func\s+isEligibleUpdate\s*\(", masked, re.MULTILINE))
    if len(matches) != 1:
        fail(f"AppVersion.isEligibleUpdate: expected 1 declaration, found {len(matches)}")
    decl = app_version_block[matches[0].start() :]
    is_static, params, ret_type = parse_func_signature(decl, "isEligibleUpdate", "AppVersion.isEligibleUpdate")
    if ret_type != "Bool":
        fail(f"AppVersion.isEligibleUpdate: expected Bool return type, got {ret_type!r}")
    version_types = {"AppVersion", "Self"}
    channel_types = {"Channel", "AppVersion.Channel", "UpdateChannel"}
    if not is_static:
        if len(params) != 2:
            fail(f"AppVersion.isEligibleUpdate: expected 2 parameters, got {params!r}")
        args: list[str] = []
        seen_version = False
        seen_channel = False
        for ext, _, ptype in params:
            if ptype in version_types and not seen_version:
                args.append(format_arg(ext, "current"))
                seen_version = True
            elif ptype in channel_types and not seen_channel:
                args.append(format_arg(ext, "channel"))
                seen_channel = True
            else:
                fail(f"AppVersion.isEligibleUpdate: unexpected parameter {(ext, ptype)!r}")
        call = f"candidate.isEligibleUpdate({', '.join(args)})"
    else:
        if len(params) != 3:
            fail(f"AppVersion.isEligibleUpdate: expected 3 static parameters, got {params!r}")
        args = []
        version_exprs = ["candidate", "current"]
        version_idx = 0
        seen_channel = False
        for ext, _, ptype in params:
            if ptype in version_types and version_idx < len(version_exprs):
                args.append(format_arg(ext, version_exprs[version_idx]))
                version_idx += 1
            elif ptype in channel_types and not seen_channel:
                args.append(format_arg(ext, "channel"))
                seen_channel = True
            else:
                fail(f"AppVersion.isEligibleUpdate: unexpected static parameter {(ext, ptype)!r}")
        call = f"AppVersion.isEligibleUpdate({', '.join(args)})"
    return (
        "func callIsEligibleUpdate(_ candidate: AppVersion, from current: AppVersion, channel: UpdateChannel) -> Bool {\n"
        f"    {call}\n"
        "}\n"
    )


def build_can_fallback_bridge(can_fallback_block: str) -> str:
    is_static, params, ret_type = parse_func_signature(
        can_fallback_block, "canFallbackToFeed", "UpdateChecker.canFallbackToFeed"
    )
    if not is_static or ret_type != "Bool" or len(params) != 4:
        fail(f"UpdateChecker.canFallbackToFeed: unexpected signature static={is_static} params={params!r} -> {ret_type!r}")
    labels = tuple(p[0] for p in params)
    if labels != ("_", "current", "saved", "channel"):
        fail(f"UpdateChecker.canFallbackToFeed: expected labels ('_', 'current', 'saved', 'channel'), got {labels!r}")

    feed_type, current_type, saved_type, channel_type = (p[2] for p in params)
    if feed_type in ("AvailableUpdate", "AvailableUpdate?"):
        feed_expr = "feed"
    elif feed_type == "AppVersion":
        feed_expr = "AppVersion(feed.version)!"
    else:
        fail(f"UpdateChecker.canFallbackToFeed: unexpected feed parameter type {feed_type!r}")

    if current_type in ("AppVersion", "AppVersion?"):
        current_expr = "current"
    elif current_type in ("String", "String?"):
        current_expr = "current.description"
    else:
        fail(f"UpdateChecker.canFallbackToFeed: unexpected current parameter type {current_type!r}")

    if saved_type == "AvailableUpdate?":
        saved_expr = "saved"
    elif saved_type == "AppVersion?":
        saved_expr = "saved.flatMap { AppVersion($0.version) }"
    else:
        fail(f"UpdateChecker.canFallbackToFeed: unexpected saved parameter type {saved_type!r}")

    if channel_type not in ("UpdateChannel", "AppVersion.Channel"):
        fail(f"UpdateChecker.canFallbackToFeed: unexpected channel parameter type {channel_type!r}")

    return (
        "func callCanFallbackToFeed(\n"
        "    _ feed: AvailableUpdate,\n"
        "    current: AppVersion,\n"
        "    saved: AvailableUpdate?,\n"
        "    channel: UpdateChannel\n"
        ") -> Bool {\n"
        f"    UpdateChecker.canFallbackToFeed({feed_expr}, current: {current_expr}, saved: {saved_expr}, channel: channel)\n"
        "}\n"
    )


def unescape_swift_string(raw: str) -> str:
    result: list[str] = []
    i = 0
    length = len(raw)
    simple = {
        "\\": "\\",
        '"': '"',
        "'": "'",
        "n": "\n",
        "r": "\r",
        "t": "\t",
        "0": "\0",
    }
    while i < length:
        ch = raw[i]
        if ch == "\\" and i + 1 < length:
            nxt = raw[i + 1]
            if nxt in simple:
                result.append(simple[nxt])
                i += 2
                continue
            if nxt == "u" and i + 2 < length and raw[i + 2] == "{":
                end = raw.find("}", i + 3)
                if end > i + 3:
                    result.append(chr(int(raw[i + 3 : end], 16)))
                    i = end + 1
                    continue
        result.append(ch)
        i += 1
    return "".join(result)


def extract_swift_string_literals(source_no_comments: str) -> list[str]:
    literals: list[str] = []
    length = len(source_no_comments)
    i = 0
    while i < length:
        if source_no_comments[i : i + 3] == '"""':
            i += 3
            start = i
            while i < length and source_no_comments[i : i + 3] != '"""':
                if source_no_comments[i] == "\\":
                    i += 2
                else:
                    i += 1
            raw = source_no_comments[start:i]
            i += 3
            if "\\(" not in raw and raw.strip():
                literals.append(unescape_swift_string(raw))
            continue
        if source_no_comments[i] == '"':
            i += 1
            start = i
            while i < length and source_no_comments[i] != '"':
                if source_no_comments[i] == "\\":
                    i += 2
                else:
                    i += 1
            raw = source_no_comments[start:i]
            i += 1
            if "\\(" not in raw and raw.strip():
                literals.append(unescape_swift_string(raw))
            continue
        i += 1
    return literals


def blank_non_localized_regions(source: str) -> str:
    """Remove comments, #Preview blocks, non-text properties (symbols/icons/colors), and Image(systemName:)."""
    no_comments = mask_swift_comments_and_strings(source, mask_strings=False)
    masked_all = mask_swift_comments_and_strings(source, mask_strings=True)
    chars = list(no_comments)

    def clear_span(start: int, end: int) -> None:
        for pos in range(start, end):
            if chars[pos] != "\n":
                chars[pos] = " "

    # Strip #Preview { ... } blocks if present
    for match in re.finditer(r"^\s*#Preview\b", masked_all, re.MULTILINE):
        open_idx = masked_all.find("{", match.end())
        if open_idx >= 0:
            close_idx = find_matching_brace(masked_all, open_idx, "UpdateChannel+Display.swift #Preview")
            clear_span(match.start(), close_idx + 1)

    # Strip symbol/icon/image/asset/color/tint/id properties
    prop_pattern = re.compile(
        r"^[ \t]*(?:(?:public|internal|private|fileprivate|nonisolated|static)[ \t]+)*(?:var|let|func)[ \t]+([A-Za-z_][A-Za-z0-9_]*)\b",
        re.MULTILINE,
    )
    for match in prop_pattern.finditer(masked_all):
        name = match.group(1).lower()
        if name in SKIP_PROPERTY_EXACT or any(tok in name for tok in SKIP_PROPERTY_TOKENS):
            line_end = masked_all.find("\n", match.end())
            if line_end < 0:
                line_end = len(masked_all)
            brace_on_line = masked_all.find("{", match.end(), line_end)
            eq_on_line = masked_all.find("=", match.end(), line_end)
            if brace_on_line >= 0 and (eq_on_line < 0 or brace_on_line < eq_on_line):
                close_idx = find_matching_brace(masked_all, brace_on_line, f"UpdateChannel+Display.swift {match.group(1)}")
                clear_span(match.start(), close_idx + 1)
            else:
                clear_span(match.start(), line_end)

    cleaned = "".join(chars)
    cleaned = re.sub(r'Image\(\s*systemName\s*:\s*"(?:\\.|[^"\\])*"\s*\)', "Image()", cleaned)
    cleaned = re.sub(r'\.accessibilityIdentifier\(\s*"(?:\\.|[^"\\])*"\s*\)', ".accessibilityIdentifier()", cleaned)
    return cleaned


def run_python_static_checks() -> None:
    # 1. Verify localization keys from UpdateChannel+Display.swift and "Update channel" in VersionSettingsPage.swift
    display_text = read_required(UPDATE_CHANNEL_DISPLAY_SOURCE)
    version_page_text = read_required(VERSION_SETTINGS_SOURCE)
    catalog_text = read_required(CATALOG_SOURCE)

    version_page_no_comments = mask_swift_comments_and_strings(version_page_text, mask_strings=False)
    version_page_literals = extract_swift_string_literals(version_page_no_comments)
    if "Update channel" not in version_page_literals:
        fail('Tivano/App/Views/Settings/VersionSettingsPage.swift: missing "Update channel" string literal')

    display_cleaned = blank_non_localized_regions(display_text)
    display_keys = list(dict.fromkeys(extract_swift_string_literals(display_cleaned)))
    all_keys = list(dict.fromkeys(["Update channel", *display_keys]))
    if len(all_keys) < 8:
        fail(
            "expected at least 8 English localization keys across UpdateChannel+Display.swift and "
            f'VersionSettingsPage.swift ("Update channel"), found {len(all_keys)}: {all_keys!r}'
        )

    try:
        catalog = json.loads(catalog_text)
    except ValueError as error:
        fail(f"Tivano/Resources/Localizable.xcstrings is not valid JSON: {error}")

    strings = catalog.get("strings")
    if not isinstance(strings, dict):
        fail("Tivano/Resources/Localizable.xcstrings is missing top-level 'strings' object")

    missing_zh: list[str] = []
    for key in all_keys:
        entry = strings.get(key)
        localizations = entry.get("localizations") if isinstance(entry, dict) else None
        zh_entry = localizations.get("zh-Hans") if isinstance(localizations, dict) else None
        unit = zh_entry.get("stringUnit") if isinstance(zh_entry, dict) else None
        value = unit.get("value") if isinstance(unit, dict) else None
        if not isinstance(value, str) or not value.strip():
            missing_zh.append(key)
    if missing_zh:
        fail(
            "Tivano/Resources/Localizable.xcstrings missing non-empty zh-Hans translation for: "
            + ", ".join(repr(k) for k in missing_zh)
        )
    print(f"PASS localization: {len(all_keys)} update channel English keys verified with zh-Hans translations")

    # 2. Verify AppUpdater.prepareInBackground uses isEligibleUpdate without referencing self.updateChannel
    updater_text = read_required(APP_UPDATER_SOURCE)
    updater_masked = mask_swift_comments_and_strings(updater_text)
    prepare_block = extract_declaration(
        updater_text,
        updater_masked,
        r"^[ \t]*(?:(?:private|internal)[ \t]+)?func[ \t]+prepareInBackground\(",
        "Tivano/App/AppUpdater.swift prepareInBackground",
    )
    prepare_masked = mask_swift_comments_and_strings(prepare_block)
    if "isEligibleUpdate" not in prepare_masked:
        fail("Tivano/App/AppUpdater.swift: prepareInBackground must use isEligibleUpdate")
    if re.search(r"\bself\s*\.\s*updateChannel\b", prepare_masked):
        fail("Tivano/App/AppUpdater.swift: prepareInBackground must not reference self.updateChannel")
    print("PASS AppUpdater.prepareInBackground uses isEligibleUpdate without self.updateChannel")

    # 3. Verify AppUpdater.install(_:) revalidates channel eligibility immediately before handOff
    install_block = extract_declaration(
        updater_text,
        updater_masked,
        r"^[ \t]*(?:(?:private|internal)[ \t]+)?func[ \t]+install\(",
        "Tivano/App/AppUpdater.swift install(_:)",
    )
    install_masked = mask_swift_comments_and_strings(install_block)
    handoff_idx = install_masked.find("handOff(")
    active_turns_idx = install_masked.find("hasActiveTurns")
    if handoff_idx < 0 or active_turns_idx < 0 or active_turns_idx >= handoff_idx:
        fail("Tivano/App/AppUpdater.swift: install(_:) missing expected hasActiveTurns/handOff markers")
    pre_handoff_segment = install_masked[active_turns_idx:handoff_idx]
    if "isEligibleUpdate" not in pre_handoff_segment:
        fail("Tivano/App/AppUpdater.swift: install(_:) must revalidate isEligibleUpdate before handOff")
    print("PASS AppUpdater.install(_:) revalidates channel eligibility before handOff")

    # 4. Verify UpdateChecker isolates UserDefaults via CaptureRun.defaults ?? .standard
    checker_text = read_required(UPDATE_CHECKER_SOURCE)
    checker_masked = mask_swift_comments_and_strings(checker_text)
    checker_block = extract_declaration(
        checker_text,
        checker_masked,
        r"^[ \t]*(?:final[ \t]+)?class[ \t]+UpdateChecker\b",
        "Tivano/App/UpdateChecker.swift class UpdateChecker",
    )
    checker_block_masked = mask_swift_comments_and_strings(checker_block)
    if not re.search(r"\bCaptureRun\s*\.\s*defaults\s*\?\?\s*\.standard\b", checker_block_masked):
        fail("Tivano/App/UpdateChecker.swift: UpdateChecker must use CaptureRun.defaults ?? .standard")
    if re.search(r"\bUserDefaults\s*\.\s*standard\b", checker_block_masked):
        fail("Tivano/App/UpdateChecker.swift: UpdateChecker must not reference UserDefaults.standard")
    print("PASS UpdateChecker isolates UserDefaults via CaptureRun.defaults ?? .standard")

    # 5. Verify AppIconManager returns the unbadged base icon for Release builds
    icon_manager_text = read_required(APP_ICON_MANAGER_SOURCE)
    icon_manager_masked = mask_swift_comments_and_strings(icon_manager_text)
    apply_now_block = extract_declaration(
        icon_manager_text,
        icon_manager_masked,
        r"^[ \t]*(?:(?:private|internal)[ \t]+)?func[ \t]+applyNow\(",
        "Tivano/App/AppIconManager.swift applyNow",
    )
    apply_now_masked = mask_swift_comments_and_strings(apply_now_block)
    switch_matches = list(re.finditer(r"^[ \t]*switch[ \t]+edition\b", apply_now_masked, re.MULTILINE))
    if len(switch_matches) != 1:
        fail(f"Tivano/App/AppIconManager.swift: expected 1 'switch edition' in applyNow, found {len(switch_matches)}")
    switch_start = switch_matches[0].start()
    switch_open = apply_now_masked.find("{", switch_matches[0].end())
    if switch_open < 0:
        fail("Tivano/App/AppIconManager.swift: missing '{' for switch edition")
    switch_close = find_matching_brace(apply_now_masked, switch_open, "Tivano/App/AppIconManager.swift switch edition")

    outside_switch_masked = apply_now_masked[:switch_start] + apply_now_masked[switch_close + 1 :]
    if "badgedIcon" in outside_switch_masked:
        fail("Tivano/App/AppIconManager.swift: applyNow must not call badgedIcon outside switch edition")

    switch_body_raw = apply_now_block[switch_open + 1 : switch_close]
    switch_body_masked = apply_now_masked[switch_open + 1 : switch_close]
    switch_body_no_comments = mask_swift_comments_and_strings(switch_body_raw, mask_strings=False)

    case_matches = list(re.finditer(r"^[ \t]*(?:case\b[^:\n]*:|default[ \t]*:)", switch_body_masked, re.MULTILINE))
    release_branches: list[tuple[str, str]] = []
    for idx, match in enumerate(case_matches):
        label = match.group(0).strip()
        if re.fullmatch(r"case\s+\.release\s*:", label):
            branch_start = match.end()
            branch_end = case_matches[idx + 1].start() if idx + 1 < len(case_matches) else len(switch_body_masked)
            release_branches.append(
                (
                    switch_body_masked[branch_start:branch_end],
                    switch_body_no_comments[branch_start:branch_end],
                )
            )
    if len(release_branches) != 1:
        fail(f"Tivano/App/AppIconManager.swift: expected 1 dedicated 'case .release:' branch, found {len(release_branches)}")
    release_masked, release_no_comments = release_branches[0]
    if "badgedIcon" in release_masked:
        fail("Tivano/App/AppIconManager.swift: case .release: must not call badgedIcon")
    release_literals = {lit.strip().upper() for lit in extract_swift_string_literals(release_no_comments)}
    forbidden_badges = release_literals & {"PRE", "DEV", "BETA"}
    if forbidden_badges:
        fail(f"Tivano/App/AppIconManager.swift: case .release: must not apply badge {sorted(forbidden_badges)!r}")
    if not re.search(r"\b(?:rendered\s*=\s*base|return\s+base)\b", release_masked):
        fail("Tivano/App/AppIconManager.swift: case .release: must return/assign unbadged base icon")
    print("PASS AppIconManager returns unbadged base icon for case .release:")

    # 6. Verify elijah.ac.cn DMG mirror location enforces rate and concurrency caps
    locations_text = read_required(ALIYUN_LOCATIONS_SOURCE)
    locations_no_comments = "\n".join(line.split("#", 1)[0] for line in locations_text.splitlines())
    dmg_headers = list(
        re.finditer(r"^[ \t]*location\s+[^{]*\.dmg[^{]*\{", locations_no_comments, re.MULTILINE)
    )
    if len(dmg_headers) != 1:
        fail(
            "scripts/deploy/aliyun/tivano-locations.conf: expected 1 DMG location block, "
            f"found {len(dmg_headers)}"
        )
    dmg_open = locations_no_comments.find("{", dmg_headers[0].start())
    dmg_close = find_matching_brace(
        locations_no_comments, dmg_open, "tivano-locations.conf DMG location"
    )
    dmg_block = locations_no_comments[dmg_open + 1 : dmg_close]
    if re.search(r"(?mi)^[ \t]*limit_rate[ \t]+512k[ \t]*;", dmg_block):
        fail(
            "scripts/deploy/aliyun/tivano-locations.conf: DMG location still uses "
            "limit_rate 512k; (expected limit_rate 4m;)"
        )
    required_dmg_directives = (
        "limit_rate 4m;",
        "limit_rate_after 0;",
        "limit_conn tivano_downloads 4;",
        "limit_conn tivano_perip 2;",
        "limit_conn_status 429;",
    )
    for directive in required_dmg_directives:
        directive_pattern = r"^[ \t]*" + r"[ \t]+".join(
            re.escape(part) for part in directive.rstrip(";").split(" ")
        ) + r"[ \t]*;"
        if not re.search(directive_pattern, dmg_block, re.MULTILINE):
            fail(
                "scripts/deploy/aliyun/tivano-locations.conf: DMG location missing "
                f"{directive}"
            )
    print("PASS aliyun DMG mirror location enforces 4m rate and concurrency limits")


def build_extracted_swift() -> str:
    checker_text = read_required(UPDATE_CHECKER_SOURCE)
    checker_masked = mask_swift_comments_and_strings(checker_text)
    updater_text = read_required(APP_UPDATER_SOURCE)
    updater_masked = mask_swift_comments_and_strings(updater_text)
    whats_new_text = read_required(WHATS_NEW_SOURCE)
    whats_new_masked = mask_swift_comments_and_strings(whats_new_text)

    app_version = extract_declaration(
        checker_text, checker_masked, r"^[ \t]*struct AppVersion:", "UpdateChecker.swift struct AppVersion"
    )
    available_update = extract_declaration(
        checker_text, checker_masked, r"^[ \t]*struct AvailableUpdate:", "UpdateChecker.swift struct AvailableUpdate"
    )
    github_release = extract_declaration(
        checker_text, checker_masked, r"^[ \t]*struct GitHubRelease:", "UpdateChecker.swift struct GitHubRelease"
    )
    static_feed = extract_declaration(
        checker_text,
        checker_masked,
        r"^[ \t]*(?:private[ \t]+)?struct StaticUpdateFeed:",
        "UpdateChecker.swift struct StaticUpdateFeed",
        strip_private_header=True,
    )
    update_error = extract_declaration(
        checker_text, checker_masked, r"^[ \t]*enum UpdateError:", "UpdateChecker.swift enum UpdateError"
    )

    checker_methods: list[tuple[str, str]] = []
    for func_name in (
        "updateFromFeed",
        "selectBestFeedCandidate",
        "newestRelease",
        "pickPreferredUpdate",
        "canFallbackToFeed",
        "reconcile",
    ):
        pattern = (
            r"^[ \t]*(?:(?:private|internal)[ \t]+)?nonisolated[ \t]+"
            r"(?:(?:private|internal)[ \t]+)?static[ \t]+func[ \t]+"
            + re.escape(func_name)
            + r"\("
        )
        extracted = extract_declaration(
            checker_text,
            checker_masked,
            pattern,
            f"UpdateChecker.swift nonisolated static func {func_name}(",
            strip_private_header=True,
        )
        checker_methods.append((func_name, extracted))

    can_fallback_block = dict(checker_methods)["canFallbackToFeed"]

    whats_new_entry = extract_declaration(
        whats_new_text, whats_new_masked, r"^[ \t]*struct Entry:", "WhatsNew.swift struct Entry"
    )
    whats_new_matching = extract_declaration(
        whats_new_text,
        whats_new_masked,
        r"^[ \t]*(?:(?:private|internal)[ \t]+)?(?:nonisolated[ \t]+)?(?:(?:private|internal)[ \t]+)?static[ \t]+func[ \t]+matchingEntries\(",
        "WhatsNew.swift matchingEntries(",
        strip_private_header=True,
    )

    auto_update_state = extract_declaration(
        updater_text, updater_masked, r"^[ \t]*enum AutoUpdateState:", "AppUpdater.swift enum AutoUpdateState"
    )
    auto_update_failure = extract_declaration(
        updater_text, updater_masked, r"^[ \t]*enum AutoUpdateFailure:", "AppUpdater.swift enum AutoUpdateFailure"
    )
    updater_channel_changed = extract_declaration(
        updater_text,
        updater_masked,
        r"^[ \t]*(?:(?:private|internal)[ \t]+)?func[ \t]+updateChannelChanged\(",
        "AppUpdater.swift updateChannelChanged(to:)",
        strip_private_header=True,
    )
    updater_prepare_background = extract_declaration(
        updater_text,
        updater_masked,
        r"^[ \t]*(?:(?:private|internal)[ \t]+)?func[ \t]+prepareInBackground\(",
        "AppUpdater.swift prepareInBackground(_:)",
        strip_private_header=True,
    )
    slow_download_policy = extract_declaration(
        updater_text,
        updater_masked,
        r"^[ \t]*struct SlowDownloadPolicy:",
        "AppUpdater.swift struct SlowDownloadPolicy",
    )
    slow_download_error = extract_declaration(
        updater_text,
        updater_masked,
        r"^[ \t]*struct SlowDownloadError:",
        "AppUpdater.swift struct SlowDownloadError",
    )
    slow_download_monitor = extract_declaration(
        updater_text,
        updater_masked,
        r"^[ \t]*struct SlowDownloadMonitor:",
        "AppUpdater.swift struct SlowDownloadMonitor",
    )

    includes_bridge = build_channel_includes_bridge(app_version)
    eligible_bridge = build_is_eligible_update_bridge(app_version)
    fallback_bridge = build_can_fallback_bridge(can_fallback_block)

    methods_source = "\n\n".join(body for _, body in checker_methods)

    updater_harness = (
        "enum AppInfo {\n"
        '    static let allowsAppUpdates = true\n'
        '    static let releaseVersion = "3.1.9"\n'
        '    nonisolated static func releaseVersion(in bundle: Bundle) -> String? { nil }\n'
        "}\n\n"
        "enum CaptureRun {\n"
        "    static let isEnabled = false\n"
        "}\n\n"
        "struct UpdateInstallError: Error {\n"
        "    let message: String\n"
        "    init(_ message: String) { self.message = message }\n"
        "}\n\n"
        f"{auto_update_state}\n\n"
        f"{auto_update_failure}\n\n"
        "@MainActor final class AppUpdaterHarness {\n"
        "    var automaticEnabled = true\n"
        "    var isClearingStorage = false\n"
        "    var handedOff = false\n"
        "    var prepareTask: Task<Void, Never>?\n"
        "    var installTask: Task<Void, Never>?\n"
        "    var installingVersion: String?\n"
        "    var deferredPreparation: AvailableUpdate?\n"
        "    var autoUpdate: AutoUpdateState = .idle\n"
        "    var downloadRequests: [(url: URL, slowTransferPolicy: SlowDownloadPolicy?, continuation: CheckedContinuation<URL, Error>)] = []\n"
        "    var scheduleCalls = 0\n\n"
        "    func scheduleIdleInstall() { scheduleCalls += 1 }\n\n"
        "    func stagedApp(_ version: String) -> URL {\n"
        '        FileManager.default.temporaryDirectory.appending(path: "nonexistent-staged-\\(version)/Tivano.app")\n'
        "    }\n\n"
        "    nonisolated static func verifySignature(of app: URL) throws {}\n\n"
        "    nonisolated static func checksum(of image: URL) async throws -> String {\n"
        '        throw UpdateInstallError("Unused in harness")\n'
        "    }\n\n"
        "    func download(_ url: URL, reportsProgress: Bool, slowTransferPolicy: SlowDownloadPolicy? = nil) async throws -> URL {\n"
        "        try await withCheckedThrowingContinuation { continuation in\n"
        "            downloadRequests.append((url: url, slowTransferPolicy: slowTransferPolicy, continuation: continuation))\n"
        "        }\n"
        "    }\n\n"
        "    func stage(image: URL, expectedVersion: String, background: Bool) async throws -> URL {\n"
        '        throw UpdateInstallError("Unused in harness")\n'
        "    }\n\n"
        f"{updater_channel_changed}\n\n"
        f"{updater_prepare_background}\n"
        "}"
    )

    return "\n\n".join([
        "import Foundation",
        "extension String {\n    var trimmed: String { trimmingCharacters(in: .whitespacesAndNewlines) }\n}",
        "enum Chrome {\n    static func localized(_ key: String) -> String { key }\n}",
        app_version,
        "typealias UpdateChannel = AppVersion.Channel",
        available_update,
        github_release,
        static_feed,
        update_error,
        (
            "enum UpdateChecker {\n"
            '    static let projectURL = URL(string: "https://github.com/elijah7x/tivano")!\n\n'
            f"{methods_source}\n"
            "}"
        ),
        (
            "enum WhatsNew {\n"
            f"{whats_new_entry}\n\n"
            f"{whats_new_matching}\n"
            "}"
        ),
        slow_download_policy,
        slow_download_error,
        slow_download_monitor,
        updater_harness,
        includes_bridge.rstrip(),
        eligible_bridge.rstrip(),
        fallback_bridge.rstrip(),
    ]) + "\n"


MAIN_SWIFT = r'''import Darwin
import Foundation

struct CheckFailure: Error, CustomStringConvertible {
    let description: String
    init(_ message: String) { description = message }
}

func require(_ condition: @autoclosure () throws -> Bool, _ message: String) throws {
    if !(try condition()) { throw CheckFailure(message) }
}

func expectThrows<T>(_ label: String, _ body: () throws -> T) throws {
    do {
        _ = try body()
    } catch let failure as CheckFailure {
        throw failure
    } catch {
        return
    }
    throw CheckFailure("Expected error: \(label)")
}

func parseVersion(_ raw: String) throws -> AppVersion {
    guard let version = AppVersion(raw) else {
        throw CheckFailure("Expected valid AppVersion for \(raw.debugDescription)")
    }
    return version
}

let validHashA = String(repeating: "a", count: 64)
let validHashB = String(repeating: "b", count: 64)
let fixedNow = ISO8601.date(from: "2026-12-01T12:00:00Z")!
let pastDateString = "2026-11-30T12:00:00Z"
let futureDateString = "2026-12-02T12:00:00Z"

func canonicalDownloadURL(tag: String, version: String) -> String {
    "https://github.com/elijah7x/tivano/releases/download/\(tag)/Tivano-\(version).dmg"
}

func mirrorDownloadURL(tag: String, version: String) -> String {
    "https://elijah.ac.cn/tivano/releases/\(tag)/Tivano-\(version).dmg"
}

func makeReleaseJSONObject(
    tag: String,
    prerelease: Bool = false,
    draft: Bool = false,
    publishedAt: String? = pastDateString,
    assetName: String? = nil,
    downloadURL: String? = nil,
    size: Int64? = 42_000_000,
    sha256: String? = nil,
    digest: String? = nil,
    includeAssets: Bool = true,
    body: String = "Release notes"
) -> [String: Any] {
    let version = AppVersion.text(ofTag: tag)
    var dict: [String: Any] = [
        "tag_name": tag,
        "name": "Tivano \(version)",
        "body": body,
        "draft": draft,
        "prerelease": prerelease,
    ]
    if let publishedAt {
        dict["published_at"] = publishedAt
    }
    if includeAssets {
        var asset: [String: Any] = [
            "name": assetName ?? "Tivano-\(version).dmg",
            "browser_download_url": downloadURL ?? canonicalDownloadURL(tag: tag, version: version),
        ]
        if let size { asset["size"] = NSNumber(value: size) }
        if let sha256 { asset["sha256"] = sha256 }
        if let digest { asset["digest"] = digest }
        dict["assets"] = [asset]
    } else {
        dict["assets"] = []
    }
    return dict
}

func decodeRelease(_ object: [String: Any]) throws -> GitHubRelease {
    let data = try JSONSerialization.data(withJSONObject: object)
    return try JSONDecoder().decode(GitHubRelease.self, from: data)
}

func makeFeedData(schemaVersion: Int = 1, releases: [[String: Any]]) throws -> Data {
    let payload: [String: Any] = [
        "schema_version": schemaVersion,
        "releases": releases,
    ]
    return try JSONSerialization.data(withJSONObject: payload)
}

func makeUpdate(
    version: String,
    downloadURL: String? = nil,
    size: Int64? = 42_000_000,
    sha256: String? = nil
) -> AvailableUpdate {
    let tag = "v\(version)"
    let urlString = downloadURL ?? canonicalDownloadURL(tag: tag, version: version)
    return AvailableUpdate(
        version: version,
        tag: tag,
        downloadURL: URL(string: urlString)!,
        size: size,
        sha256: sha256,
        notes: "Notes for \(version)",
        releasedAt: ISO8601.date(from: pastDateString),
        pageURL: UpdateChecker.projectURL.appending(path: "releases/tag/\(tag)")
    )
}

func testAppVersionParsingAndChannelClassification() throws {
    // Stable versions
    let stableCases: [(String, String)] = [
        ("3.0.0", "3.0.0"),
        ("v3.1.9", "3.1.9"),
        ("V3.2", "3.2.0"),
    ]
    for (raw, expectedDescription) in stableCases {
        let parsed = try parseVersion(raw)
        try require(parsed.description == expectedDescription, "expected \(expectedDescription) for \(raw), got \(parsed.description)")
        try require(!parsed.isPrerelease, "\(raw) should not be prerelease")
        try require(parsed.channel == .stable, "\(raw) should classify as .stable, got \(String(describing: parsed.channel))")
    }

    // Preview versions
    for raw in ["3.0.0-preview.1", "3.2.0-Preview.12", "3.2.0-preview"] {
        let parsed = try parseVersion(raw)
        try require(parsed.isPrerelease, "\(raw) should be prerelease")
        try require(parsed.channel == .preview, "\(raw) should classify as .preview, got \(String(describing: parsed.channel))")
    }

    // Beta versions
    for raw in ["3.0.0-beta.1", "3.2.0-beta.2", "3.1.10-beta.5", "3.2.0-BETA.10"] {
        let parsed = try parseVersion(raw)
        try require(parsed.isPrerelease, "\(raw) should be prerelease")
        try require(parsed.channel == .beta, "\(raw) should classify as .beta, got \(String(describing: parsed.channel))")
    }

    // Unrecognized prereleases
    for raw in ["3.2.0-alpha.1", "3.2.0-rc.1", "3.2.0-dev.1"] {
        let parsed = try parseVersion(raw)
        try require(parsed.isPrerelease, "\(raw) should be prerelease")
        try require(parsed.channel == nil, "\(raw) should have nil channel, got \(String(describing: parsed.channel))")
    }

    // Invalid version strings
    for raw in ["", "3.0.0-beta.01", "3.0.0-"] {
        try require(AppVersion(raw) == nil, "expected nil AppVersion for invalid \(raw.debugDescription)")
    }

    // UpdateChannel.resolved(from:)
    try require(UpdateChannel.resolved(from: nil) == .stable, "nil should resolve to .stable")
    try require(UpdateChannel.resolved(from: "") == .stable, "empty string should resolve to .stable")
    try require(UpdateChannel.resolved(from: "   ") == .stable, "whitespace should resolve to .stable")
    try require(UpdateChannel.resolved(from: "unknown") == .stable, "unknown channel should resolve to .stable")
    try require(UpdateChannel.resolved(from: "alpha") == .stable, "alpha should resolve to .stable")
    try require(UpdateChannel.resolved(from: "nightly") == .stable, "nightly should resolve to .stable")
    try require(UpdateChannel.resolved(from: "stable") == .stable, "stable should resolve to .stable")
    try require(UpdateChannel.resolved(from: "preview") == .preview, "preview should resolve to .preview")
    try require(UpdateChannel.resolved(from: "beta") == .beta, "beta should resolve to .beta")

    print("PASS (a) AppVersion parsing, channel classification, and UpdateChannel.resolved(from:)")
}

func testSemVerOrderingAcrossChannels() throws {
    let rawOrder = [
        "3.0.0-beta.1",
        "3.0.0-beta.2",
        "3.0.0-beta.10",
        "3.0.0-preview.1",
        "3.0.0-preview.2",
        "3.0.0-preview.10",
        "3.0.0",
        "3.1.10-beta.5",
        "3.2.0-beta.1",
        "3.2.0-beta.2",
        "3.2.0-preview.1",
        "3.2.0",
    ]
    let parsed = try rawOrder.map(parseVersion)
    for i in 0..<parsed.count {
        try require(!(parsed[i] < parsed[i]), "irreflexivity failed for \(rawOrder[i])")
        for j in (i + 1)..<parsed.count {
            try require(parsed[i] < parsed[j], "expected \(rawOrder[i]) < \(rawOrder[j])")
            try require(!(parsed[j] < parsed[i]), "expected !(\(rawOrder[j]) < \(rawOrder[i]))")
            try require(parsed[i] != parsed[j], "expected \(rawOrder[i]) != \(rawOrder[j])")
        }
    }
    print("PASS (b) SemVer ordering across channels (\(rawOrder.count) versions)")
}

func testChannelInclusionMatrix() throws {
    let cases: [(UpdateChannel, UpdateChannel, Bool)] = [
        (.stable, .stable, true),
        (.stable, .preview, false),
        (.stable, .beta, false),
        (.preview, .stable, true),
        (.preview, .preview, true),
        (.preview, .beta, false),
        (.beta, .stable, true),
        (.beta, .preview, true),
        (.beta, .beta, true),
    ]
    for (selected, release, expected) in cases {
        let actual = callChannelIncludes(selected, release)
        try require(actual == expected, "expected \(selected).includes(\(release)) == \(expected), got \(actual)")
    }
    print("PASS (c) Channel inclusion matrix (all 9 pairs)")
}

func testEligibilityMatrix() throws {
    func check(_ candidate: String, from current: String, channel: UpdateChannel, expected: Bool, _ note: String) throws {
        let actual = callIsEligibleUpdate(try parseVersion(candidate), from: try parseVersion(current), channel: channel)
        try require(actual == expected, "\(note): expected \(candidate) from \(current) on \(channel) == \(expected), got \(actual)")
    }

    // Beta/Preview catch up to newer Stable
    try check("3.0.0", from: "3.0.0-beta.1", channel: .beta, expected: true, "beta catches up to stable")
    try check("3.0.0", from: "3.0.0-preview.1", channel: .preview, expected: true, "preview catches up to stable")

    // Beta follows newer beta series
    try check("3.2.0-beta.2", from: "3.0.0", channel: .beta, expected: true, "beta advances from stable to newer beta")
    try check("3.2.0-beta.3", from: "3.2.0-beta.2", channel: .beta, expected: true, "beta advances beta.2 -> beta.3")

    // Beta graduation: beta -> preview -> stable
    try check("3.2.0-preview.1", from: "3.2.0-beta.5", channel: .beta, expected: true, "beta graduates to preview")
    try check("3.2.0", from: "3.2.0-preview.1", channel: .beta, expected: true, "beta graduates preview -> stable")

    // Beta experimental branch jumps to newer stable
    try check("3.2.0", from: "3.1.10-beta.5", channel: .beta, expected: true, "beta 3.1.10-beta.5 -> 3.2.0 stable")

    // Preview on 3.1.9
    try check("3.2.0-beta.2", from: "3.1.9", channel: .preview, expected: false, "preview rejects beta")
    try check("3.2.0-preview.1", from: "3.1.9", channel: .preview, expected: true, "preview accepts preview")
    try check("3.2.0", from: "3.1.9", channel: .preview, expected: true, "preview accepts stable")

    // Stable on 3.1.9
    try check("3.2.0-preview.1", from: "3.1.9", channel: .stable, expected: false, "stable rejects preview")
    try check("3.2.0-beta.2", from: "3.1.9", channel: .stable, expected: false, "stable rejects beta")
    try check("3.2.0", from: "3.1.9", channel: .stable, expected: true, "stable accepts stable")

    // No-downgrade switching Beta (3.2.0-beta.2) -> Stable
    try check("3.1.9", from: "3.2.0-beta.2", channel: .stable, expected: false, "switch beta->stable rejects older stable 3.1.9")
    try check("3.2.0-beta.3", from: "3.2.0-beta.2", channel: .stable, expected: false, "switch beta->stable rejects beta.3")
    try check("3.2.0-preview.1", from: "3.2.0-beta.2", channel: .stable, expected: false, "switch beta->stable rejects preview.1")
    try check("3.2.0", from: "3.2.0-beta.2", channel: .stable, expected: true, "switch beta->stable accepts 3.2.0 stable")

    // No-downgrade switching Beta (3.2.0-beta.2) -> Preview
    try check("3.1.9", from: "3.2.0-beta.2", channel: .preview, expected: false, "switch beta->preview rejects older stable 3.1.9")
    try check("3.1.10-preview.1", from: "3.2.0-beta.2", channel: .preview, expected: false, "switch beta->preview rejects older preview")
    try check("3.2.0-beta.3", from: "3.2.0-beta.2", channel: .preview, expected: false, "switch beta->preview rejects beta.3")
    try check("3.2.0-preview.1", from: "3.2.0-beta.2", channel: .preview, expected: true, "switch beta->preview accepts 3.2.0-preview.1")
    try check("3.2.0", from: "3.2.0-beta.2", channel: .preview, expected: true, "switch beta->preview accepts 3.2.0 stable")

    // Equal and older versions rejected across channels
    for channel: UpdateChannel in [.stable, .preview, .beta] {
        try check("3.2.0", from: "3.2.0", channel: channel, expected: false, "equal stable rejected")
        try check("3.1.9", from: "3.2.0", channel: channel, expected: false, "older stable rejected")
        try check("3.2.0-preview.1", from: "3.2.0-preview.1", channel: channel, expected: false, "equal preview rejected")
        try check("3.2.0-beta.2", from: "3.2.0-beta.2", channel: channel, expected: false, "equal beta rejected")
        try check("3.2.0-beta.1", from: "3.2.0-beta.2", channel: channel, expected: false, "older beta rejected")
    }

    // Unknown prereleases rejected on all channels
    for unknown in ["3.2.0-alpha.1", "3.2.0-rc.1", "3.2.0-dev.1"] {
        for channel: UpdateChannel in [.stable, .preview, .beta] {
            try check(unknown, from: "3.1.9", channel: channel, expected: false, "unknown prerelease \(unknown) rejected")
        }
    }

    print("PASS (d) Eligibility matrix (isEligibleUpdate)")
}

func testNewestReleasePools() throws {
    let poisonPills: [GitHubRelease] = try [
        makeReleaseJSONObject(tag: "v9.9.9", prerelease: false, draft: true),
        makeReleaseJSONObject(tag: "v9.9.9", prerelease: false, publishedAt: futureDateString),
        makeReleaseJSONObject(
            tag: "v9.9.9",
            prerelease: false,
            assetName: "Tivano-9.9.9.zip",
            downloadURL: "https://github.com/elijah7x/tivano/releases/download/v9.9.9/Tivano-9.9.9.zip"
        ),
        makeReleaseJSONObject(tag: "v9.9.9", prerelease: false, includeAssets: false),
        makeReleaseJSONObject(tag: "v9.9.9", prerelease: true),
        makeReleaseJSONObject(tag: "v9.9.9-alpha.1", prerelease: true),
    ].map(decodeRelease)

    // Poison pills alone must yield nil on every channel
    for channel: UpdateChannel in [.stable, .preview, .beta] {
        let picked = UpdateChecker.newestRelease(in: poisonPills, channel: channel, now: fixedNow)
        try require(picked == nil, "poison-only pool should yield nil on \(channel), got \(String(describing: picked?.version))")
    }

    // Misflagged beta tag (prerelease: false) must never leak to .stable or .preview,
    // while still classifying as .beta for .beta subscribers.
    let misflaggedBeta = try decodeRelease(makeReleaseJSONObject(tag: "v9.9.9-beta.1", prerelease: false))
    try require(UpdateChecker.newestRelease(in: [misflaggedBeta], channel: .stable, now: fixedNow) == nil, "misflagged beta must not reach .stable")
    try require(UpdateChecker.newestRelease(in: [misflaggedBeta], channel: .preview, now: fixedNow) == nil, "misflagged beta must not reach .preview")
    try require(UpdateChecker.newestRelease(in: [misflaggedBeta], channel: .beta, now: fixedNow)?.version == "9.9.9-beta.1", "misflagged beta classifies as .beta")

    // Pool 1: stable (3.2.0) > preview (3.2.0-preview.1) > beta (3.2.0-beta.2)
    let poolStableTop = poisonPills + (try [
        makeReleaseJSONObject(tag: "v3.2.0-beta.2", prerelease: true),
        makeReleaseJSONObject(tag: "v3.2.0-preview.1", prerelease: true),
        makeReleaseJSONObject(tag: "v3.2.0", prerelease: false),
    ].map(decodeRelease))
    try require(UpdateChecker.newestRelease(in: poolStableTop, channel: .stable, now: fixedNow)?.version == "3.2.0", "pool1 stable")
    try require(UpdateChecker.newestRelease(in: poolStableTop, channel: .preview, now: fixedNow)?.version == "3.2.0", "pool1 preview")
    try require(UpdateChecker.newestRelease(in: poolStableTop, channel: .beta, now: fixedNow)?.version == "3.2.0", "pool1 beta")

    // Pool 2: beta (3.2.0-beta.2) > stable (3.1.9) > preview (3.1.9-preview.1)
    let poolBetaTop = poisonPills + (try [
        makeReleaseJSONObject(tag: "v3.1.9-preview.1", prerelease: true),
        makeReleaseJSONObject(tag: "v3.1.9", prerelease: false),
        makeReleaseJSONObject(tag: "v3.2.0-beta.2", prerelease: true),
    ].map(decodeRelease))
    try require(UpdateChecker.newestRelease(in: poolBetaTop, channel: .stable, now: fixedNow)?.version == "3.1.9", "pool2 stable")
    try require(UpdateChecker.newestRelease(in: poolBetaTop, channel: .preview, now: fixedNow)?.version == "3.1.9", "pool2 preview")
    try require(UpdateChecker.newestRelease(in: poolBetaTop, channel: .beta, now: fixedNow)?.version == "3.2.0-beta.2", "pool2 beta")

    // Pool 3: preview (3.2.0-preview.1) > beta (3.2.0-beta.5) > stable (3.1.9)
    let poolPreviewTop = poisonPills + (try [
        makeReleaseJSONObject(tag: "v3.1.9", prerelease: false),
        makeReleaseJSONObject(tag: "v3.2.0-beta.5", prerelease: true),
        makeReleaseJSONObject(tag: "v3.2.0-preview.1", prerelease: true),
    ].map(decodeRelease))
    try require(UpdateChecker.newestRelease(in: poolPreviewTop, channel: .stable, now: fixedNow)?.version == "3.1.9", "pool3 stable")
    try require(UpdateChecker.newestRelease(in: poolPreviewTop, channel: .preview, now: fixedNow)?.version == "3.2.0-preview.1", "pool3 preview")
    try require(UpdateChecker.newestRelease(in: poolPreviewTop, channel: .beta, now: fixedNow)?.version == "3.2.0-preview.1", "pool3 beta")

    print("PASS (e) UpdateChecker.newestRelease(in:channel:now:) over mixed pools")
}

func testUpdateFromFeed() throws {
    let validStable = try makeFeedData(releases: [
        makeReleaseJSONObject(tag: "v3.2.0", prerelease: false, sha256: validHashA),
    ])
    for channel: UpdateChannel in [.stable, .preview, .beta] {
        let parsed = try UpdateChecker.updateFromFeed(validStable, channel: channel, now: fixedNow)
        try require(parsed.version == "3.2.0", "stable feed version mismatch on \(channel)")
        try require(parsed.sha256 == validHashA, "stable feed sha256 mismatch on \(channel)")
    }

    let validMirrorStable = try makeFeedData(releases: [
        makeReleaseJSONObject(
            tag: "v3.2.0",
            prerelease: false,
            downloadURL: mirrorDownloadURL(tag: "v3.2.0", version: "3.2.0"),
            sha256: validHashA
        ),
    ])
    let mirrorParsed = try UpdateChecker.updateFromFeed(validMirrorStable, channel: .stable, now: fixedNow)
    try require(
        mirrorParsed.downloadURL.absoluteString == mirrorDownloadURL(tag: "v3.2.0", version: "3.2.0"),
        "mirror feed should preserve mirror downloadURL"
    )
    try require(
        mirrorParsed.fallbackDownloadURL?.absoluteString == canonicalDownloadURL(tag: "v3.2.0", version: "3.2.0"),
        "mirror feed should expose canonical fallbackDownloadURL"
    )

    // Prerelease feeds rejected on .stable (and beta feed rejected on .preview)
    let previewFeed = try makeFeedData(releases: [
        makeReleaseJSONObject(tag: "v3.2.0-preview.1", prerelease: true, sha256: validHashA),
    ])
    try expectThrows("preview feed rejected on .stable") {
        try UpdateChecker.updateFromFeed(previewFeed, channel: .stable, now: fixedNow)
    }

    let betaFeed = try makeFeedData(releases: [
        makeReleaseJSONObject(tag: "v3.2.0-beta.2", prerelease: true, sha256: validHashA),
    ])
    try expectThrows("beta feed rejected on .stable") {
        try UpdateChecker.updateFromFeed(betaFeed, channel: .stable, now: fixedNow)
    }
    try expectThrows("beta feed rejected on .preview") {
        try UpdateChecker.updateFromFeed(betaFeed, channel: .preview, now: fixedNow)
    }

    // Invalid schema_version
    for badSchema in [0, 2] {
        let badSchemaData = try makeFeedData(schemaVersion: badSchema, releases: [
            makeReleaseJSONObject(tag: "v3.2.0", prerelease: false, sha256: validHashA),
        ])
        try expectThrows("schema_version \(badSchema)") {
            try UpdateChecker.updateFromFeed(badSchemaData, channel: .stable, now: fixedNow)
        }
    }

    // Bad or missing sha256
    let badHashes: [String?] = [nil, "deadbeef", String(repeating: "g", count: 64)]
    for badHash in badHashes {
        let badHashData = try makeFeedData(releases: [
            makeReleaseJSONObject(tag: "v3.2.0", prerelease: false, sha256: badHash),
        ])
        try expectThrows("bad sha256 \(String(describing: badHash))") {
            try UpdateChecker.updateFromFeed(badHashData, channel: .stable, now: fixedNow)
        }
    }

    // Non-canonical URL
    let badURLData = try makeFeedData(releases: [
        makeReleaseJSONObject(
            tag: "v3.2.0",
            prerelease: false,
            downloadURL: "https://untrusted.example.com/tivano/Tivano-3.2.0.dmg",
            sha256: validHashA
        ),
    ])
    try expectThrows("non-canonical URL") {
        try UpdateChecker.updateFromFeed(badURLData, channel: .stable, now: fixedNow)
    }

    // Future published_at
    let futureData = try makeFeedData(releases: [
        makeReleaseJSONObject(tag: "v3.2.0", prerelease: false, publishedAt: futureDateString, sha256: validHashA),
    ])
    try expectThrows("future published_at") {
        try UpdateChecker.updateFromFeed(futureData, channel: .stable, now: fixedNow)
    }

    // Missing published_at
    let missingDateData = try makeFeedData(releases: [
        makeReleaseJSONObject(tag: "v3.2.0", prerelease: false, publishedAt: nil, sha256: validHashA),
    ])
    try expectThrows("missing published_at") {
        try UpdateChecker.updateFromFeed(missingDateData, channel: .stable, now: fixedNow)
    }

    print("PASS (f) UpdateChecker.updateFromFeed(_:channel:now:)")
}

func testFallbackDownloadURL() throws {
    // GitHub API prereleases (Preview and Beta) carry asset digests, but prereleases are
    // GitHub-only and never mirrored on elijah.ac.cn.
    let betaRelease = try decodeRelease(makeReleaseJSONObject(
        tag: "v3.2.0-beta.2",
        prerelease: true,
        digest: "sha256:\(validHashA)"
    ))
    guard let betaUpdate = UpdateChecker.newestRelease(in: [betaRelease], channel: .beta, now: fixedNow) else {
        throw CheckFailure("expected Beta prerelease from GitHub API")
    }
    try require(betaUpdate.sha256 == validHashA, "beta API release should preserve sha256 digest")
    try require(
        betaUpdate.downloadURL.absoluteString == canonicalDownloadURL(tag: "v3.2.0-beta.2", version: "3.2.0-beta.2"),
        "beta API release should use canonical GitHub URL"
    )
    try require(betaUpdate.fallbackDownloadURL == nil, "prerelease beta on GitHub URL must not fall back to mirror")

    let betaRoundTrip = try JSONDecoder().decode(AvailableUpdate.self, from: try JSONEncoder().encode(betaUpdate))
    try require(betaRoundTrip.fallbackDownloadURL == nil, "persisted prerelease beta must keep nil fallbackDownloadURL")

    let previewRelease = try decodeRelease(makeReleaseJSONObject(
        tag: "v3.2.0-preview.1",
        prerelease: true,
        digest: "sha256:\(validHashA)"
    ))
    guard let previewUpdate = UpdateChecker.newestRelease(in: [previewRelease], channel: .preview, now: fixedNow) else {
        throw CheckFailure("expected Preview prerelease from GitHub API")
    }
    try require(previewUpdate.sha256 == validHashA, "preview API release should preserve sha256 digest")
    try require(previewUpdate.fallbackDownloadURL == nil, "prerelease preview on GitHub URL must not fall back to mirror")

    // Stable releases still swap between GitHub and the elijah.ac.cn mirror in both directions.
    let stableAPIRelease = try decodeRelease(makeReleaseJSONObject(
        tag: "v3.2.0",
        prerelease: false,
        digest: "sha256:\(validHashA)"
    ))
    guard let stableFromAPI = UpdateChecker.newestRelease(in: [stableAPIRelease], channel: .stable, now: fixedNow) else {
        throw CheckFailure("expected Stable release from GitHub API")
    }
    try require(
        stableFromAPI.fallbackDownloadURL?.absoluteString == mirrorDownloadURL(tag: "v3.2.0", version: "3.2.0"),
        "stable GitHub API release should map GitHub URL to mirror"
    )

    let stableCanonicalFeed = try makeFeedData(releases: [
        makeReleaseJSONObject(
            tag: "v3.2.0",
            prerelease: false,
            downloadURL: canonicalDownloadURL(tag: "v3.2.0", version: "3.2.0"),
            sha256: validHashA
        ),
    ])
    let stableFromCanonicalFeed = try UpdateChecker.updateFromFeed(stableCanonicalFeed, channel: .stable, now: fixedNow)
    try require(
        stableFromCanonicalFeed.fallbackDownloadURL?.absoluteString == mirrorDownloadURL(tag: "v3.2.0", version: "3.2.0"),
        "stable feed release on GitHub URL should map to mirror"
    )

    let stableMirrorFeed = try makeFeedData(releases: [
        makeReleaseJSONObject(
            tag: "v3.2.0",
            prerelease: false,
            downloadURL: mirrorDownloadURL(tag: "v3.2.0", version: "3.2.0"),
            sha256: validHashA
        ),
    ])
    let stableFromMirrorFeed = try UpdateChecker.updateFromFeed(stableMirrorFeed, channel: .stable, now: fixedNow)
    try require(
        stableFromMirrorFeed.fallbackDownloadURL?.absoluteString == canonicalDownloadURL(tag: "v3.2.0", version: "3.2.0"),
        "stable feed release on mirror URL should map to GitHub"
    )

    // Legacy persisted Stable cache without an isPrerelease key stays decodable and keeps fallback.
    let encodedStable = try JSONEncoder().encode(stableFromCanonicalFeed)
    guard var legacyJSON = try JSONSerialization.jsonObject(with: encodedStable) as? [String: Any] else {
        throw CheckFailure("expected JSON dictionary for encoded AvailableUpdate")
    }
    legacyJSON.removeValue(forKey: "isPrerelease")
    let legacyData = try JSONSerialization.data(withJSONObject: legacyJSON)
    let legacyDecoded = try JSONDecoder().decode(AvailableUpdate.self, from: legacyData)
    try require(
        legacyDecoded.fallbackDownloadURL?.absoluteString == mirrorDownloadURL(tag: "v3.2.0", version: "3.2.0"),
        "legacy cached Stable update without isPrerelease should decode and retain mirror fallback"
    )

    // Legacy persisted prerelease cache without an isPrerelease key must not fall back to the Stable mirror.
    let cachedBeta = makeUpdate(version: "3.3.0-beta.1", sha256: validHashA)
    let encodedBeta = try JSONEncoder().encode(cachedBeta)
    guard var legacyBetaJSON = try JSONSerialization.jsonObject(with: encodedBeta) as? [String: Any] else {
        throw CheckFailure("expected JSON dictionary for encoded beta AvailableUpdate")
    }
    legacyBetaJSON.removeValue(forKey: "isPrerelease")
    let legacyBetaData = try JSONSerialization.data(withJSONObject: legacyBetaJSON)
    let legacyBetaDecoded = try JSONDecoder().decode(AvailableUpdate.self, from: legacyBetaData)
    try require(
        !legacyBetaDecoded.isPrerelease,
        "legacy cached 3.3.0-beta.1 without isPrerelease should decode with isPrerelease == false"
    )
    try require(
        legacyBetaDecoded.fallbackDownloadURL == nil,
        "legacy cached 3.3.0-beta.1 without isPrerelease must not fall back to Stable mirror"
    )

    // A GitHub release with prerelease: false but a -preview version must not fall back to the Stable mirror.
    let misflaggedPreviewRelease = try decodeRelease(makeReleaseJSONObject(
        tag: "v3.3.0-preview.1",
        prerelease: false,
        digest: "sha256:\(validHashA)"
    ))
    guard let misflaggedPreviewUpdate = UpdateChecker.newestRelease(
        in: [misflaggedPreviewRelease],
        channel: .preview,
        now: fixedNow
    ) else {
        throw CheckFailure("expected misflagged Preview release from GitHub API")
    }
    try require(
        !misflaggedPreviewUpdate.isPrerelease,
        "misflagged preview release should decode with isPrerelease == false"
    )
    try require(
        misflaggedPreviewUpdate.fallbackDownloadURL == nil,
        "preview version with isPrerelease == false must not fall back to Stable mirror"
    )

    // Unparseable version must not fall back to the Stable mirror.
    let unparseableUpdate = makeUpdate(version: "not-a-version", sha256: validHashA)
    try require(
        unparseableUpdate.fallbackDownloadURL == nil,
        "unparseable version must not fall back to Stable mirror"
    )

    // Stable versions with a valid sha256 still fall back in both directions.
    let stableCanonical = makeUpdate(
        version: "3.3.0",
        downloadURL: canonicalDownloadURL(tag: "v3.3.0", version: "3.3.0"),
        sha256: validHashA
    )
    try require(
        stableCanonical.fallbackDownloadURL?.absoluteString == mirrorDownloadURL(tag: "v3.3.0", version: "3.3.0"),
        "stable 3.3.0 on GitHub URL with valid sha256 should fall back to mirror"
    )
    let stableMirror = makeUpdate(
        version: "3.3.0",
        downloadURL: mirrorDownloadURL(tag: "v3.3.0", version: "3.3.0"),
        sha256: validHashA
    )
    try require(
        stableMirror.fallbackDownloadURL?.absoluteString == canonicalDownloadURL(tag: "v3.3.0", version: "3.3.0"),
        "stable 3.3.0 on mirror URL with valid sha256 should fall back to GitHub"
    )

    print("PASS (f2) AvailableUpdate.fallbackDownloadURL (prereleases nil; Stable swaps both ways)")
}

func testPickPreferredUpdate() throws {
    try require(UpdateChecker.pickPreferredUpdate(feed: nil, api: nil) == nil, "nil + nil -> nil")

    let feedSame = makeUpdate(
        version: "3.2.0",
        downloadURL: mirrorDownloadURL(tag: "v3.2.0", version: "3.2.0"),
        sha256: validHashA
    )
    let apiSame = makeUpdate(
        version: "3.2.0",
        downloadURL: canonicalDownloadURL(tag: "v3.2.0", version: "3.2.0"),
        sha256: nil
    )

    try require(UpdateChecker.pickPreferredUpdate(feed: feedSame, api: nil) == feedSame, "feed only")
    try require(UpdateChecker.pickPreferredUpdate(feed: nil, api: apiSame) == apiSame, "api only")

    let preferredEqual = UpdateChecker.pickPreferredUpdate(feed: feedSame, api: apiSame)
    try require(preferredEqual == feedSame, "equal version must prefer feed")
    try require(preferredEqual?.sha256 == validHashA, "equal version must preserve feed sha256")
    try require(
        preferredEqual?.downloadURL.absoluteString == mirrorDownloadURL(tag: "v3.2.0", version: "3.2.0"),
        "equal version must preserve feed mirror URL"
    )

    let olderFeed = makeUpdate(version: "3.1.9", downloadURL: mirrorDownloadURL(tag: "v3.1.9", version: "3.1.9"), sha256: validHashA)
    let newerAPIBeta = makeUpdate(version: "3.2.0-beta.2", sha256: nil)
    let newerAPIPreview = makeUpdate(version: "3.2.0-preview.1", sha256: nil)
    let olderAPI = makeUpdate(version: "3.1.9", sha256: nil)

    try require(UpdateChecker.pickPreferredUpdate(feed: olderFeed, api: newerAPIBeta) == newerAPIBeta, "higher api beta wins")
    try require(UpdateChecker.pickPreferredUpdate(feed: olderFeed, api: newerAPIPreview) == newerAPIPreview, "higher api preview wins")
    try require(UpdateChecker.pickPreferredUpdate(feed: feedSame, api: olderAPI) == feedSame, "higher feed wins")

    print("PASS (g) UpdateChecker.pickPreferredUpdate(feed:api:)")
}

func testCanFallbackToFeed() throws {
    let feed319 = makeUpdate(version: "3.1.9", sha256: validHashA)
    let feed320 = makeUpdate(version: "3.2.0", sha256: validHashA)
    let feed321 = makeUpdate(version: "3.2.1", sha256: validHashA)
    let saved320 = makeUpdate(version: "3.2.0", sha256: validHashA)
    let saved320Beta2 = makeUpdate(version: "3.2.0-beta.2", sha256: nil)
    let saved320Preview1 = makeUpdate(version: "3.2.0-preview.1", sha256: nil)

    // .stable allows fallback when feed >= saved (or saved == nil)
    try require(
        callCanFallbackToFeed(feed319, current: try parseVersion("3.1.9"), saved: nil, channel: .stable),
        ".stable allows up-to-date feed fallback when saved is nil"
    )
    try require(
        callCanFallbackToFeed(feed320, current: try parseVersion("3.1.9"), saved: saved320, channel: .stable),
        ".stable allows fallback when feed == saved"
    )
    try require(
        callCanFallbackToFeed(feed321, current: try parseVersion("3.1.9"), saved: saved320, channel: .stable),
        ".stable allows fallback when feed > saved"
    )
    try require(
        !callCanFallbackToFeed(feed319, current: try parseVersion("3.1.8"), saved: saved320, channel: .stable),
        ".stable refuses fallback when feed < saved"
    )

    // .beta and .preview refuse fallback when feed is not newer than current
    try require(
        !callCanFallbackToFeed(feed319, current: try parseVersion("3.1.9"), saved: nil, channel: .beta),
        ".beta refuses fallback when feed == current"
    )
    try require(
        !callCanFallbackToFeed(feed319, current: try parseVersion("3.2.0-beta.2"), saved: nil, channel: .beta),
        ".beta refuses fallback when feed < current"
    )
    try require(
        !callCanFallbackToFeed(feed319, current: try parseVersion("3.1.9"), saved: nil, channel: .preview),
        ".preview refuses fallback when feed == current"
    )
    try require(
        !callCanFallbackToFeed(feed319, current: try parseVersion("3.2.0-preview.1"), saved: nil, channel: .preview),
        ".preview refuses fallback when feed < current"
    )

    // .beta and .preview allow fallback when feed carries a newer Stable release
    try require(
        callCanFallbackToFeed(feed319, current: try parseVersion("3.0.0-beta.1"), saved: nil, channel: .beta),
        ".beta allows fallback when feed carries newer Stable (3.1.9 over 3.0.0-beta.1)"
    )
    try require(
        callCanFallbackToFeed(feed319, current: try parseVersion("3.0.0-preview.1"), saved: nil, channel: .preview),
        ".preview allows fallback when feed carries newer Stable (3.1.9 over 3.0.0-preview.1)"
    )

    // Refuses fallback when feed < saved even if feed > current
    try require(
        !callCanFallbackToFeed(feed319, current: try parseVersion("3.0.0-beta.1"), saved: saved320Beta2, channel: .beta),
        ".beta refuses fallback when feed < saved"
    )
    try require(
        !callCanFallbackToFeed(feed319, current: try parseVersion("3.0.0-preview.1"), saved: saved320Preview1, channel: .preview),
        ".preview refuses fallback when feed < saved"
    )

    print("PASS (h) UpdateChecker.canFallbackToFeed(_:current:saved:channel:)")
}

func testReconcile() throws {
    let saved320 = makeUpdate(
        version: "3.2.0",
        downloadURL: mirrorDownloadURL(tag: "v3.2.0", version: "3.2.0"),
        sha256: validHashA
    )
    let saved320Beta2 = makeUpdate(version: "3.2.0-beta.2", sha256: validHashA)
    let found319 = makeUpdate(version: "3.1.9", sha256: validHashA)
    let found320NoHash = makeUpdate(version: "3.2.0", sha256: nil)
    let found320ConflictingHash = makeUpdate(version: "3.2.0", sha256: validHashB)
    let found320MatchingHash = makeUpdate(version: "3.2.0", sha256: validHashA)
    let found321 = makeUpdate(version: "3.2.1", sha256: validHashB)

    // Rejects downgrade on same channel
    try expectThrows("reconcile rejects stable downgrade") {
        try UpdateChecker.reconcile(found319, with: saved320)
    }
    try expectThrows("reconcile rejects beta downgrade") {
        try UpdateChecker.reconcile(found319, with: saved320Beta2)
    }

    // Preserves saved sha256 when API lacks it
    let preserved = try UpdateChecker.reconcile(found320NoHash, with: saved320)
    try require(preserved == saved320, "reconcile should preserve saved update when API lacks sha256")
    try require(preserved.sha256 == validHashA, "reconcile should preserve saved sha256")

    // Rejects conflicting sha256
    try expectThrows("reconcile rejects conflicting sha256") {
        try UpdateChecker.reconcile(found320ConflictingHash, with: saved320)
    }

    // Accepts matching sha256 and newer version
    let matched = try UpdateChecker.reconcile(found320MatchingHash, with: saved320)
    try require(matched.version == "3.2.0" && matched.sha256 == validHashA, "reconcile accepts matching sha256")
    let upgraded = try UpdateChecker.reconcile(found321, with: saved320)
    try require(upgraded == found321, "reconcile accepts newer version")

    // Succeeds after channel-switch clears saved (nil)
    let afterSwitch = try UpdateChecker.reconcile(found319, with: nil)
    try require(afterSwitch == found319, "reconcile succeeds when saved is nil after channel switch")

    print("PASS (i) UpdateChecker.reconcile(_:with:)")
}

func expectInvalidFeed(_ label: String, _ body: () throws -> AvailableUpdate?) throws {
    do {
        _ = try body()
    } catch UpdateError.invalidFeed {
        return
    } catch let failure as CheckFailure {
        throw failure
    } catch {
        throw CheckFailure("Expected UpdateError.invalidFeed for \(label), got \(error)")
    }
    throw CheckFailure("Expected UpdateError.invalidFeed for \(label)")
}

func testSelectBestFeedCandidate() throws {
    let emptyResult = try UpdateChecker.selectBestFeedCandidate(from: [])
    try require(emptyResult == nil, "empty candidates should select nil")

    let mirror320 = makeUpdate(
        version: "3.2.0",
        downloadURL: mirrorDownloadURL(tag: "v3.2.0", version: "3.2.0"),
        sha256: validHashA
    )
    let gitHub320 = makeUpdate(
        version: "3.2.0",
        downloadURL: canonicalDownloadURL(tag: "v3.2.0", version: "3.2.0"),
        sha256: validHashA
    )

    let mirrorFirst = try UpdateChecker.selectBestFeedCandidate(from: [mirror320, gitHub320])
    try require(
        mirrorFirst?.downloadURL.absoluteString == canonicalDownloadURL(tag: "v3.2.0", version: "3.2.0"),
        "same version with mirror first should select GitHub downloadURL"
    )

    let githubFirst = try UpdateChecker.selectBestFeedCandidate(from: [gitHub320, mirror320])
    try require(
        githubFirst?.downloadURL.absoluteString == canonicalDownloadURL(tag: "v3.2.0", version: "3.2.0"),
        "same version with GitHub first should select GitHub downloadURL"
    )

    let mirrorOnly = try UpdateChecker.selectBestFeedCandidate(from: [mirror320])
    try require(
        mirrorOnly?.downloadURL.absoluteString == mirrorDownloadURL(tag: "v3.2.0", version: "3.2.0"),
        "same version with only mirror should select mirror"
    )

    let mirror321 = makeUpdate(
        version: "3.2.1",
        downloadURL: mirrorDownloadURL(tag: "v3.2.1", version: "3.2.1"),
        sha256: validHashA
    )
    let gitHub319 = makeUpdate(
        version: "3.1.9",
        downloadURL: canonicalDownloadURL(tag: "v3.1.9", version: "3.1.9"),
        sha256: validHashA
    )
    let newerMirror = try UpdateChecker.selectBestFeedCandidate(from: [mirror321, gitHub319])
    try require(newerMirror?.version == "3.2.1", "newer version on mirror should beat older version on GitHub")
    try require(
        newerMirror?.downloadURL.absoluteString == mirrorDownloadURL(tag: "v3.2.1", version: "3.2.1"),
        "newer mirror selection should keep mirror downloadURL"
    )

    let mirror319 = makeUpdate(
        version: "3.1.9",
        downloadURL: mirrorDownloadURL(tag: "v3.1.9", version: "3.1.9"),
        sha256: validHashA
    )
    let newerGitHub = try UpdateChecker.selectBestFeedCandidate(from: [mirror319, gitHub320])
    try require(newerGitHub?.version == "3.2.0", "newer version on GitHub should beat older version on mirror")
    try require(
        newerGitHub?.downloadURL.absoluteString == canonicalDownloadURL(tag: "v3.2.0", version: "3.2.0"),
        "newer GitHub selection should keep GitHub downloadURL"
    )

    let conflictingHashMirror = makeUpdate(
        version: "3.2.0",
        downloadURL: mirrorDownloadURL(tag: "v3.2.0", version: "3.2.0"),
        sha256: validHashA
    )
    let conflictingHashGitHub = makeUpdate(
        version: "3.2.0",
        downloadURL: canonicalDownloadURL(tag: "v3.2.0", version: "3.2.0"),
        sha256: validHashB
    )
    try expectInvalidFeed("conflicting sha256 between mirror and GitHub") {
        try UpdateChecker.selectBestFeedCandidate(from: [conflictingHashMirror, conflictingHashGitHub])
    }

    let conflictingSizeMirror = makeUpdate(
        version: "3.2.0",
        downloadURL: mirrorDownloadURL(tag: "v3.2.0", version: "3.2.0"),
        size: 42_000_000,
        sha256: validHashA
    )
    let conflictingSizeGitHub = makeUpdate(
        version: "3.2.0",
        downloadURL: canonicalDownloadURL(tag: "v3.2.0", version: "3.2.0"),
        size: 42_000_001,
        sha256: validHashA
    )
    try expectInvalidFeed("conflicting size between mirror and GitHub") {
        try UpdateChecker.selectBestFeedCandidate(from: [conflictingSizeGitHub, conflictingSizeMirror])
    }

    print("PASS (l) UpdateChecker.selectBestFeedCandidate(from:)")
}

func testSlowDownloadMonitor() throws {
    let kib: Int64 = 1024
    let mib: Int64 = 1024 * 1024
    let defaultPolicy = SlowDownloadPolicy.fallbackDefault

    // (a) totalBytesWritten == 0 never starts the grace timer or aborts.
    var zeroMonitor = SlowDownloadMonitor(policy: defaultPolicy)
    let expected36MiB = 36 * mib
    for now in [0.0, 10.0, 100.0] {
        let abort = zeroMonitor.shouldAbortForSlowTransfer(
            totalBytesWritten: 0,
            totalBytesExpectedToWrite: expected36MiB,
            now: now
        )
        try require(!abort, "totalBytesWritten == 0 must not abort at t=\(now)")
    }
    let firstRealByte = zeroMonitor.shouldAbortForSlowTransfer(
        totalBytesWritten: 1,
        totalBytesExpectedToWrite: expected36MiB,
        now: 100.0
    )
    try require(!firstRealByte, "first nonzero byte must not abort")
    let stillInGrace = zeroMonitor.shouldAbortForSlowTransfer(
        totalBytesWritten: 40 * kib,
        totalBytesExpectedToWrite: expected36MiB,
        now: 104.0
    )
    try require(!stillInGrace, "zero-byte samples must not have started the grace timer")

    // (b) Within the 5s grace period even 10 KiB/s returns false.
    var graceMonitor = SlowDownloadMonitor(policy: defaultPolicy)
    _ = graceMonitor.shouldAbortForSlowTransfer(
        totalBytesWritten: 1,
        totalBytesExpectedToWrite: expected36MiB,
        now: 0.0
    )
    let withinGrace = graceMonitor.shouldAbortForSlowTransfer(
        totalBytesWritten: 40 * kib,
        totalBytesExpectedToWrite: expected36MiB,
        now: 4.0
    )
    try require(!withinGrace, "within 5s grace period even 10 KiB/s should return false")

    // (c) After the grace period, 100 KiB/s average with 30 MiB remaining returns true.
    var slowMonitor = SlowDownloadMonitor(policy: defaultPolicy)
    _ = slowMonitor.shouldAbortForSlowTransfer(
        totalBytesWritten: 1,
        totalBytesExpectedToWrite: expected36MiB,
        now: 0.0
    )
    let slowTotal = 100 * kib * 10
    let slowAbort = slowMonitor.shouldAbortForSlowTransfer(
        totalBytesWritten: slowTotal,
        totalBytesExpectedToWrite: slowTotal + 30 * mib,
        now: 10.0
    )
    try require(slowAbort, "100 KiB/s average after grace with 30 MiB remaining should return true")

    // (d) After the grace period, 300 KiB/s average returns false.
    var fastMonitor = SlowDownloadMonitor(policy: defaultPolicy)
    _ = fastMonitor.shouldAbortForSlowTransfer(
        totalBytesWritten: 1,
        totalBytesExpectedToWrite: expected36MiB,
        now: 0.0
    )
    let fastTotal = 300 * kib * 10
    let fastAbort = fastMonitor.shouldAbortForSlowTransfer(
        totalBytesWritten: fastTotal,
        totalBytesExpectedToWrite: fastTotal + 30 * mib,
        now: 10.0
    )
    try require(!fastAbort, "300 KiB/s average after grace should return false")

    // (e) Fast burst then stalled trickle: 2 MiB in 1s, ~215 KiB/s average at t=10s, 30 MiB remaining.
    var burstMonitor = SlowDownloadMonitor(policy: defaultPolicy)
    _ = burstMonitor.shouldAbortForSlowTransfer(
        totalBytesWritten: 1,
        totalBytesExpectedToWrite: expected36MiB,
        now: 0.0
    )
    _ = burstMonitor.shouldAbortForSlowTransfer(
        totalBytesWritten: 2 * mib,
        totalBytesExpectedToWrite: expected36MiB,
        now: 1.0
    )
    let trickleTotal = 2 * mib + 102 * kib
    let trickleAbort = burstMonitor.shouldAbortForSlowTransfer(
        totalBytesWritten: trickleTotal,
        totalBytesExpectedToWrite: trickleTotal + 30 * mib,
        now: 10.0
    )
    try require(trickleAbort, "fast burst followed by trickle averaging ~215 KiB/s should return true")

    // (f) Slow speed after grace is ignored while remaining bytes are below 2 MiB.
    var nearEndMonitor = SlowDownloadMonitor(policy: defaultPolicy)
    _ = nearEndMonitor.shouldAbortForSlowTransfer(
        totalBytesWritten: 1,
        totalBytesExpectedToWrite: 36 * mib,
        now: 0.0
    )
    let nearEndTotal = 35 * mib
    let nearEndNow = Double(nearEndTotal) / Double(100 * kib)
    let nearEndAbort = nearEndMonitor.shouldAbortForSlowTransfer(
        totalBytesWritten: nearEndTotal,
        totalBytesExpectedToWrite: 36 * mib,
        now: nearEndNow
    )
    try require(!nearEndAbort, "remaining bytes below 2 MiB should return false even at 100 KiB/s")

    // (g) Unknown expected size (<= 0) with slow speed after grace returns true.
    for unknownExpected in [Int64(0), Int64(-1)] {
        var unknownMonitor = SlowDownloadMonitor(policy: defaultPolicy)
        _ = unknownMonitor.shouldAbortForSlowTransfer(
            totalBytesWritten: 1,
            totalBytesExpectedToWrite: unknownExpected,
            now: 0.0
        )
        let unknownAbort = unknownMonitor.shouldAbortForSlowTransfer(
            totalBytesWritten: 100 * kib * 10,
            totalBytesExpectedToWrite: unknownExpected,
            now: 10.0
        )
        try require(
            unknownAbort,
            "unknown expected size \(unknownExpected) with slow speed after grace should return true"
        )
    }

    // (h) Large initial callback bytes are excluded from the numerator after the clock starts.
    var bufferedMonitor = SlowDownloadMonitor(policy: defaultPolicy)
    let firstBuffered = bufferedMonitor.shouldAbortForSlowTransfer(
        totalBytesWritten: 1 * mib,
        totalBytesExpectedToWrite: expected36MiB,
        now: 0.0
    )
    try require(!firstBuffered, "first callback with 1 MiB should only record baseline")
    let afterBufferedSlow = bufferedMonitor.shouldAbortForSlowTransfer(
        totalBytesWritten: 1 * mib + 500 * kib,
        totalBytesExpectedToWrite: expected36MiB,
        now: 5.0
    )
    try require(afterBufferedSlow, "100 KiB/s after 1 MiB initial callback must abort at 5s")

    print("PASS (m) SlowDownloadMonitor.shouldAbortForSlowTransfer")
}

func testWhatsNewMatchingEntries() throws {
    func entry(_ version: String) throws -> WhatsNew.Entry {
        WhatsNew.Entry(versionText: version, version: try parseVersion(version), body: "### New features\n- Item \(version)")
    }

    // Deliberately unsorted to verify descending SemVer sort as well as channel filtering
    let entries: [WhatsNew.Entry] = try [
        "3.1.10-beta.5",
        "3.2.0",
        "3.1.9",
        "3.2.0-beta.2",
        "3.1.10",
        "3.2.0-preview.1",
        "3.1.10-preview.1",
        "3.2.0-beta.1",
    ].map(entry)

    let prev319 = try parseVersion("3.1.9")

    // .stable (3.2.0): only stable entries in (3.1.9, 3.2.0]
    let stableMatched = WhatsNew.matchingEntries(from: entries, current: try parseVersion("3.2.0"), previous: prev319)
    try require(
        stableMatched.map(\.versionText) == ["3.2.0", "3.1.10"],
        "expected stable What's New [3.2.0, 3.1.10], got \(stableMatched.map(\.versionText))"
    )

    // .preview (3.2.0-preview.1): preview + stable entries in (3.1.9, 3.2.0-preview.1], excluding beta & future stable
    let previewMatched = WhatsNew.matchingEntries(from: entries, current: try parseVersion("3.2.0-preview.1"), previous: prev319)
    try require(
        previewMatched.map(\.versionText) == ["3.2.0-preview.1", "3.1.10", "3.1.10-preview.1"],
        "expected preview What's New [3.2.0-preview.1, 3.1.10, 3.1.10-preview.1], got \(previewMatched.map(\.versionText))"
    )

    // .beta (3.2.0-beta.2): beta + preview + stable entries in (3.1.9, 3.2.0-beta.2]
    let betaMatched = WhatsNew.matchingEntries(from: entries, current: try parseVersion("3.2.0-beta.2"), previous: prev319)
    try require(
        betaMatched.map(\.versionText) == ["3.2.0-beta.2", "3.2.0-beta.1", "3.1.10", "3.1.10-preview.1", "3.1.10-beta.5"],
        "expected beta What's New [3.2.0-beta.2, 3.2.0-beta.1, 3.1.10, 3.1.10-preview.1, 3.1.10-beta.5], got \(betaMatched.map(\.versionText))"
    )

    // Graduation transitions
    let betaToPreview = WhatsNew.matchingEntries(
        from: entries,
        current: try parseVersion("3.2.0-preview.1"),
        previous: try parseVersion("3.2.0-beta.2")
    )
    try require(
        betaToPreview.map(\.versionText) == ["3.2.0-preview.1"],
        "expected beta->preview graduation [3.2.0-preview.1], got \(betaToPreview.map(\.versionText))"
    )
    let previewToStable = WhatsNew.matchingEntries(
        from: entries,
        current: try parseVersion("3.2.0"),
        previous: try parseVersion("3.2.0-preview.1")
    )
    try require(
        previewToStable.map(\.versionText) == ["3.2.0"],
        "expected preview->stable graduation [3.2.0], got \(previewToStable.map(\.versionText))"
    )

    // Without previous version, only current version's own section is returned
    for currentRaw in ["3.2.0", "3.2.0-preview.1", "3.2.0-beta.2"] {
        let single = WhatsNew.matchingEntries(from: entries, current: try parseVersion(currentRaw), previous: nil)
        try require(single.map(\.versionText) == [currentRaw], "nil previous for \(currentRaw) got \(single.map(\.versionText))")
    }
    let missingCurrent = WhatsNew.matchingEntries(from: entries, current: try parseVersion("3.2.1"), previous: nil)
    try require(missingCurrent.isEmpty, "nil previous for absent version should return empty")

    print("PASS (j) WhatsNew.matchingEntries(from:current:previous:)")
}

@MainActor
func waitForCondition(_ condition: @MainActor () -> Bool, _ label: String) async throws {
    for _ in 0..<200 {
        if condition() { return }
        await Task.yield()
    }
    throw CheckFailure("Timed out waiting for \(label)")
}

@MainActor
func testUpdaterChannelTransitions() async throws {
    let defaults = UserDefaults.standard
    defer { defaults.removeObject(forKey: UpdateChannel.defaultsKey) }

    // 1. Switching Beta -> Stable cancels an in-flight manual Beta installTask.
    let manualUpdater = AppUpdaterHarness()
    defaults.set(UpdateChannel.beta.rawValue, forKey: UpdateChannel.defaultsKey)
    manualUpdater.installingVersion = "3.2.0-beta.2"
    let manualTask = Task<Void, Never> {
        try? await Task.sleep(for: .seconds(60))
    }
    manualUpdater.installTask = manualTask
    manualUpdater.updateChannelChanged(to: .beta)
    try require(!manualTask.isCancelled, "staying on .beta must not cancel manual beta install")
    defaults.set(UpdateChannel.stable.rawValue, forKey: UpdateChannel.defaultsKey)
    manualUpdater.updateChannelChanged(to: .stable)
    try require(manualTask.isCancelled, "switching to .stable must cancel manual beta installTask")
    await manualTask.value

    // 2. Switching Beta -> Preview while Beta prepareTask is still cancelling queues the
    //    new Preview release and starts preparing it once the cancelled task finishes.
    let switchUpdater = AppUpdaterHarness()
    defaults.set(UpdateChannel.beta.rawValue, forKey: UpdateChannel.defaultsKey)
    let betaRelease = makeUpdate(version: "3.2.0-beta.2", sha256: nil)
    let previewRelease = makeUpdate(version: "3.2.0-preview.1", sha256: nil)
    switchUpdater.prepareInBackground(betaRelease)
    try await waitForCondition({ switchUpdater.downloadRequests.count == 1 }, "beta download start")
    try require(switchUpdater.autoUpdate == .downloading(version: "3.2.0-beta.2"), "expected beta downloading")

    defaults.set(UpdateChannel.preview.rawValue, forKey: UpdateChannel.defaultsKey)
    switchUpdater.updateChannelChanged(to: .preview)
    try require(switchUpdater.prepareTask?.isCancelled == true, "beta prepareTask should be cancelled on switch to .preview")
    try require(switchUpdater.autoUpdate == .idle, "beta autoUpdate should reset to .idle")

    // New Preview release arrives while cancelled Beta prepareTask is still suspended.
    switchUpdater.prepareInBackground(previewRelease)
    try require(switchUpdater.deferredPreparation == previewRelease, "preview release must queue while old prepareTask unwinds")

    // Unblock the cancelled Beta download; defer must automatically launch Preview preparation.
    switchUpdater.downloadRequests[0].continuation.resume(throwing: CancellationError())
    try await waitForCondition({ switchUpdater.downloadRequests.count == 2 }, "queued preview download start")
    try require(switchUpdater.autoUpdate == .downloading(version: "3.2.0-preview.1"), "queued preview should start downloading automatically")
    try require(switchUpdater.deferredPreparation == nil, "deferredPreparation should clear once launched")
    switchUpdater.prepareTask?.cancel()
    switchUpdater.downloadRequests[1].continuation.resume(throwing: CancellationError())
    await switchUpdater.prepareTask?.value

    // 3. Switching Stable -> Beta while Stable 3.2.0 is downloading and finding newer
    //    3.2.1-beta.1 cancels 3.2.0, queues 3.2.1-beta.1, and starts it on unwind.
    let upgradeUpdater = AppUpdaterHarness()
    defaults.set(UpdateChannel.stable.rawValue, forKey: UpdateChannel.defaultsKey)
    let stable320 = makeUpdate(version: "3.2.0", sha256: nil)
    let beta321 = makeUpdate(version: "3.2.1-beta.1", sha256: nil)
    upgradeUpdater.prepareInBackground(stable320)
    try await waitForCondition({ upgradeUpdater.downloadRequests.count == 1 }, "stable 3.2.0 download start")

    defaults.set(UpdateChannel.beta.rawValue, forKey: UpdateChannel.defaultsKey)
    upgradeUpdater.updateChannelChanged(to: .beta)
    try require(upgradeUpdater.prepareTask?.isCancelled == false, "eligible 3.2.0 should stay running until newer beta arrives")

    upgradeUpdater.prepareInBackground(beta321)
    try require(upgradeUpdater.prepareTask?.isCancelled == true, "older 3.2.0 prepareTask should cancel for newer 3.2.1-beta.1")
    try require(upgradeUpdater.deferredPreparation == beta321, "newer 3.2.1-beta.1 must queue while 3.2.0 unwinds")

    upgradeUpdater.downloadRequests[0].continuation.resume(throwing: CancellationError())
    try await waitForCondition({ upgradeUpdater.downloadRequests.count == 2 }, "queued 3.2.1-beta.1 download start")
    try require(upgradeUpdater.autoUpdate == .downloading(version: "3.2.1-beta.1"), "3.2.1-beta.1 should take over downloading")
    upgradeUpdater.prepareTask?.cancel()
    upgradeUpdater.downloadRequests[1].continuation.resume(throwing: CancellationError())
    await upgradeUpdater.prepareTask?.value

    print("PASS (k) AppUpdater channel transitions (manual cancel + background preparation handoff)")
}

@MainActor
func testPrepareInBackgroundSlowFallback() async throws {
    let defaults = UserDefaults.standard
    defer { defaults.removeObject(forKey: UpdateChannel.defaultsKey) }

    // (a) Stable release with sha256 has fallbackDownloadURL: primary uses fallbackDefault,
    //     then SlowDownloadError triggers retry of fallbackDownloadURL without a slow policy.
    defaults.set(UpdateChannel.stable.rawValue, forKey: UpdateChannel.defaultsKey)
    let fallbackUpdater = AppUpdaterHarness()
    let stableRelease = makeUpdate(version: "3.2.0", sha256: validHashA)
    guard let fallbackURL = stableRelease.fallbackDownloadURL else {
        throw CheckFailure("expected stable release with sha256 to expose fallbackDownloadURL")
    }
    fallbackUpdater.prepareInBackground(stableRelease)
    try await waitForCondition({ fallbackUpdater.downloadRequests.count == 1 }, "primary stable download start")
    try require(
        fallbackUpdater.downloadRequests[0].url == stableRelease.downloadURL,
        "primary download should target release.downloadURL"
    )
    try require(
        fallbackUpdater.downloadRequests[0].slowTransferPolicy == SlowDownloadPolicy.fallbackDefault,
        "stable primary download with fallback should use .fallbackDefault"
    )
    fallbackUpdater.downloadRequests[0].continuation.resume(throwing: SlowDownloadError())
    try await waitForCondition({ fallbackUpdater.downloadRequests.count == 2 }, "fallback download start")
    try require(
        fallbackUpdater.downloadRequests[1].url == fallbackURL,
        "fallback download should target fallbackDownloadURL"
    )
    try require(
        fallbackUpdater.downloadRequests[1].slowTransferPolicy == nil,
        "fallback download should not use a slow-transfer policy"
    )
    fallbackUpdater.prepareTask?.cancel()
    fallbackUpdater.downloadRequests[1].continuation.resume(throwing: CancellationError())
    await fallbackUpdater.prepareTask?.value

    // (b) Releases without fallbackDownloadURL start primary with slowTransferPolicy == nil.
    let noHashUpdater = AppUpdaterHarness()
    let noHashRelease = makeUpdate(version: "3.2.0", sha256: nil)
    try require(noHashRelease.fallbackDownloadURL == nil, "stable release without sha256 must not expose fallbackDownloadURL")
    noHashUpdater.prepareInBackground(noHashRelease)
    try await waitForCondition({ noHashUpdater.downloadRequests.count == 1 }, "no-sha stable download start")
    try require(
        noHashUpdater.downloadRequests[0].slowTransferPolicy == nil,
        "release without fallbackDownloadURL should start primary with nil slow policy"
    )
    noHashUpdater.prepareTask?.cancel()
    noHashUpdater.downloadRequests[0].continuation.resume(throwing: CancellationError())
    await noHashUpdater.prepareTask?.value

    defaults.set(UpdateChannel.beta.rawValue, forKey: UpdateChannel.defaultsKey)
    let betaUpdater = AppUpdaterHarness()
    let betaRelease = makeUpdate(version: "3.2.0-beta.2", sha256: validHashA)
    try require(betaRelease.fallbackDownloadURL == nil, "beta release must not expose fallbackDownloadURL")
    betaUpdater.prepareInBackground(betaRelease)
    try await waitForCondition({ betaUpdater.downloadRequests.count == 1 }, "beta download start")
    try require(
        betaUpdater.downloadRequests[0].slowTransferPolicy == nil,
        "beta release should start primary with nil slow policy"
    )
    betaUpdater.prepareTask?.cancel()
    betaUpdater.downloadRequests[0].continuation.resume(throwing: CancellationError())
    await betaUpdater.prepareTask?.value

    // (c) CancellationError on primary does not trigger fallback.
    defaults.set(UpdateChannel.stable.rawValue, forKey: UpdateChannel.defaultsKey)
    let cancelUpdater = AppUpdaterHarness()
    let cancelRelease = makeUpdate(version: "3.2.0", sha256: validHashA)
    cancelUpdater.prepareInBackground(cancelRelease)
    try await waitForCondition({ cancelUpdater.downloadRequests.count == 1 }, "cancellation primary download start")
    cancelUpdater.downloadRequests[0].continuation.resume(throwing: CancellationError())
    for _ in 0..<200 {
        if cancelUpdater.downloadRequests.count != 1 || cancelUpdater.prepareTask == nil { break }
        await Task.yield()
    }
    if cancelUpdater.downloadRequests.count > 1 {
        cancelUpdater.prepareTask?.cancel()
        cancelUpdater.downloadRequests[1].continuation.resume(throwing: CancellationError())
        await cancelUpdater.prepareTask?.value
        throw CheckFailure("CancellationError on primary download must not trigger fallback")
    }
    try require(cancelUpdater.prepareTask == nil, "CancellationError should finish background preparation")
    try require(cancelUpdater.autoUpdate == .idle, "CancellationError should reset autoUpdate to .idle")

    print("PASS (n) AppUpdater.prepareInBackground slow-transfer fallback")
}

do {
    try testAppVersionParsingAndChannelClassification()
    try testSemVerOrderingAcrossChannels()
    try testChannelInclusionMatrix()
    try testEligibilityMatrix()
    try testNewestReleasePools()
    try testUpdateFromFeed()
    try testFallbackDownloadURL()
    try testPickPreferredUpdate()
    try testCanFallbackToFeed()
    try testReconcile()
    try testWhatsNewMatchingEntries()
    try testSelectBestFeedCandidate()
    try testSlowDownloadMonitor()
    try await testUpdaterChannelTransitions()
    try await testPrepareInBackgroundSlowFallback()
    print("OK: update channel checks passed")
} catch {
    fputs("FAIL: \(error)\n", stderr)
    exit(1)
}
'''


def main() -> int:
    if sys.flags.optimize:
        fail("run without -O or PYTHONOPTIMIZE; assertions must remain enabled")
    if sys.platform != "darwin":
        fail("requires macOS and xcrun")

    run_python_static_checks()
    extracted_swift = build_extracted_swift()

    if not ISO8601_SOURCE.is_file():
        fail(f"missing required source file: {ISO8601_SOURCE.relative_to(ROOT)}")

    try:
        swiftc = subprocess.check_output(["xcrun", "--find", "swiftc"], text=True, timeout=30).strip()
        sdk = subprocess.check_output(["xcrun", "--sdk", "macosx", "--show-sdk-path"], text=True, timeout=30).strip()
    except (OSError, subprocess.SubprocessError) as error:
        fail(f"could not locate swiftc / macOS SDK via xcrun: {error}")

    with tempfile.TemporaryDirectory(prefix="tivano-update-channel-checks-") as temp:
        directory = Path(temp)
        extracted_path = directory / "Extracted.swift"
        main_path = directory / "main.swift"
        binary = directory / "update-channel-checks"
        module_cache = directory / "ModuleCache"

        extracted_path.write_text(extracted_swift, encoding="utf-8")
        main_path.write_text(MAIN_SWIFT, encoding="utf-8")

        env = {
            "PATH": "/usr/bin:/bin:/usr/sbin:/sbin",
            "HOME": str(directory),
            "TMPDIR": str(directory) + "/",
            "CLANG_MODULE_CACHE_PATH": str(module_cache),
            "SWIFT_MODULECACHE_PATH": str(module_cache),
        }
        if "DEVELOPER_DIR" in os.environ:
            env["DEVELOPER_DIR"] = os.environ["DEVELOPER_DIR"]

        compile_cmd = [
            swiftc,
            "-swift-version", "6",
            "-sdk", sdk,
            "-j", "4",
            "-module-cache-path", str(module_cache),
            str(ISO8601_SOURCE),
            str(extracted_path),
            str(main_path),
            "-o", str(binary),
        ]
        compiled = subprocess.run(compile_cmd, cwd=directory, env=env, capture_output=True, text=True, timeout=120)
        if compiled.returncode != 0:
            detail = (compiled.stderr or compiled.stdout).strip()
            fail(f"swiftc failed (exit {compiled.returncode}):\n{detail}")

        run = subprocess.run([str(binary)], cwd=directory, env=env, capture_output=True, text=True, timeout=60)
        if run.stdout:
            print(run.stdout, end="")
        if run.stderr:
            print(run.stderr, end="", file=sys.stderr)
        if run.returncode != 0:
            fail(f"compiled update-channel-checks exited with status {run.returncode}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
