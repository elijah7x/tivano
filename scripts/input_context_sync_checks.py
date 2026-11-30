#!/usr/bin/env python3
"""Link paragraphs never sync AppKit input contexts, and unfocused composers stay silent too.

AppKit syncs text input contexts with the first responder (`+[NSTextInputContext
currentInputContext_withFirstResponderSync:]` and `+updateInputContexts`) whenever a text view
with a non-nil `inputContext` mutates its storage, changes selection, or turns editing off. When
focus moved since the last sync, deactivating the input method can wait for a reply in a nested
run loop inside a SwiftUI layout pass, re-entering the chat column's graph and leaving replies
blank.

Builds a standalone AppKit harness (`NSApplication` with `.prohibited` activation policy and an
offscreen window at `(-10000, -10000)` never ordered front) around `LinkShaped: NSTextView` and
`ComposerShaped: NSTextView`, populated with the production overrides extracted from
`LinkParagraphView.swift` and `ComposerTextView.swift`. First proves a plain editable
`NSTextView` reproduces the input-context syncs on this macOS, then verifies `LinkShaped`'s
pre-turn render phase and post-turn writes perform zero syncs while settling to read-only and
selectable after the deferred turn, and `ComposerShaped` performs zero syncs with a nil
`inputContext` whenever detached or unfocused while keeping a live `inputContext` and working
`insertText` when focused.
"""
from pathlib import Path
import json
import re
import subprocess
import sys
import tempfile
import traceback
from typing import Optional

ROOT = Path(__file__).resolve().parents[1]
LINK_PARAGRAPH_VIEW = "Tivano/UI/Markdown/LinkParagraphView.swift"
COMPOSER_TEXT_VIEW = "Tivano/App/Views/Composer/ComposerTextView.swift"
LINK_CLASS_MARKER = "final class LinkTextView: NSTextView {"
COMPOSER_CLASS_MARKER = "final class ComposerNSTextView: NSTextView {"
PENDING_SELECTABLE_MARKER = "private var pendingSelectable: Bool?"
IS_SELECTABLE_MARKER = "override var isSelectable: Bool {"
IS_EDITABLE_MARKER = "override var isEditable: Bool {"
INPUT_CONTEXT_MARKER = "override var inputContext: NSTextInputContext? {"
HINT = (
    "HINT: this check guards a render-path invariant behind the blank-reply bug "
    "(docs/performance/render-path-invariants.md). If your design makes the rule "
    "obsolete, change the check in the same commit with evidence (control reproduces "
    "the fault, new code shows zero) instead of working around it."
)


def mask_comments_and_strings(source: str) -> str:
    pattern = re.compile(r'//[^\n]*|/\*[\s\S]*?\*/|"""[\s\S]*?"""|"(?:\\.|[^"\\])*"')
    return pattern.sub(lambda match: re.sub(r"[^\n]", " ", match.group(0)), source)


def unique_index(source: str, marker: str, start: int = 0, end: Optional[int] = None, path: str = LINK_PARAGRAPH_VIEW) -> int:
    end = len(source) if end is None else end
    first = source.find(marker, start, end)
    if first < 0:
        raise RuntimeError(f"{path} missing marker: {marker!r}")
    if source.find(marker, first + len(marker), end) >= 0:
        raise RuntimeError(f"{path} marker is not unique: {marker!r}")
    return first


def block_end(masked: str, opening: int) -> int:
    depth = 0
    for pos in range(opening, len(masked)):
        if masked[pos] == "{":
            depth += 1
        elif masked[pos] == "}":
            depth -= 1
            if depth == 0:
                return pos + 1
    raise RuntimeError("unbalanced braces in an extracted declaration")


def extract_line(source: str, masked: str, marker: str, start: int, end: int, path: str) -> str:
    decl_start = unique_index(masked, marker, start, end, path=path)
    line_start = source.rfind("\n", start, decl_start)
    line_start = start if line_start < 0 else line_start + 1
    line_end = source.find("\n", decl_start, end)
    line_end = end if line_end < 0 else line_end
    if masked[line_start:decl_start].strip():
        raise RuntimeError(f"{path} unexpected tokens before {marker!r}")
    return source[decl_start:line_end].rstrip()


def extract_block(source: str, masked: str, marker: str, start: int, end: int, path: str) -> str:
    decl_start = unique_index(masked, marker, start, end, path=path)
    opening = decl_start + len(marker) - 1
    if masked[opening] != "{":
        raise RuntimeError(f"{path} marker does not end at '{{': {marker!r}")
    decl_end = block_end(masked, opening)
    if decl_end > end:
        raise RuntimeError(f"{path} block for {marker!r} extends past enclosing class")
    if not masked[opening + 1 : decl_end - 1].strip():
        raise RuntimeError(f"{path} empty body for {marker!r}")
    return source[decl_start:decl_end]


