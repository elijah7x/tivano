#!/usr/bin/env python3
"""Switch-timing probe runs in every edition without leaking chat titles in Release.

`SwitchLatency` stays active in Release as well as Dev and Preview so real-world thread switches
and archives leave timing breadcrumbs in the unified log (`subsystem == "dev.tivano.Tivano" &&
category == "switch"`). Switch summaries mark `<label>` as `privacy: .public` so `log show` can
correlate columns, prebuilds, and switches without private-redaction placeholders; therefore
`SwitchLatency.label` must substitute an opaque `chat-xxxxxxxx` identifier whenever `showsTitles`
is false, and no caller or `.public` log interpolation may pass a raw chat or project title.

Static and read-only:
  (a) `SwitchLatency.start()` must not reference `AppInfo.isDevelopment` or `AppInfo.isPreview`.
  (b) `showsTitles` must be defined from `AppInfo.isDevelopment` and `AppInfo.isPreview`, and
      `SwitchLatency.label(` must reference `showsTitles` and take `title: @autoclosure`.
  (c) Every `SwitchLatency` function taking a title parameter must declare it `@autoclosure`.
  (d) Across `Tivano/` (excluding `SwitchLatency.swift`), every `SwitchLatency.note(` call's
      unmasked argument text (balanced parentheses) must not contain `title` or `.name`.
  (e) Across `Tivano/` (excluding `SwitchLatency.swift`), every `SwitchLatency.noteSwitch(`,
      `noteColumn(`, `notePrebuilt(`, and `beginAction(` call must include a `title:` argument
      label; finding zero `noteSwitch` or `noteColumn` call sites fails explicitly.
  (f) Inside `SwitchLatency.swift`, every `log.notice(` / `os_signpost(` interpolation marked
      `privacy: .public` (and any `%{public}` signpost argument) must not contain `title`.
"""
from __future__ import annotations
from pathlib import Path
import re
import sys

sys.dont_write_bytecode = True

ROOT = Path(__file__).resolve().parents[1]
SOURCES = ROOT / "Tivano"
SWITCH_LATENCY = SOURCES / "Core/Support/SwitchLatency.swift"

SWITCH_BLOCK = re.compile(
    r"\b(?:(?:private|fileprivate|internal|public)\s+)*(enum|extension)\s+SwitchLatency\b[^{]*\{"
)
FUNC_DECL = re.compile(r"\bfunc\s+([A-Za-z_][A-Za-z0-9_]*)\s*(?:<[^>]*>\s*)?\(")
SHOWS_TITLES_DECL = re.compile(r"\bstatic\s+(?:let|var)\s+showsTitles\b")
APP_EDITION_FLAG = re.compile(r"\bAppInfo\s*\.\s*(?:isDevelopment|isPreview)\b")
DEV_FLAG = re.compile(r"\bAppInfo\s*\.\s*isDevelopment\b")
PREVIEW_FLAG = re.compile(r"\bAppInfo\s*\.\s*isPreview\b")
NOTE_CALL = re.compile(r"\bSwitchLatency\s*\.\s*note\s*\(")
TITLED_METHODS = ("noteSwitch", "noteColumn", "notePrebuilt", "beginAction")
TITLED_CALL = re.compile(r"\bSwitchLatency\s*\.\s*(noteSwitch|noteColumn|notePrebuilt|beginAction)\s*\(")
LOG_OR_SIGNPOST_CALL = re.compile(r"\b(?:log\s*\.\s*notice|os_signpost)\s*\(")
SIGNPOST_CALL = re.compile(r"\bos_signpost\s*\(")
PUBLIC_PRIVACY = re.compile(r"\bprivacy\s*:\s*(?:OSLogPrivacy\s*)?\.\s*public\b")


def _hash_string_prefix(source: str, pos: int) -> tuple[int, int] | None:
    n = len(source)
    hashes = 0
    while pos + hashes < n and source[pos + hashes] == "#":
        hashes += 1
    qpos = pos + hashes
    if qpos >= n or source[qpos] != '"':
        return None
    if source[qpos : qpos + 3] == '"""':
        return hashes, 3
    return hashes, 1


