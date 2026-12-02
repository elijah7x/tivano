#!/usr/bin/env python3
"""Offline checks for live voice captions in Codex voice calls.

Validates structural invariants in `Tivano/App/Views/Voice/VoiceViews.swift` (with comments
stripped and a Python negative-control self-test), then compiles and executes extracted
production declarations from `Voice.swift` and `VoiceViews.swift` via `xcrun swiftc` in a
temporary directory to verify streaming caption retention and stage layout geometry.
"""
from __future__ import annotations

import os
from pathlib import Path
import platform
import re
import subprocess
import sys
import tempfile

sys.dont_write_bytecode = True

ROOT = Path(__file__).resolve().parents[1]
VOICE_VIEWS = ROOT / 'Tivano/App/Views/Voice/VoiceViews.swift'
VOICE_MODEL = ROOT / 'Tivano/Core/Models/Voice.swift'

SYNTHETIC_VALID_VOICE_VIEWS = '''import SwiftUI

enum VoiceStageMetrics {
    struct StageLayout {
        let orbScale: CGFloat
        let orbBox: CGFloat
        let captionWidth: CGFloat
        let captionHeight: CGFloat
        let topInset: CGFloat
        let bottomInset: CGFloat
    }

    static func layout(for size: CGSize) -> StageLayout {
        StageLayout(orbScale: 2.25, orbBox: 400, captionWidth: 640, captionHeight: 160, topInset: 52, bottomInset: 108)
    }

    static func normalizedCaption(_ text: String) -> String {
        text.split(whereSeparator: \\.isNewline).joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

struct VoiceStage: View {
    var body: some View {
        GeometryReader { geometry in
            let layout = VoiceStageMetrics.layout(for: geometry.size)
            VoiceCaptionView(
                item: nil,
                text: "",
                width: layout.captionWidth,
                height: layout.captionHeight
            )
        }
    }
}

private struct VoiceCaptionView: View {
    let item: String?
    let text: String
    let width: CGFloat
    let height: CGFloat
    @State private var pinnedToBottom = true

    var body: some View {
        let caption = VoiceStageMetrics.normalizedCaption(text)
        ScrollViewReader { proxy in
            ScrollView {
                Text(verbatim: caption)
                    .id("bottom")
            }
            .onScrollGeometryChange(for: CGFloat.self) { geometry in
                geometry.contentOffset.y
            } action: { oldOffset, newOffset in
                if newOffset < oldOffset - 2 {
                    pinnedToBottom = false
                } else if newOffset >= 0 {
                    pinnedToBottom = true
                }
            }
            .onChange(of: caption) { _, _ in
                if pinnedToBottom {
                    proxy.scrollTo("bottom", anchor: .bottom)
                }
            }
        }
    }
}
'''

