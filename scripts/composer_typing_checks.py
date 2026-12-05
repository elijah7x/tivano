#!/usr/bin/env python3
"""Offline source guard for composer per-keystroke serialization and attachment counting.

Enforces four structural invariants on ComposerNSTextView in
Tivano/App/Views/Composer/ComposerTextView.swift:
1. attachmentCount(in:) enumerates .attachment attribute runs with
   .longestEffectiveRangeNotRequired and never iterates .utf16 / 0xFFFC.
2. modelText goes through a storage-identity-checked cache before calling
   FileMentionText.serialized(_:) and populates the cache on miss.
3. The cache is cleared synchronously by a NotificationCenter observer for
   NSTextStorage.didProcessEditingNotification bound to the exact current
   storage object (not nil), re-registering when textStorage identity changes.
4. The observer token is removed in deinit.

Fails explicitly on missing or duplicated markers so symbol drift cannot pass silently.
"""
from __future__ import annotations

from pathlib import Path
import re
import sys
from typing import List, Optional, Tuple

sys.dont_write_bytecode = True

ROOT = Path(__file__).resolve().parents[1]
COMPOSER_TEXT_VIEW = "Tivano/App/Views/Composer/ComposerTextView.swift"


def mask_comments_and_strings(source: str) -> str:
    """Replace Swift comments and string/regex literal interiors with spaces, preserving newlines."""
    mask_chars: List[str] = []
    interp_stack: List[List[object]] = []
    in_string: Optional[str] = None
    i = 0
    n = len(source)

    while i < n:
        if in_string is None:
            two = source[i : i + 2]
            if two == "//":
                while i < n and source[i] != "\n":
                    mask_chars.append(" ")
                    i += 1
                continue
            if two == "/*":
                depth = 1
                mask_chars.extend((" ", " "))
                i += 2
                while i < n and depth > 0:
                    pair = source[i : i + 2]
                    if pair == "/*":
                        depth += 1
                        mask_chars.extend((" ", " "))
                        i += 2
                    elif pair == "*/":
                        depth -= 1
                        mask_chars.extend((" ", " "))
                        i += 2
                    else:
                        mask_chars.append("\n" if source[i] == "\n" else " ")
                        i += 1
                continue
            if two == "#/":
                mask_chars.extend((" ", " "))
                i += 2
                while i < n:
                    if source[i : i + 2] == "/#":
                        mask_chars.extend((" ", " "))
                        i += 2
                        break
                    mask_chars.append("\n" if source[i] == "\n" else " ")
                    i += 1
                continue
            if source[i : i + 4] == '#"""':
                mask_chars.extend((" ", " ", " ", " "))
                i += 4
                while i < n:
                    if source[i : i + 4] == '"""#':
                        mask_chars.extend((" ", " ", " ", " "))
                        i += 4
                        break
                    mask_chars.append("\n" if source[i] == "\n" else " ")
                    i += 1
                continue
            if two == '#"':
                mask_chars.extend((" ", " "))
                i += 2
                while i < n:
                    if source[i : i + 2] == '"#':
                        mask_chars.extend((" ", " "))
                        i += 2
                        break
                    mask_chars.append("\n" if source[i] == "\n" else " ")
                    i += 1
                continue
            if source[i : i + 3] == '"""':
                mask_chars.extend((" ", " ", " "))
                i += 3
                in_string = "multi"
                continue
            if source[i] == '"':
                mask_chars.append(" ")
                i += 1
                in_string = "single"
                continue
            ch = source[i]
            if interp_stack:
                if ch == "(":
                    interp_stack[-1][1] = int(interp_stack[-1][1]) + 1
                elif ch == ")":
                    interp_stack[-1][1] = int(interp_stack[-1][1]) - 1
                    if int(interp_stack[-1][1]) == 0:
                        in_string = str(interp_stack.pop()[0])
                        mask_chars.append(" ")
                        i += 1
                        continue
            mask_chars.append(ch)
            i += 1
        else:
            if in_string == "multi" and source[i : i + 3] == '"""':
                mask_chars.extend((" ", " ", " "))
                i += 3
                in_string = None
                continue
            if in_string == "single" and source[i] == '"':
                mask_chars.append(" ")
                i += 1
                in_string = None
                continue
            if source[i] == "\\" and i + 1 < n:
                nxt = source[i + 1]
                if nxt == "(":
                    mask_chars.extend((" ", " "))
                    i += 2
                    interp_stack.append([in_string, 1])
                    in_string = None
                    continue
                mask_chars.extend((" ", "\n" if nxt == "\n" else " "))
                i += 2
                continue
            ch = source[i]
            if in_string == "single" and ch == "\n":
                in_string = None
                mask_chars.append(ch)
            else:
                mask_chars.append("\n" if ch == "\n" else " ")
            i += 1

    return "".join(mask_chars)


