#!/usr/bin/env python3
"""The window's layout never reaches into a chat column it is nested in.

Builds a standalone AppKit harness shaped like the main window: a root NSHostingView whose
tree (ZStack > HStack > ZStack > flexible frame) sizes a representable pane, and a column
NSHostingView inside that pane, the way `ThreadColumns` hosts chat columns. A column action
forces a window layout pass while the column is still laying out, the nesting behind the
"laid out reentrantly" faults that left replies blank. The pane counts the constraint passes
SwiftUI runs over it from inside that action.

Two processes run: a control pane that leaves `sizeThatFits` unanswered (the harness must
reproduce the descent there, or it proves nothing on this macOS), and a pane answering with
the production `ThreadColumns.sizeThatFits` body extracted from RootView.swift (no descent,
same frames). The production pane also reports the nesting through the production
`HostNestingSentinel` (extracted from WindowManager.swift): its log lines are read back, and
`atos` must resolve a frame of the recorded stack to the call that forced the window pass,
the way a field record is read. No window is ever ordered on screen and the app never
activates.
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
ROOT_VIEW = "Tivano/App/Views/RootView.swift"
WINDOW_MANAGER = "Tivano/App/Window/WindowManager.swift"
SENTINEL_MARKER = "enum HostNestingSentinel {"
SENTINEL_LINE = re.compile(r"chat pane sized inside a chat column's layout #(\d+)(?: stack (\d+)/(\d+): (.+))?")
FRAME = re.compile(r"(?:(\S+)\+)?0x([0-9a-f]+)")
STRUCT_MARKER = "private struct ThreadColumns: NSViewRepresentable {"
SIZE_MARKER = "func sizeThatFits(_ proposal: ProposedViewSize, nsView: NSView, context: Context) -> CGSize? {"
HINT = (
    "HINT: this check guards a render-path invariant behind the blank-reply bug "
    "(docs/performance/render-path-invariants.md). If your design makes the rule "
    "obsolete, change the check in the same commit with evidence (control reproduces "
    "the fault, new code shows zero) instead of working around it."
)


def mask_comments_and_strings(source: str) -> str:
    pattern = re.compile(r'//[^\n]*|/\*[\s\S]*?\*/|"""[\s\S]*?"""|"(?:\\.|[^"\\])*"')
    return pattern.sub(lambda match: re.sub(r"[^\n]", " ", match.group(0)), source)


def unique_index(source: str, marker: str, start: int = 0, end: Optional[int] = None, path: str = ROOT_VIEW) -> int:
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


def production_size_body() -> str:
    source = (ROOT / ROOT_VIEW).read_text()
    masked = mask_comments_and_strings(source)
    struct_start = unique_index(source, STRUCT_MARKER)
    struct_end = block_end(masked, masked.index("{", struct_start))
    size_start = unique_index(source, SIZE_MARKER, struct_start, struct_end)
    opening = size_start + len(SIZE_MARKER) - 1
    body = source[opening + 1 : block_end(masked, opening) - 1].strip()
    if not body:
        raise RuntimeError(f"{ROOT_VIEW} ThreadColumns.sizeThatFits has an empty body")
    return body


def production_sentinel() -> str:
    source = (ROOT / WINDOW_MANAGER).read_text()
    masked = mask_comments_and_strings(source)
    start = unique_index(source, SENTINEL_MARKER, path=WINDOW_MANAGER)
    if not source[:start].rstrip().endswith("@MainActor"):
        raise RuntimeError(f"{WINDOW_MANAGER} HostNestingSentinel is no longer @MainActor")
    return "@MainActor\n" + source[start : block_end(masked, start + len(SENTINEL_MARKER) - 1)]


HARNESS = r'''
import AppKit
import OSLog
import os
import SwiftUI

@MainActor @Observable final class Shared {
    var rootValue = 0
    var columnWidth: CGFloat = 100
}
@MainActor let shared = Shared()
@MainActor var triggerDepth = 0
@MainActor var triggers = 0
@MainActor var triggersInColumnLayout = 0
@MainActor var harnessColumnLayoutDepth = 0
@MainActor var harnessColumnPass = 0
@MainActor var rootBodiesInTrigger = 0
@MainActor var paneQueriesInTrigger = 0
@MainActor var windowRef: NSWindow?
let answersSize = CommandLine.arguments.contains("production")

/// Stand-in for the app's host class: the counters the production sizing and sentinel read.
@MainActor enum FrameHostingView {
    static var columnLayoutDepth: Int { harnessColumnLayoutDepth }
    static var columnPass: Int { harnessColumnPass }
}

__PRODUCTION_SENTINEL__

/// The production sentinel's lines, read back from this process's log as `log show` would.
func sentinelLines(since start: Date) -> [String] {
    do {
        let store = try OSLogStore(scope: .currentProcessIdentifier)
        return try store.getEntries(at: store.position(date: start)).compactMap {
            guard let entry = $0 as? OSLogEntryLog, entry.category == "host-nesting" else { return nil }
            return entry.composedMessage
        }
    } catch {
        return ["unreadable"]
    }
}

/// SwiftUI's own fault for a skipped pass, read back from this process's log: the field signature.
func reentrantLayoutFaults(since start: Date) -> Int {
    do {
        let store = try OSLogStore(scope: .currentProcessIdentifier)
        let entries = try store.getEntries(at: store.position(date: start),
                                           matching: NSPredicate(format: "composedMessage CONTAINS %@", "laid out reentrantly"))
        return entries.reduce(0) { count, _ in count + 1 }
    } catch {
        return -1
    }
}

final class Pane: NSView {
    override func updateConstraintsForSubtreeIfNeeded() {
        MainActor.assumeIsolated { if triggerDepth > 0 { paneQueriesInTrigger += 1 } }
        super.updateConstraintsForSubtreeIfNeeded()
    }
}

final class ColumnHost: NSHostingView<ColumnContent> {
    override func layout() {
        if harnessColumnLayoutDepth == 0 { harnessColumnPass &+= 1 }
        harnessColumnLayoutDepth += 1
        defer { harnessColumnLayoutDepth -= 1 }
        super.layout()
    }
}

/// Stands in for whatever, inside a column's update, forces the window to lay out. Kept out
/// of line so the sentinel's recorded stack has a frame that names it.
@inline(never) @MainActor func forceWindowPass() {
    triggers += 1
    if harnessColumnLayoutDepth > 0 { triggersInColumnLayout += 1 }
    triggerDepth += 1
    defer { triggerDepth -= 1 }
    // Twice: one column update can force more than one window pass, and the sentinel still
    // records the column pass once.
    for _ in 0..<2 {
        shared.rootValue += 1
        windowRef?.layoutIfNeeded()
    }
}

struct ColumnContent: View {
    var body: some View {
        VStack {
            Color.red.frame(width: shared.columnWidth, height: 40)
                .onGeometryChange(for: CGFloat.self, of: { $0.size.width }) { _ in forceWindowPass() }
            Text("column")
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

@MainActor let columnHost = ColumnHost(rootView: ColumnContent())

struct ControlColumns: NSViewRepresentable {
    let value: Int
    func makeNSView(context: Context) -> NSView { makePane() }
    func updateNSView(_ pane: NSView, context: Context) { columnHost.frame = pane.bounds }
}

struct ProductionColumns: NSViewRepresentable {
    let value: Int
    func makeNSView(context: Context) -> NSView { makePane() }
    func updateNSView(_ pane: NSView, context: Context) { columnHost.frame = pane.bounds }
    func sizeThatFits(_ proposal: ProposedViewSize, nsView: NSView, context: Context) -> CGSize? {
        __PRODUCTION_BODY__
    }
}

@MainActor func makePane() -> NSView {
    let pane = Pane()
    columnHost.sizingOptions = []
    columnHost.autoresizingMask = [.width, .height]
    pane.addSubview(columnHost)
    return pane
}

/// RootView > standardLayout > DetailView > ThreadColumns, reduced to its layout.
struct RootContent: View {
    var body: some View {
        let value = shared.rootValue
        let _ = { if triggerDepth > 0 { rootBodiesInTrigger += 1 } }()
        ZStack {
            HStack(spacing: 0) {
                Color.blue.frame(width: 50 + CGFloat(value % 3))
                ZStack {
                    Group {
                        if answersSize { ProductionColumns(value: value) } else { ControlColumns(value: value) }
                    }
                    .frame(minWidth: 0, maxWidth: .infinity)
                }
            }
        }
    }
}

@main
struct Harness {
    @MainActor static func main() {
        let start = Date()
        let app = NSApplication.shared
        app.setActivationPolicy(.prohibited)
        let rootHost = NSHostingView(rootView: RootContent())
        rootHost.sizingOptions = []
        let window = NSWindow(contentRect: NSRect(x: -10000, y: -10000, width: 600, height: 400),
                              styleMask: [.titled, .resizable, .fullSizeContentView], backing: .buffered, defer: false)
        window.titlebarAppearsTransparent = true
        window.isReleasedWhenClosed = false
        window.contentView = rootHost
        windowRef = window
        window.layoutIfNeeded()
        columnHost.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))
        for step in 1...8 {
            shared.rootValue += 1
            shared.columnWidth = 100 + CGFloat(step * 10)
            columnHost.needsLayout = true
            columnHost.layoutSubtreeIfNeeded()
            RunLoop.main.run(until: Date().addingTimeInterval(0.03))
        }
        let pane = columnHost.superview?.frame ?? .zero
        let report: [String: Any] = [
            "triggers": triggers,
            "triggersInColumnLayout": triggersInColumnLayout,
            "rootBodiesInTrigger": rootBodiesInTrigger,
            "paneQueriesInTrigger": paneQueriesInTrigger,
            "reentrantFaults": reentrantLayoutFaults(since: start),
            "sentinel": sentinelLines(since: start),
            "pane": [pane.width, pane.height],
            "column": [columnHost.frame.width, columnHost.frame.height],
            "windowVisible": window.isVisible,
            "appActive": app.isActive,
        ]
        let data = try! JSONSerialization.data(withJSONObject: report)
        print(String(data: data, encoding: .utf8)!)
    }
}
'''


def run(binary: Path, mode: str) -> dict:
    result = subprocess.run([str(binary), mode], capture_output=True, text=True, timeout=60, check=True)
    lines = [line for line in result.stdout.splitlines() if line.startswith("{")]
    if len(lines) != 1:
        raise RuntimeError(f"{mode} harness printed no report: {result.stdout!r} {result.stderr!r}")
    return json.loads(lines[0])


def main() -> int:
    swift = (HARNESS.replace("__PRODUCTION_BODY__", production_size_body(), 1)
             .replace("__PRODUCTION_SENTINEL__", production_sentinel(), 1))
    failures = []

    def check(condition: bool, label: str) -> None:
        print(("PASS " if condition else "FAIL ") + label)
        if not condition:
            failures.append(label)

    with tempfile.TemporaryDirectory(prefix="tivano-host-nesting-") as directory:
        source = Path(directory) / "harness.swift"
        binary = Path(directory) / "harness"
        source.write_text(swift)
        subprocess.run(["xcrun", "swiftc", "-O", "-parse-as-library", str(source), "-o", str(binary)], check=True)
        control = run(binary, "control")
        production = run(binary, "production")
        records = [SENTINEL_LINE.fullmatch(line) for line in production["sentinel"]]
        first = [record for record in records if record and record.group(1) == "1" and record.group(2)]
        frames = [FRAME.fullmatch(token) for record in first for token in record.group(4).split()]
        own = sorted({int(frame.group(2), 16) for frame in frames if frame and frame.group(1) == "harness"})
        symbols = subprocess.run(["atos", "-o", str(binary), "-l", "0x100000000", *[hex(0x100000000 + offset) for offset in own]],
                                 capture_output=True, text=True, timeout=120, stdin=subprocess.DEVNULL).stdout if own else ""

    for name, report in (("control", control), ("production", production)):
        check(report["triggers"] > 0 and report["triggersInColumnLayout"] == report["triggers"],
              f"{name}: every forced window pass starts inside the column's layout ({report['triggersInColumnLayout']}/{report['triggers']})")
        check(report["rootBodiesInTrigger"] > 0,
              f"{name}: the forced pass updates the root host inside the column's ({report['rootBodiesInTrigger']})")
        check(not report["windowVisible"] and not report["appActive"], f"{name}: no window on screen, app never active")
    for name, report in (("control", control), ("production", production)):
        if report["reentrantFaults"] < 0:
            raise RuntimeError(f"{name} harness could not read its own log (OSLogStore)")
    check(control["reentrantFaults"] > 0,
          f"control: SwiftUI skips the column's pass as reentrant ({control['reentrantFaults']} faults), the field signature")
    check(production["reentrantFaults"] == 0,
          f"production ThreadColumns.sizeThatFits: no reentrant layout faults ({production['reentrantFaults']})")
    check(control["paneQueriesInTrigger"] > 0,
          f"control: an unanswered pane is sized by a constraint pass over the column host ({control['paneQueriesInTrigger']}); "
          "the harness reproduces the field nesting on this macOS")
    check(production["paneQueriesInTrigger"] == 0,
          f"production ThreadColumns.sizeThatFits: the window pass never runs the column's constraint pass ({production['paneQueriesInTrigger']})")
    check(not control["sentinel"], f"control: an unanswered pane never reaches the sentinel ({len(control['sentinel'])} lines)")
    check(bool(records) and all(records),
          f"production sentinel: {len(records)} lines, every one in the recorded shape")
    numbers = [int(record.group(1)) for record in records if record]
    stacked = {number for number in numbers if number <= 3}
    single = [number for number in numbers if number > 3]
    check(bool(numbers) and sorted(set(numbers)) == list(range(1, max(numbers) + 1)) and max(numbers) <= production["triggers"]
          and len(single) == len(set(single)),
          f"production sentinel: one record per column pass ({max(numbers, default=0)} records; {production['triggers']} column passes forced the window)")
    check(bool(first) and sorted(int(record.group(2)) for record in first) == list(range(1, int(first[0].group(3)) + 1)),
          f"production sentinel: the first record carries its whole call stack ({len(first)} lines, stacked records {sorted(stacked)})")
    check(bool(frames) and all(frames), f"production sentinel: every recorded frame is image+0xoffset ({len(frames)} frames)")
    check("forceWindowPass" in symbols,
          f"production sentinel: atos resolves the recorded stack to the call that forced the window pass ({len(own)} harness frames)")
    check(control["pane"] == production["pane"] and control["column"] == production["column"],
          f"production sizing leaves the pane and column frames unchanged ({production['pane']} vs {control['pane']})")
    if failures:
        print(f"{len(failures)} host nesting checks failed.")
        print(HINT)
        return 1
    print("host nesting harness checks passed.")
    return 0


if __name__ == "__main__":
    try:
        raise SystemExit(main())
    except Exception:
        sys.stdout.flush()
        traceback.print_exc()
        print(HINT, file=sys.stderr)
        raise SystemExit(1)
