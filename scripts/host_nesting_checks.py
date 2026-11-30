#!/usr/bin/env python3
"""A representable whose view holds another SwiftUI host must answer `sizeThatFits`.

SwiftUI sizes an NSViewRepresentable that leaves `sizeThatFits` unanswered from its layout
traits, and getting those runs AppKit's constraint pass (`updateConstraintsForSubtreeIfNeeded`)
over the representable's whole view tree, the hosting views nested in it included. When the
outer host lays out while a nested host is still rendering, SwiftUI skips the nested host's
pass ("NSHostingView is being laid out reentrantly") and the hosts under it update against a
half-updated graph: the blank reply gaps of 3.0.x (docs/performance/text-display-structure.md).

Static and read-only: masks comments and strings, finds every NSViewRepresentable and
NSViewControllerRepresentable, follows the view type its `makeNSView` returns, and fails when
one that adds a SwiftUI host as a subview has no `sizeThatFits`. Fails explicitly when the
known nesting representables are not found, so a parser drift cannot pass silently.

Also: turning a text view's editing off (`isEditable = false`) makes AppKit sync the input
contexts, which can deactivate the input method and wait for its reply in a nested run loop.
Text views are made while a chat column lays out, and SwiftUI's transaction observers ran in
that nested loop inside the column's pass (the blank replies of 3.0.36). Every such assignment
under Tivano/ must sit in a `DispatchQueue.main.async` closure; finding none fails explicitly.
Turning selection off on a still-editable view does the same, so LinkTextView must keep holding
selection changes until its deferred read-only turn.

And an editable NSTextView's `inputContext` syncs the input method with the first responder on
every text or selection change, including the initial text written during a chat column's layout
(the blank replies of 3.0.37). Every NSTextView subclass under Tivano/ must declare
`override var inputContext` in its own body (finding zero subclasses fails explicitly):
LinkTextView's `override var inputContext: NSTextInputContext? {` body must normalize to `nil`,
and ComposerNSTextView's must gate `super.inputContext` on `window?.firstResponder === self`.
"""
from pathlib import Path
import re
import sys
import traceback

ROOT = Path(__file__).resolve().parents[1]
SOURCES = ROOT / "Tivano"
# Representables known to nest a host; detection must keep finding them.
KNOWN_NESTING = {"ThreadColumns", "BreathingTitle"}
HOST_TYPES = r"(?:FrameHostingView|NSHostingView)"
HINT = (
    "HINT: this check guards a render-path invariant behind the blank-reply bug "
    "(docs/performance/render-path-invariants.md). If your design makes the rule "
    "obsolete, change the check in the same commit with evidence (control reproduces "
    "the fault, new code shows zero) instead of working around it."
)


def mask_comments_and_strings(source: str) -> str:
    pattern = re.compile(r'//[^\n]*|/\*[\s\S]*?\*/|"""[\s\S]*?"""|"(?:\\.|[^"\\])*"')
    return pattern.sub(lambda match: re.sub(r"[^\n]", " ", match.group(0)), source)


def body_end(masked: str, opening: int, where: str) -> int:
    depth = 0
    for pos in range(opening, len(masked)):
        ch = masked[pos]
        if ch == "{":
            depth += 1
        elif ch == "}":
            depth -= 1
            if depth == 0:
                return pos + 1
    raise RuntimeError(f"unbalanced braces in {where}")


DECLARATION = re.compile(
    r"\b(?:(?:private|fileprivate|internal|public|open|final)\s+)*"
    r"(struct|class)\s+([A-Za-z_][A-Za-z0-9_]*)(\s*<[^>{]*>)?\s*(:[^{]*)?\{"
)
OWN_INPUT_CONTEXT = re.compile(r"\boverride\s+(?:(?:public|open|internal)\s+)?var\s+inputContext\b")
TYPED_INPUT_CONTEXT = re.compile(
    r"\boverride\s+(?:(?:public|open|internal)\s+)?var\s+inputContext\s*:\s*NSTextInputContext\?\s*\{"
)


def is_nstextview_subclass(inheritance: str) -> bool:
    if not inheritance.startswith(":"):
        return False
    clause = re.split(r"\bwhere\b", inheritance[1:], maxsplit=1)[0]
    return any(re.fullmatch(r"(?:AppKit\.)?NSTextView", item.strip()) for item in clause.split(","))


def shallow_class_body(body: str) -> str:
    """Keep only brace-depth-1 tokens of a `{ ... }` type body (plus the `{}` delimiting depth 2)."""
    out = []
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


def declarations(path: Path, masked: str):
    for match in DECLARATION.finditer(masked):
        opening = match.end() - 1
        end = body_end(masked, opening, f"{path.relative_to(ROOT)} near {match.group(2)}")
        yield match.group(1), match.group(2), match.group(4) or "", masked[opening:end]


def nests_host(body: str) -> bool:
    """A host created and added as a subview in the same body."""
    names = set()
    for match in re.finditer(r"\b(?:let|var)\s+([A-Za-z_][A-Za-z0-9_]*)\s*(?::[^=\n]*)?=\s*" + HOST_TYPES + r"\s*[(<]", body):
        names.add(match.group(1))
    for match in re.finditer(r"\b(?:self\.)?([A-Za-z_][A-Za-z0-9_]*)\s*=\s*" + HOST_TYPES + r"\s*[(<]", body):
        names.add(match.group(1))
    return any(re.search(r"addSubview\(\s*(?:self\.)?" + re.escape(name) + r"\b", body) for name in names)


DEFERRED = re.compile(r"DispatchQueue\.main\.async\s*\{")
NON_EDITABLE = re.compile(r"\bisEditable\s*=\s*false\b")


