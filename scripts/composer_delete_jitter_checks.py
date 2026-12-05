#!/usr/bin/env python3
"""Composer shrinking across a line wrap never bounces or flashes a scrollbar.

Two AppKit behaviors combined to make deleting text across a 2->1 line wrap in the
composer or Quick Chat bounce continuously:
1. `ComposerNSTextView` overrides `draw(_:)` for its placeholder, which forces TextKit 1.
   On Chinese input, TextKit 1 substitutes PingFang for the system font at index 0, so
   `textView.font?.fontName != font.fontName` fired on every keystroke and re-triggered
   height updates.
2. When `NSScrollView` has `hasVerticalScroller = true` and `scrollerStyle = .legacy`,
   shrinking `scrollView.frame.height` from 2 lines (`h2`) to 1 line (`h1`) leaves the
   text view's frame height at `h2`, which makes `tile()` unhide a legacy vertical
   scroller, stealing horizontal width from the text view and bouncing the text back to
   2 lines (`h2`).

This check runs static source assertions on comment/string-masked
`Tivano/App/Views/Composer/ComposerTextView.swift`, then extracts the real production
`ComposerScrollView` class into a standalone headless AppKit harness (only touching
`NSApplication.shared`, no windows, no focus stealing) and verifies:
  (a) Control 1: TextKit 1 Chinese font fallback drifts `tv.font` while `baseFont` stays stable.
  (b) Control 2: plain legacy `NSScrollView` reproduces the wrap bounce at critical width `w`.
  (c) Experiment: production `ComposerScrollView` locks `.overlay` scroller style, keeps
      width constant with zero scrollbar flicker across 2->1 backspace deletion, and enables
      overlay scrolling on 8-line overflow then cleanly disables it and resets scroll origin
      when deleted back to 3 lines.
"""
from __future__ import annotations

import json
from pathlib import Path
import re
import subprocess
import sys
import tempfile
import traceback
from typing import Optional

ROOT = Path(__file__).resolve().parents[1]
COMPOSER_TEXT_VIEW = "Tivano/App/Views/Composer/ComposerTextView.swift"

SCROLL_CLASS_MARKER = "final class ComposerScrollView: NSScrollView {"
SCROLLER_STYLE_MARKER = "override var scrollerStyle: NSScroller.Style {"
TEXT_VIEW_CLASS_MARKER = "final class ComposerNSTextView: NSTextView {"
BASE_FONT_MARKER = "var baseFont: NSFont"
MEASURED_HEIGHT_MARKER = "var measuredHeight: CGFloat"
BASE_FONT_COMPARE_MARKER = "textView.baseFont.fontName != font.fontName"
OLD_FONT_COMPARE_MARKER = "textView.font?.fontName != font.fontName"


def mask_comments_and_strings(source: str) -> str:
    pattern = re.compile(r'//[^\n]*|/\*[\s\S]*?\*/|"""[\s\S]*?"""|"(?:\\.|[^"\\])*"')
    return pattern.sub(lambda match: re.sub(r"[^\n]", " ", match.group(0)), source)


def unique_index(
    source: str,
    marker: str,
    start: int = 0,
    end: Optional[int] = None,
    path: str = COMPOSER_TEXT_VIEW,
) -> int:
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


def extract_block(
    source: str,
    masked: str,
    marker: str,
    start: int,
    end: int,
    path: str = COMPOSER_TEXT_VIEW,
) -> str:
    decl_start = unique_index(masked, marker, start, end, path=path)
    opening = decl_start + len(marker) - 1
    if masked[opening] != "{":
        raise RuntimeError(f"{path} marker does not end at '{{': {marker!r}")
    decl_end = block_end(masked, opening)
    if decl_end > end:
        raise RuntimeError(f"{path} block for {marker!r} extends past enclosing scope")
    if not masked[opening + 1 : decl_end - 1].strip():
        raise RuntimeError(f"{path} empty body for {marker!r}")
    return source[decl_start:decl_end]