def link_declarations() -> str:
    source = (ROOT / LINK_PARAGRAPH_VIEW).read_text()
    masked = mask_comments_and_strings(source)
    class_start = unique_index(masked, LINK_CLASS_MARKER, path=LINK_PARAGRAPH_VIEW)
    class_end = block_end(masked, class_start + len(LINK_CLASS_MARKER) - 1)
    parts = [
        extract_line(source, masked, PENDING_SELECTABLE_MARKER, class_start, class_end, LINK_PARAGRAPH_VIEW),
        extract_block(source, masked, IS_SELECTABLE_MARKER, class_start, class_end, LINK_PARAGRAPH_VIEW),
        extract_block(source, masked, IS_EDITABLE_MARKER, class_start, class_end, LINK_PARAGRAPH_VIEW),
        extract_block(source, masked, INPUT_CONTEXT_MARKER, class_start, class_end, LINK_PARAGRAPH_VIEW),
    ]
    return "\n\n    ".join(parts)


def composer_declaration() -> str:
    source = (ROOT / COMPOSER_TEXT_VIEW).read_text()
    masked = mask_comments_and_strings(source)
    class_start = unique_index(masked, COMPOSER_CLASS_MARKER, path=COMPOSER_TEXT_VIEW)
    class_end = block_end(masked, class_start + len(COMPOSER_CLASS_MARKER) - 1)
    return extract_block(source, masked, INPUT_CONTEXT_MARKER, class_start, class_end, COMPOSER_TEXT_VIEW)


