#!/usr/bin/env python3
"""Offline checks for full-text thread search tokenization, SQLite FTS5 indexing,
noise isolation, BM25 column weighting, high-frequency truncation, incremental
updates, deletions, and corruption self-healing.

Compiles production Swift sources directly into a temporary directory with an
isolated storage root; never touches real user directories or Keychain.
"""
from __future__ import annotations

from dataclasses import dataclass
import os
from pathlib import Path
import platform
import re
import subprocess
import sys
import tempfile

if sys.flags.optimize:
    raise SystemExit("run without -O or PYTHONOPTIMIZE; assertions must remain enabled")

ROOT = Path(__file__).resolve().parents[1]

PRODUCTION_SOURCES = (
    "Tivano/Core/Support/Coding.swift",
    "Tivano/Core/Support/StoragePaths.swift",
    "Tivano/Core/Models/LocalControl.swift",
    "Tivano/Core/Models/ProviderAccount.swift",
    "Tivano/Core/Models/Chimera.swift",
    "Tivano/Core/Models/Hydra2.swift",
    "Tivano/Core/Models/Library.swift",
    "Tivano/Core/Models/FileChangeSummary.swift",
    "Tivano/Core/Models/TokenSpend.swift",
    "Tivano/Core/Models/Timeline.swift",
    "Tivano/Core/Support/SearchTokenizer.swift",
    "Tivano/Services/Store/ThreadSearchIndex.swift",
)


def fail(message: str) -> None:
    print(f"FAIL: {message}", file=sys.stderr)
    raise SystemExit(1)


def mask_swift_comments_and_strings(source: str) -> str:
    """Return a 1:1 length string with Swift comments, strings, and regex literals masked by spaces."""
    out = list(source)
    n = len(source)
    i = 0

    def mask_span(start: int, end: int) -> None:
        for idx in range(start, min(end, n)):
            if out[idx] != "\n":
                out[idx] = " "

    while i < n:
        ch = source[i]
        nxt = source[i + 1] if i + 1 < n else ""
        # Line comment
        if ch == "/" and nxt == "/":
            start = i
            i += 2
            while i < n and source[i] != "\n":
                i += 1
            mask_span(start, i)
            continue
        # Nested block comment
        if ch == "/" and nxt == "*":
            start = i
            depth = 1
            i += 2
            while i < n and depth > 0:
                if source[i] == "/" and i + 1 < n and source[i + 1] == "*":
                    depth += 1
                    i += 2
                elif source[i] == "*" and i + 1 < n and source[i + 1] == "/":
                    depth -= 1
                    i += 2
                else:
                    i += 1
            mask_span(start, i)
            continue
        # Extended string (#"..."# / #"""..."""#) or extended regex (#/.../#)
        if ch == "#":
            k = 0
            while i + k < n and source[i + k] == "#":
                k += 1
            after = i + k
            if after < n and source[after] == "/":
                end_marker = "/" + ("#" * k)
                end_pos = source.find(end_marker, after + 1)
                if end_pos >= 0:
                    mask_span(after + 1, end_pos)
                    i = end_pos + len(end_marker)
                    continue
            if source.startswith('"""', after):
                end_marker = '"""' + ("#" * k)
                end_pos = source.find(end_marker, after + 3)
                if end_pos >= 0:
                    mask_span(after + 3, end_pos)
                    i = end_pos + len(end_marker)
                    continue
            if after < n and source[after] == '"':
                end_marker = '"' + ("#" * k)
                end_pos = source.find(end_marker, after + 1)
                if end_pos >= 0:
                    mask_span(after + 1, end_pos)
                    i = end_pos + len(end_marker)
                    continue
        # Multiline string
        if source.startswith('"""', i):
            i += 3
            while i < n and not source.startswith('"""', i):
                if source[i] == "\\" and i + 1 < n:
                    mask_span(i, i + 2)
                    i += 2
                    continue
                if source[i] != "\n":
                    out[i] = " "
                i += 1
            i += 3
            continue
        # Single-line string (handles \" and \(...))
        if ch == '"':
            i += 1
            while i < n and source[i] != '"':
                if source[i] == "\\" and i + 1 < n:
                    if source[i + 1] == "(":
                        mask_span(i, i + 2)
                        i += 2
                        pdepth = 1
                        while i < n and pdepth > 0:
                            if source[i] == '"':
                                out[i] = " "
                                i += 1
                                while i < n and source[i] != '"':
                                    if source[i] == "\\" and i + 1 < n:
                                        mask_span(i, i + 2)
                                        i += 2
                                        continue
                                    if source[i] != "\n":
                                        out[i] = " "
                                    i += 1
                                if i < n:
                                    out[i] = " "
                                    i += 1
                                continue
                            if source[i] == "(":
                                pdepth += 1
                            elif source[i] == ")":
                                pdepth -= 1
                            if source[i] != "\n":
                                out[i] = " "
                            i += 1
                        continue
                    mask_span(i, i + 2)
                    i += 2
                    continue
                if source[i] != "\n":
                    out[i] = " "
                i += 1
            i += 1
            continue
        i += 1
    return "".join(out)


def find_matching_delimiter(masked: str, open_index: int, open_ch: str, close_ch: str) -> int:
    if open_index < 0 or open_index >= len(masked) or masked[open_index] != open_ch:
        return -1
    depth = 0
    for index in range(open_index, len(masked)):
        ch = masked[index]
        if ch == open_ch:
            depth += 1
        elif ch == close_ch:
            depth -= 1
            if depth == 0:
                return index
    return -1


def extract_marker_block(source: str, label: str, marker: str) -> str:
    masked = mask_swift_comments_and_strings(source)
    count = masked.count(marker)
    if count != 1:
        fail(f"{label}: expected marker {marker!r} once, found {count}")
    start = masked.index(marker)
    opening = masked.find("{", start)
    if opening < 0:
        fail(f"{label}: marker {marker!r} has no opening brace")
    closing = find_matching_delimiter(masked, opening, "{", "}")
    if closing < 0:
        fail(f"{label}: unbalanced braces for marker {marker!r}")
    return source[start:closing + 1]


def extract_type_by_name(source: str, label: str, kind: str, type_name: str, *, strip_private: bool = False) -> str:
    masked = mask_swift_comments_and_strings(source)
    pattern = re.compile(
        r"(?m)^[ \t]*(?:(?:private|fileprivate|internal|public|final)\s+)*"
        + re.escape(kind)
        + r"\s+"
        + re.escape(type_name)
        + r"\b"
    )
    matches = list(pattern.finditer(masked))
    if len(matches) != 1:
        fail(f"{label}: expected single '{kind} {type_name}' declaration, found {len(matches)}")
    start = matches[0].start()
    opening = masked.find("{", matches[0].end())
    if opening < 0:
        fail(f"{label}: '{kind} {type_name}' has no opening brace")
    closing = find_matching_delimiter(masked, opening, "{", "}")
    if closing < 0:
        fail(f"{label}: unbalanced braces in '{kind} {type_name}'")
    decl = source[start:closing + 1]
    if strip_private:
        decl = re.sub(r"^([ \t]*)(?:private|fileprivate)\s+", r"\1", decl)
    return decl


def extract_func_by_name(
    source: str,
    label: str,
    func_name: str,
    *,
    static_only: bool = True,
    required: bool = True,
    allow_multiple: bool = False,
) -> list[str]:
    masked = mask_swift_comments_and_strings(source)
    static_part = r"static\s+" if static_only else r"(?:static\s+)?"
    pattern = re.compile(
        r"(?m)^[ \t]*(?:@(?:discardableResult|concurrent|MainActor)\s+)*"
        r"(?:(?:private|fileprivate|internal|public|nonisolated)\s+)*"
        + static_part
        + r"func\s+"
        + re.escape(func_name)
        + r"\s*(?:<[^>]+>\s*)?\("
    )
    matches = list(pattern.finditer(masked))
    if required and not matches:
        fail(f"{label}: missing required function declaration {func_name!r}")
    if not allow_multiple and len(matches) > 1:
        fail(f"{label}: expected single declaration for {func_name!r}, found {len(matches)}")
    extracted: list[str] = []
    for match in matches:
        paren_open = masked.find("(", match.start())
        paren_close = find_matching_delimiter(masked, paren_open, "(", ")")
        if paren_close < 0:
            fail(f"{label}: unbalanced parentheses in {func_name!r}")
        brace_open = masked.find("{", paren_close + 1)
        if brace_open < 0:
            fail(f"{label}: missing opening brace in {func_name!r}")
        brace_close = find_matching_delimiter(masked, brace_open, "{", "}")
        if brace_close < 0:
            fail(f"{label}: unbalanced braces in {func_name!r}")
        extracted.append(source[match.start():brace_close + 1])
    return extracted