def verify_source_and_extract_scroll_view() -> str:
    source_path = ROOT / COMPOSER_TEXT_VIEW
    if not source_path.is_file():
        raise RuntimeError(f"missing source file: {COMPOSER_TEXT_VIEW}")
    source = source_path.read_text(encoding="utf-8")
    masked = mask_comments_and_strings(source)

    scroll_start = unique_index(masked, SCROLL_CLASS_MARKER, path=COMPOSER_TEXT_VIEW)
    scroll_end = block_end(masked, scroll_start + len(SCROLL_CLASS_MARKER) - 1)
    if not masked[scroll_start + len(SCROLL_CLASS_MARKER) : scroll_end - 1].strip():
        raise RuntimeError(f"{COMPOSER_TEXT_VIEW} empty body for {SCROLL_CLASS_MARKER!r}")

    # Confirm scrollerStyle override exists uniquely in the file and inside ComposerScrollView.
    scroller_idx = unique_index(masked, SCROLLER_STYLE_MARKER, path=COMPOSER_TEXT_VIEW)
    if not (scroll_start <= scroller_idx < scroll_end):
        raise RuntimeError(
            f"{COMPOSER_TEXT_VIEW} {SCROLLER_STYLE_MARKER!r} is outside ComposerScrollView"
        )
    extract_block(source, masked, SCROLLER_STYLE_MARKER, scroll_start, scroll_end, COMPOSER_TEXT_VIEW)

    unique_index(masked, TEXT_VIEW_CLASS_MARKER, path=COMPOSER_TEXT_VIEW)
    unique_index(masked, BASE_FONT_MARKER, path=COMPOSER_TEXT_VIEW)
    unique_index(masked, MEASURED_HEIGHT_MARKER, path=COMPOSER_TEXT_VIEW)
    unique_index(masked, BASE_FONT_COMPARE_MARKER, path=COMPOSER_TEXT_VIEW)

    if masked.find(OLD_FONT_COMPARE_MARKER) >= 0:
        raise RuntimeError(
            f"{COMPOSER_TEXT_VIEW} still contains legacy font comparison: {OLD_FONT_COMPARE_MARKER!r}"
        )

    return source[scroll_start:scroll_end]


