#!/usr/bin/env python3
"""Offline check for sidebar row frame scroll-out/scroll-back tracking, disappear-race owner isolation, untrackable rows, and SidebarMagnifier disable/recovery."""
from __future__ import annotations

from pathlib import Path
import platform
import re
import subprocess
import sys
import tempfile

sys.dont_write_bytecode = True

ROOT = Path(__file__).resolve().parents[1]

OBSERVED_VALUE = ROOT / 'Tivano/Core/Support/ObservedValue.swift'
SIDEBAR_MAGNIFIER = ROOT / 'Tivano/App/Views/Sidebar/SidebarMagnifier.swift'
SIDEBAR_VIEW = ROOT / 'Tivano/App/Views/Sidebar/SidebarView.swift'


def fail(message: str) -> None:
    print(f'FAIL: {message}', file=sys.stderr)
    raise SystemExit(1)


def require_regex(source: str, pattern: str, description: str, label: str) -> re.Match:
    match = re.search(pattern, source)
    if not match:
        fail(f'expected {description} in {label}')
    return match


def forbid_regex(source: str, pattern: str, description: str, label: str) -> None:
    if re.search(pattern, source):
        fail(f'unexpected {description} in {label}')


def mask_comments_and_strings(source: str) -> str:
    pattern = re.compile(r'//[^\n]*|/\*[\s\S]*?\*/|"""[\s\S]*?"""|"(?:\\.|[^"\\])*"')
    return pattern.sub(lambda match: re.sub(r'[^\n]', ' ', match.group(0)), source)


def extract_balanced_block(
    text: str,
    open_pos: int,
    open_ch: str,
    close_ch: str,
    label: str,
) -> tuple[str, int]:
    if open_pos < 0 or open_pos >= len(text) or text[open_pos] != open_ch:
        fail(f'missing opening {open_ch!r} for {label}')
    depth = 0
    for pos in range(open_pos, len(text)):
        ch = text[pos]
        if ch == open_ch:
            depth += 1
        elif ch == close_ch:
            depth -= 1
            if depth == 0:
                return text[open_pos:pos + 1], pos + 1
    fail(f'unbalanced {open_ch!r}/{close_ch!r} for {label}')
    return '', open_pos


def extract_unique_decl(source: str, pattern: str, label: str) -> str:
    masked = mask_comments_and_strings(source)
    matches = list(re.finditer(pattern, masked))
    if not matches:
        fail(f'missing declaration {pattern!r} in {label}')
    if len(matches) > 1:
        fail(f'ambiguous declaration {pattern!r} in {label} ({len(matches)} matches)')
    match = matches[0]
    brace_start = masked.find('{', match.start())
    if brace_start < 0:
        fail(f'missing opening brace for {pattern!r} in {label}')
    _, end_pos = extract_balanced_block(masked, brace_start, '{', '}', f'{pattern!r} in {label}')
    return source[match.start():end_pos]


def extract_switch_case(func_src: str, case_name: str, label: str) -> str:
    masked = mask_comments_and_strings(func_src)
    func_brace = masked.find('{')
    if func_brace < 0:
        fail(f'missing function body brace in {label}')
    switch_match = re.search(r'\bswitch\s+[^{]+\{', masked[func_brace + 1:])
    if not switch_match:
        fail(f'missing switch statement in {label}')
    switch_brace = func_brace + 1 + switch_match.end() - 1
    switch_block, _ = extract_balanced_block(masked, switch_brace, '{', '}', f'{label} switch')
    inner = switch_block[1:-1]

    case_entries: list[tuple[int, str]] = []
    offset = 0
    depth = 0
    for line in inner.splitlines(keepends=True):
        if depth == 0 and re.match(r'^[ \t]*(?:case\b|default\s*:)', line):
            case_entries.append((offset, line))
        for ch in line:
            if ch == '{':
                depth += 1
            elif ch == '}':
                depth -= 1
        offset += len(line)

    matched = [
        idx for idx, (_, line) in enumerate(case_entries)
        if re.match(rf'^[ \t]*case\s+\.{re.escape(case_name)}\b', line)
    ]
    if not matched:
        fail(f'missing case .{case_name} in {label}')
    if len(matched) > 1:
        fail(f'ambiguous case .{case_name} in {label} ({len(matched)} matches)')

    idx = matched[0]
    start = case_entries[idx][0]
    end = case_entries[idx + 1][0] if idx + 1 < len(case_entries) else len(inner)
    return inner[start:end]


def extract_tracker_args(branch_masked: str, label: str) -> str:
    matches = list(re.finditer(r'\bSidebarRowFrameTracker\s*\(', branch_masked))
    if not matches:
        fail(f'missing SidebarRowFrameTracker(...) in {label}')
    if len(matches) > 1:
        fail(f'ambiguous SidebarRowFrameTracker(...) in {label} ({len(matches)} matches)')
    open_paren = matches[0].end() - 1
    args_block, _ = extract_balanced_block(
        branch_masked,
        open_paren,
        '(',
        ')',
        f'SidebarRowFrameTracker(...) in {label}',
    )
    return args_block