def extract_searchable_helper_types(storage_source: str) -> tuple[list[str], list[str]]:
    """Extract any Searchable* helper structs/enums from Storage.swift, split into (top_level, nested_in_storage)."""
    masked = mask_swift_comments_and_strings(storage_source)
    storage_match = re.search(r"(?m)^[ \t]*enum\s+Storage\s*\{", masked)
    if not storage_match:
        fail("Tivano/Services/Store/Storage.swift: missing marker 'enum Storage {'")
    storage_open = masked.find("{", storage_match.start())
    storage_close = find_matching_delimiter(masked, storage_open, "{", "}")
    if storage_close < 0:
        fail("Tivano/Services/Store/Storage.swift: unbalanced braces in 'enum Storage'")

    top_level: list[str] = []
    nested: list[str] = []
    pattern = re.compile(
        r"(?m)^[ \t]*(?:(?:private|fileprivate|internal|public)\s+)*"
        r"(?:struct|enum)\s+(Searchable[A-Za-z0-9_]*)\b"
    )
    for match in pattern.finditer(masked):
        brace_open = masked.find("{", match.end())
        if brace_open < 0:
            fail(f"Tivano/Services/Store/Storage.swift: helper {match.group(1)} has no opening brace")
        brace_close = find_matching_delimiter(masked, brace_open, "{", "}")
        if brace_close < 0:
            fail(f"Tivano/Services/Store/Storage.swift: helper {match.group(1)} has unbalanced braces")
        decl = re.sub(r"^([ \t]*)private\s+", r"\1", storage_source[match.start():brace_close + 1])
        if storage_open < match.start() < storage_close:
            nested.append(decl)
        else:
            top_level.append(decl)
    return top_level, nested


def extract_optional_storage_search_members(storage_source: str) -> list[str]:
    """Extract optional static search-index URL/path properties inside enum Storage if defined."""
    masked = mask_swift_comments_and_strings(storage_source)
    storage_match = re.search(r"(?m)^[ \t]*enum\s+Storage\s*\{", masked)
    if not storage_match:
        return []
    storage_open = masked.find("{", storage_match.start())
    storage_close = find_matching_delimiter(masked, storage_open, "{", "}")
    if storage_close < 0:
        return []
    body_masked = masked[storage_open + 1:storage_close]
    body_offset = storage_open + 1
    results: list[str] = []
    for match in re.finditer(
        r"(?m)^[ \t]*(?:(?:private|fileprivate|internal|public|nonisolated)\s+)*static\s+(?:let|var)\s+(search[A-Za-z0-9_]*URL|searchIndex[A-Za-z0-9_]*)\b[^\n]*",
        body_masked,
    ):
        abs_start = body_offset + match.start()
        line_end = body_offset + match.end()
        line_masked = masked[abs_start:line_end]
        if "{" in line_masked and "}" not in line_masked[line_masked.find("{"):]:
            brace_open = masked.find("{", abs_start)
            brace_close = find_matching_delimiter(masked, brace_open, "{", "}")
            if brace_close < 0:
                fail(f"Storage.swift: unbalanced braces for {match.group(1)}")
            results.append(storage_source[abs_start:brace_close + 1])
        else:
            results.append(storage_source[abs_start:line_end])
    return results


@dataclass
class SwiftParam:
    label: str
    name: str
    type_str: str
    has_default: bool


@dataclass
class SwiftMethod:
    name: str
    params: list[SwiftParam]
    is_async: bool
    is_throws: bool
    is_nonisolated: bool
    return_type: str
    raw_header: str


def split_top_level(text: str, sep: str = ",") -> list[str]:
    parts: list[str] = []
    current: list[str] = []
    depth_paren = 0
    depth_bracket = 0
    depth_angle = 0
    for ch in text:
        if ch == "(":
            depth_paren += 1
        elif ch == ")":
            depth_paren = max(0, depth_paren - 1)
        elif ch == "[":
            depth_bracket += 1
        elif ch == "]":
            depth_bracket = max(0, depth_bracket - 1)
        elif ch == "<":
            depth_angle += 1
        elif ch == ">":
            depth_angle = max(0, depth_angle - 1)
        elif ch == sep and depth_paren == 0 and depth_bracket == 0 and depth_angle == 0:
            parts.append("".join(current))
            current = []
            continue
        current.append(ch)
    if current or parts:
        parts.append("".join(current))
    return [part.strip() for part in parts if part.strip()]


def find_top_level_char(text: str, target: str) -> int:
    depth_paren = 0
    depth_bracket = 0
    depth_angle = 0
    for idx, ch in enumerate(text):
        if ch == "(":
            depth_paren += 1
        elif ch == ")":
            depth_paren = max(0, depth_paren - 1)
        elif ch == "[":
            depth_bracket += 1
        elif ch == "]":
            depth_bracket = max(0, depth_bracket - 1)
        elif ch == "<":
            depth_angle += 1
        elif ch == ">":
            depth_angle = max(0, depth_angle - 1)
        elif ch == target and depth_paren == 0 and depth_bracket == 0 and depth_angle == 0:
            return idx
    return -1


def parse_swift_params(param_blob: str) -> list[SwiftParam]:
    params: list[SwiftParam] = []
    for raw in split_top_level(param_blob, ","):
        eq_idx = find_top_level_char(raw, "=")
        has_default = eq_idx >= 0
        head = raw[:eq_idx].strip() if has_default else raw
        colon_idx = find_top_level_char(head, ":")
        if colon_idx < 0:
            fail(f"could not parse Swift parameter {raw!r}")
        lhs = head[:colon_idx].strip().split()
        rhs = head[colon_idx + 1:].strip()
        rhs = re.sub(r"@(?:escaping|Sendable|autoclosure)\s+", "", rhs)
        rhs = re.sub(r"\b(?:inout|borrowing|consuming)\s+", "", rhs).strip()
        if len(lhs) == 1:
            label, name = lhs[0], lhs[0]
        elif len(lhs) >= 2:
            label, name = lhs[-2], lhs[-1]
        else:
            fail(f"could not parse Swift parameter name in {raw!r}")
        params.append(SwiftParam(label=label, name=name, type_str=rhs, has_default=has_default))
    return params


def collect_type_bodies(source: str, type_name: str) -> tuple[bool, list[str]]:
    masked = mask_swift_comments_and_strings(source)
    decl_pattern = re.compile(
        r"(?m)^[ \t]*(?:(?:private|fileprivate|internal|public|final)\s+)*"
        r"(actor|class|struct)\s+"
        + re.escape(type_name)
        + r"\b[^{]*\{"
    )
    decl_matches = list(decl_pattern.finditer(masked))
    if len(decl_matches) != 1:
        fail(f"ThreadSearchIndex.swift: expected one declaration of {type_name}, found {len(decl_matches)}")
    is_actor = decl_matches[0].group(1) == "actor"

    bodies: list[str] = []
    for match in decl_matches:
        brace_open = masked.find("{", match.start())
        brace_close = find_matching_delimiter(masked, brace_open, "{", "}")
        if brace_close < 0:
            fail(f"ThreadSearchIndex.swift: unbalanced braces in {type_name}")
        bodies.append(source[brace_open + 1:brace_close])

    ext_pattern = re.compile(r"(?m)^[ \t]*extension\s+" + re.escape(type_name) + r"\b[^{]*\{")
    for match in ext_pattern.finditer(masked):
        brace_open = masked.find("{", match.start())
        brace_close = find_matching_delimiter(masked, brace_open, "{", "}")
        if brace_close < 0:
            fail(f"ThreadSearchIndex.swift: unbalanced braces in extension {type_name}")
        bodies.append(source[brace_open + 1:brace_close])
    return is_actor, bodies


def find_methods_in_bodies(bodies: list[str], method_name: str) -> list[SwiftMethod]:
    results: list[SwiftMethod] = []
    if method_name == "init":
        pattern = re.compile(
            r"(?m)^[ \t]*(?:@[A-Za-z0-9_()]+\s+)*"
            r"(?P<mods>(?:(?:private|fileprivate|internal|public|nonisolated|convenience|required|override)\s+)*)"
            r"init\s*(?:\?\s*)?\("
        )
    else:
        pattern = re.compile(
            r"(?m)^[ \t]*(?:@[A-Za-z0-9_()]+\s+)*"
            r"(?P<mods>(?:(?:private|fileprivate|internal|public|nonisolated|static|class|mutating)\s+)*)"
            r"func\s+"
            + re.escape(method_name)
            + r"\s*(?:<[^>]+>\s*)?\("
        )
    for body in bodies:
        masked = mask_swift_comments_and_strings(body)
        # Walk only top-level declarations inside the type body (depth 0).
        depths: list[int] = []
        depth = 0
        for ch in masked:
            depths.append(depth)
            if ch == "{":
                depth += 1
            elif ch == "}":
                depth = max(0, depth - 1)
        for match in pattern.finditer(masked):
            if depths[match.start()] != 0:
                continue
            mods = match.group("mods") or ""
            if "private" in mods.split() or "fileprivate" in mods.split():
                continue
            if method_name != "init" and "static" in mods.split():
                continue
            paren_open = masked.find("(", match.start())
            paren_close = find_matching_delimiter(masked, paren_open, "(", ")")
            if paren_close < 0:
                continue
            brace_open = masked.find("{", paren_close + 1)
            if brace_open < 0:
                continue
            param_blob = body[paren_open + 1:paren_close]
            trailer = masked[paren_close + 1:brace_open].strip()
            is_async = bool(re.search(r"\basync\b", trailer))
            is_throws = bool(re.search(r"\bthrows\b", trailer))
            is_nonisolated = "nonisolated" in mods.split()
            ret_match = re.search(r"->\s*(.+)$", trailer, flags=re.S)
            ret_type = " ".join(ret_match.group(1).split()) if ret_match else "Void"
            raw_header = " ".join(body[match.start():brace_open].split())
            results.append(
                SwiftMethod(
                    name=method_name,
                    params=parse_swift_params(param_blob),
                    is_async=is_async,
                    is_throws=is_throws,
                    is_nonisolated=is_nonisolated,
                    return_type=ret_type,
                    raw_header=raw_header,
                )
            )
    return results