def _scan_block_comment(source: str, pos: int, out: list[str]) -> int:
    n = len(source)
    out.append("  ")
    i = pos + 2
    depth = 1
    while i < n and depth > 0:
        if source.startswith("/*", i):
            out.append("  ")
            i += 2
            depth += 1
        elif source.startswith("*/", i):
            out.append("  ")
            i += 2
            depth -= 1
        else:
            out.append("\n" if source[i] == "\n" else " ")
            i += 1
    return i


def _scan_string(
    source: str,
    pos: int,
    hashes: int,
    quote_len: int,
    out: list[str],
    interpolations: list[tuple[int, int]],
) -> int:
    n = len(source)
    open_len = hashes + quote_len
    out.append(" " * open_len)
    i = pos + open_len
    closer = ('"' * quote_len) + ("#" * hashes)
    esc = "\\" + ("#" * hashes)

    while i < n:
        if source.startswith(esc, i):
            after_esc = i + len(esc)
            if after_esc < n and source[after_esc] == "(":
                out.append(" " * (len(esc) + 1))
                interp_open = after_esc
                j = after_esc + 1
                depth = 1
                while j < n and depth > 0:
                    if source.startswith("//", j):
                        end = source.find("\n", j)
                        if end == -1:
                            end = n
                        out.append(" " * (end - j))
                        j = end
                        continue
                    if source.startswith("/*", j):
                        j = _scan_block_comment(source, j, out)
                        continue
                    str_prefix = _hash_string_prefix(source, j)
                    if str_prefix is not None:
                        j = _scan_string(source, j, str_prefix[0], str_prefix[1], out, interpolations)
                        continue
                    ch = source[j]
                    if ch == "(":
                        depth += 1
                        out.append(" ")
                    elif ch == ")":
                        depth -= 1
                        out.append(" ")
                    else:
                        out.append("\n" if ch == "\n" else " ")
                    j += 1
                if depth == 0:
                    interpolations.append((interp_open, j))
                i = j
                continue
            if after_esc < n:
                out.append(" " * len(esc))
                out.append("\n" if source[after_esc] == "\n" else " ")
                i = after_esc + 1
                continue
        if source.startswith(closer, i):
            if quote_len == 3 and hashes == 0 and i + 3 < n and source[i + 3] == '"':
                out.append(" ")
                i += 1
                continue
            out.append(" " * len(closer))
            return i + len(closer)
        out.append("\n" if source[i] == "\n" else " ")
        i += 1
    return n


def scan_swift(source: str) -> tuple[str, list[tuple[int, int]]]:
    n = len(source)
    out: list[str] = []
    interpolations: list[tuple[int, int]] = []
    i = 0
    while i < n:
        if source.startswith("//", i):
            end = source.find("\n", i)
            if end == -1:
                end = n
            out.append(" " * (end - i))
            i = end
            continue
        if source.startswith("/*", i):
            i = _scan_block_comment(source, i, out)
            continue
        str_prefix = _hash_string_prefix(source, i)
        if str_prefix is not None:
            i = _scan_string(source, i, str_prefix[0], str_prefix[1], out, interpolations)
            continue
        out.append(source[i])
        i += 1
    masked = "".join(out)
    if len(masked) != n:
        raise RuntimeError(f"masked length mismatch: {len(masked)} != {n}")
    return masked, interpolations


def matching_end(masked: str, opening: int, open_ch: str, close_ch: str, where: str) -> int:
    depth = 0
    for pos in range(opening, len(masked)):
        ch = masked[pos]
        if ch == open_ch:
            depth += 1
        elif ch == close_ch:
            depth -= 1
            if depth == 0:
                return pos + 1
    raise RuntimeError(f"unbalanced {open_ch}{close_ch} in {where}")


def body_end(masked: str, opening: int, where: str) -> int:
    return matching_end(masked, opening, "{", "}", where)


def paren_end(masked: str, opening: int, where: str) -> int:
    return matching_end(masked, opening, "(", ")", where)


def shallow_type_body(body: str) -> str:
    """Keep only brace-depth-1 tokens of a `{ ... }` type body (plus `{}` delimiting depth 2)."""
    out: list[str] = []
    depth = 0
    for ch in body:
        if ch == "{":
            depth += 1
            out.append("{" if depth <= 2 else " ")
        elif ch == "}":
            out.append("}" if depth <= 2 else " ")
            depth -= 1
        elif depth == 1 or ch == "\n":
            out.append(ch)
        else:
            out.append(" ")
    return "".join(out)