SWIFT_HARNESS_TEMPLATE = r'''import CoreGraphics
import Foundation
import SwiftUI

private extension String {
    var trimmed: String { trimmingCharacters(in: .whitespacesAndNewlines) }
    var nilIfEmpty: String? { isEmpty ? nil : self }
}

__VOICE_ROLE_DECL__

enum VoiceCatalog {
    __MAX_TRANSCRIPT_BYTES_LINE__
}

__VOICE_CAPTION_DECL__

__STAGE_LAYOUT_TOP_LEVEL_DECL__
__VOICE_STAGE_METRICS_DECL__

@MainActor
@main
enum VoiceCaptionChecks {
    private static func expect(_ condition: @autoclosure () -> Bool, _ message: String) {
        if !condition() {
            fputs("FAIL: \(message)\n", stderr)
            exit(1)
        }
    }

    private static func topInset(for layout: __STAGE_LAYOUT_TYPE__) -> CGFloat {
        __TOP_INSET_EXPR__
    }

    private static func bottomInset(for layout: __STAGE_LAYOUT_TYPE__) -> CGFloat {
        __BOTTOM_INSET_EXPR__
    }

    static func main() {
        checkStreamingAndNormalization()
        checkStageLayoutInvariants()
    }

    private static func checkStreamingAndNormalization() {
        let sentences = [
            "第一句先说明当前语音通话的实时字幕已经不再限制在两行以内，而是会随着窗口高度自动扩展出更舒适的阅读区域。",
            "第二句补充长回复在流式输出时会自动平滑滚动到最新说出的内容，避免停留在开头两行导致后面讲的话完全看不到。",
            "第三句解释当你向上滚动回看前面提到的细节时，界面会暂时解除自动贴底，让你从容读完历史句子而不会被强行拉回。",
            "第四句明确当你重新滚回底部或者新一轮发言开始后，字幕会自动恢复贴底跟随，既保留回看自由也不影响后续实时跟读。",
            "第五句说明我们移除了原本一百六十个字符的尾部截断上限，因此前面说过的要点与中间的推理过程都能完整保留在屏幕上。",
            "第六句提到在较矮的窗口里球体与字幕会按比例协同收缩，确保上方拖拽区与底部通话控制栏之间始终留有足够的安全间距。",
            "第七句总结长段中文回复从开头到结尾的全部七句话都会完整呈现，方便你在语音对话过程中随时核对每一个关键结论。",
        ]
        let sentence1 = sentences[0]
        let sentence4 = sentences[3]
        let sentence7 = sentences[6]
        let fullText = sentences.joined()
        expect(
            fullText.count >= 350 && fullText.count <= 380,
            "test fixture should be ~360 CJK chars, got \(fullText.count)"
        )

        var caption = VoiceCaption()
        let itemID = "item_zh_assistant_7_sentences"
        let chars = Array(fullText)
        let chunkSize = 7
        var offset = 0
        var deliveredCount = 0
        while offset < chars.count {
            let end = min(offset + chunkSize, chars.count)
            let delta = String(chars[offset..<end])
            let fits = caption.partial(item: itemID, delta: delta)
            expect(fits, "streamed delta at offset \(offset) unexpectedly overflowed maxTranscriptBytes")
            deliveredCount += delta.count
            let normalized = VoiceStageMetrics.normalizedCaption(caption.text)
            expect(
                normalized.count == deliveredCount,
                "normalized streamed caption truncated at \(deliveredCount) chars (got \(normalized.count))"
            )
            if deliveredCount >= sentence1.count {
                expect(
                    normalized.contains(sentence1),
                    "sentence 1 lost after streaming \(deliveredCount) chars"
                )
            }
            offset = end
        }

        let streamedNormalized = VoiceStageMetrics.normalizedCaption(caption.text)
        expect(
            streamedNormalized.count > 160,
            "streamed caption must exceed 160 chars without truncation, got \(streamedNormalized.count)"
        )
        expect(
            !streamedNormalized.hasPrefix("…"),
            "streamed caption must not be truncated with a leading ellipsis"
        )
        expect(streamedNormalized.contains(sentence1), "streamed caption missing sentence 1")
        expect(streamedNormalized.contains(sentence4), "streamed caption missing sentence 4")
        expect(streamedNormalized.contains(sentence7), "streamed caption missing sentence 7")
        expect(streamedNormalized == fullText, "streamed normalized caption must preserve full 7-sentence text")

        caption.complete(item: itemID, role: .assistant, text: fullText)
        expect(caption.item == itemID, "completed caption item mismatch")
        expect(caption.role == .assistant, "completed caption role mismatch")
        expect(caption.text == fullText, "VoiceCaption.complete(item:role:text:) must keep the full text")
        let completedNormalized = VoiceStageMetrics.normalizedCaption(caption.text)
        expect(completedNormalized.contains(sentence1), "completed caption missing sentence 1")
        expect(completedNormalized.contains(sentence4), "completed caption missing sentence 4")
        expect(completedNormalized.contains(sentence7), "completed caption missing sentence 7")
        expect(completedNormalized == fullText, "completed normalized caption must equal full text")

        let multiline = "  \(sentence1)\n\n\(sentence7)  "
        let normalizedMultiline = VoiceStageMetrics.normalizedCaption(multiline)
        expect(normalizedMultiline.contains(sentence1), "multiline normalized caption missing sentence 1")
        expect(normalizedMultiline.contains(sentence7), "multiline normalized caption missing sentence 7")
        expect(
            normalizedMultiline == normalizedMultiline.trimmingCharacters(in: .whitespacesAndNewlines),
            "normalizedCaption must trim surrounding whitespace"
        )

        let firstTurnID = caption.turnID
        expect(firstTurnID > 0, "completed turn must have a positive turnID")
        caption.partial(item: nil, delta: "无 ID 新一轮的首批文本")
        let nilTurnID = caption.turnID
        expect(
            nilTurnID != firstTurnID,
            "new turn starting with nil item ID after completion must advance turnID"
        )
        caption.complete(item: "item_settled_from_nil", role: .assistant, text: "无 ID 新一轮的最终文本")
        expect(
            caption.turnID == nilTurnID,
            "completing an in-progress nil-item turn must keep the same turnID"
        )
    }

    private static func checkStageLayoutInvariants() {
        let size560 = CGSize(width: 860, height: 560)
        let size640 = CGSize(width: 620, height: 640)
        let size860 = CGSize(width: 1320, height: 860)
        let size1117 = CGSize(width: 1728, height: 1117)

        let layout560 = VoiceStageMetrics.layout(for: size560)
        let layout640 = VoiceStageMetrics.layout(for: size640)
        let layout860 = VoiceStageMetrics.layout(for: size860)
        let layout1117 = VoiceStageMetrics.layout(for: size1117)

        let available560 = 560 - topInset(for: layout560) - bottomInset(for: layout560) + 1
        expect(
            layout560.captionHeight >= 80,
            "at 560pt height captionHeight (\(layout560.captionHeight)) must be >= 80"
        )
        expect(
            layout560.orbBox + 36 + layout560.captionHeight <= available560,
            "at 560pt height orbBox (\(layout560.orbBox)) + 36 + captionHeight (\(layout560.captionHeight)) must be <= 560 - topInset (\(topInset(for: layout560))) - bottomInset (\(bottomInset(for: layout560))) + 1 (\(available560))"
        )

        expect(
            layout860.captionHeight >= 150,
            "at 1320x860 captionHeight (\(layout860.captionHeight)) must be >= 150"
        )
        expect(
            layout860.captionWidth >= 640,
            "at 1320x860 captionWidth (\(layout860.captionWidth)) must be >= 640"
        )
        expect(
            layout860.orbScale == 2.25,
            "at 1320x860 orbScale (\(layout860.orbScale)) must be 2.25"
        )

        let samples: [(CGSize, __STAGE_LAYOUT_TYPE__)] = [
            (size560, layout560),
            (size640, layout640),
            (size860, layout860),
            (size1117, layout1117),
        ]
        for (size, layout) in samples {
            expect(layout.captionHeight > 0, "captionHeight must be positive for \(size)")
            expect(layout.captionWidth > 0, "captionWidth must be positive for \(size)")
            expect(layout.orbBox > 0, "orbBox must be positive for \(size)")
            expect(layout.orbScale > 0, "orbScale must be positive for \(size)")
            if size.width >= 416 {
                expect(
                    layout.captionWidth + 96 <= size.width,
                    "captionWidth (\(layout.captionWidth)) + 96 must be <= stageWidth (\(size.width)) for \(size)"
                )
            }
        }

        for index in 1..<samples.count {
            let (prevSize, prev) = samples[index - 1]
            let (currSize, curr) = samples[index]
            expect(
                curr.captionHeight >= prev.captionHeight,
                "captionHeight must be monotonically non-decreasing as stage height grows: \(prevSize.height) -> \(currSize.height) (\(prev.captionHeight) -> \(curr.captionHeight))"
            )
            expect(
                curr.orbBox >= prev.orbBox,
                "orbBox must be monotonically non-decreasing as stage height grows: \(prevSize.height) -> \(currSize.height) (\(prev.orbBox) -> \(curr.orbBox))"
            )
        }

        let minWideSize = CGSize(width: 416, height: 640)
        let minWideLayout = VoiceStageMetrics.layout(for: minWideSize)
        expect(
            minWideLayout.captionWidth + 96 <= minWideSize.width,
            "captionWidth (\(minWideLayout.captionWidth)) + 96 must be <= stageWidth (416) at \(minWideSize)"
        )
    }
}
'''