def qualify_type_in_index(source: str, raw_type: str) -> str:
    """Qualify a nested type declared inside ThreadSearchIndex so top-level adapter code can name it."""
    stripped = raw_type.strip()
    if not stripped or "." in stripped or any(ch in stripped for ch in "[]()<>,:"):
        return stripped
    masked = mask_swift_comments_and_strings(source)
    owner_match = re.search(
        r"(?m)^[ \t]*(?:(?:private|fileprivate|internal|public|final)\s+)*(?:actor|class|struct)\s+ThreadSearchIndex\b[^{]*\{",
        masked,
    )
    if not owner_match:
        return stripped
    owner_open = masked.find("{", owner_match.start())
    owner_close = find_matching_delimiter(masked, owner_open, "{", "}")
    if owner_close < 0:
        return stripped
    nested_pattern = re.compile(
        r"(?m)^[ \t]*(?:(?:private|fileprivate|internal|public|final)\s+)*(?:struct|enum|class|actor|typealias)\s+"
        + re.escape(stripped)
        + r"\b"
    )
    for match in nested_pattern.finditer(masked):
        if owner_open < match.start() < owner_close:
            return f"ThreadSearchIndex.{stripped}"
    return stripped


def normalize_collection_type(type_str: str) -> str:
    s = type_str.strip()
    m_dict = re.fullmatch(r"Dictionary\s*<\s*([^,>]+)\s*,\s*(.+)\s*>", s)
    if m_dict:
        return f"[{m_dict.group(1).strip()}: {m_dict.group(2).strip()}]"
    m_arr = re.fullmatch(r"Array\s*<\s*(.+)\s*>", s)
    if m_arr:
        return f"[{m_arr.group(1).strip()}]"
    return s


def parse_struct_properties(source: str, struct_name: str) -> list[tuple[str, str, bool]]:
    """Return [(name, type_str, has_default)] for stored properties of a struct in source."""
    masked = mask_swift_comments_and_strings(source)
    short = struct_name.split(".")[-1]
    pattern = re.compile(
        r"(?m)^[ \t]*(?:(?:private|fileprivate|internal|public)\s+)*struct\s+"
        + re.escape(short)
        + r"\b[^{]*\{"
    )
    matches = list(pattern.finditer(masked))
    if not matches:
        return []
    brace_open = masked.find("{", matches[0].start())
    brace_close = find_matching_delimiter(masked, brace_open, "{", "}")
    if brace_close < 0:
        return []
    body = source[brace_open + 1:brace_close]
    body_masked = mask_swift_comments_and_strings(body)
    props: list[tuple[str, str, bool]] = []
    depth = 0
    lines = body.splitlines()
    masked_lines = body_masked.splitlines()
    for idx, (raw_line, m_line) in enumerate(zip(lines, masked_lines)):
        stripped = m_line.strip()
        if depth == 0 and stripped and not re.match(r"^(?:(?:private|fileprivate|internal|public)\s+)?static\b", stripped):
            next_nonempty = next((l.strip() for l in masked_lines[idx + 1:] if l.strip()), "")
            if not next_nonempty.startswith("{"):
                m = re.match(
                    r"^(?:(?:private|fileprivate|internal|public)\s+)?(?:var|let)\s+"
                    r"([A-Za-z_][A-Za-z0-9_]*)\s*:\s*([^={]+?)(?:\s*=\s*(.+))?$",
                    stripped,
                )
                if m:
                    props.append((m.group(1), m.group(2).strip(), m.group(3) is not None))
                else:
                    inf = re.match(
                        r"^(?:(?:private|fileprivate|internal|public)\s+)?(?:var|let)\s+"
                        r"([A-Za-z_][A-Za-z0-9_]*)\s*=\s*([^{]+)$",
                        stripped,
                    )
                    if inf:
                        rhs = raw_line.split("=", 1)[1].split("//", 1)[0].strip()
                        if re.fullmatch(r"-?\d+", rhs):
                            props.append((inf.group(1), "Int", True))
                        elif rhs in ("true", "false"):
                            props.append((inf.group(1), "Bool", True))
                        elif rhs.startswith('"'):
                            props.append((inf.group(1), "String", True))
        depth += m_line.count("{") - m_line.count("}")
    return props


def call_prefix(method: SwiftMethod, is_actor: bool) -> str:
    needs_try = method.is_throws
    needs_await = method.is_async or (is_actor and not method.is_nonisolated)
    prefix = ""
    if needs_try:
        prefix += "try "
    if needs_await:
        prefix += "await "
    return prefix


def format_arg(label: str, expr: str) -> str:
    return expr if label == "_" else f"{label}: {expr}"


def build_adapter_swift(index_source: str) -> str:
    """Verify concrete ThreadSearchIndex signatures and return direct Swift adapter."""
    for required_marker in (
        "struct ThreadSearchResult:",
        "final class ThreadSearchIndex:",
        "func scheduleBackfill(",
        "func syncLibrary(",
        "func noteThreadSaved(",
        "func remove(threadIDs:",
        "func flushForTesting()",
        "func search(query:",
        "func snippet(for threadID:",
    ):
        if required_marker not in index_source:
            fail(f"Tivano/Services/Store/ThreadSearchIndex.swift: missing marker {required_marker!r}")

    return r'''
struct ThreadMeta: Sendable {
    var id: UUID
    var title: String
    var updatedAt: Date
}

enum IndexAdapter {
    static func makeIndex(databaseURL: URL) async throws -> ThreadSearchIndex {
        ThreadSearchIndex(rootDirectory: databaseURL.deletingLastPathComponent())
    }

    static func flush(_ index: ThreadSearchIndex) async throws {
        await index.flushForTesting()
    }

    static func backfill(_ index: ThreadSearchIndex, entries: [ThreadMeta]) async throws {
        var library = Library()
        library.threads = entries.map { entry in
            var thread = ChatThread(projectID: nil, provider: .claude, model: "m", effort: nil, runtimeMode: .supervised)
            thread.id = entry.id
            thread.title = entry.title
            thread.updatedAt = entry.updatedAt
            return thread
        }
        index.scheduleBackfill(from: library, delay: .zero, allowDuringCapture: true)
        try await flush(index)
    }

    static func noteThreadSaved(
        _ index: ThreadSearchIndex,
        threadID: UUID,
        title: String,
        head: ThreadDocument,
        dirtyTurns: [UUID: StoredTurn]
    ) async throws {
        index.noteThreadSaved(threadID, allowDuringCapture: true)
        try await flush(index)
    }

    static func remove(_ index: ThreadSearchIndex, threadIDs: [UUID]) async throws {
        index.remove(threadIDs: threadIDs)
        try await flush(index)
    }

    static func search(
        _ index: ThreadSearchIndex,
        query: String,
        scopeIDs: [UUID],
        limit: Int = 20,
        snippetLimit: Int = 20
    ) async throws -> ThreadSearchResult {
        await index.search(query: query, scopeIDs: Set(scopeIDs), limit: limit, snippetLimit: snippetLimit)
    }

    static func snippetText(in result: ThreadSearchResult, for id: UUID) -> String? {
        result.snippets[id]
    }
}
'''


