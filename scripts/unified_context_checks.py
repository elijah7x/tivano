#!/usr/bin/env python3
"""Offline checks for unified context attachments: inline @chat + @file chips,
ThreadReferenceSnapshot rendering & budget truncation, slash-command index-0
preservation, and Composer / QuickChat wiring invariants.
"""
from __future__ import annotations

from pathlib import Path
import re
import subprocess
import sys
import tempfile

sys.dont_write_bytecode = True

ROOT = Path(__file__).resolve().parents[1]

SWIFT_HARNESS = r'''
import AppKit
import Foundation

enum ProviderError: LocalizedError {
    case failed(String)
    var errorDescription: String? {
        switch self { case .failed(let message): message }
    }
}

enum ToolTitles {
    static func relativePath(_ path: String, to root: String) -> String {
        let normalizedRoot = root.hasSuffix("/") ? root : root + "/"
        return path.hasPrefix(normalizedRoot) ? String(path.dropFirst(normalizedRoot.count)) : path
    }
}

@main
@MainActor
enum UnifiedContextChecks {
    static var passed = 0

    static func check(_ condition: @autoclosure () -> Bool, _ label: String) {
        if !condition() {
            fputs("FAIL: \(label)\n", stderr)
            exit(1)
        }
        passed += 1
        print("PASS \(label)")
    }

    static func main() async {
        setbuf(stdout, nil)
        _ = NSApplication.shared

        let idA = UUID(uuidString: "7F2E91C4-8F2A-4C1B-9A02-3D11B82F90E1")!
        let idB = UUID(uuidString: "4A90B7D1-2C10-4E43-87DE-6F89C3102B44")!

        // 1. Thread mention encoding, decoding, CJK adjacency, and removal
        do {
            let encoded = FileMentions.encodeThreadMention(id: idA, title: "缓存死锁 [定位]\n与修复")
            check(
                encoded == "@[缓存死锁 (定位) 与修复](tivano://thread/7f2e91c4-8f2a-4c1b-9a02-3d11b82f90e1)",
                "encodeThreadMention sanitizes brackets and newlines"
            )

            let adjacent = "参考\(encoded)里的分析修改@Docs/a.md 和 @Docs/b.md"
            let threads = FileMentions.threadTokens(in: adjacent)
            check(
                threads.count == 1
                    && threads[0].mention.threadID == idA
                    && threads[0].mention.title == "缓存死锁 (定位) 与修复",
                "threadTokens parses CJK-adjacent token without leading space"
            )

            let resolve: (String) -> Bool? = { ["Docs/a.md": false, "Docs/b.md": false][$0] }
            let combined = FileMentions.inlineTokens(in: adjacent, resolveFile: resolve)
            check(
                combined.count == 2
                    && combined[0].token == .thread(ThreadMention(threadID: idA, title: "缓存死锁 (定位) 与修复"))
                    && combined[1].token == .file(path: "Docs/b.md"),
                "inlineTokens merges thread tokens with boundary-checked file tokens"
            )

            let extracted = FileMentions.extractThreadMentions(
                from: "先看 \(encoded) 再看 \(encoded) 和 \(FileMentions.encodeThreadMention(id: idB, title: "登录排查"))"
            )
            check(
                extracted.mentions.map(\.threadID) == [idA, idB]
                    && !extracted.rewrittenText.contains("tivano://thread/")
                    && extracted.rewrittenText.contains("「缓存死锁 (定位) 与修复」(thread: 7f2e91c4)"),
                "extractThreadMentions deduplicates IDs and rewrites raw URIs"
            )

            let removed = FileMentions.removingToken(encoded, from: "参考 \(encoded) 修改代码")
            check(!removed.contains("tivano://thread/") && removed == "参考 修改代码", "removingToken strips token cleanly")
        }

        // 2. FileMentionText mixed attachments + standalone nil-resolver support + live rename relabel
        do {
            let font = NSFont.systemFont(ofSize: 14)
            let accent = NSColor.controlAccentColor
            let attrs: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: NSColor.labelColor]
            let tokA = FileMentions.encodeThreadMention(id: idA, title: "旧标题")
            let sample = "对比 \(tokA) 与 @Docs/a.md 的实现"
            let resolve: (String) -> Bool? = { $0 == "Docs/a.md" ? false : nil }

            var liveTitle = "旧标题"
            let built = FileMentionText.attributed(
                from: sample,
                attributes: attrs,
                font: font,
                accent: accent,
                resolveFile: resolve,
                resolveThreadTitle: { $0 == idA ? liveTitle : nil }
            )
            check(FileMentionText.serialized(built) == sample, "mixed thread + file chip round-trip")

            let totalModel = (sample as NSString).length
            var offsetsConsistent = true
            for v in 0...built.length {
                let m = FileMentionText.modelOffset(v, in: built)
                let vBack = FileMentionText.viewOffset(m, in: built)
                if vBack != v || m < 0 || m > totalModel {
                    offsetsConsistent = false
                }
            }
            check(offsetsConsistent, "mixed chips viewOffset/modelOffset bijection at chip boundaries")

            let storage = NSTextStorage(attributedString: built)
            liveTitle = "重命名后的新对话标题"
            FileMentionText.relabel(storage, font: font, accent: accent, resolveThreadTitle: { $0 == idA ? liveTitle : nil })
            check(FileMentionText.serialized(storage) == sample, "relabel updates display title while keeping rawToken stable")

            // Standalone thread (resolveFile == nil) still renders thread chips
            let standaloneOnly = FileMentionText.attributed(
                from: "独立对话引用 \(tokA) 正常渲染",
                attributes: attrs,
                font: font,
                accent: accent,
                resolveFile: nil
            )
            check(
                standaloneOnly.string.utf16.contains(0xFFFC)
                    && FileMentionText.serialized(standaloneOnly) == "独立对话引用 \(tokA) 正常渲染",
                "nil file resolver still renders and serializes thread chips"
            )
        }

        // 3. ThreadReferenceSnapshot rendering, URI sanitization, and oversized latest-turn preservation
        do {
            let nestedTok = FileMentions.encodeThreadMention(id: idB, title: "早期设计")
            var doc = ThreadDocument(threadID: idA)
            var turn = TurnRecord(index: 0)
            turn.status = .completed
            turn.touchedPaths = ["Tivano/Services/Store/Storage.swift"]
            let u = TimelineItem(turnID: turn.id, content: .user(UserMessage(text: "结合 \(nestedTok) 排查死锁")))
            turn.userItemID = u.id
            let a = TimelineItem(turnID: turn.id, content: .assistant(AssistantMessage(text: "已定位到锁序反转并修复。")))
            doc.turns = [turn]
            doc.items = [u, a]

            let meta = ThreadReferenceSnapshot.Metadata(
                id: idA,
                title: "缓存死锁定位",
                projectName: "tivano",
                workingDirectory: "/repo/a",
                branch: "main",
                isRunning: true,
                cueGoal: "修复存储死锁",
                cueStage: "验证中"
            )
            let rendered = ThreadReferenceSnapshot.render(
                document: doc,
                metadata: meta,
                currentDirectory: "/repo/b",
                digestBudget: 3_600
            )
            check(
                rendered.fullMarkdown.contains("in_progress")
                    && rendered.fullMarkdown.contains("/repo/a")
                    && !rendered.fullMarkdown.contains("tivano://thread/")
                    && rendered.inlineDigest.contains("Storage.swift"),
                "ThreadReferenceSnapshot marks in_progress, cross-project path, touched files, and sanitizes nested URIs"
            )

            // 2-turn conversation where Turn 1 fits and Turn 2 (latest) exceeds remaining budget
            var twoTurnDoc = ThreadDocument(threadID: idA)
            var t1 = TurnRecord(index: 0)
            t1.status = .completed
            let u1 = TimelineItem(turnID: t1.id, content: .user(UserMessage(text: "初始需求：梳理认证模块")))
            t1.userItemID = u1.id
            let a1 = TimelineItem(turnID: t1.id, content: .assistant(AssistantMessage(text: "好的，已梳理初步结构。")))
            var t2 = TurnRecord(index: 1)
            t2.status = .completed
            let u2 = TimelineItem(turnID: t2.id, content: .user(UserMessage(text: "给出完整迁移报告")))
            t2.userItemID = u2.id
            let oversizedLatest = "LATEST_HEAD_MARKER " + String(repeating: "详细迁移步骤与边界说明。", count: 140)
            let a2 = TimelineItem(turnID: t2.id, content: .assistant(AssistantMessage(text: oversizedLatest)))
            twoTurnDoc.turns = [t1, t2]
            twoTurnDoc.items = [u1, a1, u2, a2]

            let cappedTwoTurn = ThreadReferenceSnapshot.render(
                document: twoTurnDoc,
                metadata: meta,
                currentDirectory: "/repo/a",
                maxSnapshotBytes: 1_500
            )
            check(
                cappedTwoTurn.fullMarkdown.utf8.count <= 1_500
                    && cappedTwoTurn.fullMarkdown.contains("## Turn 1")
                    && cappedTwoTurn.fullMarkdown.contains("## Turn 2")
                    && cappedTwoTurn.fullMarkdown.contains("LATEST_HEAD_MARKER")
                    && cappedTwoTurn.fullMarkdown.contains("Latest turn truncated to fit snapshot limit")
                    && !cappedTwoTurn.fullMarkdown.contains("middle turn"),
                "2-turn snapshot with oversized latest turn preserves Turn 1 + truncated Turn 2 without false middle-turn marker"
            )

            // 4-turn conversation where Turns 2 & 3 are omitted AND Turn 4 (latest) is truncated
            var fourTurnDoc = ThreadDocument(threadID: idA)
            var tMid1 = TurnRecord(index: 1)
            let uMid1 = TimelineItem(turnID: tMid1.id, content: .user(UserMessage(text: String(repeating: "中间讨论一 ", count: 60))))
            tMid1.userItemID = uMid1.id
            var tMid2 = TurnRecord(index: 2)
            let uMid2 = TimelineItem(turnID: tMid2.id, content: .user(UserMessage(text: String(repeating: "中间讨论二 ", count: 60))))
            tMid2.userItemID = uMid2.id
            var t4 = TurnRecord(index: 3)
            let u4 = TimelineItem(turnID: t4.id, content: .user(UserMessage(text: "最终结论")))
            t4.userItemID = u4.id
            let a4 = TimelineItem(turnID: t4.id, content: .assistant(AssistantMessage(text: oversizedLatest)))
            fourTurnDoc.turns = [t1, tMid1, tMid2, t4]
            fourTurnDoc.items = [u1, a1, uMid1, uMid2, u4, a4]

            let cappedFourTurn = ThreadReferenceSnapshot.render(
                document: fourTurnDoc,
                metadata: meta,
                currentDirectory: "/repo/a",
                maxSnapshotBytes: 1_600
            )
            check(
                cappedFourTurn.fullMarkdown.utf8.count <= 1_600
                    && cappedFourTurn.fullMarkdown.contains("## Turn 1")
                    && cappedFourTurn.fullMarkdown.contains("2 middle turns omitted to fit snapshot limit")
                    && cappedFourTurn.fullMarkdown.contains("## Turn 4")
                    && cappedFourTurn.fullMarkdown.contains("Latest turn truncated to fit snapshot limit"),
                "4-turn snapshot accurately reports 2 omitted middle turns AND preserves truncated Turn 4"
            )
        }

        print("\(passed) unified context checks passed.")
    }
}
'''