def fail(message: str) -> None:
    print(f'FAIL: {message}', file=sys.stderr)
    raise SystemExit(1)


def strip_comments_and_mask_strings(source: str) -> tuple[str, str]:
    """Return (code, masked) of identical length to source.

    `code` replaces // and /* ... */ comments with spaces (preserving newlines)
    while keeping string literals intact. `masked` also replaces string and regex
    literal interiors with spaces so delimiter and identifier matching ignores literal contents.
    """
    code_chars: list[str] = []
    mask_chars: list[str] = []
    interp_stack: list[list[object]] = []
    in_string: str | None = None
    i = 0
    n = len(source)

    while i < n:
        if in_string is None:
            two = source[i:i + 2]
            if two == '//':
                while i < n and source[i] != '\n':
                    code_chars.append(' ')
                    mask_chars.append(' ')
                    i += 1
                continue
            if two == '/*':
                depth = 1
                code_chars.extend((' ', ' '))
                mask_chars.extend((' ', ' '))
                i += 2
                while i < n and depth > 0:
                    pair = source[i:i + 2]
                    if pair == '/*':
                        depth += 1
                        code_chars.extend((' ', ' '))
                        mask_chars.extend((' ', ' '))
                        i += 2
                    elif pair == '*/':
                        depth -= 1
                        code_chars.extend((' ', ' '))
                        mask_chars.extend((' ', ' '))
                        i += 2
                    else:
                        ch = '\n' if source[i] == '\n' else ' '
                        code_chars.append(ch)
                        mask_chars.append(ch)
                        i += 1
                continue
            if two == '#/':
                code_chars.extend(('#', '/'))
                mask_chars.extend((' ', ' '))
                i += 2
                while i < n:
                    if source[i:i + 2] == '/#':
                        code_chars.extend(('/', '#'))
                        mask_chars.extend((' ', ' '))
                        i += 2
                        break
                    ch = source[i]
                    code_chars.append(ch)
                    mask_chars.append('\n' if ch == '\n' else ' ')
                    i += 1
                continue
            if source[i:i + 4] == '#"""':
                code_chars.extend(source[i:i + 4])
                mask_chars.extend((' ', ' ', ' ', ' '))
                i += 4
                while i < n:
                    if source[i:i + 4] == '"""#':
                        code_chars.extend(source[i:i + 4])
                        mask_chars.extend((' ', ' ', ' ', ' '))
                        i += 4
                        break
                    ch = source[i]
                    code_chars.append(ch)
                    mask_chars.append('\n' if ch == '\n' else ' ')
                    i += 1
                continue
            if two == '#"':
                code_chars.extend(('#', '"'))
                mask_chars.extend((' ', ' '))
                i += 2
                while i < n:
                    if source[i:i + 2] == '"#':
                        code_chars.extend(('"', '#'))
                        mask_chars.extend((' ', ' '))
                        i += 2
                        break
                    ch = source[i]
                    code_chars.append(ch)
                    mask_chars.append('\n' if ch == '\n' else ' ')
                    i += 1
                continue
            if source[i:i + 3] == '"""':
                code_chars.extend(('"', '"', '"'))
                mask_chars.extend((' ', ' ', ' '))
                i += 3
                in_string = 'multi'
                continue
            if source[i] == '"':
                code_chars.append('"')
                mask_chars.append(' ')
                i += 1
                in_string = 'single'
                continue
            ch = source[i]
            if interp_stack:
                if ch == '(':
                    interp_stack[-1][1] = int(interp_stack[-1][1]) + 1
                elif ch == ')':
                    interp_stack[-1][1] = int(interp_stack[-1][1]) - 1
                    if interp_stack[-1][1] == 0:
                        in_string = str(interp_stack.pop()[0])
                        code_chars.append(')')
                        mask_chars.append(' ')
                        i += 1
                        continue
            code_chars.append(ch)
            mask_chars.append(ch)
            i += 1
        else:
            if in_string == 'multi' and source[i:i + 3] == '"""':
                code_chars.extend(('"', '"', '"'))
                mask_chars.extend((' ', ' ', ' '))
                i += 3
                in_string = None
                continue
            if in_string == 'single' and source[i] == '"':
                code_chars.append('"')
                mask_chars.append(' ')
                i += 1
                in_string = None
                continue
            if source[i] == '\\' and i + 1 < n:
                nxt = source[i + 1]
                if nxt == '(':
                    code_chars.extend(('\\', '('))
                    mask_chars.extend((' ', ' '))
                    i += 2
                    interp_stack.append([in_string, 1])
                    in_string = None
                    continue
                code_chars.extend(('\\', nxt))
                mask_chars.extend((' ', '\n' if nxt == '\n' else ' '))
                i += 2
                continue
            ch = source[i]
            if in_string == 'single' and ch == '\n':
                in_string = None
                code_chars.append(ch)
                mask_chars.append(ch)
            else:
                code_chars.append(ch)
                mask_chars.append('\n' if ch == '\n' else ' ')
            i += 1

    return ''.join(code_chars), ''.join(mask_chars)