def build_support_and_storage_swift() -> str:
    text_source = (ROOT / "Tivano/Core/Support/Text.swift").read_text(encoding="utf-8")
    hydra_source = (ROOT / "Tivano/Core/Models/Hydra.swift").read_text(encoding="utf-8")
    cont_source = (ROOT / "Tivano/Core/Models/ThreadContinuation.swift").read_text(encoding="utf-8")
    storage_source = (ROOT / "Tivano/Services/Store/Storage.swift").read_text(encoding="utf-8")

    app_text = extract_marker_block(text_source, "Tivano/Core/Support/Text.swift", "enum AppText {")
    text_cleanup = extract_marker_block(text_source, "Tivano/Core/Support/Text.swift", "enum TextCleanup {")
    trimmed_decl = extract_marker_block(text_source, "Tivano/Core/Support/Text.swift", "    var trimmed:")
    nil_if_empty_decl = extract_marker_block(text_source, "Tivano/Core/Support/Text.swift", "    var nilIfEmpty:")
    hydra_status_decl = extract_marker_block(hydra_source, "Tivano/Core/Models/Hydra.swift", "    enum Status:")
    continuation_decl = extract_marker_block(cont_source, "Tivano/Core/Models/ThreadContinuation.swift", "struct ThreadContinuation:")

    stored_turn_decl = extract_type_by_name(storage_source, "Tivano/Services/Store/Storage.swift", "struct", "StoredTurn", strip_private=True)
    stored_turn_file_decl = extract_type_by_name(storage_source, "Tivano/Services/Store/Storage.swift", "struct", "StoredTurnFile", strip_private=True)
    thread_save_decl = extract_type_by_name(storage_source, "Tivano/Services/Store/Storage.swift", "struct", "ThreadSave", strip_private=True)

    thread_url_fn = extract_func_by_name(storage_source, "Tivano/Services/Store/Storage.swift", "threadURL")[0]
    turns_url_fn = extract_func_by_name(storage_source, "Tivano/Services/Store/Storage.swift", "turnsURL")[0]
    turn_url_fn = extract_func_by_name(storage_source, "Tivano/Services/Store/Storage.swift", "turnURL")[0]
    read_turns_unlocked_fn = extract_func_by_name(storage_source, "Tivano/Services/Store/Storage.swift", "readTurnsUnlocked")[0]
    sort_items_fn = extract_func_by_name(storage_source, "Tivano/Services/Store/Storage.swift", "sortItems")[0]
    read_searchable_head_fn = extract_func_by_name(storage_source, "Tivano/Services/Store/Storage.swift", "readSearchableHead")[0]
    read_searchable_turn_items_fn = extract_func_by_name(storage_source, "Tivano/Services/Store/Storage.swift", "readSearchableTurnItems")[0]

    searchable_top_types, searchable_nested_types = extract_searchable_helper_types(storage_source)
    optional_search_members = extract_optional_storage_search_members(storage_source)

    parts = [
        r'''import Foundation

enum RuntimeMode: String, Codable, Hashable, Sendable { case supervised }
enum ProviderKind: String, Codable, Hashable, Sendable {
    case codex, claude, grok, pi, antigravity
    static let retiredCursorRawValue = "cursor"
    init?(storedValue raw: String) { self.init(rawValue: raw) }
    var displayName: String {
        switch self {
        case .codex: "Codex"
        case .claude: "Claude"
        case .grok: "Grok"
        case .pi: "Pi"
        case .antigravity: "Antigravity"
        }
    }
    func supported(_ mode: RuntimeMode) -> RuntimeMode { mode }
}
enum DshAgentMode: String, Codable, Hashable, Sendable { case standard }
enum InteractionMode: String, Codable, Hashable, Sendable { case build }
struct HydraPair: Codable, Hashable, Sendable { var id = UUID() }
struct HydraHeadInfo: Codable, Hashable, Sendable {
    struct Persona: Codable, Hashable, Sendable { var name = "" }
    var persona = Persona()
    var task = ""
    var targetCheckout: String?
}
struct HydraLaunch: Sendable {
    var isChimera = false
    var chimeraPresets: [String] = []
    var chimeraAutoDispatch = false
}
enum HydraPrompts {
    static func v2Policy(_ launch: HydraLaunch) -> String { "" }
}
enum PermissionLowering {
    static func note(provider: ProviderKind, from: RuntimeMode, to: RuntimeMode) {}
}
enum Chrome {
    static func localized(_ key: String) -> String { key }
}
enum ProviderError: Error { case failed(String), notRunning }

enum AppInfo {
    nonisolated static let libraryName = "Unused thread search checks"
    nonisolated static let stateDirectoryName = ".tivano-unused-search-checks"
}

enum CaptureRun {
    nonisolated static let outputDirectory: URL? = nil
    nonisolated static let replayDirectory: URL? = nil
    nonisolated static let isEnabled: Bool = false
    nonisolated static let isControlReplay: Bool = false
    nonisolated static let isIsolated: Bool = false
    nonisolated static let storageRoot: URL? = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
    nonisolated(unsafe) static let defaults: UserDefaults? = UserDefaults(suiteName: "search-checks-" + UUID().uuidString)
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
''',
        app_text,
        text_cleanup,
        "extension HydraHeadInfo {\n" + hydra_status_decl + "\n}\n",
        "extension String {\n" + nil_if_empty_decl + "\n" + trimmed_decl + "\n}\n",
        continuation_decl,
        stored_turn_decl,
        stored_turn_file_decl,
        thread_save_decl,
        *searchable_top_types,
        "enum Storage {\n"
        "    nonisolated static let root: URL = StoragePaths.root\n"
        "    nonisolated static let threadsDirectory: URL = StoragePaths.directory(\"threads\")\n"
        "    private nonisolated static func directory(_ name: String) -> URL { StoragePaths.directory(name) }\n"
        + "\n".join(searchable_nested_types) + "\n"
        + "\n".join(optional_search_members) + "\n"
        + thread_url_fn + "\n"
        + turns_url_fn + "\n"
        + turn_url_fn + "\n"
        + read_turns_unlocked_fn + "\n"
        + sort_items_fn + "\n"
        + read_searchable_head_fn + "\n"
        + read_searchable_turn_items_fn + "\n"
        + "}\n",
    ]
    return "\n\n".join(part for part in parts if part.strip()) + "\n"