def check_sidebar_view_source(sidebar_view_src: str) -> None:
    masked_view = mask_comments_and_strings(sidebar_view_src)

    # 1. rowFrames & projectFrames use SidebarRowFrames; legacy private final class RowFrames is removed.
    require_regex(
        masked_view,
        r'@State\s+private\s+var\s+rowFrames(?:\s*:\s*SidebarRowFrames)?\s*=\s*SidebarRowFrames\s*\(\s*\)',
        'rowFrames initialized with SidebarRowFrames()',
        'SidebarView.swift',
    )
    require_regex(
        masked_view,
        r'@State\s+private\s+var\s+projectFrames(?:\s*:\s*SidebarRowFrames)?\s*=\s*SidebarRowFrames\s*\(\s*\)',
        'projectFrames initialized with SidebarRowFrames()',
        'SidebarView.swift',
    )
    forbid_regex(
        masked_view,
        r'\bclass\s+RowFrames\b',
        'legacy class RowFrames declaration',
        'SidebarView.swift',
    )
    forbid_regex(
        masked_view,
        r'\bRowFrames\s*\(',
        'legacy RowFrames() usage',
        'SidebarView.swift',
    )

    # 2. itemView .project & .thread branches use SidebarRowFrameTracker; no bare forget(...) calls remain.
    item_view_decl = extract_unique_decl(
        sidebar_view_src,
        r'(?m)^[ \t]*private\s+func\s+itemView\s*\(',
        'SidebarView.swift',
    )
    project_branch = extract_switch_case(item_view_decl, 'project', 'SidebarView.swift (itemView)')
    project_tracker_args = extract_tracker_args(project_branch, 'SidebarView.swift (itemView .project)')
    require_regex(
        project_tracker_args,
        r'\bframes\s*:\s*projectFrames\b',
        'frames: projectFrames in SidebarRowFrameTracker',
        'SidebarView.swift (itemView .project)',
    )
    require_regex(
        project_tracker_args,
        r'\bisTrackable\s*:\s*!\s*project\.isShelved\b',
        'isTrackable: !project.isShelved in SidebarRowFrameTracker',
        'SidebarView.swift (itemView .project)',
    )

    thread_branch = extract_switch_case(item_view_decl, 'thread', 'SidebarView.swift (itemView)')
    thread_tracker_args = extract_tracker_args(thread_branch, 'SidebarView.swift (itemView .thread)')
    require_regex(
        thread_tracker_args,
        r'\bframes\s*:\s*rowFrames\b',
        'frames: rowFrames in SidebarRowFrameTracker',
        'SidebarView.swift (itemView .thread)',
    )

    forbid_regex(
        masked_view,
        r'\browFrames\s*\.\s*forget\s*\(',
        'bare rowFrames.forget(...) bypassing owner validation',
        'SidebarView.swift',
    )
    forbid_regex(
        masked_view,
        r'\bprojectFrames\s*\.\s*forget\s*\(',
        'bare projectFrames.forget(...) bypassing owner validation',
        'SidebarView.swift',
    )

    # 3. updateMagnifier(at:) heals magnifier.setDisabled(false) after guard !isMagnifierDisabled.
    update_magnifier_decl = extract_unique_decl(
        sidebar_view_src,
        r'(?m)^[ \t]*private\s+func\s+updateMagnifier\s*\(',
        'SidebarView.swift',
    )
    masked_update = mask_comments_and_strings(update_magnifier_decl)
    guard_matches = list(re.finditer(r'\bguard\s+!\s*isMagnifierDisabled\b', masked_update))
    if len(guard_matches) != 1:
        fail(
            'expected unique guard !isMagnifierDisabled in updateMagnifier(at:), '
            f'found {len(guard_matches)}'
        )
    else_match = re.search(r'\belse\s*\{', masked_update[guard_matches[0].end():])
    if not else_match:
        fail('missing else block for guard !isMagnifierDisabled in updateMagnifier(at:)')
    else_brace_pos = guard_matches[0].end() + else_match.end() - 1
    _, after_guard_pos = extract_balanced_block(
        masked_update,
        else_brace_pos,
        '{',
        '}',
        'guard !isMagnifierDisabled else block in updateMagnifier(at:)',
    )
    after_guard = masked_update[after_guard_pos:]
    heal_match = require_regex(
        after_guard,
        r'\bmagnifier\s*\.\s*setDisabled\s*\(\s*false\s*\)',
        'magnifier.setDisabled(false) self-healing after guard !isMagnifierDisabled',
        'SidebarView.swift (updateMagnifier)',
    )
    set_match = require_regex(
        after_guard,
        r'\bmagnifier\s*\.\s*set\s*\(',
        'magnifier.set(...) call',
        'SidebarView.swift (updateMagnifier)',
    )
    if heal_match.start() >= set_match.start():
        fail('magnifier.setDisabled(false) must appear before magnifier.set(...) in updateMagnifier(at:)')

    # 4. projectDragChanged(_:translation:) must not disable magnifier before expandedTop guard.
    project_drag_decl = extract_unique_decl(
        sidebar_view_src,
        r'(?m)^[ \t]*private\s+func\s+projectDragChanged\s*\(',
        'SidebarView.swift',
    )
    masked_drag = mask_comments_and_strings(project_drag_decl)
    expanded_top_matches = list(re.finditer(
        r'\bguard\s+let\s+expandedTop\s*=\s*projectFrames\s*\.\s*frame\s*\(\s*of\s*:\s*id\s*\)\s*\?\s*\.\s*minY\b',
        masked_drag,
    ))
    if len(expanded_top_matches) != 1:
        fail(
            'expected unique guard let expandedTop = projectFrames.frame(of: id)?.minY '
            f'in projectDragChanged(_:translation:), found {len(expanded_top_matches)}'
        )
    before_expanded_top = masked_drag[:expanded_top_matches[0].start()]
    forbid_regex(
        before_expanded_top,
        r'\bmagnifier\s*\.\s*setDisabled\s*\(\s*true\s*\)',
        'magnifier.setDisabled(true) before guard let expandedTop = projectFrames.frame(of: id)?.minY',
        'SidebarView.swift (projectDragChanged)',
    )

    # 5. Slide hold on focus/fold/archive, cleared on drag start, and flushRevision never read in SidebarView.body.
    sidebar_struct_decl = extract_unique_decl(
        sidebar_view_src,
        r'(?m)^[ \t]*struct\s+SidebarView\s*:\s*View\s*\{',
        'SidebarView.swift',
    )
    sidebar_body_decl = extract_unique_decl(
        sidebar_struct_decl,
        r'(?m)^[ \t]*var\s+body\s*:\s*some\s+View\s*\{',
        'SidebarView.swift (SidebarView)',
    )
    masked_body = mask_comments_and_strings(sidebar_body_decl)
    forbid_regex(
        masked_body,
        r'\bflushRevision\b',
        'flushRevision read in SidebarView.body (must be observed only by SidebarRowFrameTracker)',
        'SidebarView.swift (body)',
    )
    require_regex(
        masked_body,
        r'\bholdRowFramesForSlide\s*\(\s*\)',
        'holdRowFramesForSlide() call in SidebarView.body',
        'SidebarView.swift (body)',
    )
    end_hold_match = require_regex(
        masked_body,
        r'\bendRowFrameHold\s*\(\s*\)',
        'endRowFrameHold() call in SidebarView.body drag gesture',
        'SidebarView.swift (body)',
    )
    drag_call_match = require_regex(
        masked_body,
        r'\b(?:projectDragChanged|dragChanged)\s*\(',
        'drag handler call in SidebarView.body',
        'SidebarView.swift (body)',
    )
    if end_hold_match.start() >= drag_call_match.start():
        fail('endRowFrameHold() must run before dragChanged/projectDragChanged in SidebarView.swift')

    fold_decl = extract_unique_decl(
        sidebar_view_src,
        r'(?m)^[ \t]*private\s+func\s+fold\s*\(',
        'SidebarView.swift',
    )
    require_regex(
        mask_comments_and_strings(fold_decl),
        r'\bholdRowFramesForSlide\s*\(\s*\)',
        'holdRowFramesForSlide() in SidebarView.fold',
        'SidebarView.swift (fold)',
    )