def find_matching_delim(
    masked: str,
    open_index: int,
    open_char: str,
    close_char: str,
    label: str,
) -> int:
    if open_index < 0 or open_index >= len(masked) or masked[open_index] != open_char:
        raise ValueError(f'expected {open_char!r} for {label}')
    depth = 0
    for pos in range(open_index, len(masked)):
        ch = masked[pos]
        if ch == open_char:
            depth += 1
        elif ch == close_char:
            depth -= 1
            if depth == 0:
                return pos
    raise ValueError(f'unbalanced {open_char}{close_char} in {label}')


def extract_unique_block(
    source: str,
    code: str,
    masked: str,
    pattern: str,
    decl_label: str,
    file_label: str,
) -> tuple[str, str, str]:
    matches = list(re.finditer(pattern, masked))
    if not matches:
        raise ValueError(f'{file_label}: missing declaration {decl_label}')
    if len(matches) > 1:
        raise ValueError(f'{file_label}: ambiguous declaration {decl_label} (found {len(matches)} matches)')
    start_idx = matches[0].start()
    open_idx = matches[0].end() - 1
    close_idx = find_matching_delim(masked, open_idx, '{', '}', f'{file_label}: {decl_label}')
    return (
        source[start_idx:close_idx + 1],
        code[start_idx:close_idx + 1],
        masked[start_idx:close_idx + 1],
    )


def extract_scroll_geometry_blocks(masked: str, file_label: str) -> list[str]:
    blocks: list[str] = []
    n = len(masked)
    for match in re.finditer(r'\.\s*onScrollGeometryChange\s*\(', masked):
        open_paren = match.end() - 1
        end_pos = find_matching_delim(masked, open_paren, '(', ')', f'{file_label}: .onScrollGeometryChange(...)')
        while True:
            pos = end_pos + 1
            while pos < n and masked[pos].isspace():
                pos += 1
            if pos < n and masked[pos] == '{':
                end_pos = find_matching_delim(
                    masked, pos, '{', '}', f'{file_label}: .onScrollGeometryChange closure'
                )
                continue
            label_match = re.match(r'[A-Za-z_][A-Za-z0-9_]*\s*:\s*\{', masked[pos:])
            if label_match:
                brace_pos = pos + label_match.end() - 1
                end_pos = find_matching_delim(
                    masked, brace_pos, '{', '}', f'{file_label}: .onScrollGeometryChange labeled closure'
                )
                continue
            break
        blocks.append(masked[match.start():end_pos + 1])
    return blocks