def fail(message: str) -> None:
    print(f'FAIL: {message}', file=sys.stderr)
    raise SystemExit(1)


def extract_brace_block(source: str, anchor: str, label: str) -> str:
    start = source.find(anchor)
    if start < 0:
        fail(f'could not find {label} ({anchor!r})')
    open_idx = source.find('{', start)
    if open_idx < 0:
        fail(f'could not find opening brace for {label}')
    depth = 0
    i = open_idx
    n = len(source)
    in_string = False
    in_line_comment = False
    in_block_comment = False
    while i < n:
        ch = source[i]
        nxt = source[i + 1] if i + 1 < n else ''
        if in_line_comment:
            if ch == '\n':
                in_line_comment = False
        elif in_block_comment:
            if ch == '*' and nxt == '/':
                in_block_comment = False
                i += 1
        elif in_string:
            if ch == '\\':
                i += 1
            elif ch == '"':
                in_string = False
        else:
            if ch == '/' and nxt == '/':
                in_line_comment = True
                i += 1
            elif ch == '/' and nxt == '*':
                in_block_comment = True
                i += 1
            elif ch == '"':
                in_string = True
            elif ch == '{':
                depth += 1
            elif ch == '}':
                depth -= 1
                if depth == 0:
                    return source[start:i + 1]
        i += 1
    fail(f'unterminated brace block for {label}')
    return ''