def find_matching_delim(
    masked: str,
    open_index: int,
    open_char: str,
    close_char: str,
    label: str,
) -> int:
    if open_index < 0 or open_index >= len(masked) or masked[open_index] != open_char:
        raise ValueError(f"expected {open_char!r} for {label}")
    depth = 0
    for pos in range(open_index, len(masked)):
        ch = masked[pos]
        if ch == open_char:
            depth += 1
        elif ch == close_char:
            depth -= 1
            if depth == 0:
                return pos
    raise ValueError(f"unbalanced {open_char}{close_char} in {label}")


def extract_unique_block(masked: str, pattern: str, label: str) -> Tuple[int, int, str]:
    matches = list(re.finditer(pattern, masked))
    if not matches:
        raise ValueError(f"missing marker: {label}")
    if len(matches) != 1:
        raise ValueError(f"expected 1 {label}, found {len(matches)}")
    open_idx = matches[0].end() - 1
    close_idx = find_matching_delim(masked, open_idx, "{", "}", label)
    return open_idx, close_idx, masked[open_idx : close_idx + 1]


def check_attachment_count(class_body: str, failures: List[str]) -> None:
    try:
        _, _, attach_body = extract_unique_block(
            class_body,
            r"\bprivate\s+static\s+func\s+attachmentCount\s*\(\s*in\s+[A-Za-z_][A-Za-z0-9_]*\s*:\s*NSTextStorage\s*\)\s*->\s*Int\s*\{",
            "ComposerNSTextView.attachmentCount(in:)",
        )
    except ValueError as exc:
        failures.append(f"{COMPOSER_TEXT_VIEW}: {exc}")
        return

    if re.search(r"\.\s*utf16\b", attach_body):
        failures.append(f"{COMPOSER_TEXT_VIEW}: attachmentCount(in:) must not iterate .utf16")
    if re.search(r"\b0x[fF]{4}\b", attach_body):
        failures.append(f"{COMPOSER_TEXT_VIEW}: attachmentCount(in:) must not scan UTF-16 code units for 0xFFFC")
    if not re.search(r"\benumerateAttribute\s*\(", attach_body):
        failures.append(
            f"{COMPOSER_TEXT_VIEW}: attachmentCount(in:) must use storage.enumerateAttribute(.attachment, ...)"
        )
    if not re.search(r"\.\s*attachment\b", attach_body):
        failures.append(f"{COMPOSER_TEXT_VIEW}: attachmentCount(in:) must enumerate .attachment")
    if not re.search(r"\.\s*longestEffectiveRangeNotRequired\b", attach_body):
        failures.append(
            f"{COMPOSER_TEXT_VIEW}: attachmentCount(in:) must pass .longestEffectiveRangeNotRequired"
        )
    if not re.search(r"!=\s*nil\b", attach_body) or not re.search(
        r"\+=\s*[A-Za-z_][A-Za-z0-9_]*\s*\.\s*length\b", attach_body
    ):
        failures.append(
            f"{COMPOSER_TEXT_VIEW}: attachmentCount(in:) must sum range.length for non-nil attachment values"
        )

    try:
        _, _, relabel_body = extract_unique_block(
            class_body,
            r"\bfileprivate\s+func\s+relabelMentionsIfNeeded\s*\(\s*\)\s*\{",
            "ComposerNSTextView.relabelMentionsIfNeeded()",
        )
    except ValueError as exc:
        failures.append(f"{COMPOSER_TEXT_VIEW}: {exc}")
    else:
        if not re.search(r"\battachmentCount\s*\(\s*in\s*:", relabel_body):
            failures.append(
                f"{COMPOSER_TEXT_VIEW}: relabelMentionsIfNeeded() no longer calls attachmentCount(in:)"
            )