def extract_geometry_reader_blocks(masked: str, file_label: str) -> list[str]:
    blocks: list[str] = []
    n = len(masked)
    for match in re.finditer(r'\bGeometryReader\b', masked):
        pos = match.end()
        while pos < n and masked[pos].isspace():
            pos += 1
        if pos < n and masked[pos] == '(':
            close_paren = find_matching_delim(masked, pos, '(', ')', f'{file_label}: GeometryReader(...)')
            pos = close_paren + 1
            while pos < n and masked[pos].isspace():
                pos += 1
        if pos < n and masked[pos] == '{':
            close_brace = find_matching_delim(masked, pos, '{', '}', f'{file_label}: GeometryReader {{ ... }}')
            blocks.append(masked[match.start():close_brace + 1])
    return blocks


def extract_named_functions(masked: str, file_label: str) -> dict[str, list[str]]:
    functions: dict[str, list[str]] = {}
    for match in re.finditer(r'\bfunc\s+([A-Za-z_][A-Za-z0-9_]*)\s*(?:<[^>]*>\s*)?\(', masked):
        name = match.group(1)
        open_paren = match.end() - 1
        close_paren = find_matching_delim(masked, open_paren, '(', ')', f'{file_label}: func {name}(...)')
        brace_pos = masked.find('{', close_paren + 1)
        if brace_pos < 0:
            continue
        close_brace = find_matching_delim(masked, brace_pos, '{', '}', f'{file_label}: func {name} body')
        functions.setdefault(name, []).append(masked[match.start():close_brace + 1])
    return functions