CHECKS_SWIFT_BODY = r'''import Foundation
import Darwin

struct CheckFailure: Error, CustomStringConvertible {
    let description: String
    init(_ message: String) { description = message }
}

func require(_ condition: @autoclosure () -> Bool, _ message: String) throws {
    if !condition() { throw CheckFailure(message) }
}

struct TurnSpec {
    var turnID: UUID = UUID()
    var index: Int
    var date: Date
    var items: [TimelineItem]
}

@discardableResult
func writeLegacyThread(
    id: UUID = UUID(),
    turns: [TurnSpec]
) throws -> ThreadDocument {
    var doc = ThreadDocument(threadID: id)
    doc.turnIndex = nil
    var positions: [String: Double] = [:]
    var seq = 1.0
    for spec in turns {
        let userItemID = spec.items.first { if case .user = $0.content { return true }; return false }?.id
        let record = TurnRecord(
            id: spec.turnID,
            index: spec.index,
            startedAt: spec.date,
            completedAt: spec.date.addingTimeInterval(2),
            status: .completed,
            userItemID: userItemID
        )
        doc.turns.append(record)
        for var item in spec.items {
            item.turnID = spec.turnID
            doc.items.append(item)
            positions[item.id] = seq
            seq += 1.0
        }
    }
    doc.itemPositions = positions
    try FileManager.default.createDirectory(at: Storage.threadsDirectory, withIntermediateDirectories: true)
    let data = try JSONEncoder.storage.encode(doc)
    try data.write(to: Storage.threadURL(id), options: .atomic)
    return doc
}

@discardableResult
func writeSplitThread(
    id: UUID = UUID(),
    turns: [TurnSpec]
) throws -> (head: ThreadDocument, dirtyTurns: [UUID: StoredTurn]) {
    let turnsDir = Storage.turnsURL(id)
    try FileManager.default.createDirectory(at: turnsDir, withIntermediateDirectories: true)
    var head = ThreadDocument(threadID: id)
    var refs: [ThreadTurnReference] = []
    var dirtyTurns: [UUID: StoredTurn] = [:]
    var seq = 1.0
    for spec in turns {
        var turnItems: [TimelineItem] = []
        var turnPositions: [String: Double] = [:]
        var userItemID: String?
        for var item in spec.items {
            item.turnID = spec.turnID
            if userItemID == nil, case .user = item.content { userItemID = item.id }
            turnItems.append(item)
            turnPositions[item.id] = seq
            seq += 1.0
        }
        let record = TurnRecord(
            id: spec.turnID,
            index: spec.index,
            startedAt: spec.date,
            completedAt: spec.date.addingTimeInterval(2),
            status: .completed,
            userItemID: userItemID
        )
        let stored = StoredTurn(turn: record, items: turnItems, itemPositions: turnPositions)
        let file = StoredTurnFile(revisions: ["1": stored])
        let turnData = try JSONEncoder.storage.encode(file)
        try turnData.write(to: Storage.turnURL(id, spec.turnID), options: .atomic)
        refs.append(ThreadTurnReference(id: spec.turnID, revision: 1))
        dirtyTurns[spec.turnID] = stored
    }
    head.turnIndex = refs
    head.itemPositions = [:]
    head.items = []
    head.turns = []
    let headData = try JSONEncoder.storage.encode(head)
    try headData.write(to: Storage.threadURL(id), options: .atomic)
    return (head, dirtyTurns)
}

func snapshotThreadJSONFiles() throws -> [String: Data] {
    let fm = FileManager.default
    let rootPath = Storage.threadsDirectory.standardizedFileURL.path
    guard let enumerator = fm.enumerator(at: Storage.threadsDirectory, includingPropertiesForKeys: [.isRegularFileKey]) else {
        throw CheckFailure("could not enumerate threads directory")
    }
    var result: [String: Data] = [:]
    for case let url as URL in enumerator where url.pathExtension == "json" {
        let rel = String(url.standardizedFileURL.path.dropFirst(rootPath.count))
        result[rel] = try Data(contentsOf: url)
    }
    return result
}

func locateSearchIndexSQLite() throws -> URL {
    let direct = StoragePaths.root.appendingPathComponent("search-index.sqlite")
    if FileManager.default.fileExists(atPath: direct.path) {
        return direct
    }
    guard let enumerator = FileManager.default.enumerator(at: StoragePaths.root, includingPropertiesForKeys: [.isRegularFileKey]) else {
        throw CheckFailure("could not enumerate isolated storage root for search-index.sqlite")
    }
    var found: [URL] = []
    for case let url as URL in enumerator where url.lastPathComponent == "search-index.sqlite" {
        found.append(url)
    }
    try require(found.count == 1, "expected search-index.sqlite under isolated storage root, found \(found.count)")
    return found[0]
}

@main
enum ThreadSearchChecks {
    static func main() async {
        setbuf(stdout, nil)
        do {
            try await runAll()
            print("OK: all thread search offline checks passed")
        } catch {
            fputs("FAIL: \(error)\n", stderr)
            exit(1)
        }
    }

    static func runAll() async throws {
        // Isolation guard: must never point into ~/Library/Application Support
        let expectedRoot = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true).standardizedFileURL
        try require(
            StoragePaths.root.standardizedFileURL == expectedRoot,
            "StoragePaths.root (\(StoragePaths.root.path)) was not isolated to \(expectedRoot.path)"
        )
        try require(
            !StoragePaths.root.path.contains("/Library/Application Support/"),
            "StoragePaths.root leaked into Application Support: \(StoragePaths.root.path)"
        )

        let baseDate = Date(timeIntervalSince1970: 1_760_000_000)
        var allEntries: [ThreadMeta] = []

        // ---------------------------------------------------------------
        // (a) Chinese search fixtures (mix of split-turn and legacy layout)
        // ---------------------------------------------------------------
        let zhExpenseID = UUID()
        try writeSplitThread(id: zhExpenseID, turns: [
            TurnSpec(index: 0, date: baseDate.addingTimeInterval(10), items: [
                TimelineItem(id: "zh-exp-u1", turnID: nil, date: baseDate.addingTimeInterval(10), content: .user(UserMessage(text: "帮我整理本月的差旅报销台账，把发票金额和审批单号都核对一遍。"))),
                TimelineItem(id: "zh-exp-a1", turnID: nil, date: baseDate.addingTimeInterval(11), content: .assistant(AssistantMessage(text: "已经按部门整理好报销台账，共核对十二张发票。"))),
            ])
        ])
        allEntries.append(ThreadMeta(id: zhExpenseID, title: "财务流程整理", updatedAt: baseDate.addingTimeInterval(11)))

        let zhPackageID = UUID()
        try writeLegacyThread(id: zhPackageID, turns: [
            TurnSpec(index: 0, date: baseDate.addingTimeInterval(20), items: [
                TimelineItem(id: "zh-pkg-u1", turnID: nil, date: baseDate.addingTimeInterval(20), content: .user(UserMessage(text: "请帮我打包最新版本的安装包并核对签名。"))),
                TimelineItem(id: "zh-pkg-a1", turnID: nil, date: baseDate.addingTimeInterval(21), content: .assistant(AssistantMessage(text: "已完成本机打包流程，签名校验通过。"))),
            ])
        ])
        allEntries.append(ThreadMeta(id: zhPackageID, title: "发布前检查", updatedAt: baseDate.addingTimeInterval(21)))

        let zhDeadlockID = UUID()
        try writeSplitThread(id: zhDeadlockID, turns: [
            TurnSpec(index: 0, date: baseDate.addingTimeInterval(30), items: [
                TimelineItem(id: "zh-dl-u1", turnID: nil, date: baseDate.addingTimeInterval(30), content: .user(UserMessage(text: "后台队列在高频写入时偶尔发生死锁，请分析原因。"))),
                TimelineItem(id: "zh-dl-a1", turnID: nil, date: baseDate.addingTimeInterval(31), content: .assistant(AssistantMessage(text: "定位到互斥访问顺序不一致导致的死锁问题。"))),
            ])
        ])
        allEntries.append(ThreadMeta(id: zhDeadlockID, title: "并发问题排查", updatedAt: baseDate.addingTimeInterval(31)))

        let zhUnrelatedID = UUID()
        try writeLegacyThread(id: zhUnrelatedID, turns: [
            TurnSpec(index: 0, date: baseDate.addingTimeInterval(40), items: [
                TimelineItem(id: "zh-unr-u1", turnID: nil, date: baseDate.addingTimeInterval(40), content: .user(UserMessage(text: "今天下午出门需要带伞吗？"))),
                TimelineItem(id: "zh-unr-a1", turnID: nil, date: baseDate.addingTimeInterval(41), content: .assistant(AssistantMessage(text: "傍晚有小雨，建议带伞。"))),
            ])
        ])
        allEntries.append(ThreadMeta(id: zhUnrelatedID, title: "周末天气查询", updatedAt: baseDate.addingTimeInterval(41)))

        let zhScope = [zhExpenseID, zhPackageID, zhDeadlockID, zhUnrelatedID]

        // ---------------------------------------------------------------
        // (b) English, code symbols & path fixtures
        // ---------------------------------------------------------------
        let codeCamelID = UUID()
        try writeSplitThread(id: codeCamelID, turns: [
            TurnSpec(index: 0, date: baseDate.addingTimeInterval(50), items: [
                TimelineItem(id: "code-camel-u1", turnID: nil, date: baseDate.addingTimeInterval(50), content: .user(UserMessage(text: "Please inspect StorageArchivedChats and CommandPalette for search integration."))),
                TimelineItem(id: "code-camel-a1", turnID: nil, date: baseDate.addingTimeInterval(51), content: .assistant(AssistantMessage(text: "Updated StorageArchivedChats and wired CommandPalette incremental lookup."))),
            ])
        ])
        allEntries.append(ThreadMeta(id: codeCamelID, title: "Palette and archive refactor", updatedAt: baseDate.addingTimeInterval(51)))

        let codeSnakeID = UUID()
        try writeLegacyThread(id: codeSnakeID, turns: [
            TurnSpec(index: 0, date: baseDate.addingTimeInterval(60), items: [
                TimelineItem(id: "code-snake-u1", turnID: nil, date: baseDate.addingTimeInterval(60), content: .user(UserMessage(text: "Check thread_search_index_worker and retry_backoff_ms settings."))),
                TimelineItem(id: "code-snake-a1", turnID: nil, date: baseDate.addingTimeInterval(61), content: .assistant(AssistantMessage(text: "The thread_search_index_worker uses retry_backoff_ms safely."))),
            ])
        ])
        allEntries.append(ThreadMeta(id: codeSnakeID, title: "Worker queue diagnostics", updatedAt: baseDate.addingTimeInterval(61)))

        let codePathID = UUID()
        try writeSplitThread(id: codePathID, turns: [
            TurnSpec(index: 0, date: baseDate.addingTimeInterval(70), items: [
                TimelineItem(id: "code-path-u1", turnID: nil, date: baseDate.addingTimeInterval(70), content: .user(UserMessage(text: "Look at Tivano/Services/Store/Storage.swift for the turn reader."))),
                TimelineItem(id: "code-path-t1", turnID: nil, date: baseDate.addingTimeInterval(71), content: .tool(ToolCall(kind: .read, title: "Read file", detail: "Tivano/Services/Store/Storage.swift", output: "ok", status: .completed))),
                TimelineItem(id: "code-path-a1", turnID: nil, date: baseDate.addingTimeInterval(72), content: .assistant(AssistantMessage(text: "Reviewed Tivano/Services/Store/Storage.swift and verified revision decoding."))),
            ])
        ])
        allEntries.append(ThreadMeta(id: codePathID, title: "Store helper review", updatedAt: baseDate.addingTimeInterval(72)))

        let codeScope = [codeCamelID, codeSnakeID, codePathID]

        // ---------------------------------------------------------------
        // (c) Strict noise isolation + BM25 column weight fixtures
        // ---------------------------------------------------------------
        let noiseID = UUID()
        let hugeOutput = String(repeating: "verbose stdout log payload ", count: 1950)
            + " CANARY_TOOL_STDOUT "
            + String(repeating: "trailing stdout bytes ", count: 50)
        try require(hugeOutput.utf8.count >= 50 * 1024, "test setup: ToolCall.output must be at least 50KB")
        try writeSplitThread(id: noiseID, turns: [
            TurnSpec(index: 0, date: baseDate.addingTimeInterval(80), items: [
                TimelineItem(id: "noise-u1", turnID: nil, date: baseDate.addingTimeInterval(80), content: .user(UserMessage(text: "Please diagnose NOISE_USER_SIGNAL in this workspace."))),
                TimelineItem(id: "noise-r1", turnID: nil, date: baseDate.addingTimeInterval(81), content: .reasoning(ReasoningBlock(text: "Private chain of thought mentioning CANARY_THINKING_SECRET only.", isStreaming: false))),
                TimelineItem(id: "noise-t1", turnID: nil, date: baseDate.addingTimeInterval(82), content: .tool(ToolCall(
                    kind: .command,
                    title: "Run diagnostic",
                    detail: "Sources/UniqueToolDetailPath/NeedleFile.swift",
                    output: hugeOutput,
                    status: .completed,
                    edits: [FileEdit(path: "Sources/UniqueEditPath/EditedFile.swift", diff: "@@ -1,2 +1,2 @@\n-oldLine\n+CANARY_DIFF_HUNK\n", additions: 1, deletions: 1)]
                ))),
                TimelineItem(id: "noise-a1", turnID: nil, date: baseDate.addingTimeInterval(83), content: .assistant(AssistantMessage(text: "Confirmed NOISE_ASSISTANT_SIGNAL after inspecting the repository."))),
            ])
        ])
        allEntries.append(ThreadMeta(id: noiseID, title: "Noise isolation fixture", updatedAt: baseDate.addingTimeInterval(83)))

        // BM25 column weight fixtures: identical lengths per column, recency reversed against weight order.
        let rankTitleID = UUID()
        let rankUserID = UUID()
        let rankAssistantID = UUID()
        let rankToolID = UUID()

        try writeSplitThread(id: rankTitleID, turns: [
            TurnSpec(index: 0, date: baseDate.addingTimeInterval(100), items: [
                TimelineItem(id: "rk-t-u", turnID: nil, date: baseDate.addingTimeInterval(100), content: .user(UserMessage(text: "General discussion about daily workflow steps and repository upkeep."))),
                TimelineItem(id: "rk-t-tool", turnID: nil, date: baseDate.addingTimeInterval(101), content: .tool(ToolCall(kind: .read, title: "Read file", detail: "Sources/Common/PlaceholderPath.swift", output: "ok", status: .completed))),
                TimelineItem(id: "rk-t-a", turnID: nil, date: baseDate.addingTimeInterval(102), content: .assistant(AssistantMessage(text: "Acknowledged the workflow notes and summarized the checklist cleanly."))),
            ])
        ])
        allEntries.append(ThreadMeta(id: rankTitleID, title: "QuasarRankToken calibration note", updatedAt: baseDate.addingTimeInterval(102)))

        try writeSplitThread(id: rankUserID, turns: [
            TurnSpec(index: 0, date: baseDate.addingTimeInterval(110), items: [
                TimelineItem(id: "rk-u-u", turnID: nil, date: baseDate.addingTimeInterval(110), content: .user(UserMessage(text: "General discussion about QuasarRankToken workflow steps and repository upkeep."))),
                TimelineItem(id: "rk-u-tool", turnID: nil, date: baseDate.addingTimeInterval(111), content: .tool(ToolCall(kind: .read, title: "Read file", detail: "Sources/Common/PlaceholderPath.swift", output: "ok", status: .completed))),
                TimelineItem(id: "rk-u-a", turnID: nil, date: baseDate.addingTimeInterval(112), content: .assistant(AssistantMessage(text: "Acknowledged the workflow notes and summarized the checklist cleanly."))),
            ])
        ])
        allEntries.append(ThreadMeta(id: rankUserID, title: "Alpha calibration note", updatedAt: baseDate.addingTimeInterval(112)))

        try writeSplitThread(id: rankAssistantID, turns: [
            TurnSpec(index: 0, date: baseDate.addingTimeInterval(120), items: [
                TimelineItem(id: "rk-a-u", turnID: nil, date: baseDate.addingTimeInterval(120), content: .user(UserMessage(text: "General discussion about daily workflow steps and repository upkeep."))),
                TimelineItem(id: "rk-a-tool", turnID: nil, date: baseDate.addingTimeInterval(121), content: .tool(ToolCall(kind: .read, title: "Read file", detail: "Sources/Common/PlaceholderPath.swift", output: "ok", status: .completed))),
                TimelineItem(id: "rk-a-a", turnID: nil, date: baseDate.addingTimeInterval(122), content: .assistant(AssistantMessage(text: "Acknowledged the QuasarRankToken notes and summarized the checklist cleanly."))),
            ])
        ])
        allEntries.append(ThreadMeta(id: rankAssistantID, title: "Beta calibration note", updatedAt: baseDate.addingTimeInterval(122)))

        try writeSplitThread(id: rankToolID, turns: [
            TurnSpec(index: 0, date: baseDate.addingTimeInterval(130), items: [
                TimelineItem(id: "rk-tool-u", turnID: nil, date: baseDate.addingTimeInterval(130), content: .user(UserMessage(text: "General discussion about daily workflow steps and repository upkeep."))),
                TimelineItem(id: "rk-tool-tool", turnID: nil, date: baseDate.addingTimeInterval(131), content: .tool(ToolCall(kind: .read, title: "Read file", detail: "Sources/Common/QuasarRankToken.swift", output: "ok", status: .completed))),
                TimelineItem(id: "rk-tool-a", turnID: nil, date: baseDate.addingTimeInterval(132), content: .assistant(AssistantMessage(text: "Acknowledged the workflow notes and summarized the checklist cleanly."))),
            ])
        ])
        allEntries.append(ThreadMeta(id: rankToolID, title: "Gamma calibration note", updatedAt: baseDate.addingTimeInterval(132)))

        let rankScope = [rankTitleID, rankUserID, rankAssistantID, rankToolID]

        // ---------------------------------------------------------------
        // (d) High-frequency truncation fixtures: 40 threads with "好的"
        // ---------------------------------------------------------------
        var highFreqIDs: [UUID] = []
        for i in 0..<40 {
            let tid = UUID()
            let tDate = baseDate.addingTimeInterval(Double(200 + i * 5))
            let spec = TurnSpec(index: 0, date: tDate, items: [
                TimelineItem(id: "hf-u-\(i)", turnID: nil, date: tDate, content: .user(UserMessage(text: "好的，第 \(i) 条确认请求已经记录。"))),
                TimelineItem(id: "hf-a-\(i)", turnID: nil, date: tDate.addingTimeInterval(1), content: .assistant(AssistantMessage(text: "收到，已完成第 \(i) 条处理。"))),
            ])
            if i % 2 == 0 {
                try writeSplitThread(id: tid, turns: [spec])
            } else {
                try writeLegacyThread(id: tid, turns: [spec])
            }
            highFreqIDs.append(tid)
            allEntries.append(ThreadMeta(id: tid, title: "高频会话 \(i)", updatedAt: tDate.addingTimeInterval(1)))
        }

        // ---------------------------------------------------------------
        // (e) Incremental update / deletion baseline fixture
        // ---------------------------------------------------------------
        let incID = UUID()
        let incTurn1 = TurnSpec(index: 0, date: baseDate.addingTimeInterval(500), items: [
            TimelineItem(id: "inc-u1", turnID: nil, date: baseDate.addingTimeInterval(500), content: .user(UserMessage(text: "初始基线内容 BASELINE_TERM_ALPHA"))),
            TimelineItem(id: "inc-a1", turnID: nil, date: baseDate.addingTimeInterval(501), content: .assistant(AssistantMessage(text: "已确认初始基线。"))),
        ])
        try writeSplitThread(id: incID, turns: [incTurn1])
        allEntries.append(ThreadMeta(id: incID, title: "增量更新测试会话", updatedAt: baseDate.addingTimeInterval(501)))

        // Build and backfill initial index inside a scope so we can release it cleanly before corruption test.
        let dbURL = StoragePaths.root.appendingPathComponent("search-index.sqlite")
        do {
            let index = try await IndexAdapter.makeIndex(databaseURL: dbURL)
            let revInitial = index.revision
            try await IndexAdapter.backfill(index, entries: allEntries)
            let revAfterBackfill = index.revision
            try require(revAfterBackfill > revInitial, "(e) expected index.revision to advance after backfill (\(revInitial) -> \(revAfterBackfill))")

            // --- (a) Chinese search assertions ---
            let rBaoxiao = try await IndexAdapter.search(index, query: "报销", scopeIDs: zhScope)
            try require(rBaoxiao.totalCount == 1 && rBaoxiao.orderedIDs == [zhExpenseID], "(a) '报销' expected [\(zhExpenseID)], got \(rBaoxiao.orderedIDs) (total=\(rBaoxiao.totalCount))")
            let sBaoxiao = IndexAdapter.snippetText(in: rBaoxiao, for: zhExpenseID) ?? ""
            try require(sBaoxiao.contains("报销") && sBaoxiao.trimmed.count > 2, "(a) '报销' snippet missing context: \(sBaoxiao)")

            let rDabao = try await IndexAdapter.search(index, query: "打包", scopeIDs: zhScope)
            try require(rDabao.totalCount == 1 && rDabao.orderedIDs == [zhPackageID], "(a) '打包' (legacy layout) expected [\(zhPackageID)], got \(rDabao.orderedIDs)")
            let sDabao = IndexAdapter.snippetText(in: rDabao, for: zhPackageID) ?? ""
            try require(sDabao.contains("打包") && sDabao.trimmed.count > 2, "(a) '打包' snippet missing context: \(sDabao)")

            let rTaizhang = try await IndexAdapter.search(index, query: "报销台账", scopeIDs: zhScope)
            try require(rTaizhang.totalCount == 1 && rTaizhang.orderedIDs == [zhExpenseID], "(a) '报销台账' expected [\(zhExpenseID)], got \(rTaizhang.orderedIDs)")
            let sTaizhang = IndexAdapter.snippetText(in: rTaizhang, for: zhExpenseID) ?? ""
            try require(sTaizhang.contains("报销") && sTaizhang.contains("台账") && sTaizhang.trimmed.count > 4, "(a) '报销台账' snippet missing context: \(sTaizhang)")

            let rSuo = try await IndexAdapter.search(index, query: "锁", scopeIDs: zhScope)
            try require(rSuo.totalCount == 1 && rSuo.orderedIDs == [zhDeadlockID], "(a) single CJK char '锁' inside '死锁' expected [\(zhDeadlockID)], got \(rSuo.orderedIDs)")
            let sSuo = IndexAdapter.snippetText(in: rSuo, for: zhDeadlockID) ?? ""
            try require(sSuo.contains("锁") && sSuo.trimmed.count > 1, "(a) '锁' snippet missing context: \(sSuo)")
            print("PASS (a) Chinese 2-char, multi-char, single-char-in-bigram recall and snippets")

            // --- (b) English, code symbols, file paths & dangerous queries ---
            for query in ["ArchivedChats", "CommandPal", "storagearchivedchats", "archived"] {
                let res = try await IndexAdapter.search(index, query: query, scopeIDs: codeScope)
                try require(res.orderedIDs.contains(codeCamelID), "(b) camelCase query '\(query)' missed codeCamel thread (got \(res.orderedIDs))")
            }
            for query in ["thread_search_index_worker", "retry_backoff_ms", "backoff"] {
                let res = try await IndexAdapter.search(index, query: query, scopeIDs: codeScope)
                try require(res.orderedIDs.contains(codeSnakeID), "(b) snake_case query '\(query)' missed codeSnake thread (got \(res.orderedIDs))")
            }
            for query in ["Tivano/Services/Store/Storage.swift", "Services/Store/Storage.swift"] {
                let res = try await IndexAdapter.search(index, query: query, scopeIDs: codeScope)
                try require(res.orderedIDs.contains(codePathID), "(b) path query '\(query)' missed codePath thread (got \(res.orderedIDs))")
            }
            let dangerousQueries = [
                #"error: "foo*bar" -1 AND OR NOT NEAR :"#,
                "\"\"",
                #"\"\""#,
                "*",
                "AND OR NOT NEAR () ^ : - +",
                "(((unbalanced \"quotes 'single' -- ; DROP TABLE threads; --",
                "   \t\n  ",
            ]
            for dangerous in dangerousQueries {
                let res = try await IndexAdapter.search(index, query: dangerous, scopeIDs: codeScope)
                try require(res.totalCount >= 0 && res.orderedIDs.count <= res.totalCount, "(b) dangerous query '\(dangerous)' returned inconsistent counts")
            }
            let afterDangerous = try await IndexAdapter.search(index, query: "StorageArchivedChats", scopeIDs: codeScope)
            try require(afterDangerous.orderedIDs.contains(codeCamelID), "(b) index damaged after dangerous queries")
            print("PASS (b) snake_case, camelCase, file paths and dangerous FTS5 operator queries")

            // --- (c) Strict noise isolation & BM25 column weight ordering ---
            for canary in ["CANARY_TOOL_STDOUT", "CANARY_DIFF_HUNK", "CANARY_THINKING_SECRET"] {
                let res = try await IndexAdapter.search(index, query: canary, scopeIDs: [noiseID])
                try require(res.totalCount == 0 && res.orderedIDs.isEmpty, "(c) noise canary '\(canary)' leaked into index (total=\(res.totalCount))")
            }
            for signal in ["Sources/UniqueToolDetailPath/NeedleFile.swift", "NOISE_USER_SIGNAL", "NOISE_ASSISTANT_SIGNAL"] {
                let res = try await IndexAdapter.search(index, query: signal, scopeIDs: [noiseID])
                try require(res.totalCount == 1 && res.orderedIDs == [noiseID], "(c) expected signal '\(signal)' to match noiseID")
            }
            let rRank = try await IndexAdapter.search(index, query: "QuasarRankToken", scopeIDs: rankScope, limit: 10, snippetLimit: 10)
            try require(rRank.totalCount == 4, "(c) BM25 expected 4 matches, got \(rRank.totalCount)")
            try require(
                rRank.orderedIDs == [rankTitleID, rankUserID, rankAssistantID, rankToolID],
                "(c) BM25 column weight order violated: expected [title, user, assistant, tool] = \([rankTitleID, rankUserID, rankAssistantID, rankToolID]), got \(rRank.orderedIDs)"
            )
            print("PASS (c) strict noise isolation (50KB stdout/diff/reasoning) and BM25 column weighting")

            // --- (d) High-frequency truncation ---
            let rHigh = try await IndexAdapter.search(index, query: "好的", scopeIDs: highFreqIDs, limit: 5, snippetLimit: 3)
            try require(rHigh.totalCount == 40, "(d) expected totalCount == 40, got \(rHigh.totalCount)")
            try require(rHigh.orderedIDs.count == 5, "(d) expected orderedIDs.count == 5, got \(rHigh.orderedIDs.count)")
            try require(Set(rHigh.orderedIDs).count == 5, "(d) orderedIDs contained duplicates")
            try require(rHigh.snippets.count == 3, "(d) expected snippets.count == 3, got \(rHigh.snippets.count)")
            async let concLeft = IndexAdapter.search(index, query: "报销", scopeIDs: zhScope, limit: 10, snippetLimit: 4)
            async let concRight = IndexAdapter.search(index, query: "好的", scopeIDs: highFreqIDs, limit: 5, snippetLimit: 3)
            let (leftRes, rightRes) = try await (concLeft, concRight)
            try require(leftRes.orderedIDs.contains(zhExpenseID), "(d) concurrent dual search dropped active scope result")
            try require(rightRes.totalCount == 40 && rightRes.orderedIDs.count == 5, "(d) concurrent dual search dropped archived scope result")
            print("PASS (d) high-frequency truncation and concurrent dual-scope search")

            // --- (e) Incremental update and removal ---
            let rBeforeInc = try await IndexAdapter.search(index, query: "INCREMENTAL_ZEBRA_TOKEN", scopeIDs: [incID])
            try require(rBeforeInc.totalCount == 0, "(e) new token unexpectedly matched before incremental save")

            let incTurn2 = TurnSpec(index: 1, date: baseDate.addingTimeInterval(520), items: [
                TimelineItem(id: "inc-u2", turnID: nil, date: baseDate.addingTimeInterval(520), content: .user(UserMessage(text: "新增已完成回合 INCREMENTAL_ZEBRA_TOKEN"))),
                TimelineItem(id: "inc-a2", turnID: nil, date: baseDate.addingTimeInterval(521), content: .assistant(AssistantMessage(text: "增量写入完成。"))),
            ])
            let saved = try writeSplitThread(id: incID, turns: [incTurn1, incTurn2])
            try await IndexAdapter.noteThreadSaved(
                index,
                threadID: incID,
                title: "增量更新测试会话",
                head: saved.head,
                dirtyTurns: saved.dirtyTurns
            )
            let rAfterInc = try await IndexAdapter.search(index, query: "INCREMENTAL_ZEBRA_TOKEN", scopeIDs: [incID])
            try require(rAfterInc.totalCount == 1 && rAfterInc.orderedIDs == [incID], "(e) incremental turn token not searchable after noteThreadSaved + flushForTesting")
            let rBaselineStill = try await IndexAdapter.search(index, query: "BASELINE_TERM_ALPHA", scopeIDs: [incID])
            try require(rBaselineStill.totalCount == 1 && rBaselineStill.orderedIDs == [incID], "(e) baseline turn lost after incremental update")

            try await IndexAdapter.remove(index, threadIDs: [incID])
            let rAfterRemoveNew = try await IndexAdapter.search(index, query: "INCREMENTAL_ZEBRA_TOKEN", scopeIDs: [incID])
            let rAfterRemoveOld = try await IndexAdapter.search(index, query: "BASELINE_TERM_ALPHA", scopeIDs: [incID])
            try require(rAfterRemoveNew.totalCount == 0 && rAfterRemoveNew.orderedIDs.isEmpty, "(e) removed thread still returned new token")
            try require(rAfterRemoveOld.totalCount == 0 && rAfterRemoveOld.orderedIDs.isEmpty, "(e) removed thread still returned baseline token")
        }

        // --- (e) Corruption self-healing without modifying threads/*.json ---
        let beforeJSON = try snapshotThreadJSONFiles()
        try require(!beforeJSON.isEmpty, "(e) expected thread JSON files on disk before corruption check")
        let actualDBURL = try locateSearchIndexSQLite()
        for suffix in ["-wal", "-shm"] {
            let sidecar = URL(fileURLWithPath: actualDBURL.path + suffix)
            if FileManager.default.fileExists(atPath: sidecar.path) {
                try FileManager.default.removeItem(at: sidecar)
            }
        }
        let garbage = Data("CORRUPT_SQLITE_GARBAGE_BYTES_NOT_A_DATABASE_HEADER".utf8) + Data(repeating: 0xFF, count: 4096)
        try garbage.write(to: actualDBURL, options: .atomic)

        let survivingEntries = allEntries.filter { $0.id != incID }
        let healedIndex = try await IndexAdapter.makeIndex(databaseURL: actualDBURL)
        try await IndexAdapter.backfill(healedIndex, entries: survivingEntries)

        let healedZh = try await IndexAdapter.search(healedIndex, query: "报销台账", scopeIDs: zhScope)
        try require(healedZh.totalCount == 1 && healedZh.orderedIDs == [zhExpenseID], "(e) healed index failed Chinese query")
        let healedCode = try await IndexAdapter.search(healedIndex, query: "ArchivedChats", scopeIDs: codeScope)
        try require(healedCode.orderedIDs.contains(codeCamelID), "(e) healed index failed camelCase query")
        let healedHigh = try await IndexAdapter.search(healedIndex, query: "好的", scopeIDs: highFreqIDs, limit: 5, snippetLimit: 3)
        try require(healedHigh.totalCount == 40 && healedHigh.orderedIDs.count == 5 && healedHigh.snippets.count == 3, "(e) healed index failed high-frequency truncation")

        let headerBytes = try Data(contentsOf: actualDBURL).prefix(16)
        try require(headerBytes == Data("SQLite format 3\0".utf8), "(e) rebuilt search-index.sqlite does not have a valid SQLite header")

        let afterJSON = try snapshotThreadJSONFiles()
        try require(afterJSON == beforeJSON, "(e) corruption recovery modified or damaged threads/*.json files")
        print("PASS (e) incremental noteThreadSaved, remove, and SQLite corruption self-healing")

        // --- (f) Duplicate project IDs in Library must not crash metadata indexing ---
        let dupRoot = StoragePaths.root.appendingPathComponent("dup-project-test", isDirectory: true)
        let dupDBURL = dupRoot.appendingPathComponent("search-index.sqlite")
        let dupProjectID = UUID()
        var firstProject = Project(name: "PrimaryProjectAlpha", path: "/tmp/dup-project-first")
        firstProject.id = dupProjectID
        var secondProject = Project(name: "ShadowProjectOmega", path: "/tmp/dup-project-second")
        secondProject.id = dupProjectID

        let dupThreadID = UUID()
        var dupThread = ChatThread(projectID: dupProjectID, provider: .claude, model: "m", effort: nil, runtimeMode: .supervised)
        dupThread.id = dupThreadID
        dupThread.title = "Duplicate project metadata check"
        dupThread.updatedAt = baseDate.addingTimeInterval(600)

        var dupLibrary = Library()
        dupLibrary.projects = [firstProject, secondProject]
        dupLibrary.threads = [dupThread]

        let dupIndex = try await IndexAdapter.makeIndex(databaseURL: dupDBURL)
        dupIndex.scheduleBackfill(from: dupLibrary, delay: .zero, allowDuringCapture: true)
        try await IndexAdapter.flush(dupIndex)
        dupIndex.syncLibrary(dupLibrary, allowDuringCapture: true)
        try await IndexAdapter.flush(dupIndex)

        let dupSecondResult = try await IndexAdapter.search(dupIndex, query: "ShadowProjectOmega", scopeIDs: [dupThreadID])
        try require(
            dupSecondResult.totalCount == 1 && dupSecondResult.orderedIDs == [dupThreadID],
            "(f) duplicate-project-ID backfill should index the last project name as in the app (got \(dupSecondResult.orderedIDs), total=\(dupSecondResult.totalCount))"
        )
        let dupFirstResult = try await IndexAdapter.search(dupIndex, query: "PrimaryProjectAlpha", scopeIDs: [dupThreadID])
        try require(
            dupFirstResult.totalCount == 0 && dupFirstResult.orderedIDs.isEmpty,
            "(f) duplicate-project-ID backfill unexpectedly indexed the first project name; the last project must win as in the app (got \(dupFirstResult.orderedIDs), total=\(dupFirstResult.totalCount))"
        )
        print("PASS (f) duplicate project IDs do not crash scheduleBackfill or syncLibrary and last project wins as in the app")
    }
}
'''