def check_model_text_cache(
    class_body: str,
    failures: List[str],
) -> Tuple[Optional[str], Optional[str]]:
    try:
        _, _, model_body = extract_unique_block(
            class_body,
            r"\bfileprivate\s+var\s+modelText\s*:\s*String\s*\{",
            "ComposerNSTextView.modelText",
        )
    except ValueError as exc:
        failures.append(f"{COMPOSER_TEXT_VIEW}: {exc}")
        return None, None

    guard_match = re.search(
        r"\bguard\s+let\s+([A-Za-z_][A-Za-z0-9_]*)\s*=\s*textStorage\s+else\s*\{",
        model_body,
    )
    if not guard_match:
        failures.append(
            f"{COMPOSER_TEXT_VIEW}: modelText must bind textStorage via 'guard let <storage> = textStorage else' "
            "and check cached storage identity before serializing"
        )
        return None, None

    storage_var = guard_match.group(1)
    try:
        else_close = find_matching_delim(
            model_body, guard_match.end() - 1, "{", "}", "modelText textStorage guard else"
        )
    except ValueError as exc:
        failures.append(f"{COMPOSER_TEXT_VIEW}: {exc}")
        return None, None

    main_path = model_body[else_close + 1 :]
    ser_match = re.search(
        r"\bFileMentionText\s*\.\s*serialized\s*\(\s*" + re.escape(storage_var) + r"\b",
        main_path,
    )
    if not ser_match:
        failures.append(
            f"{COMPOSER_TEXT_VIEW}: modelText must serialize {storage_var!r} via FileMentionText.serialized({storage_var}) on cache miss"
        )
        return None, None

    pre_ser = main_path[: ser_match.start()]
    post_ser = main_path[ser_match.start() :]

    ident_match = re.search(
        r"\b([A-Za-z_][A-Za-z0-9_]*)\s*===\s*" + re.escape(storage_var) + r"\b"
        + r"|\b" + re.escape(storage_var) + r"\s*===\s*([A-Za-z_][A-Za-z0-9_]*)\b",
        pre_ser,
    )
    cached_storage_var: Optional[str] = None
    if not ident_match:
        failures.append(
            f"{COMPOSER_TEXT_VIEW}: modelText must compare cached storage identity with '===' against {storage_var!r} before serializing"
        )
    else:
        cached_storage_var = ident_match.group(1) or ident_match.group(2)

    cache_hit_match = re.search(
        r"\bif\s+let\s+([A-Za-z_][A-Za-z0-9_]*)(?:\s*=\s*([A-Za-z_][A-Za-z0-9_]*))?\b",
        pre_ser,
    )
    cached_text_var: Optional[str] = None
    if not cache_hit_match:
        failures.append(
            f"{COMPOSER_TEXT_VIEW}: modelText must read the cached String before calling FileMentionText.serialized"
        )
    else:
        cached_local = cache_hit_match.group(1)
        cached_text_var = cache_hit_match.group(2) or cached_local
        if not re.search(r"\breturn\s+" + re.escape(cached_local) + r"\b", pre_ser):
            failures.append(
                f"{COMPOSER_TEXT_VIEW}: modelText must return cached value {cached_local!r} before calling FileMentionText.serialized"
            )

    if not re.search(r"\bobserveModelTextStorageIfNeeded\s*\(\s*" + re.escape(storage_var) + r"\s*\)", pre_ser):
        failures.append(
            f"{COMPOSER_TEXT_VIEW}: modelText must call observeModelTextStorageIfNeeded({storage_var}) before returning the cache"
        )

    if cached_text_var is not None and not re.search(
        r"\b" + re.escape(cached_text_var) + r"\s*=", post_ser
    ):
        failures.append(
            f"{COMPOSER_TEXT_VIEW}: modelText must store serialized text into {cached_text_var!r} after FileMentionText.serialized"
        )
    if cached_storage_var is not None and not re.search(
        r"\b" + re.escape(cached_storage_var) + r"\s*=\s*" + re.escape(storage_var) + r"\b",
        post_ser,
    ):
        failures.append(
            f"{COMPOSER_TEXT_VIEW}: modelText must record storage identity {cached_storage_var!r} = {storage_var!r} after FileMentionText.serialized"
        )
    if cached_storage_var is not None and not re.search(
        r"\bweak\s+var\s+" + re.escape(cached_storage_var) + r"\s*:\s*NSTextStorage\?",
        class_body,
    ):
        failures.append(
            f"{COMPOSER_TEXT_VIEW}: {cached_storage_var!r} must be declared 'weak var' to avoid retaining storage and ABA pointer reuse"
        )

    return cached_text_var, cached_storage_var