def check_magnifier_source(magnifier_src: str) -> None:
    frames_decl = extract_unique_decl(
        magnifier_src,
        r'(?m)^[ \t]*(?:@MainActor\s+)?(?:(?:private|fileprivate|internal|public)\s+)*(?:final\s+)?class\s+SidebarRowFrames\b',
        'SidebarMagnifier.swift',
    )
    masked_frames = mask_comments_and_strings(frames_decl)
    for pattern, desc in (
        (r'\bvar\s+isHoldingFrames\s*:\s*Bool\b', 'plain non-observed isHoldingFrames flag'),
        (r'\blet\s+flushRevision\s*=\s*ObservedValue<UInt64>\s*\(\s*0\s*\)', 'ObservedValue<UInt64>(0) flushRevision'),
        (r'\bfunc\s+beginHold\s*\(', 'beginHold(for:)'),
        (r'\bfunc\s+endHold\s*\(', 'endHold()'),
    ):
        require_regex(masked_frames, pattern, desc, 'SidebarMagnifier.swift (SidebarRowFrames)')

    tracker_decl = extract_unique_decl(
        magnifier_src,
        r'(?m)^[ \t]*(?:(?:private|fileprivate|internal|public)\s+)*struct\s+SidebarRowFrameTracker\b',
        'SidebarMagnifier.swift',
    )
    masked_tracker = mask_comments_and_strings(tracker_decl)
    require_regex(
        masked_tracker,
        r'\bguard\s+reported\.generation\s*==\s*appearGeneration\s+else\s*\{\s*return\s*\}',
        'generation freshness guard in SidebarRowFrameTracker action',
        'SidebarMagnifier.swift (SidebarRowFrameTracker)',
    )
    require_regex(
        masked_tracker,
        r'\bif\s+reported\.active\s*&&\s*isAppeared\s*&&\s*isTrackable\b',
        'live isAppeared and isTrackable check before frames.note in SidebarRowFrameTracker',
        'SidebarMagnifier.swift (SidebarRowFrameTracker)',
    )
    require_regex(
        masked_tracker,
        r'\bframes\s*\.\s*flushRevision\s*\.\s*value\b',
        'frames.flushRevision.value observation in SidebarRowFrameTracker',
        'SidebarMagnifier.swift (SidebarRowFrameTracker)',
    )
    require_regex(
        masked_tracker,
        r'\bif\s+frames\s*\.\s*isHoldingFrames\s*,\s*let\s+previous\s*=\s*lastReported\s*\.\s*load\s*\(\s*\)',
        'isHoldingFrames short-circuit returning last reported value in SidebarRowFrameTracker',
        'SidebarMagnifier.swift (SidebarRowFrameTracker)',
    )