def main() -> int:
    for rel in PRODUCTION_SOURCES:
        if not (ROOT / rel).is_file():
            fail(f"missing required production source file: {rel}")

    tokenizer_source = (ROOT / "Tivano/Core/Support/SearchTokenizer.swift").read_text(encoding="utf-8")
    if "SearchTokenizer" not in tokenizer_source:
        fail("Tivano/Core/Support/SearchTokenizer.swift: missing SearchTokenizer declaration")

    index_source = (ROOT / "Tivano/Services/Store/ThreadSearchIndex.swift").read_text(encoding="utf-8")

    support_swift = build_support_and_storage_swift()
    adapter_swift = build_adapter_swift(index_source)
    checks_swift = CHECKS_SWIFT_BODY + "\n" + adapter_swift

    try:
        sdk = subprocess.check_output(
            ["xcrun", "--sdk", "macosx", "--show-sdk-path"],
            text=True,
            timeout=30,
        ).strip()
    except (OSError, subprocess.SubprocessError) as error:
        fail(f"could not locate macOS SDK via xcrun: {error}")
        return 1

    arch = platform.machine().strip()
    with tempfile.TemporaryDirectory(prefix="tivano-thread-search-checks-") as temp:
        directory = Path(temp)
        support_path = directory / "SupportAndStorage.swift"
        checks_path = directory / "Checks.swift"
        binary = directory / "thread-search-checks"
        module_cache = directory / "ModuleCache"
        isolated_root = directory / "isolated-library"
        isolated_home = directory / "isolated-home"
        isolated_home.mkdir(mode=0o700)

        support_path.write_text(support_swift, encoding="utf-8")
        checks_path.write_text(checks_swift, encoding="utf-8")

        compile_cmd = [
            "xcrun",
            "swiftc",
            "-O",
            "-parse-as-library",
            "-swift-version", "6",
            "-enable-upcoming-feature", "InferIsolatedConformances",
            "-enable-upcoming-feature", "NonisolatedNonsendingByDefault",
            "-sdk", sdk,
            "-target", f"{arch}-apple-macosx15.0",
            "-module-cache-path", str(module_cache),
            "-lsqlite3",
            "-j", "4",
            *[str(ROOT / rel) for rel in PRODUCTION_SOURCES],
            str(support_path),
            str(checks_path),
            "-o", str(binary),
        ]
        compiled = subprocess.run(compile_cmd, cwd=ROOT, capture_output=True, text=True, timeout=180)
        if compiled.returncode != 0:
            detail = (compiled.stderr or compiled.stdout).strip()
            fail(f"swiftc failed (exit {compiled.returncode}):\n{detail}")

        run_env = dict(os.environ, HOME=str(isolated_home))
        run = subprocess.run(
            [str(binary), str(isolated_root)],
            cwd=directory,
            env=run_env,
            capture_output=True,
            text=True,
            timeout=120,
        )
        if run.stdout:
            print(run.stdout, end="")
        if run.stderr:
            print(run.stderr, end="", file=sys.stderr)
        if run.returncode != 0:
            fail(f"compiled thread-search-checks exited with status {run.returncode}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