HARNESS = r'''
import AppKit
import ObjectiveC

enum Counter {
    nonisolated(unsafe) static var syncs = 0
    nonisolated(unsafe) static var updates = 0
}

extension NSTextInputContext {
    @objc dynamic class func counted_currentInputContext_withFirstResponderSync(_ sync: Bool) -> NSTextInputContext? {
        Counter.syncs += 1
        return counted_currentInputContext_withFirstResponderSync(sync)
    }

    @objc dynamic class func counted_updateInputContexts() {
        Counter.updates += 1
        counted_updateInputContexts()
    }
}

func installInputContextCounters() {
    guard let originalSync = class_getClassMethod(
              NSTextInputContext.self,
              NSSelectorFromString("currentInputContext_withFirstResponderSync:")
          ),
          let countedSync = class_getClassMethod(
              NSTextInputContext.self,
              #selector(NSTextInputContext.counted_currentInputContext_withFirstResponderSync(_:))
          ),
          let originalUpdate = class_getClassMethod(
              NSTextInputContext.self,
              NSSelectorFromString("updateInputContexts")
          ),
          let countedUpdate = class_getClassMethod(
              NSTextInputContext.self,
              #selector(NSTextInputContext.counted_updateInputContexts)
          ) else {
        fatalError("NSTextInputContext class methods for swizzling not found")
    }
    method_exchangeImplementations(originalSync, countedSync)
    method_exchangeImplementations(originalUpdate, countedUpdate)
}

struct Delta {
    let syncs: Int
    let updates: Int

    var json: [String: Int] {
        ["syncs": syncs, "updates": updates]
    }
}

@MainActor func measure(_ body: () -> Void) -> Delta {
    let startSyncs = Counter.syncs
    let startUpdates = Counter.updates
    body()
    return Delta(syncs: Counter.syncs - startSyncs, updates: Counter.updates - startUpdates)
}

final class LinkShaped: NSTextView {
    __LINK_DECLARATIONS__

    override init(frame frameRect: NSRect, textContainer container: NSTextContainer?) {
        super.init(frame: frameRect, textContainer: container)
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        DispatchQueue.main.async { [weak self] in
            self?.isEditable = false
        }
        isSelectable = true
    }

    required init?(coder: NSCoder) {
        nil
    }
}

final class ComposerShaped: NSTextView {
    __COMPOSER_DECLARATION__
}

@main
struct Harness {
    @MainActor static func main() {
        let app = NSApplication.shared
        app.setActivationPolicy(.prohibited)

        let window = NSWindow(
            contentRect: NSRect(x: -10000, y: -10000, width: 600, height: 400),
            styleMask: [.titled, .resizable],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        let contentView = NSView(frame: NSRect(x: 0, y: 0, width: 600, height: 400))
        window.contentView = contentView

        installInputContextCounters()

        // 1. Control: plain editable and plain read-only NSTextView.
        let plain = NSTextView(frame: NSRect(x: 0, y: 0, width: 240, height: 40))
        let controlWrite = measure {
            plain.textStorage!.setAttributedString(NSAttributedString(string: "hello"))
        }
        let controlDisableEditable = measure {
            plain.isEditable = false
        }
        let plainReadOnly = NSTextView(frame: NSRect(x: 0, y: 0, width: 240, height: 40))
        plainReadOnly.isEditable = false
        let controlReadOnlyContextNil = plain.inputContext == nil && plainReadOnly.inputContext == nil

        // 2. LinkTextView render phase (before any run loop turn) and deferred turn.
        var link: LinkShaped!
        var linkRenderContextNil = false
        var linkRenderEditable = false
        let linkRender = measure {
            let view = LinkShaped(frame: NSRect(x: 0, y: 0, width: 200, height: 40))
            view.textStorage!.setAttributedString(NSAttributedString(string: "hello"))
            view.textStorage!.append(NSAttributedString(string: " world"))
            view.setSelectedRange(NSRange(location: 0, length: 3))
            view.isSelectable = false
            view.isSelectable = true
            contentView.addSubview(view)
            view.frame = NSRect(x: 0, y: 0, width: 260, height: 50)
            linkRenderContextNil = view.inputContext == nil
            linkRenderEditable = view.isEditable
            link = view
        }

        let linkDeferredTurn = measure {
            RunLoop.main.run(until: Date().addingTimeInterval(0.1))
        }
        let linkAfterTurnEditable = link.isEditable
        let linkAfterTurnSelectable = link.isSelectable
        let linkPostTurnWrites = measure {
            link.textStorage!.setAttributedString(NSAttributedString(string: "updated reply"))
            link.setSelectedRange(NSRange(location: 0, length: 7))
        }

        // 3. ComposerNSTextView unfocused (detached and in-window) vs focused.
        var composer: ComposerShaped!
        var composerDetachedContextNil = false
        let composerDetached = measure {
            let view = ComposerShaped(frame: NSRect(x: 0, y: 80, width: 240, height: 60))
            view.string = "draft"
            composerDetachedContextNil = view.inputContext == nil
            composer = view
        }

        let other = NSTextView(frame: NSRect(x: 0, y: 160, width: 240, height: 60))
        other.string = "other"
        contentView.addSubview(other)
        let otherFocused = window.makeFirstResponder(other)

        var composerUnfocusedContextNil = false
        let composerUnfocusedInWindow = measure {
            contentView.addSubview(composer)
            composer.textStorage!.append(NSAttributedString(string: "s"))
            composer.setSelectedRange(NSRange(location: 3, length: 0))
            composerUnfocusedContextNil = composer.inputContext == nil
        }

        let composerFocused = window.makeFirstResponder(composer)
        let composerFocusedContextNonNil = composer.inputContext != nil
        let composerBeforeInsert = composer.string
        composer.insertText("y", replacementRange: NSRange(location: NSNotFound, length: 0))
        let composerAfterInsert = composer.string

        let refocusedOther = window.makeFirstResponder(other)
        let composerAfterBlurContextNil = composer.inputContext == nil

        let report: [String: Any] = [
            "controlWrite": controlWrite.json,
            "controlDisableEditable": controlDisableEditable.json,
            "controlReadOnlyContextNil": controlReadOnlyContextNil,
            "linkRender": linkRender.json,
            "linkRenderContextNil": linkRenderContextNil,
            "linkRenderEditable": linkRenderEditable,
            "linkDeferredTurn": linkDeferredTurn.json,
            "linkAfterTurnEditable": linkAfterTurnEditable,
            "linkAfterTurnSelectable": linkAfterTurnSelectable,
            "linkPostTurnWrites": linkPostTurnWrites.json,
            "composerDetached": composerDetached.json,
            "composerDetachedContextNil": composerDetachedContextNil,
            "otherFocused": otherFocused,
            "composerUnfocusedInWindow": composerUnfocusedInWindow.json,
            "composerUnfocusedContextNil": composerUnfocusedContextNil,
            "composerFocused": composerFocused,
            "composerFocusedContextNonNil": composerFocusedContextNonNil,
            "composerBeforeInsert": composerBeforeInsert,
            "composerAfterInsert": composerAfterInsert,
            "refocusedOther": refocusedOther,
            "composerAfterBlurContextNil": composerAfterBlurContextNil,
            "windowVisible": window.isVisible,
            "appActive": NSApp.isActive,
        ]
        let data = try! JSONSerialization.data(withJSONObject: report)
        print(String(data: data, encoding: .utf8)!)
    }
}
'''