def check_structural_invariants(views_source: str, file_label: str) -> list[str]:
    failures: list[str] = []
    code, masked = strip_comments_and_mask_strings(views_source)

    try:
        _, _, metrics_masked = extract_unique_block(
            views_source,
            code,
            masked,
            r'(?m)^[ \t]*(?:(?:private|fileprivate|internal|public)\s+)*enum\s+VoiceStageMetrics\b[^{]*\{',
            'enum VoiceStageMetrics',
            file_label,
        )
    except ValueError as exc:
        failures.append(str(exc))
        metrics_masked = ''

    try:
        _, _, stage_masked = extract_unique_block(
            views_source,
            code,
            masked,
            r'(?m)^[ \t]*(?:(?:private|fileprivate|internal|public)\s+)*struct\s+VoiceStage\b[^{]*\{',
            'struct VoiceStage',
            file_label,
        )
    except ValueError as exc:
        failures.append(str(exc))
        stage_masked = ''

    try:
        _, _, caption_masked = extract_unique_block(
            views_source,
            code,
            masked,
            r'(?m)^[ \t]*private\s+struct\s+VoiceCaptionView\b[^{]*\{',
            'private struct VoiceCaptionView',
            file_label,
        )
    except ValueError as exc:
        failures.append(str(exc))
        caption_masked = ''

    if metrics_masked:
        if re.search(r'\bcaptionCharacters\b', metrics_masked):
            failures.append(f'{file_label}: VoiceStageMetrics must not define a captionCharacters cap')
        if not re.search(r'\bstatic\s+func\s+layout\s*\(\s*for\b', metrics_masked):
            failures.append(f'{file_label}: VoiceStageMetrics must define static func layout(for:)')
        if not re.search(r'\bstatic\s+func\s+normalizedCaption\s*\(\s*_', metrics_masked):
            failures.append(f'{file_label}: VoiceStageMetrics must define static func normalizedCaption(_:)')

    if caption_masked:
        if re.search(r'\bcaptionCharacters\b', caption_masked):
            failures.append(f'{file_label}: VoiceCaptionView must not reference captionCharacters')
        if re.search(r'\.\s*suffix\s*\(', caption_masked):
            failures.append(f'{file_label}: VoiceCaptionView must not truncate captions with .suffix(')
        if re.search(r'\.\s*lineLimit\s*\(', caption_masked):
            failures.append(f'{file_label}: VoiceCaptionView must not clamp captions with .lineLimit(')
        if not re.search(r'\bScrollViewReader\b', caption_masked):
            failures.append(f'{file_label}: VoiceCaptionView must use ScrollViewReader')
        if not re.search(r'\bScrollView\b', caption_masked):
            failures.append(f'{file_label}: VoiceCaptionView must use ScrollView')
        if not re.search(r'\.\s*scrollTo\s*\(', caption_masked):
            failures.append(f'{file_label}: VoiceCaptionView must auto-scroll with .scrollTo(')

        try:
            scroll_geom_blocks = extract_scroll_geometry_blocks(caption_masked, file_label)
        except ValueError as exc:
            failures.append(str(exc))
            scroll_geom_blocks = []

        if not scroll_geom_blocks:
            failures.append(f'{file_label}: VoiceCaptionView must observe scroll geometry with .onScrollGeometryChange')

        if not re.search(r'\bvar\s+pinnedToBottom\b', caption_masked):
            failures.append(f'{file_label}: VoiceCaptionView must track pinnedToBottom state')
        elif not re.search(r'\bpinnedToBottom\b(?!\s*=(?!=))', caption_masked):
            failures.append(f'{file_label}: VoiceCaptionView must read pinnedToBottom to gate auto-scroll')

        if scroll_geom_blocks:
            scroll_geom_text = '\n'.join(scroll_geom_blocks)
            caption_helpers = extract_named_functions(caption_masked, file_label)
            metrics_helpers = extract_named_functions(metrics_masked, file_label) if metrics_masked else {}
            referenced_helpers: list[str] = []
            for name, bodies in caption_helpers.items():
                if re.search(rf'\b{re.escape(name)}\s*\(', scroll_geom_text):
                    referenced_helpers.extend(bodies)
            for name, bodies in metrics_helpers.items():
                if re.search(rf'\b{re.escape(name)}\s*\(', scroll_geom_text):
                    referenced_helpers.extend(bodies)

            pin_handler_text = scroll_geom_text + '\n' + '\n'.join(referenced_helpers)
            if not re.search(r'\bpinnedToBottom\b', pin_handler_text):
                failures.append(
                    f'{file_label}: VoiceCaptionView .onScrollGeometryChange must update pinnedToBottom'
                )
            else:
                has_unpin = bool(
                    re.search(r'\bpinnedToBottom\s*=\s*false\b', pin_handler_text)
                    or re.search(r'\bpinnedToBottom\s*=\s*[^;\n]*\?[^;\n]*\bfalse\b', pin_handler_text)
                    or (
                        re.search(r'\bpinnedToBottom\s*=\s*[A-Za-z0-9_.]+\s*\(', scroll_geom_text)
                        and referenced_helpers
                        and re.search(r'\breturn\s+false\b', '\n'.join(referenced_helpers))
                    )
                )
                has_repin = bool(
                    re.search(r'\bpinnedToBottom\s*=\s*true\b', pin_handler_text)
                    or re.search(r'\bpinnedToBottom\s*=\s*[^;\n]*\?[^;\n]*\btrue\b', pin_handler_text)
                    or (
                        re.search(r'\bpinnedToBottom\s*=\s*[A-Za-z0-9_.]+\s*\(', scroll_geom_text)
                        and referenced_helpers
                        and re.search(r'\breturn\s+true\b', '\n'.join(referenced_helpers))
                    )
                )
                if not has_unpin:
                    failures.append(
                        f'{file_label}: VoiceCaptionView .onScrollGeometryChange must release pinnedToBottom on upward scroll'
                    )
                if not has_repin:
                    failures.append(
                        f'{file_label}: VoiceCaptionView .onScrollGeometryChange must re-pin pinnedToBottom at bottom'
                    )
            if not re.search(r'\b(?:contentOffset|visibleRect|bounds)\b', pin_handler_text):
                failures.append(
                    f'{file_label}: VoiceCaptionView .onScrollGeometryChange must inspect scroll position (contentOffset, visibleRect, or bounds)'
                )

    if stage_masked:
        try:
            geo_blocks = extract_geometry_reader_blocks(stage_masked, file_label)
        except ValueError as exc:
            failures.append(str(exc))
            geo_blocks = []

        if not geo_blocks:
            failures.append(f'{file_label}: VoiceStage must compute stage layout inside GeometryReader')
        else:
            matched_stage_geo = False
            best_missing: list[str] | None = None
            for geo in geo_blocks:
                missing: list[str] = []
                if not re.search(r'\bVoiceStageMetrics\s*\.\s*layout\s*\(\s*for\s*:', geo):
                    missing.append('VoiceStageMetrics.layout(for:)')
                if not re.search(r'\bVoiceCaptionView\s*\(', geo):
                    missing.append('VoiceCaptionView(...)')
                if not re.search(r'\blayout\s*\.\s*captionWidth\b', geo):
                    missing.append('layout.captionWidth')
                if not re.search(r'\blayout\s*\.\s*captionHeight\b', geo):
                    missing.append('layout.captionHeight')
                if not missing:
                    matched_stage_geo = True
                    break
                if best_missing is None or len(missing) < len(best_missing):
                    best_missing = missing
            if not matched_stage_geo:
                missing_desc = ', '.join(best_missing or ())
                failures.append(
                    f'{file_label}: VoiceStage GeometryReader is missing {missing_desc}'
                )

    return failures


def run_negative_control_self_test() -> None:
    baseline_failures = check_structural_invariants(SYNTHETIC_VALID_VOICE_VIEWS, 'synthetic-valid')
    if baseline_failures:
        fail(
            'negative-control self-test baseline failed unexpectedly:\n  '
            + '\n  '.join(baseline_failures)
        )

    commented = SYNTHETIC_VALID_VOICE_VIEWS.replace(
        'Text(verbatim: caption)',
        '// .lineLimit(2) caption.suffix(160) captionCharacters\n                Text(verbatim: caption)',
        1,
    )
    commented_failures = check_structural_invariants(commented, 'synthetic-comments')
    if commented_failures:
        fail(
            'comment stripping failed in structural checker self-test:\n  '
            + '\n  '.join(commented_failures)
        )

    line_limit_snippet = SYNTHETIC_VALID_VOICE_VIEWS.replace(
        'Text(verbatim: caption)',
        'Text(verbatim: caption)\n                    .lineLimit(2)',
        1,
    )
    line_limit_failures = check_structural_invariants(line_limit_snippet, 'synthetic-line-limit')
    if not any('.lineLimit(' in item for item in line_limit_failures):
        fail(
            'negative-control self-test did not reject synthetic .lineLimit(2) snippet: '
            f'got {line_limit_failures!r}'
        )

    suffix_snippet = SYNTHETIC_VALID_VOICE_VIEWS.replace(
        'Text(verbatim: caption)',
        'Text(verbatim: String(caption.suffix(160)))',
        1,
    )
    suffix_failures = check_structural_invariants(suffix_snippet, 'synthetic-suffix')
    if not any('.suffix(' in item for item in suffix_failures):
        fail(
            'negative-control self-test did not reject synthetic caption.suffix(160) snippet: '
            f'got {suffix_failures!r}'
        )