def run_negative_controls(sidebar_view_src: str, magnifier_src: str) -> None:
    def expect_failure(fn, mutated: str, label: str) -> None:
        try:
            fn(mutated)
        except SystemExit:
            return
        fail(f'negative control failed: did not catch {label}')

    for label, old, new in (
        (
            'missing endRowFrameHold() on drag start',
            '                                if rowFrames.isHoldingFrames || projectFrames.isHoldingFrames {\n                                    endRowFrameHold()\n                                }',
            '                                // omitted hold end',
        ),
        (
            'SidebarView.body observing flushRevision',
            '        let placements: UInt64 = threadPlacements',
            '        let _ = rowFrames.flushRevision.value\n        let placements: UInt64 = threadPlacements',
        ),
        (
            'SidebarView.fold omitting holdRowFramesForSlide()',
            '        guard let parentID else { return }\n        holdRowFramesForSlide()',
            '        guard let parentID else { return }',
        ),
    ):
        if sidebar_view_src.count(old) != 1:
            fail(f'negative control anchor mismatch for {label} (count={sidebar_view_src.count(old)})')
        expect_failure(check_sidebar_view_source, sidebar_view_src.replace(old, new, 1), label)

    for label, old, new in (
        (
            'SidebarRowFrameTracker missing isHoldingFrames short-circuit',
            '                if frames.isHoldingFrames, let previous = lastReported.load() {\n                    return previous\n                }',
            '                // hold disabled',
        ),
        (
            'SidebarRowFrameTracker missing flushRevision read',
            '        let flush = frames.flushRevision.value',
            '        let flush: UInt64 = 0',
        ),
    ):
        if magnifier_src.count(old) != 1:
            fail(f'negative control anchor mismatch for {label} (count={magnifier_src.count(old)})')
        expect_failure(check_magnifier_source, magnifier_src.replace(old, new, 1), label)


def extract_owner_snippets(magnifier_src: str) -> tuple[str, str]:
    decl = extract_unique_decl(
        magnifier_src,
        r'(?m)^[ \t]*(?:@MainActor\s+)?(?:(?:private|fileprivate|internal|public)\s+)*(?:final\s+)?class\s+SidebarRowFrames\b',
        'SidebarMagnifier.swift',
    )
    masked = mask_comments_and_strings(decl)
    note_match = re.search(
        r'\bfunc\s+note\s*\([^)]*?\bowner(?:\s+[A-Za-z_][A-Za-z0-9_]*)?\s*:\s*([^,\)\n=]+)',
        masked,
    )
    if not note_match:
        fail('missing note(_:_:owner:) in SidebarRowFrames (SidebarMagnifier.swift)')
    forget_match = re.search(
        r'\bfunc\s+forget\s*\([^)]*?\bowner(?:\s+[A-Za-z_][A-Za-z0-9_]*)?\s*:\s*([^,\)\n=]+)',
        masked,
    )
    if not forget_match:
        fail('missing forget(_:owner:) in SidebarRowFrames (SidebarMagnifier.swift)')

    owner_type = note_match.group(1).strip()
    forget_owner_type = forget_match.group(1).strip()
    if owner_type != forget_owner_type:
        fail(
            f'SidebarRowFrames owner type mismatch between note ({owner_type!r}) '
            f'and forget ({forget_owner_type!r})'
        )

    short_name = owner_type.split('.')[-1]
    alias_match = re.search(rf'\btypealias\s+{re.escape(short_name)}\s*=\s*([^\n{{]+)', masked)
    resolved = alias_match.group(1).strip() if alias_match else owner_type

    if resolved == 'UUID':
        return (
            'let oldOwner = UUID()\n        let newOwner = UUID()',
            '',
        )
    if resolved in {'Int', 'UInt', 'Int64', 'UInt64', 'Int32', 'UInt32'}:
        return (
            f'let oldOwner: {owner_type} = 1\n        let newOwner: {owner_type} = 2',
            '',
        )
    if resolved == 'ObjectIdentifier':
        return (
            'final class OwnerToken {}\n'
            '        let oldToken = OwnerToken()\n'
            '        let newToken = OwnerToken()\n'
            '        let oldOwner = ObjectIdentifier(oldToken)\n'
            '        let newOwner = ObjectIdentifier(newToken)',
            '_ = (oldToken, newToken)',
        )
    if resolved == 'String':
        return (
            'let oldOwner = "owner-old"\n        let newOwner = "owner-new"',
            '',
        )
    if resolved == 'AnyHashable':
        return (
            'let oldOwner = AnyHashable(UUID())\n        let newOwner = AnyHashable(UUID())',
            '',
        )
    fail(f'unsupported SidebarRowFrames owner type: {owner_type!r} (resolved {resolved!r})')
    return '', ''