def run_harness(binary: Path) -> dict:
    result = subprocess.run([str(binary)], capture_output=True, text=True, timeout=60, check=True)
    lines = [line for line in result.stdout.splitlines() if line.startswith("{")]
    if len(lines) != 1:
        raise RuntimeError(f"harness printed no JSON report: {result.stdout!r} {result.stderr!r}")
    return json.loads(lines[0])


def main() -> int:
    swift = (HARNESS
             .replace("__LINK_DECLARATIONS__", link_declarations(), 1)
             .replace("__COMPOSER_DECLARATION__", composer_declaration(), 1))
    failures = []

    def check(condition: bool, label: str, fail_detail: Optional[str] = None) -> None:
        if condition:
            print(f"PASS {label}")
        else:
            message = f"{label}; {fail_detail}" if fail_detail else label
            print(f"FAIL {message}")
            failures.append(message)

    with tempfile.TemporaryDirectory(prefix="tivano-input-context-sync-") as directory:
        source = Path(directory) / "harness.swift"
        binary = Path(directory) / "harness"
        source.write_text(swift)
        subprocess.run(["xcrun", "swiftc", "-O", "-parse-as-library", str(source), "-o", str(binary)], check=True)
        report = run_harness(binary)

    hazard_note = "the harness cannot reproduce the hazard on this macOS, so it proves nothing"
    control_write = report["controlWrite"]["syncs"]
    control_disable = report["controlDisableEditable"]["syncs"]
    check(
        control_write >= 1,
        f"control: plain editable NSTextView syncs input context on setAttributedString ({control_write} syncs)",
        hazard_note,
    )
    check(
        control_disable >= 1,
        f"control: plain editable NSTextView syncs input context on isEditable=false ({control_disable} syncs)",
        hazard_note,
    )
    check(report["controlReadOnlyContextNil"], "control: plain read-only NSTextView has nil inputContext")

    link_render = report["linkRender"]
    check(
        link_render["syncs"] == 0 and link_render["updates"] == 0,
        f"link render phase: zero syncs and updates ({link_render['syncs']} syncs, {link_render['updates']} updates)",
    )
    check(report["linkRenderContextNil"], "link render phase: inputContext is nil")
    check(report["linkRenderEditable"], "link render phase: still editable before the deferred turn")

    deferred = report["linkDeferredTurn"]
    check(
        not report["linkAfterTurnEditable"] and report["linkAfterTurnSelectable"],
        f"link after deferred turn: read-only and selectable (deferred turn recorded {deferred['syncs']} syncs, {deferred['updates']} updates)",
    )
    link_post = report["linkPostTurnWrites"]
    check(
        link_post["syncs"] == 0,
        f"link post-turn writes: zero syncs ({link_post['syncs']} syncs, {link_post['updates']} updates)",
    )

    composer_detached = report["composerDetached"]
    composer_unfocused = report["composerUnfocusedInWindow"]
    check(
        composer_detached["syncs"] == 0 and report["composerDetachedContextNil"],
        f"composer without window: zero syncs ({composer_detached['syncs']} syncs) and nil inputContext",
    )
    check(
        report["otherFocused"] and composer_unfocused["syncs"] == 0 and report["composerUnfocusedContextNil"],
        f"composer unfocused in window: zero syncs ({composer_unfocused['syncs']} syncs) and nil inputContext",
    )
    check(
        report["composerFocused"] and report["composerFocusedContextNonNil"],
        "composer focused: inputContext is non-nil",
    )
    before_insert = report["composerBeforeInsert"]
    after_insert = report["composerAfterInsert"]
    check(
        after_insert != before_insert and after_insert == "drayfts",
        f"composer focused: insertText updates text ({before_insert!r} -> {after_insert!r})",
    )
    check(
        report["refocusedOther"] and report["composerAfterBlurContextNil"],
        "composer after focus leaves: inputContext is nil again",
    )
    check(
        not report["windowVisible"] and not report["appActive"],
        "harness: no window visible, app never active",
    )

    if failures:
        print(f"{len(failures)} input context sync checks failed.")
        print(HINT)
        return 1
    print("input context sync checks passed.")
    return 0


if __name__ == "__main__":
    try:
        raise SystemExit(main())
    except Exception:
        sys.stdout.flush()
        traceback.print_exc()
        print(HINT, file=sys.stderr)
        raise SystemExit(1)