def extract_brace_block_optional(source: str, anchor: str) -> str | None:
    start = source.find(anchor)
    if start < 0:
        return None
    open_idx = source.find('{', start)
    if open_idx < 0:
        return None
    depth = 0
    i = open_idx
    n = len(source)
    in_string = False
    in_line_comment = False
    in_block_comment = False
    while i < n:
        ch = source[i]
        nxt = source[i + 1] if i + 1 < n else ''
        if in_line_comment:
            if ch == '\n':
                in_line_comment = False
        elif in_block_comment:
            if ch == '*' and nxt == '/':
                in_block_comment = False
                i += 1
        elif in_string:
            if ch == '\\':
                i += 1
            elif ch == '"':
                in_string = False
        else:
            if ch == '/' and nxt == '/':
                in_line_comment = True
                i += 1
            elif ch == '/' and nxt == '*':
                in_block_comment = True
                i += 1
            elif ch == '"':
                in_string = True
            elif ch == '{':
                depth += 1
            elif ch == '}':
                depth -= 1
                if depth == 0:
                    return source[start:i + 1]
        i += 1
    return None


def evaluate_context_popover_overview(popover: str) -> list[str]:
    failures: list[str] = []
    popover_struct = extract_brace_block_optional(popover, 'struct ComposerContextPopover: View')
    if popover_struct is None:
        return ['could not find struct ComposerContextPopover: View']

    overview_fn = extract_brace_block_optional(popover_struct, 'static func unfilteredOverviewThreads(')
    if overview_fn is None:
        failures.append('ComposerContextPopover must define `unfilteredOverviewThreads` for single-pass empty overview collection')
    else:
        thread_scans = re.findall(r'\bmodel\s*\.\s*threads\b', overview_fn)
        if len(thread_scans) != 1:
            failures.append(f'ComposerContextPopover.unfilteredOverviewThreads must scan `model.threads` once, found {len(thread_scans)}')
        if re.search(r'\.\s*sort(?:ed)?\b', overview_fn):
            failures.append('ComposerContextPopover.unfilteredOverviewThreads must not sort the full thread list')
        for required in ('insertBounded(', 'mergeEmptyQueryBuckets(', 'topPreferred', 'topStandalone', 'otherProjectTopThreads'):
            if required not in overview_fn:
                failures.append(f'ComposerContextPopover.unfilteredOverviewThreads must use `{required}`')

    matching_fn = extract_brace_block_optional(popover_struct, 'static func matchingThreads(')
    if matching_fn is None:
        failures.append('could not find `matchingThreads` in ComposerContextPopover')
    else:
        empty_branch = extract_brace_block_optional(matching_fn, 'if trimmedQuery.isEmpty')
        if empty_branch is None:
            failures.append('could not find `if trimmedQuery.isEmpty` in ComposerContextPopover.matchingThreads')
        else:
            if re.search(r'\.\s*sort(?:ed)?\b', empty_branch):
                failures.append('ComposerContextPopover.matchingThreads empty-query path must not sort all threads')
            if 'insertBounded(' not in empty_branch or 'mergeEmptyQueryBuckets(' not in empty_branch:
                failures.append('ComposerContextPopover.matchingThreads empty-query path must use bounded insertion and mergeEmptyQueryBuckets')

    popover_body = extract_brace_block_optional(popover_struct, 'var body: some View')
    if popover_body is None:
        failures.append('could not find `var body: some View` in ComposerContextPopover')
    else:
        if not re.search(r'selectedTab\s*==\s*\.chats\s*\?\s*availableThreadScopes\s*\(', popover_body):
            failures.append('ComposerContextPopover.body must compute `availableThreadScopes` only when `selectedTab == .chats`')
        task_block = extract_brace_block_optional(popover_body, '.task(id: ThreadSearchKey(')
        if task_block is None:
            failures.append('could not find `.task(id: ThreadSearchKey(` in ComposerContextPopover.body')
        else:
            if 'Self.unfilteredOverviewThreads(' not in task_block:
                failures.append('ComposerContextPopover ThreadSearchKey task must use `Self.unfilteredOverviewThreads(` for unfiltered empty overview')
            matching_calls = re.findall(r'\bSelf\s*\.\s*matchingThreads\s*\(', task_block)
            if len(matching_calls) > 1:
                failures.append(f'ComposerContextPopover ThreadSearchKey task must call `Self.matchingThreads` at most once, found {len(matching_calls)}')
            for forbidden_scope in ('scope: .currentProject', 'scope: .standalone', 'scope: .project('):
                if forbidden_scope in task_block:
                    failures.append(f'ComposerContextPopover ThreadSearchKey task must not rescan threads with `{forbidden_scope}`')

    return failures