HARNESS = r'''
import AppKit
import Foundation

final class ComposerNSTextView: NSTextView {
    var baseFont: NSFont = NSFont.systemFont(ofSize: 14)
    var measuredHeight: CGFloat = 0
    var widthChangeCount = 0

    override func setFrameSize(_ newSize: NSSize) {
        if abs(newSize.width - frame.width) > 0.01 {
            widthChangeCount += 1
        }
        super.setFrameSize(newSize)
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
    }
}

__COMPOSER_SCROLL_VIEW__

@MainActor
func makeConfiguredTextView(width: CGFloat, height: CGFloat, font: NSFont) -> ComposerNSTextView {
    let tv = ComposerNSTextView(frame: NSRect(x: 0, y: 0, width: width, height: height))
    tv.isRichText = false
    tv.importsGraphics = false
    tv.allowsUndo = true
    tv.drawsBackground = false
    tv.font = font
    tv.baseFont = font
    tv.textContainerInset = NSSize(width: 0, height: 2)
    tv.isVerticallyResizable = true
    tv.isHorizontallyResizable = false
    tv.autoresizingMask = [.width]
    tv.minSize = .zero
    tv.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
    tv.textContainer?.widthTracksTextView = true
    tv.textContainer?.lineFragmentPadding = 0
    tv.textContainer?.containerSize = NSSize(width: width, height: CGFloat.greatestFiniteMagnitude)
    return tv
}

@MainActor
func setPlainText(_ textView: NSTextView, _ text: String, font: NSFont) {
    guard let storage = textView.textStorage else {
        textView.string = text
        return
    }
    let attributed = NSAttributedString(
        string: text,
        attributes: [.font: font, .foregroundColor: NSColor.labelColor]
    )
    storage.beginEditing()
    storage.setAttributedString(attributed)
    storage.endEditing()
}

@MainActor
func measureHeight(of textView: NSTextView) -> CGFloat {
    var contentHeight: CGFloat = 18
    if let layoutManager = textView.textLayoutManager {
        layoutManager.ensureLayout(for: layoutManager.documentRange)
        contentHeight = layoutManager.usageBoundsForTextContainer.height
    } else if let layoutManager = textView.layoutManager, let container = textView.textContainer {
        layoutManager.ensureLayout(for: container)
        contentHeight = layoutManager.usedRect(for: container).height
    }
    return ceil(max(18, contentHeight) + textView.textContainerInset.height * 2)
}

@MainActor
func findCriticalWidth(twoLine: String, oneLine: String, font: NSFont) -> (width: CGFloat, h1: CGFloat, h2: CGFloat)? {
    let probe = makeConfiguredTextView(width: 400, height: 100, font: font)
    for candidate in stride(from: 200, through: 1400, by: 1) {
        let w = CGFloat(candidate)
        probe.setFrameSize(NSSize(width: w, height: 100))
        probe.textContainer?.containerSize = NSSize(width: w, height: CGFloat.greatestFiniteMagnitude)

        setPlainText(probe, twoLine, font: font)
        let h2 = measureHeight(of: probe)

        setPlainText(probe, oneLine, font: font)
        let h1 = measureHeight(of: probe)

        if h2 > 30 && h1 < 30 {
            return (w, h1, h2)
        }
    }
    return nil
}

@main
struct Harness {
    @MainActor static func main() {
        _ = NSApplication.shared

        let baseFont = NSFont.systemFont(ofSize: 14)
        let twoLineText = "两个Opus子代理中断过，我自己手动触发继续了。后面子代理少点派OPUS吧，继续不不尽量不要多个OPUS并行"
        let oneLineText = "两个Opus子代理中断过，我自己手动触发继续了。后面子代理少点派OPUS吧，继续不尽量不要多个OPUS并行"

        // (a) Control 1: TextKit 1 Chinese font fallback drifts tv.font while baseFont stays equal.
        let c1View = makeConfiguredTextView(width: 420, height: 60, font: baseFont)
        setPlainText(c1View, twoLineText, font: baseFont)
        _ = measureHeight(of: c1View)
        let c1UsesTextKit1 = c1View.textLayoutManager == nil && c1View.layoutManager != nil
        let c1FontAfterWrite = c1View.font?.fontName ?? "<nil>"
        let c1DriftedAfterWrite = c1View.font?.fontName != baseFont.fontName
        let c1BaseFontStableAfterWrite =
            c1View.baseFont.fontName == baseFont.fontName && c1View.baseFont.pointSize == baseFont.pointSize

        let c1Marker = (c1View.string as NSString).range(of: "继续不不")
        var c1DeletedOneChar = false
        if c1Marker.location != NSNotFound {
            c1View.setSelectedRange(NSRange(location: NSMaxRange(c1Marker), length: 0))
            c1View.deleteBackward(nil)
            _ = measureHeight(of: c1View)
            c1DeletedOneChar = c1View.string == oneLineText
        }
        let c1FontAfterDelete = c1View.font?.fontName ?? "<nil>"
        let c1DriftedAfterDelete = c1View.font?.fontName != baseFont.fontName
        let c1BaseFontStableAfterDelete =
            c1View.baseFont.fontName == baseFont.fontName && c1View.baseFont.pointSize == baseFont.pointSize

        // Find critical boundary width w where twoLineText is 2 lines (h2 > 30) and oneLineText is 1 line (h1 < 30).
        guard let critical = findCriticalWidth(twoLine: twoLineText, oneLine: oneLineText, font: baseFont) else {
            let report: [String: Any] = ["criticalWidthFound": false]
            let data = try! JSONSerialization.data(withJSONObject: report)
            print(String(data: data, encoding: .utf8)!)
            return
        }
        let w = critical.width
        let h1 = critical.h1
        let h2 = critical.h2

        // (b) Control 2: plain legacy NSScrollView reproduces scrollbar width steal and wrap rebound.
        let plainScroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: w, height: h2))
        plainScroll.drawsBackground = false
        plainScroll.borderType = .noBorder
        plainScroll.hasVerticalScroller = true
        plainScroll.autohidesScrollers = true
        plainScroll.scrollerStyle = .legacy

        let plainTV = makeConfiguredTextView(width: w, height: h2, font: baseFont)
        setPlainText(plainTV, twoLineText, font: baseFont)
        plainScroll.documentView = plainTV
        plainScroll.needsLayout = true
        plainScroll.layoutSubtreeIfNeeded()
        plainScroll.tile()
        let c2InitialHeight = measureHeight(of: plainTV)

        let c2Marker = (plainTV.string as NSString).range(of: "继续不不")
        var c2DeletedOneChar = false
        if c2Marker.location != NSNotFound {
            plainTV.setSelectedRange(NSRange(location: NSMaxRange(c2Marker), length: 0))
            plainTV.deleteBackward(nil)
            c2DeletedOneChar = plainTV.string == oneLineText
        }
        let c2MeasuredBeforeShrink = measureHeight(of: plainTV)

        plainScroll.frame = NSRect(x: 0, y: 0, width: w, height: h1)
        plainScroll.needsLayout = true
        plainScroll.layoutSubtreeIfNeeded()
        plainScroll.tile()

        let c2DocHeightAfterShrink = plainTV.frame.height
        let c2ScrollerVisible = plainScroll.verticalScroller?.isHidden == false
        let c2DocWidthAfterShrink = plainTV.frame.width
        let c2ReboundedHeight = measureHeight(of: plainTV)

        // (c) Experiment: production ComposerScrollView.
        let expScroll = ComposerScrollView(frame: NSRect(x: 0, y: 0, width: w, height: h2))
        expScroll.drawsBackground = false
        expScroll.borderType = .noBorder
        expScroll.autohidesScrollers = true

        // (c)(i) Scroller style stays .overlay even after explicit .legacy assignment and system notification.
        expScroll.scrollerStyle = .legacy
        NotificationCenter.default.post(name: NSScroller.preferredScrollerStyleDidChangeNotification, object: nil)
        let expStyleLockedOverlay = expScroll.scrollerStyle == .overlay

        // (c)(ii) Continuous backspace across 2->1 line boundary at critical width w.
        let expStartText = twoLineText.replacingOccurrences(of: "继续不不", with: "继续不不不")
        let expTV = makeConfiguredTextView(width: w, height: h2, font: baseFont)
        setPlainText(expTV, expStartText, font: baseFont)
        expScroll.documentView = expTV

        let expInitialMeasured = measureHeight(of: expTV)
        expTV.measuredHeight = expInitialMeasured
        expScroll.frame = NSRect(x: 0, y: 0, width: w, height: expInitialMeasured)
        expScroll.syncDocumentGeometry()
        expScroll.needsLayout = true
        expScroll.layoutSubtreeIfNeeded()
        expScroll.tile()

        let expStartMarker = (expTV.string as NSString).range(of: "继续不不不")
        if expStartMarker.location != NSNotFound {
            expTV.setSelectedRange(NSRange(location: NSMaxRange(expStartMarker), length: 0))
        }
        expTV.widthChangeCount = 0

        var expNeverHadVerticalScroller = !expScroll.hasVerticalScroller
        var expWidthAlwaysExact = abs(expTV.frame.width - w) < 0.01
        var expMonotonicNoRebound = true
        var expCrossedToOneLine = false
        var expOneLineFrameHeightOK = true
        var expOneLineOriginZero = true
        var previousHeight = expInitialMeasured
        var expStepHeights: [Double] = [Double(expInitialMeasured)]

        for _ in 0..<8 {
            expTV.deleteBackward(nil)
            let measured = measureHeight(of: expTV)
            expTV.measuredHeight = measured
            expScroll.syncDocumentGeometry()
            expScroll.frame = NSRect(x: 0, y: 0, width: w, height: measured)
            expScroll.needsLayout = true
            expScroll.layoutSubtreeIfNeeded()
            expScroll.tile()
            let remeasured = measureHeight(of: expTV)

            expStepHeights.append(Double(remeasured))
            if expScroll.hasVerticalScroller {
                expNeverHadVerticalScroller = false
            }
            if abs(expTV.frame.width - w) >= 0.01 {
                expWidthAlwaysExact = false
            }
            if remeasured > previousHeight + 0.01 || abs(remeasured - measured) >= 0.01 {
                expMonotonicNoRebound = false
            }
            if abs(measured - h1) < 0.01 {
                expCrossedToOneLine = true
                if abs(expTV.frame.height - h1) >= 0.01 {
                    expOneLineFrameHeightOK = false
                }
                if abs(expScroll.contentView.bounds.origin.y) >= 0.01 {
                    expOneLineOriginZero = false
                }
            }
            previousHeight = remeasured
        }
        let expDeleteWidthChangeCount = expTV.widthChangeCount
        let expFinalOneLineHeight = expTV.frame.height
        let expFinalOneLineOriginY = expScroll.contentView.bounds.origin.y

        // (c)(iii) 8-line overflow at fixed viewport height 99, then delete back to 3 lines.
        let fixedViewportHeight: CGFloat = 99
        let longLines = (1...8).map { "第\($0)行：测试多行输入与滚动条切换" }.joined(separator: "\n")
        let shortLines = (1...3).map { "第\($0)行：测试多行输入与滚动条切换" }.joined(separator: "\n")

        setPlainText(expTV, longLines, font: baseFont)
        let expLongHeight = measureHeight(of: expTV)
        expTV.measuredHeight = expLongHeight
        expScroll.frame = NSRect(x: 0, y: 0, width: w, height: fixedViewportHeight)
        expScroll.syncDocumentGeometry()
        expScroll.needsLayout = true
        expScroll.layoutSubtreeIfNeeded()
        expScroll.tile()

        let expLongOverflows = expLongHeight > fixedViewportHeight
        let expLongHasScroller = expScroll.hasVerticalScroller
        let expLongStyleOverlay = expScroll.scrollerStyle == .overlay
        let expLongWidth = expTV.frame.width
        let expLongWidthExact = abs(expLongWidth - w) < 0.01

        // Scroll down while overflowing so we verify origin resets back to 0 on shrink.
        let maxScrollY = max(0, expTV.frame.height - expScroll.contentView.bounds.height)
        if maxScrollY > 0 {
            expScroll.contentView.scroll(to: NSPoint(x: 0, y: maxScrollY))
            expScroll.reflectScrolledClipView(expScroll.contentView)
        }
        let expScrolledDownY = expScroll.contentView.bounds.origin.y

        if let storage = expTV.textStorage {
            let keepLength = (shortLines as NSString).length
            let deleteRange = NSRange(location: keepLength, length: max(0, storage.length - keepLength))
            storage.beginEditing()
            storage.deleteCharacters(in: deleteRange)
            storage.endEditing()
            expTV.didChangeText()
        } else {
            setPlainText(expTV, shortLines, font: baseFont)
        }
        let expShortHeight = measureHeight(of: expTV)
        expTV.measuredHeight = expShortHeight
        expScroll.syncDocumentGeometry()
        expScroll.needsLayout = true
        expScroll.layoutSubtreeIfNeeded()
        expScroll.tile()

        let expShortFitsViewport = expShortHeight <= fixedViewportHeight
        let expShortAtFixedScrollerOff = !expScroll.hasVerticalScroller
        let expShortAtFixedOriginY = expScroll.contentView.bounds.origin.y
        let expShortAtFixedWidthExact = abs(expTV.frame.width - w) < 0.01

        expScroll.frame = NSRect(x: 0, y: 0, width: w, height: expShortHeight)
        expScroll.needsLayout = true
        expScroll.layoutSubtreeIfNeeded()
        expScroll.tile()

        let expShortShrunkScrollerOff = !expScroll.hasVerticalScroller
        let expShortShrunkOriginY = expScroll.contentView.bounds.origin.y
        let expShortShrunkWidthExact = abs(expTV.frame.width - w) < 0.01
        let expTotalWidthChangeCount = expTV.widthChangeCount

        let report: [String: Any] = [
            "criticalWidthFound": true,
            "baseFontName": baseFont.fontName,
            "w": Double(w),
            "h1": Double(h1),
            "h2": Double(h2),
            "c1UsesTextKit1": c1UsesTextKit1,
            "c1FontAfterWrite": c1FontAfterWrite,
            "c1DriftedAfterWrite": c1DriftedAfterWrite,
            "c1BaseFontStableAfterWrite": c1BaseFontStableAfterWrite,
            "c1DeletedOneChar": c1DeletedOneChar,
            "c1FontAfterDelete": c1FontAfterDelete,
            "c1DriftedAfterDelete": c1DriftedAfterDelete,
            "c1BaseFontStableAfterDelete": c1BaseFontStableAfterDelete,
            "c2InitialHeight": Double(c2InitialHeight),
            "c2DeletedOneChar": c2DeletedOneChar,
            "c2MeasuredBeforeShrink": Double(c2MeasuredBeforeShrink),
            "c2DocHeightAfterShrink": Double(c2DocHeightAfterShrink),
            "c2ScrollerVisible": c2ScrollerVisible,
            "c2DocWidthAfterShrink": Double(c2DocWidthAfterShrink),
            "c2ReboundedHeight": Double(c2ReboundedHeight),
            "expStyleLockedOverlay": expStyleLockedOverlay,
            "expInitialMeasured": Double(expInitialMeasured),
            "expNeverHadVerticalScroller": expNeverHadVerticalScroller,
            "expWidthAlwaysExact": expWidthAlwaysExact,
            "expDeleteWidthChangeCount": expDeleteWidthChangeCount,
            "expCrossedToOneLine": expCrossedToOneLine,
            "expMonotonicNoRebound": expMonotonicNoRebound,
            "expOneLineFrameHeightOK": expOneLineFrameHeightOK,
            "expOneLineOriginZero": expOneLineOriginZero,
            "expFinalOneLineHeight": Double(expFinalOneLineHeight),
            "expFinalOneLineOriginY": Double(expFinalOneLineOriginY),
            "expStepHeights": expStepHeights,
            "expLongHeight": Double(expLongHeight),
            "expLongOverflows": expLongOverflows,
            "expLongHasScroller": expLongHasScroller,
            "expLongStyleOverlay": expLongStyleOverlay,
            "expLongWidth": Double(expLongWidth),
            "expLongWidthExact": expLongWidthExact,
            "expScrolledDownY": Double(expScrolledDownY),
            "expShortHeight": Double(expShortHeight),
            "expShortFitsViewport": expShortFitsViewport,
            "expShortAtFixedScrollerOff": expShortAtFixedScrollerOff,
            "expShortAtFixedOriginY": Double(expShortAtFixedOriginY),
            "expShortAtFixedWidthExact": expShortAtFixedWidthExact,
            "expShortShrunkScrollerOff": expShortShrunkScrollerOff,
            "expShortShrunkOriginY": Double(expShortShrunkOriginY),
            "expShortShrunkWidthExact": expShortShrunkWidthExact,
            "expTotalWidthChangeCount": expTotalWidthChangeCount,
        ]
        let data = try! JSONSerialization.data(withJSONObject: report)
        print(String(data: data, encoding: .utf8)!)
    }
}
'''