def split_top_level_commas(masked_slice: str) -> list[tuple[int, int]]:
    spans: list[tuple[int, int]] = []
    depth = 0
    start = 0
    for idx, ch in enumerate(masked_slice):
        if ch in "([{":
            depth += 1
        elif ch in ")]}":
            depth = max(0, depth - 1)
        elif ch == "," and depth == 0:
            spans.append((start, idx))
            start = idx + 1
    spans.append((start, len(masked_slice)))
    return spans


def first_top_level_colon(masked_param: str) -> int | None:
    depth = 0
    for idx, ch in enumerate(masked_param):
        if ch in "([{":
            depth += 1
        elif ch in ")]}":
            depth = max(0, depth - 1)
        elif ch == ":" and depth == 0:
            return idx
    return None


def check_switch_latency_file(failures: list[str]) -> tuple[int, int]:
    rel = "Tivano/Core/Support/SwitchLatency.swift"
    if not SWITCH_LATENCY.is_file():
        failures.append(f"{rel}: file not found")
        return 0, 0

    source = SWITCH_LATENCY.read_text(encoding="utf-8")
    masked, interpolations = scan_swift(source)

    blocks: list[tuple[str, int, str]] = []
    for match in SWITCH_BLOCK.finditer(masked):
        opening = match.end() - 1
        end = body_end(masked, opening, f"{rel} SwitchLatency")
        blocks.append((match.group(1), opening, masked[opening:end]))

    if not any(kind == "enum" for kind, _, _ in blocks):
        failures.append(f"{rel}: 'enum SwitchLatency' declaration not found")
        return 0, 0

    shows_matches: list[tuple[int, str, str]] = []
    functions: dict[str, list[tuple[int, str, str]]] = {}
    title_param_funcs = 0

    for _, block_offset, block_body in blocks:
        shallow = shallow_type_body(block_body)
        for smatch in SHOWS_TITLES_DECL.finditer(shallow):
            line = source.count("\n", 0, block_offset + smatch.start()) + 1
            rest = shallow[smatch.end() :]
            computed = re.match(r"\s*:\s*Bool\s*\{", rest)
            stored = re.match(r"\s*(?::\s*Bool\s*)?=", rest)
            if computed:
                b_open = smatch.end() + computed.end() - 1
                b_end = body_end(block_body, b_open, f"{rel}:{line} showsTitles")
                rhs = block_body[b_open + 1 : b_end - 1]
            elif stored:
                rhs_start = smatch.end() + stored.end()
                boundary = re.search(
                    r"\b(?:private|fileprivate|internal|public|static|func|let|var|enum|struct|class)\b|\}",
                    shallow[rhs_start:],
                )
                rhs = shallow[rhs_start : rhs_start + boundary.start()] if boundary else shallow[rhs_start:]
            else:
                rhs = ""
            shows_matches.append((line, smatch.group(0), rhs))

        for fmatch in FUNC_DECL.finditer(shallow):
            fname = fmatch.group(1)
            line = source.count("\n", 0, block_offset + fmatch.start()) + 1
            p_open = fmatch.end() - 1
            p_end = paren_end(shallow, p_open, f"{rel}:{line} {fname} params")
            params = block_body[p_open + 1 : p_end - 1]
            b_open = shallow.find("{", p_end)
            if b_open == -1:
                failures.append(f"{rel}:{line}: SwitchLatency.{fname} has no body")
                continue
            b_end = body_end(block_body, b_open, f"{rel}:{line} {fname} body")
            fbody = block_body[b_open:b_end]
            functions.setdefault(fname, []).append((line, params, fbody))

            # Rule (c): every function in SwitchLatency taking a title must declare it @autoclosure.
            for p_start, p_stop in split_top_level_commas(params):
                param = params[p_start:p_stop]
                if not param.strip():
                    continue
                colon = first_top_level_colon(param)
                if colon is None:
                    continue
                param_names = param[:colon]
                param_type = param[colon + 1 :]
                if "title" in param_names.lower():
                    title_param_funcs += 1
                    if "@autoclosure" not in param_type:
                        failures.append(
                            f"{rel}:{line}: SwitchLatency.{fname} parameter '{param_names.strip()}' "
                            "must declare @autoclosure"
                        )

    # Rule (a): static func start() body must not reference AppInfo.isDevelopment or AppInfo.isPreview.
    start_entries = functions.get("start", [])
    if len(start_entries) != 1:
        failures.append(f"{rel}: expected 1 SwitchLatency.start() declaration, found {len(start_entries)}")
    else:
        start_line, _, start_body = start_entries[0]
        if APP_EDITION_FLAG.search(start_body):
            failures.append(
                f"{rel}:{start_line}: SwitchLatency.start() must run in every edition "
                "(must not reference AppInfo.isDevelopment or AppInfo.isPreview)"
            )

    # Rule (b): showsTitles defined from AppInfo.isDevelopment and AppInfo.isPreview;
    #           func label( references showsTitles and takes title: @autoclosure.
    if len(shows_matches) != 1:
        failures.append(f"{rel}: expected 1 SwitchLatency.showsTitles definition, found {len(shows_matches)}")
    else:
        shows_line, _, shows_rhs = shows_matches[0]
        leftover = DEV_FLAG.sub("", PREVIEW_FLAG.sub("", shows_rhs))
        leftover = re.sub(r"\breturn\b|\|\||[()\s]", "", leftover)
        if not (DEV_FLAG.search(shows_rhs) and PREVIEW_FLAG.search(shows_rhs) and "||" in shows_rhs) or leftover:
            failures.append(
                f"{rel}:{shows_line}: SwitchLatency.showsTitles must be defined from "
                f"AppInfo.isDevelopment || AppInfo.isPreview (got {' '.join(shows_rhs.split())!r})"
            )

    label_entries = functions.get("label", [])
    if len(label_entries) != 1:
        failures.append(f"{rel}: expected 1 SwitchLatency.label(...) declaration, found {len(label_entries)}")
    else:
        label_line, label_params, label_body = label_entries[0]
        has_title_autoclosure = False
        for p_start, p_stop in split_top_level_commas(label_params):
            param = label_params[p_start:p_stop]
            colon = first_top_level_colon(param)
            if colon is None:
                continue
            if re.match(r"^\s*title(?:\s+[A-Za-z_][A-Za-z0-9_]*)?\s*$", param[:colon]) and (
                "@autoclosure" in param[colon + 1 :]
            ):
                has_title_autoclosure = True
        if not has_title_autoclosure:
            failures.append(f"{rel}:{label_line}: SwitchLatency.label must take 'title: @autoclosure'")
        if not re.search(r"\bshowsTitles\b", label_body):
            failures.append(f"{rel}:{label_line}: SwitchLatency.label must reference showsTitles")

    if title_param_funcs == 0:
        failures.append(f"{rel}: found zero SwitchLatency functions taking a title parameter")

    # Rule (f): every log.notice( / os_signpost( interpolation marked privacy: .public
    #           (and any %{public} signpost argument) must not contain 'title'.
    call_spans: list[tuple[int, int]] = []
    for cmatch in LOG_OR_SIGNPOST_CALL.finditer(masked):
        c_open = cmatch.end() - 1
        c_line = source.count("\n", 0, cmatch.start()) + 1
        c_end = paren_end(masked, c_open, f"{rel}:{c_line} log/signpost call")
        call_spans.append((c_open, c_end))

    if not call_spans:
        failures.append(f"{rel}: found no log.notice( or os_signpost( calls")

    public_interps = 0
    for interp_open, interp_close in interpolations:
        interp_raw = source[interp_open + 1 : interp_close - 1]
        interp_masked, _ = scan_swift(interp_raw)
        if not PUBLIC_PRIVACY.search(interp_masked):
            continue
        if any(c_open <= interp_open and interp_close <= c_end for c_open, c_end in call_spans):
            public_interps += 1
        if "title" in interp_raw.lower():
            line = source.count("\n", 0, interp_open) + 1
            failures.append(
                f"{rel}:{line}: privacy: .public interpolation must not contain 'title': "
                f"{' '.join(interp_raw.split())!r}"
            )

    if call_spans and public_interps == 0:
        failures.append(f"{rel}: found zero privacy: .public interpolations in log.notice( / os_signpost( calls")

    for smatch in SIGNPOST_CALL.finditer(masked):
        s_open = smatch.end() - 1
        s_line = source.count("\n", 0, smatch.start()) + 1
        s_end = paren_end(masked, s_open, f"{rel}:{s_line} os_signpost")
        masked_args = masked[s_open + 1 : s_end - 1]
        raw_args = source[s_open + 1 : s_end - 1]
        arg_spans = split_top_level_commas(masked_args)
        public_fmt_index = None
        for idx, (a_start, a_stop) in enumerate(arg_spans):
            if "%{public" in raw_args[a_start:a_stop]:
                public_fmt_index = idx
                break
        if public_fmt_index is not None:
            for a_start, a_stop in arg_spans[public_fmt_index + 1 :]:
                arg_text = raw_args[a_start:a_stop]
                if "title" in arg_text.lower():
                    failures.append(
                        f"{rel}:{s_line}: os_signpost %{{public}} argument must not contain 'title': "
                        f"{' '.join(arg_text.split())!r}"
                    )

    return title_param_funcs, public_interps