def extract_tracker_space_expr(magnifier_src: str) -> str:
    decl = extract_unique_decl(
        magnifier_src,
        r'(?m)^[ \t]*(?:@MainActor\s+)?(?:(?:private|fileprivate|internal|public)\s+)*struct\s+SidebarRowFrameTracker\b',
        'SidebarMagnifier.swift',
    )
    masked = mask_comments_and_strings(decl)
    for field in ('id', 'space', 'frames', 'isTrackable', 'onHeight', 'onRemoved'):
        if not re.search(rf'\b{field}\b', masked):
            fail(f'missing {field!r} in SidebarRowFrameTracker (SidebarMagnifier.swift)')

    match = re.search(r'\b(?:let|var)\s+space\s*:\s*([^\n={]+)', masked)
    if not match:
        match = re.search(
            r'\binit\s*\([^)]*?\bspace(?:\s+[A-Za-z_][A-Za-z0-9_]*)?\s*:\s*([^,\)\n=]+)',
            masked,
        )
    if not match:
        fail('missing typed space property/parameter in SidebarRowFrameTracker')
    space_type = match.group(1).strip()
    if 'CoordinateSpace' in space_type:
        return '.named("sidebar-list")'
    return '"sidebar-list"'


SWIFT_HARNESS_TEMPLATE = r'''import AppKit
import Foundation
import Observation
import SwiftUI

@MainActor
private final class SidebarCheckProbe {
    var heights: [UUID: CGFloat] = [:]
    var removedIDs: Set<UUID> = []
}

private struct SidebarListHarnessView: View {
    let rowIDs: [UUID]
    let frames: SidebarRowFrames
    let magnifier: SidebarMagnifier
    let probe: SidebarCheckProbe

    var body: some View {
        ScrollView(.vertical) {
            LazyVStack(alignment: .leading, spacing: 1) {
                ForEach(0..<rowIDs.count, id: \.self) { index in
                    let rowID = rowIDs[index]
                    Text("Row \(index)")
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .frame(height: 30)
                        .modifier(SidebarMagnify(id: rowID, magnifier: magnifier))
                        .modifier(SidebarRowFrameTracker(
                            id: rowID,
                            space: __TRACKER_SPACE_EXPR__,
                            frames: frames,
                            isTrackable: true,
                            onHeight: { height in
                                MainActor.assumeIsolated {
                                    probe.heights[rowID] = height
                                }
                            },
                            onRemoved: {
                                MainActor.assumeIsolated {
                                    probe.removedIDs.insert(rowID)
                                    if magnifier.hoveredID == rowID {
                                        magnifier.reset()
                                    }
                                }
                            }
                        ))
                }
            }
            .coordinateSpace(name: "sidebar-list")
        }
        .frame(width: 260, height: 220)
    }
}

private struct UntrackableRowHarnessView: View {
    let rowID: UUID
    let frames: SidebarRowFrames
    let probe: SidebarCheckProbe

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("Shelved Project")
                .frame(maxWidth: .infinity, alignment: .leading)
                .frame(height: 34)
                .modifier(SidebarRowFrameTracker(
                    id: rowID,
                    space: __TRACKER_SPACE_EXPR__,
                    frames: frames,
                    isTrackable: false,
                    onHeight: { height in
                        MainActor.assumeIsolated {
                            probe.heights[rowID] = height
                        }
                    },
                    onRemoved: {
                        MainActor.assumeIsolated {
                            probe.removedIDs.insert(rowID)
                        }
                    }
                ))
        }
        .coordinateSpace(name: "sidebar-list")
        .frame(width: 260, height: 80, alignment: .topLeading)
    }
}

@MainActor
@Observable
private final class SlideHoldModel {
    var topPadding: CGFloat = 0
}

private struct SlideHoldHarnessView: View {
    let rowID: UUID
    let frames: SidebarRowFrames
    let model: SlideHoldModel
    let onAction: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Color.clear.frame(height: model.topPadding)
            Text("Sliding Row")
                .frame(maxWidth: .infinity, alignment: .leading)
                .frame(height: 30)
                .modifier(SidebarRowFrameTracker(
                    id: rowID,
                    space: __TRACKER_SPACE_EXPR__,
                    frames: frames,
                    isTrackable: true,
                    onHeight: { _ in
                        MainActor.assumeIsolated { onAction() }
                    }
                ))
        }
        .coordinateSpace(name: "sidebar-list")
        .frame(width: 260, height: 220, alignment: .topLeading)
    }
}

@MainActor
@main
struct SidebarMagnifierChecks {
    private static func expect(_ condition: @autoclosure () -> Bool, _ message: String) {
        if !condition() {
            fputs("FAIL: \(message)\n", stderr)
            exit(1)
        }
    }

    private static func findScrollView(in view: NSView) -> NSScrollView? {
        if let scrollView = view as? NSScrollView {
            return scrollView
        }
        for subview in view.subviews {
            if let found = findScrollView(in: subview) {
                return found
            }
        }
        return nil
    }

    private static func settleHost(_ host: NSView, passes: Int = 8, until ready: (() -> Bool)? = nil) {
        var stablePasses = 0
        let maxPasses = max(passes, 30)
        for pass in 0..<maxPasses {
            host.needsLayout = true
            host.layoutSubtreeIfNeeded()
            RunLoop.main.run(until: Date().addingTimeInterval(0.02))
            host.layoutSubtreeIfNeeded()
            if let ready {
                if ready() {
                    stablePasses += 1
                    if stablePasses >= 2 { break }
                } else {
                    stablePasses = 0
                }
            } else if pass + 1 >= passes {
                break
            }
        }
    }

    private static func scroll(_ scrollView: NSScrollView, toY y: CGFloat) {
        let clip = scrollView.contentView
        clip.scroll(to: NSPoint(x: 0, y: y))
        scrollView.reflectScrolledClipView(clip)
    }

    // (1) LazyVStack scroll-out and scroll-back frame restoration + hover/magnification hit check.
    private static func runScrollOutAndBackCheck() {
        let rowIDs = (0..<80).map { _ in UUID() }
        let frames = SidebarRowFrames()
        let magnifier = SidebarMagnifier()
        let probe = SidebarCheckProbe()

        let host = NSHostingView(
            rootView: SidebarListHarnessView(
                rowIDs: rowIDs,
                frames: frames,
                magnifier: magnifier,
                probe: probe
            )
        )
        host.sizingOptions = []
        host.frame = NSRect(x: 0, y: 0, width: 260, height: 220)

        withExtendedLifetime(host) {
            settleHost(host) {
                (0..<6).allSatisfy { frames.frame(of: rowIDs[$0]) != nil }
            }
            for i in 0..<6 {
                guard let rect = frames.frame(of: rowIDs[i]) else {
                    expect(false, "initial row \(i) must be recorded in frames")
                    return
                }
                expect(rect.height > 0 && rect.width > 0, "initial row \(i) frame must be non-zero, got \(rect)")
                expect(frames.frames[rowIDs[i]] == rect, "frames[\(i)] must match frame(of:)")
            }

            guard let scrollView = findScrollView(in: host) else {
                expect(false, "could not locate NSScrollView inside offscreen NSHostingView")
                return
            }

            scroll(scrollView, toY: 1400)
            settleHost(host) {
                (0..<6).allSatisfy { frames.frame(of: rowIDs[$0]) == nil }
            }
            expect(
                scrollView.contentView.bounds.origin.y >= 1000,
                "scrollView must scroll down near y = 1400, got origin.y = \(scrollView.contentView.bounds.origin.y)"
            )
            for i in 0..<6 {
                expect(
                    frames.frame(of: rowIDs[i]) == nil,
                    "row \(i) must be forgotten after scrolling to y = 1400, got \(String(describing: frames.frame(of: rowIDs[i])))"
                )
                expect(
                    frames.frames[rowIDs[i]] == nil,
                    "frames dictionary must not retain scrolled-out row \(i)"
                )
            }

            scroll(scrollView, toY: 0)
            settleHost(host) {
                (0..<6).allSatisfy { (frames.frame(of: rowIDs[$0])?.height ?? 0) > 0 }
            }
            expect(
                scrollView.contentView.bounds.origin.y <= 1,
                "scrollView must scroll back to y = 0, got origin.y = \(scrollView.contentView.bounds.origin.y)"
            )

            for i in 0..<6 {
                guard let rect = frames.frame(of: rowIDs[i]) else {
                    expect(false, "row \(i) must be written back to frames after scrolling back to y = 0")
                    return
                }
                expect(rect.height > 0 && rect.width > 0, "restored row \(i) frame must have non-zero size, got \(rect)")
                let midpoint = CGPoint(x: rect.midX, y: rect.midY)
                let hit = frames.hoveredRow(at: midpoint)
                expect(
                    hit == rowIDs[i],
                    "hoveredRow(at:) must hit restored row \(i) midpoint \(midpoint), got \(String(describing: hit))"
                )
                expect(
                    frames.row(at: midpoint) == rowIDs[i],
                    "row(at:) must hit restored row \(i) midpoint \(midpoint)"
                )

                var neighbors: [UUID] = []
                if i > 0 { neighbors.append(rowIDs[i - 1]) }
                if i + 1 < 6 { neighbors.append(rowIDs[i + 1]) }
                magnifier.set(hovered: hit, neighbors: neighbors)
                expect(magnifier.hoveredID == rowIDs[i], "magnifier.hoveredID must match hit row \(i)")
                expect(
                    magnifier.level(rowIDs[i]).value == 2,
                    "hit row \(i) must magnify to level == 2, got \(magnifier.level(rowIDs[i]).value)"
                )
                for neighbor in neighbors {
                    expect(
                        magnifier.level(neighbor).value == 1,
                        "adjacent row of \(i) must magnify to level == 1, got \(magnifier.level(neighbor).value)"
                    )
                }
                for other in 0..<6 where abs(other - i) > 1 {
                    expect(
                        magnifier.level(rowIDs[other]).value == 0,
                        "non-adjacent row \(other) must remain at level == 0, got \(magnifier.level(rowIDs[other]).value)"
                    )
                }
            }
        }
    }

    // (2) Disappear-race owner isolation.
    private static func runOwnerIsolationCheck() {
        let frames = SidebarRowFrames()
        let id = UUID()
        let rect1 = CGRect(x: 0, y: 10, width: 240, height: 30)
        let rect2 = CGRect(x: 0, y: 42, width: 240, height: 30)
        __OWNER_SETUP__

        frames.note(id, rect1, owner: oldOwner)
        expect(frames.frame(of: id) == rect1, "initial note(oldOwner) must store rect1")

        frames.note(id, rect2, owner: newOwner)
        expect(frames.frame(of: id) == rect2, "subsequent note(newOwner) must overwrite with rect2")

        let staleRemoved = frames.forget(id, owner: oldOwner)
        expect(!staleRemoved, "forget(id, owner: oldOwner) must return false once newOwner owns the row")
        expect(
            frames.frame(of: id) == rect2,
            "stale forget(oldOwner) must keep rect2, got \(String(describing: frames.frame(of: id)))"
        )

        let activeRemoved = frames.forget(id, owner: newOwner)
        expect(activeRemoved, "forget(id, owner: newOwner) must return true for the current owner")
        expect(
            frames.frame(of: id) == nil,
            "forget(newOwner) must clear frame to nil, got \(String(describing: frames.frame(of: id)))"
        )
        __OWNER_KEEPALIVE__
    }

    // (3) Untrackable row (shelved project) reports positive height without entering frames.
    private static func runUntrackableRowCheck() {
        let frames = SidebarRowFrames()
        let rowID = UUID()
        let probe = SidebarCheckProbe()

        let host = NSHostingView(
            rootView: UntrackableRowHarnessView(rowID: rowID, frames: frames, probe: probe)
        )
        host.sizingOptions = []
        host.frame = NSRect(x: 0, y: 0, width: 260, height: 80)

        withExtendedLifetime(host) {
            settleHost(host) {
                (probe.heights[rowID] ?? 0) > 0
            }
            let reportedHeight = probe.heights[rowID] ?? 0
            expect(
                reportedHeight > 0,
                "isTrackable == false row must still deliver positive height to onHeight, got \(reportedHeight)"
            )
            expect(
                frames.frame(of: rowID) == nil,
                "isTrackable == false row must keep frames.frame(of: id) == nil, got \(String(describing: frames.frame(of: rowID)))"
            )
            expect(
                frames.frames[rowID] == nil,
                "isTrackable == false row must not be inserted into frames dictionary"
            )
        }
    }

    // (4) SidebarMagnifier.setDisabled(true -> false) recovery.
    private static func runMagnifierDisableRecoveryCheck() {
        let magnifier = SidebarMagnifier()
        let center = UUID()
        let upper = UUID()
        let lower = UUID()

        let centerCell = magnifier.level(center)
        let upperCell = magnifier.level(upper)
        let lowerCell = magnifier.level(lower)

        magnifier.set(hovered: center, neighbors: [upper, lower])
        expect(!magnifier.isDisabled, "magnifier must start with isDisabled == false")
        expect(magnifier.hoveredID == center, "initial hoveredID must be center")
        expect(
            centerCell.value == 2 && upperCell.value == 1 && lowerCell.value == 1,
            "initial hover must set levels 2/1/1, got \(centerCell.value)/\(upperCell.value)/\(lowerCell.value)"
        )

        magnifier.setDisabled(true)
        expect(magnifier.isDisabled, "setDisabled(true) must set isDisabled == true")
        expect(magnifier.hoveredID == nil, "setDisabled(true) must clear hoveredID")
        expect(
            centerCell.value == 0 && upperCell.value == 0 && lowerCell.value == 0,
            "setDisabled(true) must reset levels to 0/0/0, got \(centerCell.value)/\(upperCell.value)/\(lowerCell.value)"
        )

        magnifier.setDisabled(false)
        expect(!magnifier.isDisabled, "setDisabled(false) must set isDisabled == false")

        magnifier.set(hovered: center, neighbors: [upper, lower])
        expect(!magnifier.isDisabled, "isDisabled must remain false after re-hover")
        expect(magnifier.hoveredID == center, "hoveredID must recover to center after setDisabled(false)")
        expect(
            centerCell.value == 2 && upperCell.value == 1 && lowerCell.value == 1,
            "re-hover after setDisabled(false) must restore levels to 2/1/1, got \(centerCell.value)/\(upperCell.value)/\(lowerCell.value)"
        )
    }

    // (5) Slide hold suppresses per-frame action callbacks and flushes final frame once on clear.
    private static func runSlideHoldCheck() {
        let frames = SidebarRowFrames()
        let rowID = UUID()
        let model = SlideHoldModel()
        var actionCount = 0

        let host = NSHostingView(
            rootView: SlideHoldHarnessView(
                rowID: rowID,
                frames: frames,
                model: model,
                onAction: { actionCount += 1 }
            )
        )
        host.sizingOptions = []
        host.frame = NSRect(x: 0, y: 0, width: 260, height: 220)

        withExtendedLifetime(host) {
            settleHost(host) {
                frames.frame(of: rowID) != nil
            }
            guard let initial = frames.frame(of: rowID) else {
                expect(false, "initial frame must be recorded before slide hold")
                return
            }
            expect(abs(initial.minY - 0) < 1, "initial frame minY must be near 0, got \(initial)")
            let actionsBeforeHold = actionCount

            frames.beginHold(for: .seconds(5))
            expect(frames.isHoldingFrames, "beginHold must set isHoldingFrames == true")
            model.topPadding = 40
            settleHost(host, passes: 5)
            expect(
                actionCount == actionsBeforeHold,
                "geometry action must not fire while holding (before=\(actionsBeforeHold), during=\(actionCount))"
            )
            expect(
                frames.frame(of: rowID) == initial,
                "stored frame must stay at pre-hold value while holding, got \(String(describing: frames.frame(of: rowID)))"
            )

            let flushBefore = frames.flushRevision.value
            frames.endHold()
            expect(!frames.isHoldingFrames, "endHold must clear isHoldingFrames")
            expect(frames.flushRevision.value == flushBefore &+ 1, "endHold must bump flushRevision once")
            settleHost(host) {
                guard let current = frames.frame(of: rowID) else { return false }
                return abs(current.minY - 40) < 1
            }
            guard let afterManualEnd = frames.frame(of: rowID) else {
                expect(false, "frame must be present after endHold")
                return
            }
            expect(abs(afterManualEnd.minY - 40) < 1, "frame must flush to minY=40 after endHold, got \(afterManualEnd)")
            expect(
                actionCount == actionsBeforeHold + 1,
                "endHold must report final frame exactly once (expected \(actionsBeforeHold + 1), got \(actionCount))"
            )
            expect(
                frames.hoveredRow(at: CGPoint(x: afterManualEnd.midX, y: afterManualEnd.midY)) == rowID,
                "hover hit test must match flushed frame immediately after endHold"
            )

            // Timed hold clear also flushes automatically once duration elapses.
            frames.beginHold(for: .milliseconds(50))
            model.topPadding = 80
            settleHost(host) {
                !frames.isHoldingFrames && (frames.frame(of: rowID).map { abs($0.minY - 80) < 1 } ?? false)
            }
            expect(!frames.isHoldingFrames, "timed hold must clear automatically")
            guard let afterTimedEnd = frames.frame(of: rowID) else {
                expect(false, "frame must be present after timed hold clear")
                return
            }
            expect(abs(afterTimedEnd.minY - 80) < 1, "frame must flush to minY=80 after timed hold clear, got \(afterTimedEnd)")
        }
    }

    static func main() {
        let app = NSApplication.shared
        app.setActivationPolicy(.prohibited)

        runScrollOutAndBackCheck()
        runOwnerIsolationCheck()
        runUntrackableRowCheck()
        runMagnifierDisableRecoveryCheck()
        runSlideHoldCheck()
    }
}
'''