def run_harness(binary: Path) -> dict[str, object]:
    result = subprocess.run([str(binary)], capture_output=True, text=True, timeout=60, check=True)
    lines = [line for line in result.stdout.splitlines() if line.startswith("{")]
    if len(lines) != 1:
        raise RuntimeError(f"harness printed no JSON report: {result.stdout!r} {result.stderr!r}")
    return json.loads(lines[0])


def main() -> int:
    scroll_view_source = verify_source_and_extract_scroll_view()
    print(f"PASS static: {COMPOSER_TEXT_VIEW} markers verified and ComposerScrollView extracted")

    swift = HARNESS.replace("__COMPOSER_SCROLL_VIEW__", scroll_view_source, 1)
    failures: list[str] = []

    def check(condition: bool, label: str, fail_detail: Optional[str] = None) -> None:
        if condition:
            print(f"PASS {label}")
        else:
            message = f"{label}; {fail_detail}" if fail_detail else label
            print(f"FAIL {message}")
            failures.append(message)

    with tempfile.TemporaryDirectory(prefix="tivano-composer-delete-jitter-") as directory:
        source = Path(directory) / "harness.swift"
        binary = Path(directory) / "harness"
        source.write_text(swift, encoding="utf-8")
        compile_res = subprocess.run(
            ["xcrun", "swiftc", "-parse-as-library", str(source), "-o", str(binary)],
            capture_output=True,
            text=True,
            timeout=120,
        )
        if compile_res.returncode != 0:
            detail = (compile_res.stderr or compile_res.stdout).strip()
            raise RuntimeError(f"swiftc failed (exit {compile_res.returncode}):\n{detail}")
        report = run_harness(binary)

    if not report.get("criticalWidthFound"):
        print("FAIL control: could not find critical wrap width w where h2 > 30 and h1 < 30")
        return 1

    w = float(report["w"])
    h1 = float(report["h1"])
    h2 = float(report["h2"])

    # (a) Control 1: TextKit 1 Chinese font fallback.
    check(bool(report["c1UsesTextKit1"]), "control 1: draw(_:) override falls back to TextKit 1")
    check(
        bool(report["c1DriftedAfterWrite"]),
        f"control 1: Chinese write drifts tv.font ({report['baseFontName']!r} -> {report['c1FontAfterWrite']!r})",
    )
    check(
        bool(report["c1BaseFontStableAfterWrite"]),
        "control 1: baseFont stays equal after Chinese write",
    )
    check(
        bool(report["c1DeletedOneChar"]) and bool(report["c1DriftedAfterDelete"]),
        f"control 1: backspace keeps tv.font drifted ({report['baseFontName']!r} != {report['c1FontAfterDelete']!r})",
    )
    check(
        bool(report["c1BaseFontStableAfterDelete"]),
        "control 1: baseFont stays equal after backspace",
    )

    # (b) Control 2: plain legacy NSScrollView wrap bounce.
    check(
        h2 > 30.0 and h1 < 30.0,
        f"control 2: found critical width w={w:.0f} (h2={h2:.1f} > 30, h1={h1:.1f} < 30)",
    )
    check(
        bool(report["c2DeletedOneChar"])
        and abs(float(report["c2InitialHeight"]) - h2) < 0.5
        and abs(float(report["c2MeasuredBeforeShrink"]) - h1) < 0.5,
        f"control 2: deleting one char shrinks measured height ({report['c2InitialHeight']} -> {report['c2MeasuredBeforeShrink']})",
    )
    check(
        abs(float(report["c2DocHeightAfterShrink"]) - h2) < 0.5,
        f"control 2: plain NSScrollView leaves tv.frame.height stuck at h2 ({report['c2DocHeightAfterShrink']} vs {h2})",
    )
    check(
        bool(report["c2ScrollerVisible"]),
        "control 2: plain legacy NSScrollView unhides verticalScroller on shrink",
    )
    check(
        float(report["c2DocWidthAfterShrink"]) < w - 0.5,
        f"control 2: legacy verticalScroller steals tv.frame.width ({report['c2DocWidthAfterShrink']} < {w})",
    )
    check(
        abs(float(report["c2ReboundedHeight"]) - h2) < 0.5,
        f"control 2: narrowed width rebounds measured text height back to h2 ({report['c2ReboundedHeight']} vs {h2})",
    )

    # (c) Experiment: production ComposerScrollView.
    check(
        bool(report["expStyleLockedOverlay"]),
        "experiment (i): ComposerScrollView stays .overlay after .legacy assignment and system notification",
    )
    check(
        abs(float(report["expInitialMeasured"]) - h2) < 0.5
        and bool(report["expCrossedToOneLine"]),
        f"experiment (ii): continuous backspace crosses 2->1 boundary ({report['expStepHeights']})",
    )
    check(
        bool(report["expNeverHadVerticalScroller"]),
        "experiment (ii): hasVerticalScroller stays false across 2->1 backspace sequence",
    )
    check(
        bool(report["expWidthAlwaysExact"]) and int(report["expDeleteWidthChangeCount"]) == 0,
        f"experiment (ii): tv.frame.width stays {w:.0f} with 0 width changes (changes={report['expDeleteWidthChangeCount']})",
    )
    check(
        bool(report["expMonotonicNoRebound"]),
        f"experiment (ii): remeasured height decreases monotonically without rebound ({report['expStepHeights']})",
    )
    check(
        bool(report["expOneLineFrameHeightOK"]) and bool(report["expOneLineOriginZero"]),
        f"experiment (ii): 1-line frame settles to h1 ({report['expFinalOneLineHeight']} == {h1}) with origin.y=0 ({report['expFinalOneLineOriginY']})",
    )
    check(
        bool(report["expLongOverflows"])
        and bool(report["expLongHasScroller"])
        and bool(report["expLongStyleOverlay"])
        and bool(report["expLongWidthExact"]),
        f"experiment (iii): 8-line overflow (h={report['expLongHeight']} > 99) enables overlay verticalScroller without stealing width (w={report['expLongWidth']})",
    )
    check(
        bool(report["expShortFitsViewport"])
        and bool(report["expShortAtFixedScrollerOff"])
        and abs(float(report["expShortAtFixedOriginY"])) < 0.01
        and bool(report["expShortAtFixedWidthExact"])
        and bool(report["expShortShrunkScrollerOff"])
        and abs(float(report["expShortShrunkOriginY"])) < 0.01
        and bool(report["expShortShrunkWidthExact"])
        and int(report["expTotalWidthChangeCount"]) == 0,
        (
            f"experiment (iii): deleting back to 3 lines (h={report['expShortHeight']} <= 99, scrolled from y={report['expScrolledDownY']}) "
            f"disables verticalScroller, resets origin.y=0 (fixed={report['expShortAtFixedOriginY']}, shrunk={report['expShortShrunkOriginY']}), "
            f"and keeps width exact (widthChanges={report['expTotalWidthChangeCount']})"
        ),
    )

    if failures:
        print(f"{len(failures)} composer delete jitter checks failed.")
        return 1
    print("composer delete jitter checks passed.")
    return 0


if __name__ == "__main__":
    try:
        raise SystemExit(main())
    except Exception:
        sys.stdout.flush()
        traceback.print_exc()
        raise SystemExit(1)