def check_call_sites(failures: list[str]) -> tuple[int, int, dict[str, int]]:
    swift_files = sorted(SOURCES.rglob("*.swift"))
    if not swift_files:
        failures.append("found no Swift files under Tivano/")
        return 0, 0, {}

    note_calls = 0
    call_counts = {name: 0 for name in TITLED_METHODS}
    scanned = 0

    for path in swift_files:
        if path == SWITCH_LATENCY:
            continue
        scanned += 1
        rel = path.relative_to(ROOT).as_posix()
        source = path.read_text(encoding="utf-8")
        masked, _ = scan_swift(source)

        # Rule (d): SwitchLatency.note( argument text (unmasked, balanced parens) must be content-free.
        for nmatch in NOTE_CALL.finditer(masked):
            note_calls += 1
            n_open = nmatch.end() - 1
            n_line = source.count("\n", 0, nmatch.start()) + 1
            n_end = paren_end(masked, n_open, f"{rel}:{n_line} SwitchLatency.note")
            arg_text = source[n_open + 1 : n_end - 1]
            if "title" in arg_text.lower() or ".name" in arg_text:
                failures.append(
                    f"{rel}:{n_line}: SwitchLatency.note(...) must be content-free "
                    "(argument text may not contain 'title' or '.name')"
                )

        # Rule (e): noteSwitch / noteColumn / notePrebuilt / beginAction calls must include 'title:'.
        for tmatch in TITLED_CALL.finditer(masked):
            method = tmatch.group(1)
            call_counts[method] += 1
            t_open = tmatch.end() - 1
            t_line = source.count("\n", 0, tmatch.start()) + 1
            t_end = paren_end(masked, t_open, f"{rel}:{t_line} SwitchLatency.{method}")
            masked_args = masked[t_open + 1 : t_end - 1]
            has_title_label = any(
                re.match(r"^\s*title\s*:", masked_args[a_start:a_stop])
                for a_start, a_stop in split_top_level_commas(masked_args)
            )
            if not has_title_label:
                failures.append(
                    f"{rel}:{t_line}: SwitchLatency.{method}(...) call must pass an explicit 'title:' argument"
                )

    if call_counts["noteSwitch"] == 0:
        failures.append("found zero SwitchLatency.noteSwitch( call sites under Tivano/")
    if call_counts["noteColumn"] == 0:
        failures.append("found zero SwitchLatency.noteColumn( call sites under Tivano/")

    return scanned, note_calls, call_counts


def main() -> int:
    failures: list[str] = []
    title_funcs, public_interps = check_switch_latency_file(failures)
    scanned, note_calls, call_counts = check_call_sites(failures)

    for failure in failures:
        print(f"FAIL {failure}")
    if failures:
        return 1

    counts_summary = ", ".join(f"{name}={call_counts[name]}" for name in TITLED_METHODS)
    print(
        f"PASS SwitchLatency runs in all editions; {title_funcs} title-taking entry points use @autoclosure; "
        f"{public_interps} .public log interpolations free of title; "
        f"{note_calls} content-free note() calls and ({counts_summary}) across {scanned} Swift files"
    )
    return 0


if __name__ == "__main__":
    sys.exit(main())