def resolve_inset_expr(
    field_name: str,
    stage_layout_masked: str,
    metrics_masked: str,
    stage_layout_type: str,
    file_label: str,
) -> str:
    if re.search(rf'\bstatic\s+(?:let|var)\s+{field_name}\b', stage_layout_masked):
        return f'{stage_layout_type}.{field_name}'
    if re.search(rf'\b(?:let|var)\s+{field_name}\b', stage_layout_masked):
        return f'layout.{field_name}'
    if re.search(rf'\bstatic\s+(?:let|var)\s+{field_name}\b', metrics_masked):
        return f'VoiceStageMetrics.{field_name}'
    fail(
        f'{file_label}: missing {field_name} declaration on {stage_layout_type} or VoiceStageMetrics'
    )
    return ''


def build_swift_harness(views_source: str, model_source: str) -> str:
    views_label = str(VOICE_VIEWS.relative_to(ROOT))
    model_label = str(VOICE_MODEL.relative_to(ROOT))

    views_code, views_masked = strip_comments_and_mask_strings(views_source)
    model_code, model_masked = strip_comments_and_mask_strings(model_source)

    try:
        voice_role_raw, _, _ = extract_unique_block(
            model_source,
            model_code,
            model_masked,
            r'(?m)^[ \t]*(?:(?:private|fileprivate|internal|public)\s+)*enum\s+VoiceRole\b[^{]*\{',
            'enum VoiceRole',
            model_label,
        )
        voice_caption_raw, _, _ = extract_unique_block(
            model_source,
            model_code,
            model_masked,
            r'(?m)^[ \t]*(?:(?:private|fileprivate|internal|public)\s+)*struct\s+VoiceCaption\b[^{]*\{',
            'struct VoiceCaption',
            model_label,
        )
        voice_catalog_raw, _, voice_catalog_masked = extract_unique_block(
            model_source,
            model_code,
            model_masked,
            r'(?m)^[ \t]*(?:(?:private|fileprivate|internal|public)\s+)*enum\s+VoiceCatalog\b[^{]*\{',
            'enum VoiceCatalog',
            model_label,
        )
        metrics_raw, metrics_code, metrics_masked = extract_unique_block(
            views_source,
            views_code,
            views_masked,
            r'(?m)^[ \t]*(?:(?:private|fileprivate|internal|public)\s+)*enum\s+VoiceStageMetrics\b[^{]*\{',
            'enum VoiceStageMetrics',
            views_label,
        )
    except ValueError as exc:
        fail(str(exc))

    max_bytes_matches = list(
        re.finditer(
            r'(?m)^[ \t]*(?:(?:private|fileprivate|internal|public)\s+)*static\s+let\s+maxTranscriptBytes\b[^\n]*',
            voice_catalog_masked,
        )
    )
    if len(max_bytes_matches) != 1:
        fail(
            f'{model_label}: expected 1 static let maxTranscriptBytes in VoiceCatalog, '
            f'found {len(max_bytes_matches)}'
        )
    max_bytes_line = voice_catalog_raw[max_bytes_matches[0].start():max_bytes_matches[0].end()].strip()

    stage_layout_top_level_raw = ''
    stage_layout_pattern = r'(?m)^[ \t]*(?:(?:private|fileprivate|internal|public)\s+)*struct\s+StageLayout\b[^{]*\{'
    if re.search(stage_layout_pattern, metrics_masked):
        try:
            _, _, stage_layout_masked = extract_unique_block(
                metrics_raw,
                metrics_code,
                metrics_masked,
                stage_layout_pattern,
                'VoiceStageMetrics.StageLayout',
                views_label,
            )
        except ValueError as exc:
            fail(str(exc))
        stage_layout_type = 'VoiceStageMetrics.StageLayout'
    else:
        try:
            stage_layout_top_level_raw, _, stage_layout_masked = extract_unique_block(
                views_source,
                views_code,
                views_masked,
                stage_layout_pattern,
                'struct StageLayout',
                views_label,
            )
        except ValueError as exc:
            fail(str(exc))
        stage_layout_type = 'StageLayout'

    for prop in ('orbScale', 'orbBox', 'captionWidth', 'captionHeight'):
        if not re.search(rf'\b(?:let|var)\s+{prop}\b', stage_layout_masked):
            fail(f'{views_label}: {stage_layout_type} is missing property {prop}')

    top_inset_expr = resolve_inset_expr(
        'topInset', stage_layout_masked, metrics_masked, stage_layout_type, views_label
    )
    bottom_inset_expr = resolve_inset_expr(
        'bottomInset', stage_layout_masked, metrics_masked, stage_layout_type, views_label
    )

    replacements = {
        '__VOICE_ROLE_DECL__': voice_role_raw,
        '__MAX_TRANSCRIPT_BYTES_LINE__': max_bytes_line,
        '__VOICE_CAPTION_DECL__': voice_caption_raw,
        '__STAGE_LAYOUT_TOP_LEVEL_DECL__': stage_layout_top_level_raw,
        '__VOICE_STAGE_METRICS_DECL__': metrics_raw,
        '__STAGE_LAYOUT_TYPE__': stage_layout_type,
        '__TOP_INSET_EXPR__': top_inset_expr,
        '__BOTTOM_INSET_EXPR__': bottom_inset_expr,
    }
    rendered = SWIFT_HARNESS_TEMPLATE
    for token, value in replacements.items():
        if token not in rendered:
            fail(f'internal harness template missing token {token!r}')
        rendered = rendered.replace(token, value)
    return rendered