def check_storage_observer_and_deinit(
    class_body: str,
    cached_text_var: Optional[str],
    cached_storage_var: Optional[str],
    failures: List[str],
) -> None:
    editing_observers: List[Tuple[re.Match, int, int, str]] = []
    for match in re.finditer(r"\bNotificationCenter\s*\.\s*default\s*\.\s*addObserver\s*\(", class_body):
        open_paren = match.end() - 1
        try:
            close_paren = find_matching_delim(
                class_body, open_paren, "(", ")", "NotificationCenter.default.addObserver(...)"
            )
        except ValueError as exc:
            failures.append(f"{COMPOSER_TEXT_VIEW}: {exc}")
            return
        args = class_body[open_paren + 1 : close_paren]
        if re.search(r"\bNSTextStorage\s*\.\s*didProcessEditingNotification\b", args):
            editing_observers.append((match, open_paren, close_paren, args))

    if len(editing_observers) != 1:
        failures.append(
            f"{COMPOSER_TEXT_VIEW}: ComposerNSTextView must register exactly 1 "
            "NotificationCenter.default.addObserver for NSTextStorage.didProcessEditingNotification "
            f"(found {len(editing_observers)})"
        )
        observer_var: Optional[str] = None
    else:
        add_match, _, close_paren, args = editing_observers[0]
        obj_match = re.search(r"\bobject\s*:\s*([A-Za-z_][A-Za-z0-9_]*)\b", args)
        if not obj_match or obj_match.group(1) == "nil":
            failures.append(
                f"{COMPOSER_TEXT_VIEW}: didProcessEditingNotification observer must bind object: to the current storage, not nil"
            )
            obj_var = None
        else:
            obj_var = obj_match.group(1)

        if not re.search(r"\bqueue\s*:\s*nil\b", args):
            failures.append(
                f"{COMPOSER_TEXT_VIEW}: didProcessEditingNotification observer must pass queue: nil for synchronous cache clearing"
            )

        line_start = class_body.rfind("\n", 0, add_match.start()) + 1
        lhs = class_body[line_start : add_match.start()]
        assign_match = re.search(r"\b([A-Za-z_][A-Za-z0-9_]*)\s*=\s*$", lhs)
        if not assign_match:
            failures.append(
                f"{COMPOSER_TEXT_VIEW}: didProcessEditingNotification observer token must be assigned to a stored property"
            )
            observer_var = None
        else:
            observer_var = assign_match.group(1)

        pos = close_paren + 1
        while pos < len(class_body) and class_body[pos].isspace():
            pos += 1
        if pos >= len(class_body) or class_body[pos] != "{":
            failures.append(
                f"{COMPOSER_TEXT_VIEW}: didProcessEditingNotification addObserver call missing trailing closure"
            )
        else:
            try:
                closure_end = find_matching_delim(
                    class_body, pos, "{", "}", "didProcessEditingNotification observer closure"
                )
            except ValueError as exc:
                failures.append(f"{COMPOSER_TEXT_VIEW}: {exc}")
            else:
                closure_body = class_body[pos : closure_end + 1]
                if not re.search(r"\[\s*weak\s+self\s*\]", closure_body):
                    failures.append(
                        f"{COMPOSER_TEXT_VIEW}: didProcessEditingNotification observer closure must capture [weak self]"
                    )
                clears_directly = (
                    cached_text_var is not None
                    and re.search(r"\b" + re.escape(cached_text_var) + r"\s*=\s*nil\b", closure_body) is not None
                )
                calls_invalidate = re.search(r"\binvalidateModelTextCache\s*\(\s*\)", closure_body) is not None
                if not clears_directly and not calls_invalidate:
                    failures.append(
                        f"{COMPOSER_TEXT_VIEW}: didProcessEditingNotification observer closure must clear the modelText cache"
                    )
                if calls_invalidate:
                    try:
                        _, _, inv_body = extract_unique_block(
                            class_body,
                            r"\bprivate\s+func\s+invalidateModelTextCache\s*\(\s*\)\s*\{",
                            "ComposerNSTextView.invalidateModelTextCache()",
                        )
                    except ValueError as exc:
                        failures.append(f"{COMPOSER_TEXT_VIEW}: {exc}")
                    else:
                        if cached_text_var is not None and not re.search(
                            r"\b" + re.escape(cached_text_var) + r"\s*=\s*nil\b", inv_body
                        ):
                            failures.append(
                                f"{COMPOSER_TEXT_VIEW}: invalidateModelTextCache() must clear {cached_text_var!r} = nil"
                            )
                        if cached_storage_var is not None and not re.search(
                            r"\b" + re.escape(cached_storage_var) + r"\s*=\s*nil\b", inv_body
                        ):
                            failures.append(
                                f"{COMPOSER_TEXT_VIEW}: invalidateModelTextCache() must clear {cached_storage_var!r} = nil"
                            )

        # Verify re-registration helper handles storage replacement cleanly.
        try:
            _, _, obs_body = extract_unique_block(
                class_body,
                r"\bprivate\s+func\s+observeModelTextStorageIfNeeded\s*\([^)]*\)\s*\{",
                "ComposerNSTextView.observeModelTextStorageIfNeeded(_:)",
            )
        except ValueError as exc:
            failures.append(f"{COMPOSER_TEXT_VIEW}: {exc}")
        else:
            if obj_var is not None:
                obs_ident = re.search(
                    r"\b([A-Za-z_][A-Za-z0-9_]*)\s*===\s*" + re.escape(obj_var) + r"\b"
                    + r"|\b" + re.escape(obj_var) + r"\s*===\s*([A-Za-z_][A-Za-z0-9_]*)\b",
                    obs_body,
                )
                if not obs_ident:
                    failures.append(
                        f"{COMPOSER_TEXT_VIEW}: observeModelTextStorageIfNeeded must compare observed storage identity with '===' against {obj_var!r}"
                    )
                else:
                    observed_storage_var = obs_ident.group(1) or obs_ident.group(2)
                    if not re.search(
                        r"\bweak\s+var\s+" + re.escape(observed_storage_var) + r"\s*:\s*NSTextStorage\?",
                        class_body,
                    ):
                        failures.append(
                            f"{COMPOSER_TEXT_VIEW}: {observed_storage_var!r} must be declared 'weak var'"
                        )
            add_pos = obs_body.find("addObserver")
            if add_pos < 0:
                failures.append(
                    f"{COMPOSER_TEXT_VIEW}: observeModelTextStorageIfNeeded must own the didProcessEditingNotification addObserver registration"
                )
            else:
                before_add = obs_body[:add_pos]
                if not re.search(r"\bremoveModelTextStorageObserver\s*\(\s*\)|\bremoveObserver\s*\(", before_add):
                    failures.append(
                        f"{COMPOSER_TEXT_VIEW}: observeModelTextStorageIfNeeded must remove any prior observer before re-registering"
                    )
                if not re.search(r"\binvalidateModelTextCache\s*\(\s*\)", before_add):
                    failures.append(
                        f"{COMPOSER_TEXT_VIEW}: observeModelTextStorageIfNeeded must clear cached modelText when switching storage"
                    )

        if observer_var is not None:
            try:
                _, _, remove_body = extract_unique_block(
                    class_body,
                    r"\bprivate\s+func\s+removeModelTextStorageObserver\s*\(\s*\)\s*\{",
                    "ComposerNSTextView.removeModelTextStorageObserver()",
                )
            except ValueError as exc:
                failures.append(f"{COMPOSER_TEXT_VIEW}: {exc}")
            else:
                if not re.search(r"\bNotificationCenter\s*\.\s*default\s*\.\s*removeObserver\s*\(", remove_body) or not re.search(
                    r"\b" + re.escape(observer_var) + r"\b", remove_body
                ):
                    failures.append(
                        f"{COMPOSER_TEXT_VIEW}: removeModelTextStorageObserver() must remove {observer_var!r} from NotificationCenter.default"
                    )

    # Check deinit removes the observer.
    try:
        _, _, deinit_body = extract_unique_block(
            class_body,
            r"\b(?:isolated\s+)?deinit\s*\{",
            "ComposerNSTextView.deinit",
        )
    except ValueError as exc:
        failures.append(f"{COMPOSER_TEXT_VIEW}: {exc}")
    else:
        if not re.search(r"\bNotificationCenter\s*\.\s*default\s*\.\s*removeObserver\s*\(", deinit_body):
            failures.append(
                f"{COMPOSER_TEXT_VIEW}: ComposerNSTextView.deinit must call NotificationCenter.default.removeObserver(...)"
            )
        if observer_var is not None and not re.search(r"\b" + re.escape(observer_var) + r"\b", deinit_body):
            failures.append(
                f"{COMPOSER_TEXT_VIEW}: ComposerNSTextView.deinit must remove stored observer {observer_var!r}"
            )