def editability_failures() -> tuple[int, list[str]]:
    found, failures = 0, []
    for path in sorted(SOURCES.rglob("*.swift")):
        masked = mask_comments_and_strings(path.read_text())
        closures = []
        for match in DEFERRED.finditer(masked):
            opening = match.end() - 1
            closures.append((opening, body_end(masked, opening, f"{path.relative_to(ROOT)} async closure")))
        for match in NON_EDITABLE.finditer(masked):
            found += 1
            if not any(start < match.start() < end for start, end in closures):
                line = masked.count("\n", 0, match.start()) + 1
                failures.append(f"{path.relative_to(ROOT)}:{line}: isEditable = false outside a DispatchQueue.main.async closure "
                                "(syncs the input method, which can spin a nested run loop inside a SwiftUI pass)")
    return found, failures


def main() -> int:
    types: dict[str, list[tuple[str, str]]] = {}
    representables = []
    text_views: list[tuple[str, str, str]] = []
    for path in sorted(SOURCES.rglob("*.swift")):
        source = path.read_text()
        masked = mask_comments_and_strings(source)
        rel = str(path.relative_to(ROOT))
        for kind, name, inheritance, body in declarations(path, masked):
            types.setdefault(name, []).append((rel, body))
            if kind == "struct" and re.search(r"\bNSView(?:Controller)?Representable\b", inheritance):
                representables.append((rel, name, body))
            if kind == "class" and is_nstextview_subclass(inheritance):
                text_views.append((rel, name, body))
    if not representables:
        raise RuntimeError("found no NSViewRepresentable declarations under Tivano/")

    nesting = []
    failures = []
    for path, name, body in representables:
        bodies = [body]
        made = re.search(r"func\s+makeNSView(?:Controller)?\s*\([^)]*\)\s*->\s*([A-Za-z_][A-Za-z0-9_]*)", body)
        if made:
            bodies += [other for _, other in types.get(made.group(1), [])]
        if not any(nests_host(candidate) for candidate in bodies):
            continue
        nesting.append(name)
        if not re.search(r"\bfunc\s+sizeThatFits\s*\(", body):
            failures.append(f"{path}: {name} adds a SwiftUI host as a subview but does not answer sizeThatFits")

    editable_found, editable_failures = editability_failures()
    if editable_found == 0:
        raise RuntimeError("found no isEditable = false under Tivano/; LinkTextView's read-only setup moved, update the check")
    failures += editable_failures
    # Selection turned off on a still-editable text view turns editing off too (same sync);
    # LinkTextView holds such a request until its deferred turn.
    link = mask_comments_and_strings((SOURCES / "UI/Markdown/LinkParagraphView.swift").read_text())
    for required in ("override var isSelectable", "override var isEditable", "pendingSelectable"):
        if required not in link:
            failures.append(f"Tivano/UI/Markdown/LinkParagraphView.swift: LinkTextView no longer has {required!r}; "
                            "selection changes before its deferred read-only turn would sync the input method mid-render")

    if not text_views:
        failures.append("found no NSTextView subclasses under Tivano/; update the parser or check")
    text_views_by_name: dict[str, list[tuple[str, str]]] = {}
    for path, name, body in text_views:
        text_views_by_name.setdefault(name, []).append((path, body))
        shallow = shallow_class_body(body)
        if not OWN_INPUT_CONTEXT.search(shallow):
            failures.append(f"{path}: {name} subclasses NSTextView without 'override var inputContext' in its own body")

    for target in ("LinkTextView", "ComposerNSTextView"):
        entries = text_views_by_name.get(target, [])
        if len(entries) != 1:
            failures.append(f"expected exactly 1 NSTextView subclass named {target} under Tivano/, found {len(entries)}")
            continue
        path, body = entries[0]
        shallow = shallow_class_body(body)
        matches = list(TYPED_INPUT_CONTEXT.finditer(shallow))
        if len(matches) != 1:
            failures.append(
                f"{path}: {target} must declare 'override var inputContext: NSTextInputContext? {{' once in its own body "
                f"(found {len(matches)})"
            )
            continue
        opening = matches[0].end() - 1
        end = body_end(body, opening, f"{path} {target}.inputContext")
        normalized = " ".join(body[opening + 1 : end - 1].split())
        if target == "LinkTextView" and normalized != "nil":
            failures.append(
                f"{path}: LinkTextView's 'override var inputContext: NSTextInputContext? {{' body must normalize to 'nil', "
                f"got {normalized!r}"
            )
        elif target == "ComposerNSTextView":
            missing_parts = [
                part for part in ("window?.firstResponder === self", "super.inputContext") if part not in normalized
            ]
            if missing_parts:
                failures.append(
                    f"{path}: ComposerNSTextView's 'override var inputContext: NSTextInputContext? {{' body missing "
                    f"{', '.join(repr(part) for part in missing_parts)} (got {normalized!r})"
                )

    missing = KNOWN_NESTING - set(nesting)
    if missing:
        raise RuntimeError(f"nesting detection no longer finds {sorted(missing)}; update the parser or KNOWN_NESTING")
    for failure in failures:
        print(f"FAIL {failure}")
    if failures:
        print(HINT)
        return 1
    subclass_names = ", ".join(sorted(name for _, name, _ in text_views))
    print(f"PASS {len(nesting)} nesting representables answer sizeThatFits ({', '.join(sorted(nesting))}); "
          f"{len(representables)} representables scanned; {editable_found} isEditable = false deferred to the main queue; "
          f"{len(text_views)} NSTextView subclasses override inputContext ({subclass_names})")
    return 0


if __name__ == "__main__":
    try:
        sys.exit(main())
    except Exception:
        sys.stdout.flush()
        traceback.print_exc()
        print(HINT, file=sys.stderr)
        sys.exit(1)