def compile_and_run_swift(harness_source: str) -> None:
    if sys.platform != 'darwin':
        fail('voice_caption_checks requires macOS and xcrun swiftc')
    try:
        compiler = subprocess.check_output(['xcrun', '--find', 'swiftc'], text=True, timeout=30).strip()
        sdk = subprocess.check_output(['xcrun', '--sdk', 'macosx', '--show-sdk-path'], text=True, timeout=30).strip()
    except (OSError, subprocess.SubprocessError) as exc:
        fail(f'failed to locate swiftc or macosx SDK via xcrun: {exc}')
    if not compiler or not sdk:
        fail('xcrun returned an empty swiftc or macosx SDK path')

    machine = 'arm64' if platform.machine() == 'arm64' else 'x86_64'
    with tempfile.TemporaryDirectory(prefix='tivano-voice-caption-checks-') as temp:
        temp_dir = Path(temp)
        swift_file = temp_dir / 'VoiceCaptionChecks.swift'
        binary = temp_dir / 'voice-caption-checks'
        module_cache = temp_dir / 'ModuleCache'
        swift_file.write_text(harness_source, encoding='utf-8')

        env = {
            'PATH': '/usr/bin:/bin:/usr/sbin:/sbin',
            'HOME': str(temp_dir),
            'TMPDIR': str(temp_dir) + '/',
            'CLANG_MODULE_CACHE_PATH': str(module_cache),
        }
        if 'DEVELOPER_DIR' in os.environ:
            env['DEVELOPER_DIR'] = os.environ['DEVELOPER_DIR']

        compile_cmd = [
            compiler,
            '-swift-version', '6',
            '-parse-as-library',
            '-target', f'{machine}-apple-macos15.0',
            '-sdk', sdk,
            '-module-cache-path', str(module_cache),
            str(swift_file),
            '-o', str(binary),
        ]
        try:
            built = subprocess.run(compile_cmd, env=env, capture_output=True, text=True, timeout=90)
        except (OSError, subprocess.TimeoutExpired) as exc:
            fail(f'failed to compile VoiceCaptionChecks harness: {exc}')
        if built.returncode != 0:
            detail = (built.stderr or built.stdout).strip()
            fail(f'VoiceCaptionChecks harness failed to compile:\n{detail[-4000:]}')

        try:
            ran = subprocess.run([str(binary)], env=env, capture_output=True, text=True, timeout=30)
        except (OSError, subprocess.TimeoutExpired) as exc:
            fail(f'failed to execute VoiceCaptionChecks harness: {exc}')
        if ran.returncode != 0:
            detail = (ran.stderr or ran.stdout).strip()
            fail(f'VoiceCaptionChecks behavioral assertions failed:\n{detail[-4000:]}')


def main() -> int:
    for path in (VOICE_VIEWS, VOICE_MODEL):
        if not path.is_file():
            fail(f'missing source file: {path.relative_to(ROOT)}')

    run_negative_control_self_test()

    views_source = VOICE_VIEWS.read_text(encoding='utf-8')
    model_source = VOICE_MODEL.read_text(encoding='utf-8')

    structural_failures = check_structural_invariants(views_source, str(VOICE_VIEWS.relative_to(ROOT)))
    if structural_failures:
        for item in structural_failures:
            print('FAIL: ' + item, file=sys.stderr)
        return 1

    harness_source = build_swift_harness(views_source, model_source)
    compile_and_run_swift(harness_source)

    print(
        'PASS: voice_caption_checks '
        '(structural invariants, negative-control self-test, 7-sentence streaming retention, '
        'VoiceStageMetrics.layout geometry)'
    )
    return 0


if __name__ == '__main__':
    raise SystemExit(main())