def check_static_wiring() -> None:
    runtime = (ROOT / 'Tivano/App/Runtime/ThreadRuntime.swift').read_text(encoding='utf-8')
    if 'StoragePaths.threadRefsDirectory.path' in runtime:
        fail('ThreadRuntime.swift must not grant the shared threadRefsDirectory to every session')
    if 'readOnlyFiles: snapshotFiles' not in runtime or 'referencedSnapshotFiles()' not in runtime:
        fail('ThreadRuntime.swift must scope snapshot access via referencedSnapshotFiles() and readOnlyFiles')
    if 'leadingCommandToken' not in runtime or 'buildReferencedThreadsContext' not in runtime:
        fail('ThreadRuntime.swift must preserve leadingCommandToken at index 0 and build referenced thread context')
    build_pos = runtime.find('let referencedThreadsBlock = await buildReferencedThreadsContext(')
    ensure_pos = runtime.find('self.ensureSession(allowNewSession: externalTurnID == nil')
    if build_pos < 0 or ensure_pos < 0 or build_pos > ensure_pos:
        fail('ThreadRuntime.startTurn must build referenced snapshots before ensureSession computes snapshotFiles')

    copilot = (ROOT / 'Tivano/Services/Providers/CopilotSession.swift').read_text(encoding='utf-8')
    if 'images: []' in copilot:
        fail('CopilotSession.swift must forward turn images on agent-prompt command expansion instead of images: []')

    qc_panel = (ROOT / 'Tivano/App/QuickChat/QuickChatPanel.swift').read_text(encoding='utf-8')
    qc_view = (ROOT / 'Tivano/App/QuickChat/QuickChatView.swift').read_text(encoding='utf-8')
    if 'var isPlanMode = false' not in qc_panel or '$0.interactionMode = .plan' not in qc_panel:
        fail('QuickChatPanel.swift must track isPlanMode independently of command and set thread.interactionMode = .plan')
    if 'DraftCommand(\n                                        name: "plan"' in qc_view or 'state.command?.name == "plan"' in qc_view:
        fail('QuickChatView.swift must toggle state.isPlanMode instead of storing /plan in state.command')

    composer_view = (ROOT / 'Tivano/App/Views/Composer/ComposerView.swift').read_text(encoding='utf-8')
    for rel, text in (
        ('Tivano/App/Views/Composer/ComposerView.swift', composer_view),
        ('Tivano/App/QuickChat/QuickChatView.swift', qc_view),
    ):
        if 'ContextAddButton' not in text or 'ComposerContextPopover' not in text:
            fail(f'{rel} must mount ContextAddButton and ComposerContextPopover')

    controls_struct = extract_brace_block(
        composer_view,
        'struct ComposerControls: View',
        'ComposerControls in ComposerView.swift',
    )
    controls_body = extract_brace_block(
        controls_struct,
        'var body: some View',
        'ComposerControls.body in ComposerView.swift',
    )
    model_pos = controls_body.find('ModelEffortSlot')
    last_model_pos = controls_body.rfind('ModelEffortSlot')
    spacer_pos = controls_body.find('Spacer(minLength: 8)')
    perm_pos = controls_body.find('PermissionMenu')
    context_pos = controls_body.find('ContextAddSlot')
    if min(model_pos, spacer_pos, perm_pos, context_pos) < 0:
        fail('ComposerView.swift ComposerControls must contain ModelEffortSlot, Spacer(minLength: 8), PermissionMenu, and ContextAddSlot')
    if not (model_pos < spacer_pos and last_model_pos < spacer_pos and spacer_pos < perm_pos < context_pos):
        fail('ComposerView.swift ComposerControls must place ModelEffortSlot before Spacer(minLength: 8) and ContextAddSlot after Spacer(minLength: 8) and PermissionMenu')

    qc_input_start = qc_view.find('struct QuickChatInput: View')
    if qc_input_start < 0:
        fail('could not find QuickChatInput in QuickChatView.swift')
    qc_body = extract_brace_block(
        qc_view[qc_input_start:],
        'var body: some View',
        'QuickChatInput.body in QuickChatView.swift',
    )
    qc_model_pos = qc_body.find('modelPicker')
    qc_spacer_pos = qc_body.find('Spacer()')
    qc_context_pos = qc_body.find('ContextAddButton')
    qc_expand_pos = qc_body.find('controller.expand(')
    if min(qc_model_pos, qc_spacer_pos, qc_context_pos, qc_expand_pos) < 0:
        fail('QuickChatView.swift QuickChatInput.body must contain modelPicker, Spacer(), ContextAddButton, and the expand button')
    if not (qc_model_pos < qc_spacer_pos < qc_context_pos < qc_expand_pos):
        fail('QuickChatView.swift must place modelPicker before Spacer() and ContextAddButton after Spacer() before the expand button')

    popover = (ROOT / 'Tivano/App/Views/Composer/ComposerContextPopover.swift').read_text(encoding='utf-8')
    glyph_enum = extract_brace_block(
        popover,
        'enum ContextTriggerGlyph',
        'ContextTriggerGlyph in ComposerContextPopover.swift',
    )
    if 'case openAt' not in glyph_enum or 'static let current: Self = .openAt' not in glyph_enum:
        fail('ComposerContextPopover.swift must define .openAt as ContextTriggerGlyph.current')
    if 'ThreadScope' not in popover or 'Standalone' not in popover:
        fail('ComposerContextPopover.swift must include ThreadScope and Standalone cross-project/standalone support')
    kw_start = popover.find('standaloneSearchKeywords = [')
    kw_end = popover.find(']', kw_start) if kw_start >= 0 else -1
    kw_block = popover[kw_start:kw_end + 1] if kw_start >= 0 and kw_end > kw_start else ''
    if not kw_block or 'needle.contains(keyword)' in popover or '"task"' in kw_block:
        fail('ComposerContextPopover.swift must restrict standalone category matching to explicit category queries')
    if 'reservedForContent' not in popover or 'preferredQuota' not in popover:
        fail('ComposerContextPopover.swift must preserve FTS content matches and current-project empty-query quota')

    overview_failures = evaluate_context_popover_overview(popover)
    if overview_failures:
        fail('; '.join(overview_failures))

    overview_controls = (
        (
            'ThreadSearchKey task rescans standalone bucket',
            'matched = Self.unfilteredOverviewThreads(',
            'matched = await Self.matchingThreads(query: "", in: model, excluding: currentThreadID, preferredProjectID: preferredProjectID, limit: 1, scope: .standalone)\n                _ = Self.unfilteredOverviewThreads(',
        ),
        (
            'unfilteredOverviewThreads sorts all threads',
            '        for thread in model.threads {\n            guard isReferenceableThread(thread, excluding: currentThreadID) else { continue }',
            '        for thread in model.threads.sorted(by: { $0.updatedAt > $1.updatedAt }) {\n            guard isReferenceableThread(thread, excluding: currentThreadID) else { continue }',
        ),
        (
            'body computes availableThreadScopes unconditionally',
            '        let scopes: [ThreadScope] = selectedTab == .chats\n            ? availableThreadScopes(projectsByID: projectsByID)\n            : [.all]',
            '        let scopes = availableThreadScopes(projectsByID: projectsByID)',
        ),
        (
            'matchingThreads empty-query path sorts all threads',
            '            for thread in model.threads {\n                guard isReferenceableThread(thread, excluding: currentThreadID),\n                      matchesScope',
            '            for thread in model.threads.sorted(by: { $0.updatedAt > $1.updatedAt }) {\n                guard isReferenceableThread(thread, excluding: currentThreadID),\n                      matchesScope',
        ),
    )
    for label, old, new in overview_controls:
        if old not in popover:
            fail(f'negative control anchor missing ({label})')
        mutated = popover.replace(old, new, 1)
        if not evaluate_context_popover_overview(mutated):
            fail(f'negative control not caught: {label}')

    print('PASS static runtime/composer/quickchat wiring invariants')