def render_template(template: str, replacements: dict[str, tuple[str, int]]) -> str:
    rendered = template
    for token, (value, expected_count) in replacements.items():
        actual_count = rendered.count(token)
        if actual_count != expected_count:
            fail(
                f'internal harness template token mismatch for {token!r}: '
                f'expected {expected_count}, found {actual_count}'
            )
        rendered = rendered.replace(token, value)
    return rendered


def main() -> None:
    required = (OBSERVED_VALUE, SIDEBAR_MAGNIFIER, SIDEBAR_VIEW)
    for path in required:
        if not path.is_file():
            fail(f'missing source file: {path.relative_to(ROOT)}')

    sidebar_view_src = SIDEBAR_VIEW.read_text(encoding='utf-8')
    check_sidebar_view_source(sidebar_view_src)

    magnifier_src = SIDEBAR_MAGNIFIER.read_text(encoding='utf-8')
    check_magnifier_source(magnifier_src)
    run_negative_controls(sidebar_view_src, magnifier_src)
    owner_setup, owner_keepalive = extract_owner_snippets(magnifier_src)
    tracker_space_expr = extract_tracker_space_expr(magnifier_src)

    harness_source = render_template(
        SWIFT_HARNESS_TEMPLATE,
        {
            '__TRACKER_SPACE_EXPR__': (tracker_space_expr, 3),
            '__OWNER_SETUP__': (owner_setup, 1),
            '__OWNER_KEEPALIVE__': (owner_keepalive, 1),
        },
    )

    sdk = subprocess.check_output(['xcrun', '--sdk', 'macosx', '--show-sdk-path'], text=True, timeout=30).strip()
    if not sdk:
        fail('xcrun returned an empty macosx SDK path')

    machine = 'arm64' if platform.machine() == 'arm64' else 'x86_64'
    with tempfile.TemporaryDirectory(prefix='tivano-sidebar-magnifier-') as temp:
        temp_dir = Path(temp)
        harness_path = temp_dir / 'checks.swift'
        binary_path = temp_dir / 'sidebar-magnifier-checks'
        module_cache = temp_dir / 'ModuleCache'
        harness_path.write_text(harness_source, encoding='utf-8')

        compile_cmd = [
            'xcrun', 'swiftc', '-O', '-parse-as-library', '-swift-version', '6',
            '-target', f'{machine}-apple-macosx26.0',
            '-sdk', sdk,
            '-module-cache-path', str(module_cache),
            '-framework', 'AppKit',
            '-framework', 'SwiftUI',
            str(OBSERVED_VALUE),
            str(SIDEBAR_MAGNIFIER),
            str(harness_path),
            '-o', str(binary_path),
        ]
        compiled = subprocess.run(compile_cmd, capture_output=True, text=True, timeout=90)
        if compiled.returncode != 0:
            fail(f'swiftc failed:\n{compiled.stdout}\n{compiled.stderr}')

        executed = subprocess.run([str(binary_path)], capture_output=True, text=True, timeout=30)
        if executed.returncode != 0:
            fail(f'check binary failed:\n{executed.stdout}\n{executed.stderr}')

    print(
        'PASS: sidebar_magnifier_checks '
        '(SidebarView source guards, LazyVStack scroll-out/scroll-back frame write-back, '
        'disappear-race owner isolation, isTrackable==false height/frame boundary, '
        'SidebarMagnifier setDisabled recovery)'
    )


if __name__ == '__main__':
    main()