def check_callers(masked: str, failures: List[str]) -> None:
    try:
        _, _, did_change_body = extract_unique_block(
            masked,
            r"\bfunc\s+textDidChange\s*\([^)]*\)\s*\{",
            "ComposerTextView.Coordinator.textDidChange(_:)",
        )
    except ValueError as exc:
        failures.append(f"{COMPOSER_TEXT_VIEW}: {exc}")
    else:
        if not re.search(r"\btextView\s*\.\s*modelText\b", did_change_body):
            failures.append(
                f"{COMPOSER_TEXT_VIEW}: Coordinator.textDidChange no longer reads textView.modelText"
            )

    try:
        _, _, update_body = extract_unique_block(
            masked,
            r"\bfunc\s+updateNSView\s*\([^)]*\)\s*\{",
            "ComposerTextView.updateNSView(_:context:)",
        )
    except ValueError as exc:
        failures.append(f"{COMPOSER_TEXT_VIEW}: {exc}")
    else:
        if not re.search(r"\btextView\s*\.\s*modelText\s*!=\s*text\b", update_body):
            failures.append(
                f"{COMPOSER_TEXT_VIEW}: ComposerTextView.updateNSView no longer compares textView.modelText != text"
            )


def main() -> int:
    path = ROOT / COMPOSER_TEXT_VIEW
    if not path.is_file():
        print(f"FAIL: missing source file: {COMPOSER_TEXT_VIEW}", file=sys.stderr)
        return 1

    masked = mask_comments_and_strings(path.read_text(encoding="utf-8"))
    failures: List[str] = []

    try:
        _, _, class_body = extract_unique_block(
            masked,
            r"\bfinal\s+class\s+ComposerNSTextView\s*:\s*NSTextView\s*\{",
            "final class ComposerNSTextView: NSTextView",
        )
    except ValueError as exc:
        print(f"FAIL: {COMPOSER_TEXT_VIEW}: {exc}", file=sys.stderr)
        return 1

    check_attachment_count(class_body, failures)
    cached_text_var, cached_storage_var = check_model_text_cache(class_body, failures)
    check_storage_observer_and_deinit(class_body, cached_text_var, cached_storage_var, failures)
    check_callers(masked, failures)

    if failures:
        for failure in failures:
            print(f"FAIL: {failure}", file=sys.stderr)
        return 1

    print(
        "PASS: composer_typing_checks "
        "(attachmentCount attribute-run scan, memoized modelText cache, "
        "storage-bound didProcessEditingNotification invalidation, deinit cleanup)"
    )
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