def main() -> None:
    check_static_wiring()

    core_files = sorted((ROOT / 'Tivano/Core').rglob('*.swift'))
    extra_files = [
        ROOT / 'Tivano/App/Views/Composer/FileMentionText.swift',
    ]
    source_paths = [str(p) for p in (*core_files, *extra_files)]

    with tempfile.TemporaryDirectory(prefix='tivano-unified-context-') as temp:
        directory = Path(temp)
        harness = directory / 'main.swift'
        binary = directory / 'checks'
        harness.write_text(SWIFT_HARNESS, encoding='utf-8')

        build = subprocess.run(
            [
                'xcrun', 'swiftc', '-swift-version', '6', '-parse-as-library',
                *source_paths, str(harness), '-o', str(binary),
            ],
            capture_output=True,
            text=True,
            timeout=180,
        )
        if build.returncode != 0:
            detail = (build.stderr or build.stdout).strip()
            fail(f'failed to compile unified_context_checks:\n{detail}')

        run = subprocess.run([str(binary)], capture_output=True, text=True, timeout=60)
        if run.stdout:
            print(run.stdout, end='')
        if run.returncode != 0:
            detail = (run.stderr or run.stdout).strip()
            fail(f'unified_context_checks failed:\n{detail}')


if __name__ == '__main__':
    main()
