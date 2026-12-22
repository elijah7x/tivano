#!/usr/bin/env python3
"""Offline guards for unconditional narration folding and opt-in compact prompts.

Part A checks Swift wiring and localized settings with in-memory negative controls.
Part B compiles the real partition, provider enum, policy and session state with Swift 6.
No app launch, network, Keychain or user data is needed.
"""
from __future__ import annotations

import copy
from functools import lru_cache
import json
from pathlib import Path
import platform
import re
import subprocess
import sys
import tempfile

sys.dont_write_bytecode = True

ROOT = Path(__file__).resolve().parents[1]

TURN_REPLY_PARTITION = "Tivano/Core/Models/TurnReplyPartition.swift"
TIMELINE = "Tivano/Core/Models/Timeline.swift"
ACTIVITY_TREE = "Tivano/App/Views/Chat/ActivityTree.swift"
TIMELINE_ROWS = "Tivano/App/Views/Chat/TimelineRows.swift"
THREAD_TIMELINE = "Tivano/App/Views/Chat/ThreadTimeline.swift"
APP_SETTINGS = "Tivano/App/AppSettings.swift"
CONVERSATION_SETTINGS = "Tivano/App/Views/Settings/ConversationSettingsPage.swift"
CATALOG = "Tivano/Resources/Localizable.xcstrings"
THREAD_RUNTIME = "Tivano/App/Runtime/ThreadRuntime.swift"
THREAD_RUNTIME_COMPACT = "Tivano/App/Runtime/ThreadRuntime+CompactReplies.swift"
PROVIDER_SESSION = "Tivano/Services/Providers/ProviderSession.swift"
SWIFT_TREE = "Tivano"

POLICY = "Tivano/Core/Models/CompactReplyPolicy.swift"
HYDRA = "Tivano/Core/Models/Hydra.swift"
HYDRA_PROMPTS_V2 = "Tivano/Core/Models/HydraPrompts+V2.swift"
SETTINGS_VIEW = "Tivano/App/Views/Settings/SettingsView.swift"
CODE_RUNTIME = "Tivano/App/Runtime/ThreadRuntime+TivanoCode.swift"
CODE_SESSION = "Tivano/Services/Providers/TivanoCode/TivanoCodeSession.swift"
PI_SESSION = "Tivano/Services/Providers/PiSession.swift"

COMPILE_SOURCES = (
    POLICY,
    "Tivano/Core/Models/Provider.swift",
    TURN_REPLY_PARTITION,
    TIMELINE,
    "Tivano/Core/Models/FileChangeSummary.swift",
    "Tivano/Core/Models/TokenSpend.swift",
    "Tivano/Core/Models/ThreadContinuation.swift",
    "Tivano/Core/Support/Coding.swift",
    "Tivano/Core/Support/JSONValue.swift",
    "Tivano/Core/Support/Text.swift",
)

COMPACT_REPLIES_FILES = frozenset({APP_SETTINGS, CONVERSATION_SETTINGS, THREAD_RUNTIME_COMPACT, POLICY})

GUARDED_SOURCES = (
    SETTINGS_VIEW,
    CODE_RUNTIME,
    CODE_SESSION,
    PI_SESSION,
    APP_SETTINGS,
    CONVERSATION_SETTINGS,
    THREAD_TIMELINE,
    TIMELINE_ROWS,
    ACTIVITY_TREE,
    THREAD_RUNTIME,
    THREAD_RUNTIME_COMPACT,
    PROVIDER_SESSION,
    HYDRA,
    HYDRA_PROMPTS_V2,
    *COMPILE_SOURCES,
)

SETTINGS_TITLE = "Compact replies"
SETTINGS_DETAIL = (
    "Ask models for short, direct answers without filler, repeated summaries, or unsolicited code dumps. "
    "Takes effect immediately on your next message without resetting existing chats."
)
ZH_HANS = {
    SETTINGS_TITLE: "极简回复",
    SETTINGS_DETAIL: "要求模型先给结论、少废话，省略寒暄、重复总结与未要求的大段代码；不重置当前会话，从下一条消息起立即生效。",
}
START_TURN = r"\bfunc\s+startTurn\s*\("
ENSURE = r"\bfunc\s+ensureSession\s*\("
RELEASE = r"\bfunc\s+releaseSession\s*\("
REVERT = r"\bfunc\s+revert\s*\(\s*to\s+turnID\s*:\s*UUID\s*,\s*restoreFiles\s*:\s*Bool\s*\)"
START_HYDRA_REPORT = r"\bfunc\s+startHydraReportTurn\s*\("
BASELINE = "installCompactReplyState(baseline: compactLaunch.baseline, thread: thread)"
API_RESUMED_BASELINE = "installCompactReplyState(baseline: compactLaunch.baseline, thread: thread, resumedID: apiResumedID)"
RESUMED_BASELINE = "installCompactReplyState(baseline: compactLaunch.baseline, thread: thread, resumedID: resumedID)"
REQUIRED_LOCALIZATION_KEYS = (SETTINGS_TITLE, SETTINGS_DETAIL)

# (file, brace-block scope pattern or None for the whole file, old text, replacement, label)
NEGATIVE_CONTROLS = (
    (
        APP_SETTINGS, None,
        "compactReplies = defaults.object(forKey: Key.compactReplies) as? Bool ?? false",
        "compactReplies = defaults.object(forKey: Key.compactReplies) as? Bool ?? true",
        "compactReplies defaulting to true",
    ),
    (
        APP_SETTINGS, None,
        'static let compactReplies = "compactReplies"',
        'static let compactReplies = "compactReply"',
        "renamed compactReplies defaults key",
    ),
    (
        CONVERSATION_SETTINGS, None,
        "$settings.compactReplies",
        "$settings.threadCuesEnabled",
        "Compact replies switch bound to another setting",
    ),
    (CONVERSATION_SETTINGS, None, SETTINGS_DETAIL, "Fold progress updates.", "stale render-only detail"),
    (SETTINGS_VIEW, None, '"compact replies"', '"fold replies"', "missing compact search term"),
    (THREAD_TIMELINE, None, "let liveSuperseded = ", "let liveSuperseded = context.compactReplies ? ",
     "live fold gated by compactReplies"),
    (THREAD_TIMELINE, None, "let liveSuperseded = ", "let liveSuperseded = enabled ? ",
     "conditional live partition"),
    (THREAD_TIMELINE, r"\bstruct\s+TurnRunningBlock\b", r"entries.map(\.unobservedItem))",
     r"entries.map(\.item))", "live partition reading observed items"),
    (TIMELINE_ROWS, None, "let foldedIndices = TurnReplyPartition",
     "let foldedIndices = compactReplies ? TurnReplyPartition", "finished fold gated by compactReplies"),
    (TIMELINE_ROWS, None, "let foldedIndices = TurnReplyPartition",
     "let foldedIndices = enabled ? TurnReplyPartition", "conditional finished partition"),
    (TIMELINE_ROWS, None, "if hasResponse { imageEntries.removeAll { !$0.deliversPicture } }", "",
     "tool screenshots left outside the finished fold"),
    (TIMELINE_ROWS, None, "if call.kind == .agent {\n                        headEntries.append(entry)",
     "if call.kind == .agent, call.images == nil {\n                        headEntries.append(entry)",
     "heads with images dropped from the heads list"),
    (THREAD_RUNTIME, None, "(call.images, call.deliversImages) = (images, update.deliversImages)",
     "call.images = images", "the picture's source dropped"),
    (THREAD_TIMELINE, None, "if deliversPicture(entry) {", "if entry.hasImages {",
     "tool screenshots splitting the work group"),
    (
        TIMELINE_ROWS, r"\bstruct\s+TurnStepGroupRow\b[^{]*\{",
        "ActivityNarrationStep(entry: entry, runtime: runtime, turnID: turnID)",
        "ActivityNarrationStep(entry: entry, runtime: runtime)",
        "TurnStepGroupRow dropping turnID",
    ),
    (
        TIMELINE_ROWS, r"\bstruct\s+WorkSteps\b[^{]*\{",
        "transaction.disablesAnimations = true",
        "transaction.disablesAnimations = false",
        "WorkSteps expanding with animation",
    ),
    (
        ACTIVITY_TREE, r"\bstruct\s+ActivityNarrationStep\b[^{]*\{",
        ".messageMenu(text: message.text, runtime: runtime, turnID: turnID)",
        ".messageMenu(text: message.text, runtime: runtime, turnID: nil)",
        "ActivityNarrationStep dropping turnID from the message menu",
    ),
    (
        THREAD_RUNTIME, r"\bstruct\s+SessionSignature\b[^{]*\{",
        "struct SessionSignature: Equatable {",
        "struct SessionSignature: Equatable {\n        var compactReplies = false",
        "compactReplies leaking into SessionSignature",
    ),
    *((path, None, "import Foundation\n", "import Foundation\nlet compactReplies = false\n",
       "direct setting reference in " + path)
      for path in (PROVIDER_SESSION, CODE_SESSION, PI_SESSION, HYDRA, HYDRA_PROMPTS_V2)),
    (THREAD_RUNTIME_COMPACT, r"\bfunc\s+usesCompactReportStyle\s*\(",
     "!$0.isHelper && app.settings.compactReplies", "app.settings.compactReplies",
     "helper compact report style"),
    (THREAD_RUNTIME_COMPACT, r"\bfunc\s+usesCompactReportStyle\s*\(",
     "!$0.isHelper && app.settings.compactReplies", "!$0.isHelper",
     "compact report style ignoring setting"),
    (THREAD_RUNTIME_COMPACT, None, "let baseline = !thread.isHelper",
     "let baseline = true", "helper launch"),
    (THREAD_RUNTIME_COMPACT, None, "(resumedID != nil && !thread.isHelper)",
     "(resumedID != nil)", "helper resumed override"),
    (THREAD_RUNTIME_COMPACT, None, "CompactReplyPolicy.supportsNativeSystemPrompt(thread.provider)",
     "true", "non-native launch"),
    (THREAD_RUNTIME_COMPACT, r"\bfunc\s+compactReplyLaunchPrompt\s*\(",
     "&& app.settings.compactReplies", "&& true", "ignoring launch preference"),
    (THREAD_RUNTIME_COMPACT, None, "compactReplies: baseline", "compactReplies: false",
     "ignoring launch snapshot"),
    *((THREAD_RUNTIME, rf"\bfunc\s+{factory}\(", "appendSystemPrompt: compactLaunch.appendSystemPrompt",
       "appendSystemPrompt: nil", factory + " dropping prompt") for factory in ("makeAPISession", "makeSession")),
    (CODE_RUNTIME, None, "appendSystemPrompt: appendSystemPrompt", "appendSystemPrompt: nil",
     "Tivano Code dropping prompt"),
    (THREAD_RUNTIME, RELEASE, "compactReplyState = CompactReplySessionState(systemBaseline: false)",
     "", "stale release state"),
    (THREAD_RUNTIME, ENSURE, "let apiResumedID = thread.providerSessionID",
     "let apiResumedID: String? = nil", "API resumedID not captured from thread.providerSessionID"),
    (THREAD_RUNTIME, ENSURE, "makeAPISession(resumeID: apiResumedID)",
     "makeAPISession(resumeID: nil)", "API initial candidate"),
    (THREAD_RUNTIME, ENSURE, "resumedID: apiResumedID)", "resumedID: nil)", "dropping apiResumedID on API install"),
    (THREAD_RUNTIME, ENSURE,
     "clearCompactReplyTranscriptOverride(app: app)\n                candidate = makeAPISession(resumeID: nil)",
     "candidate = makeAPISession(resumeID: nil)", "missing API resume-fallback override clear"),
    (THREAD_RUNTIME, ENSURE, "if apiResumedID == nil { clearCompactReplyTranscriptOverride(app: app) }",
     "", "missing fresh API session override clear"),
    (THREAD_RUNTIME, ENSURE, "makeSession(resumeID: resumedID)", "makeSession(resumeID: nil)", "CLI initial candidate"),
    (THREAD_RUNTIME, ENSURE,
     "app.updateThread(threadID) { $0.providerResumeAt = nil }\n            clearCompactReplyTranscriptOverride(app: app)",
     "app.updateThread(threadID) { $0.providerResumeAt = nil }", "missing CLI resume-fallback override clear"),
    (THREAD_RUNTIME_COMPACT, None, "!thread.isHelper && !isFinalReport", "!isFinalReport", "helper reminder"),
    (THREAD_RUNTIME_COMPACT, None, "!thread.isHelper && !isFinalReport", "!thread.isHelper", "final report reminder"),
    (THREAD_RUNTIME_COMPACT, None, "hydraHeads?.isEmpty != true", "true", "Hydra review reminder"),
    (THREAD_RUNTIME_COMPACT, None, "&& SlashCommand.name(in: text) == nil,", ",", "slash command reminder"),
    (THREAD_RUNTIME_COMPACT, None, "compactReplyState.nextReminder(enabled: app.settings.compactReplies)",
     "compactReplyState.nextReminder(enabled: false)", "stale turn preference"),
    (THREAD_RUNTIME, START_TURN, "let compactEpoch = sessionEpoch", "let compactEpoch = 0", "stale epoch"),
    (THREAD_RUNTIME_COMPACT, None, "promptBody.isEmpty ? reminderText", "promptBody.isEmpty ? promptBody",
     "reminder absent from prompt"),
    (THREAD_RUNTIME, START_TURN, "try await session.send(",
     "if let sentCompactReminder { commitCompactReplyReminder(sentCompactReminder, turnID: turn.id, thread: thread, app: app) }\ntry await session.send(",
     "recording before send"),
    (THREAD_RUNTIME, START_TURN, "try await session.send(",
     "compactReplyState = CompactReplySessionState()\ntry await session.send(", "reset before send"),
    (THREAD_RUNTIME, START_TURN, "sessionEpoch == compactEpoch", "true", "wrong session epoch"),
    (THREAD_RUNTIME, START_TURN, "runtimeGeneration: sending.runtimeGeneration) else { return }",
     "runtimeGeneration: sending.runtimeGeneration) || true else { return }", "unowned send result"),
    (THREAD_RUNTIME, START_TURN,
     "commitCompactReplyReminder(sentCompactReminder, turnID: turn.id, thread: thread, app: app)",
     "", "missing send commit"),
    (THREAD_RUNTIME, START_TURN,
     "commitCompactReplyReminder(sentCompactReminder, turnID: turn.id, thread: thread, app: app)",
     "commitCompactReplyReminder(sentCompactReminder, thread: thread, app: app)",
     "commitCompactReplyReminder dropping turnID"),
    (THREAD_RUNTIME_COMPACT, None, "compactReplyState.recordSent(reminder)", "", "missing state recordSent"),
    (THREAD_RUNTIME_COMPACT, None, "$0.compactReplyTranscriptOverride = reminder.rawValue", "", "missing persisted transcript override"),
    (THREAD_RUNTIME_COMPACT, None,
     "app.updateThread(threadID) { $0.compactReplyTranscriptOverride = reminder.rawValue }",
     "if !thread.provider.isAPIKeyBased { app.updateThread(threadID) { $0.compactReplyTranscriptOverride = reminder.rawValue } }",
     "API-key provider skipping persisted transcript override"),
    (THREAD_RUNTIME_COMPACT, None,
     "let previousOverride = currentThread?.compactReplyTranscriptOverride",
     "let previousOverride: String? = nil",
     "commitCompactReplyReminder dropping prior override snapshot"),
    (THREAD_RUNTIME_COMPACT, None,
     "let activeSessionID = currentThread?.providerSessionID ?? unsentSessionID",
     "let activeSessionID: String? = nil",
     "commitCompactReplyReminder dropping active provider session ID"),
    (THREAD_RUNTIME_COMPACT, None,
     "$0.compactReplyReminder = reminder.rawValue",
     "", "missing per-turn compactReplyReminder record"),
    (THREAD_RUNTIME_COMPACT, None,
     "$0.compactReplyPreviousOverride = previousOverride",
     "", "missing per-turn compactReplyPreviousOverride record"),
    (THREAD_RUNTIME_COMPACT, None,
     "$0.compactReplyReminderSessionID = activeSessionID",
     "", "missing per-turn compactReplyReminderSessionID record"),
    (THREAD_RUNTIME_COMPACT, None, "resumedTranscriptOverride: resumedOverride", "resumedTranscriptOverride: nil", "missing resumed transcript override"),
    (THREAD_RUNTIME_COMPACT, None,
     "guard let currentSessionID = app.thread(threadID)?.providerSessionID, !turns.isEmpty else",
     "guard let currentSessionID = app.thread(threadID)?.providerSessionID else",
     "revert reconcile not clearing on empty turns"),
    (THREAD_RUNTIME_COMPACT, None,
     "guard let currentSessionID = app.thread(threadID)?.providerSessionID, !turns.isEmpty else",
     "guard !turns.isEmpty, let currentSessionID = Optional(\"ignored\") else",
     "revert reconcile not clearing on nil providerSessionID"),
    (THREAD_RUNTIME_COMPACT, None,
     "turn.compactReplyReminderSessionID == currentSessionID",
     "true",
     "revert reconcile ignoring provider session boundary"),
    (THREAD_RUNTIME_COMPACT, None,
     "let restored = firstRemoved.compactReplyPreviousOverride",
     "let restored: String? = nil ?? firstRemoved.compactReplyPreviousOverride.map { _ in \"\" }",
     "revert reconcile ignoring compactReplyPreviousOverride"),
    (THREAD_RUNTIME_COMPACT, None, "$0.compactReplyTranscriptOverride = restored", "",
     "revert reconcile not writing restored override"),
    (THREAD_RUNTIME, ENSURE, "if resumedID == nil { clearCompactReplyTranscriptOverride(app: app) }", "", "missing fresh-session override clear"),
    (THREAD_RUNTIME, ENSURE, "resumedID: resumedID)", "resumedID: nil)", "dropping resumedID on CLI install"),
    (THREAD_RUNTIME, REVERT, "reconcileCompactReplyOverrideAfterRevert(removed: removed, app: app)", "",
     "revert missing compact reply override reconcile"),
    (THREAD_RUNTIME, START_HYDRA_REPORT,
     "compact: usesCompactReportStyle(for: app.thread(threadID), app: app)",
     "compact: false", "startHydraReportTurn hardcoding non-compact report style"),
    (THREAD_RUNTIME, START_HYDRA_REPORT,
     ", compact: usesCompactReportStyle(for: app.thread(threadID), app: app)",
     "", "startHydraReportTurn omitting compact report style"),
    (TIMELINE, r"\bstruct\s+TurnRecord\b[^{]*\{",
     "var compactReplyReminder: String? = nil", "",
     "TurnRecord dropping compactReplyReminder property"),
    (TIMELINE, r"\bstruct\s+TurnRecord\b[^{]*\{",
     "var compactReplyPreviousOverride: String? = nil", "",
     "TurnRecord dropping compactReplyPreviousOverride property"),
    (TIMELINE, r"\bstruct\s+TurnRecord\b[^{]*\{",
     "var compactReplyReminderSessionID: String? = nil", "",
     "TurnRecord dropping compactReplyReminderSessionID property"),
    (TIMELINE, r"\bextension\s+TurnRecord\b[^{]*\{",
     "compactReplyReminder = container.value(.compactReplyReminder, default: nil)", "",
     "TurnRecord decoder dropping compactReplyReminder"),
    (TIMELINE, r"\bextension\s+TurnRecord\b[^{]*\{",
     "compactReplyPreviousOverride = container.value(.compactReplyPreviousOverride, default: nil)", "",
     "TurnRecord decoder dropping compactReplyPreviousOverride"),
    (TIMELINE, r"\bextension\s+TurnRecord\b[^{]*\{",
     "compactReplyReminderSessionID = container.value(.compactReplyReminderSessionID, default: nil)", "",
     "TurnRecord decoder dropping compactReplyReminderSessionID"),
    (HYDRA, r"\benum\s+HydraPrompts\b[^{]*\{",
     "static let compactReportStyleRule =", "static let compactReportStyleRuleRemoved =",
     "HydraPrompts missing compactReportStyleRule"),
    (HYDRA_PROMPTS_V2, r"\bstatic\s+func\s+v2ReportMessage\s*\(",
     "compact: Bool = false", "compact: Bool = true",
     "v2ReportMessage defaulting compact to true"),
    (HYDRA_PROMPTS_V2, r"\bstatic\s+func\s+v2ReportMessage\s*\(",
     "compact ? compactReportStyleRule : reportStyleRule", "reportStyleRule",
     "v2ReportMessage ignoring compactReportStyleRule"),
)


def fail(message: str) -> None:
    print(f"FAIL: {message}", file=sys.stderr)
    raise SystemExit(1)


# ---------------------------------------------------------------------------
# Swift source reading helpers
# ---------------------------------------------------------------------------

@lru_cache(maxsize=None)
def mask_swift(source: str, *, mask_strings: bool = True) -> str:
    """Blanks Swift comments (always) and string literals (with `mask_strings`) with spaces,
    keeping every offset and newline so blocks sliced from the result line up with the
    original. Interpolations are walked as code, so quotes nested inside `\\(...)` and braces
    inside strings never disturb brace or parenthesis matching."""
    out = list(source)
    length = len(source)

    def blank(start: int, end: int) -> None:
        for position in range(start, min(end, length)):
            if out[position] != "\n":
                out[position] = " "

    # Frames: ("str", hashes, triple) for an open literal, ("interp", depth) inside \\(...).
    stack: list[tuple] = []
    i = 0
    while i < length:
        frame = stack[-1] if stack else None
        if frame is not None and frame[0] == "str":
            _, hashes, triple = frame
            closer = ('"""' if triple else '"') + "#" * hashes
            if source.startswith(closer, i):
                if mask_strings:
                    blank(i, i + len(closer))
                stack.pop()
                i += len(closer)
                continue
            if source[i] == "\\":
                escape = "\\" + "#" * hashes
                if source.startswith(escape + "(", i):
                    if mask_strings:
                        blank(i, i + len(escape) + 1)
                    stack.append(("interp", 0))
                    i += len(escape) + 1
                    continue
                if source.startswith(escape, i):
                    i += len(escape) + 1
                    continue
            i += 1
            continue
        if source.startswith("//", i):
            end = source.find("\n", i)
            end = length if end < 0 else end
            blank(i, end)
            i = end
            continue
        if source.startswith("/*", i):
            depth = 1
            j = i + 2
            while j < length and depth:
                if source.startswith("/*", j):
                    depth += 1
                    j += 2
                elif source.startswith("*/", j):
                    depth -= 1
                    j += 2
                else:
                    j += 1
            blank(i, j)
            i = j
            continue
        if source[i] in "\"#":
            hashes = 0
            while source.startswith("#", i + hashes):
                hashes += 1
            quote = i + hashes
            triple = source.startswith('"""', quote)
            single = not triple and quote < length and source[quote] == '"'
            if triple or single:
                if mask_strings:
                    blank(i, quote + (3 if triple else 1))
                stack.append(("str", hashes, triple))
                i = quote + (3 if triple else 1)
                continue
            if source[i] == "#":
                i += 1
                continue
        if frame is not None and frame[0] == "interp":
            if source[i] == "(":
                stack[-1] = ("interp", frame[1] + 1)
                i += 1
                continue
            if source[i] == ")":
                if frame[1] > 0:
                    stack[-1] = ("interp", frame[1] - 1)
                else:
                    if mask_strings:
                        blank(i, i + 1)
                    stack.pop()
                i += 1
                continue
        i += 1
    return "".join(out)


def strip_comments(source: str) -> str:
    """The source with comments blanked and string literals kept, for markers that quote text."""
    return mask_swift(source, mask_strings=False)


def _balanced(text: str, masked: str, start: int, open_index: int, open_ch: str, close_ch: str, label: str) -> str:
    depth = 0
    for position in range(open_index, len(masked)):
        char = masked[position]
        if char == open_ch:
            depth += 1
        elif char == close_ch:
            depth -= 1
            if depth == 0:
                return text[start:position + 1]
    raise ValueError(f"{label}: unbalanced {open_ch}{close_ch} from offset {open_index}")


def find_block(text: str, pattern: str, label: str) -> str:
    """The brace-balanced declaration whose header `pattern` (the text up to its `{`) matches exactly once."""
    masked = mask_swift(text)
    matches = list(re.finditer(pattern, masked))
    if len(matches) != 1:
        raise ValueError(f"{label}: expected exactly 1 declaration matching {pattern!r}, found {len(matches)}")
    open_index = masked.find("{", matches[0].start())
    if open_index < 0:
        raise ValueError(f"{label}: no '{{' after {pattern!r}")
    return _balanced(text, masked, matches[0].start(), open_index, "{", "}", label)


def find_call(text: str, pattern: str, label: str) -> str:
    """The parenthesis-balanced call whose opening token `pattern` matches exactly once."""
    masked = mask_swift(text)
    matches = list(re.finditer(pattern, masked))
    if len(matches) != 1:
        raise ValueError(f"{label}: expected exactly 1 call matching {pattern!r}, found {len(matches)}")
    open_index = masked.find("(", matches[0].start())
    if open_index < 0:
        raise ValueError(f"{label}: no '(' after {pattern!r}")
    return _balanced(text, masked, matches[0].start(), open_index, "(", ")", label)


# ---------------------------------------------------------------------------
# Part A: static wiring guards
# ---------------------------------------------------------------------------

def check_structure(sources: dict, catalog) -> list:
    """Every static guard. Returns one message per missing marker, each naming its file."""
    failures: list = []

    def guard(code, rel: str, pattern: str, description: str) -> None:
        # A block that could not be found was reported already; nothing more to say about it.
        if code is not None and re.search(pattern, code) is None:
            failures.append(f"{rel}: missing {description}")

    def block(code, rel: str, pattern: str, label: str):
        if code is None:
            return None
        try:
            return find_block(code, pattern, f"{rel} {label}")
        except ValueError as error:
            failures.append(str(error))
            return None

    def call(code, rel: str, pattern: str, label: str):
        if code is None:
            return None
        try:
            return find_call(code, pattern, f"{rel} {label}")
        except ValueError as error:
            failures.append(str(error))
            return None

    # --- AppSettings.swift: key, property, persistence, default false ---
    code = strip_comments(sources[APP_SETTINGS])
    guard(code, APP_SETTINGS, r"\bvar\s+compactReplies\s*:\s*Bool\b", "`var compactReplies: Bool`")
    property_block = block(code, APP_SETTINGS, r"\bvar\s+compactReplies\s*:\s*Bool\b[^{]*\{", "var compactReplies")
    guard(property_block, APP_SETTINGS,
          r"\bdefaults\s*\.\s*set\s*\(\s*compactReplies\s*,\s*forKey\s*:\s*Key\s*\.\s*compactReplies\s*\)",
          "`defaults.set(compactReplies, forKey: Key.compactReplies)` in its `didSet`")
    key_block = block(code, APP_SETTINGS, r"\benum\s+Key\b[^{]*\{", "enum Key")
    guard(key_block, APP_SETTINGS, r'\bstatic\s+let\s+compactReplies\s*=\s*"compactReplies"',
          '`static let compactReplies = "compactReplies"`')
    guard(code, APP_SETTINGS,
          r"\bcompactReplies\s*=\s*defaults\s*\.\s*object\s*\(\s*forKey\s*:\s*Key\s*\.\s*compactReplies\s*\)\s*as\?\s*Bool\s*\?\?\s*false\b",
          "`compactReplies = defaults.object(forKey: Key.compactReplies) as? Bool ?? false` in `init`")
    if re.search(r"\bcompactReplies\s*=\s*defaults\s*\.\s*object\s*\(\s*forKey\s*:\s*Key\s*\.\s*compactReplies\s*\)\s*as\?\s*Bool\s*\?\?\s*true\b", code):
        failures.append(f"{APP_SETTINGS}: `compactReplies` must default to false, not true")

    # --- ConversationSettingsPage.swift: one row, title + detail + switch binding ---
    code = strip_comments(sources[CONVERSATION_SETTINGS])
    title_literal = re.escape(json.dumps(SETTINGS_TITLE))
    detail_literal = re.escape(json.dumps(SETTINGS_DETAIL, ensure_ascii=False))
    guard(code, CONVERSATION_SETTINGS, r"\btitle\s*:\s*" + title_literal, f'`title: "Compact replies"`')
    guard(code, CONVERSATION_SETTINGS, r"\bdetail\s*:\s*" + detail_literal, f"the detail string {SETTINGS_DETAIL!r}")
    guard(code, CONVERSATION_SETTINGS, r"\$settings\s*\.\s*compactReplies\b", "`$settings.compactReplies`")
    guard(code, CONVERSATION_SETTINGS,
          r"\bChromeRow\s*\(\s*title\s*:\s*" + title_literal + r"\s*,\s*"
          r"detail\s*:\s*" + detail_literal + r"\s*\)\s*\{\s*"
          r"SettingsSwitch\s*\(\s*isOn\s*:\s*\$settings\s*\.\s*compactReplies\s*\)",
          'a single `ChromeRow(title: "Compact replies", detail: ...) { SettingsSwitch(isOn: $settings.compactReplies) }` '
          "wiring the switch to the setting")

    # --- Localizable.xcstrings: exact prompt-mode copy in both languages ---
    if catalog is None:
        failures.append(f"{CATALOG}: could not be read as a JSON string catalog")
    else:
        strings = catalog.get("strings") if isinstance(catalog, dict) else None
        if not isinstance(strings, dict):
            failures.append(f'{CATALOG}: missing the "strings" object')
        else:
            for key in REQUIRED_LOCALIZATION_KEYS:
                entry = strings.get(key)
                localizations = entry.get("localizations") if isinstance(entry, dict) else None
                zh_hans = localizations.get("zh-Hans") if isinstance(localizations, dict) else None
                unit = zh_hans.get("stringUnit") if isinstance(zh_hans, dict) else None
                value = unit.get("value") if isinstance(unit, dict) else None
                if value != ZH_HANS[key]:
                    failures.append(f"{CATALOG}: expected zh-Hans {ZH_HANS[key]!r} for {key!r}")

    keywords = strip_comments(sources[SETTINGS_VIEW])
    for word in ("compact replies", ZH_HANS[SETTINGS_TITLE]):
        guard(keywords, SETTINGS_VIEW, r'case\s+\.conversation:\s*\[[^\]]*"' + re.escape(word) + '"',
              f"conversation search keyword {word!r}")

    # Layer A always folds superseded narration, independent of the prompt preference.
    code = strip_comments(sources[THREAD_TIMELINE])
    running = block(code, THREAD_TIMELINE, r"\bstruct\s+TurnRunningBlock\b[^{]*\{", "struct TurnRunningBlock")
    guard(running, THREAD_TIMELINE,
          r"\blet\s+liveSuperseded\s*=\s*TurnReplyPartition\.liveSupersededNarrationIndices"
          r"\(in:\s*entries\.map\(\\\.unobservedItem\)\)\s*"
          r"let\s+supersededNarration\s*=\s*Set\(liveSuperseded\.map\s*\{\s*ObjectIdentifier\(entries\[\$0\]\)\s*\}\)",
          "unconditional live partition using unobservedItem and mapping indices to entries")
    guard(running, THREAD_TIMELINE,
          r"\bcase\s+\.single\s*\(\s*let\s+entry\s*\)\s+where\s+supersededNarration\s*\.\s*contains\s*\(\s*ObjectIdentifier\s*\(\s*entry\s*\)\s*\)\s*:\s*"
          r"liveWork\s*\.\s*append\s*\(\s*entry\s*\)",
          "superseded narration rows joining the working card "
          "(`case .single(let entry) where supersededNarration.contains(ObjectIdentifier(entry)): liveWork.append(entry)`)")

    guard(strip_comments(sources[THREAD_RUNTIME]), THREAD_RUNTIME,
          r"\(call\.images,\s*call\.deliversImages\)\s*=\s*\(images,\s*update\.deliversImages\)",
          "the picture's source recorded with the picture")
    group = block(code, THREAD_TIMELINE, r"\benum\s+TimelineGroup\b[^{]*\{", "enum TimelineGroup")
    guard(group, THREAD_TIMELINE, r"\bif\s+deliversPicture\(entry\)\s*\{\s*flushWork\(\)",
          "only delivered pictures splitting the work group")

    # --- TimelineRows.swift: TurnFinishedBlock, DerivedCache, Derived, TurnStepGroupRow, WorkSteps ---
    code = strip_comments(sources[TIMELINE_ROWS])
    finished = block(code, TIMELINE_ROWS, r"\bstruct\s+TurnFinishedBlock\b[^{]*\{", "struct TurnFinishedBlock")
    derived = block(finished, TIMELINE_ROWS, r"\bstruct\s+Derived\b[^{]*\{", "TurnFinishedBlock.Derived")
    guard(derived, TIMELINE_ROWS,
          r"\binit\(content:\s*\[TimelineEntry\],\s*expanded:\s*Bool,\s*stepLimit:\s*Int\)\s*\{\s*"
          r"let\s+foldedIndices\s*=\s*TurnReplyPartition\.foldedNarrationIndices\(in:\s*content\.map\(\\\.item\)\)\s*"
          r"var\s+foldedNarration\b", "unconditional finished narration partition")
    guard(derived, TIMELINE_ROWS, r"case\s+\.assistant:\s*foldedNarration\.contains\(id\)",
          "folded narration counted among steps")
    guard(derived, TIMELINE_ROWS,
          r"\bif\s+foldedIndices\s*\.\s*contains\s*\(\s*index\s*\)\s*\{\s*"
          r"foldedNarration\s*\.\s*insert\s*\(\s*ObjectIdentifier\s*\(\s*entry\s*\)\s*\)\s*continue\s*\}",
          "folded rows collected into `foldedNarration` when `foldedIndices.contains(index)`")
    guard(derived, TIMELINE_ROWS,
          r"entry\s*\.\s*kind\s*!=\s*\.assistant\s*\|\|\s*foldedNarration\s*\.\s*contains\s*\(\s*ObjectIdentifier\s*\(\s*entry\s*\)\s*\)",
          "folded narration kept reachable among the expanded steps "
          "(`entry.kind != .assistant || foldedNarration.contains(ObjectIdentifier(entry))`)")
    guard(derived, TIMELINE_ROWS,
          r"\bif\s+hasResponse\s*\{\s*imageEntries\s*\.\s*removeAll\s*\{\s*!\$0\s*\.\s*deliversPicture\s*\}\s*\}",
          "tool screenshots folding with their steps once the turn has a response")
    guard(derived, TIMELINE_ROWS,
          r"\bif\s+call\.kind\s*==\s*\.agent\s*\{\s*headEntries\.append\(entry\)",
          "heads with images staying in the heads list")
    guard(derived, TIMELINE_ROWS, r"\bvar\s+hiddenStepCount\s*=\s*0\b",
          "`var hiddenStepCount = 0` on `TurnFinishedBlock.Derived`")
    guard(derived, TIMELINE_ROWS,
          r"\bhiddenStepCount\s*=\s*max\s*\(\s*0\s*,\s*stepIndices\s*\.\s*count\s*-\s*stepLimit\s*\)",
          "paginating `TurnFinishedBlock.Derived` over actual foldable steps (`stepIndices`)")
    guard(finished, TIMELINE_ROWS,
          r"\blet\s+showsSteps\s*=\s*isExpanded\s*&&\s*\(\s*!derived\s*\.\s*detailGroups\s*\.\s*isEmpty\s*\|\|\s*derived\s*\.\s*hiddenStepCount\s*>\s*0\s*\)",
          "`showsSteps` checking `!derived.detailGroups.isEmpty || derived.hiddenStepCount > 0`")
    guard(finished, TIMELINE_ROWS,
          r"\bSelf\s*\.\s*earlierStepsLabel\s*\(\s*hidden\s*:\s*derived\s*\.\s*hiddenStepCount\s*\)",
          "earlier-steps pager button displaying `derived.hiddenStepCount`")
    guard(finished, TIMELINE_ROWS,
          r"\bderivedCache\s*\.\s*resolve\s*\(\s*content\s*:\s*content\s*,\s*expanded\s*:\s*isExpanded\s*,\s*"
          r"stepLimit\s*:\s*currentStepLimit\s*\)",
          "derivedCache.resolve(content:expanded:stepLimit:) in body")
    step_call = call(finished, TIMELINE_ROWS, r"\bTurnStepGroupRow\s*\(", "TurnFinishedBlock TurnStepGroupRow(...)")
    guard(step_call, TIMELINE_ROWS, r"\bturnID\s*:\s*turnID\b", "`turnID: turnID` passed into `TurnStepGroupRow(...)`")
    step_row = block(code, TIMELINE_ROWS, r"\bstruct\s+TurnStepGroupRow\b[^{]*\{", "struct TurnStepGroupRow")
    guard(step_row, TIMELINE_ROWS, r"\bvar\s+turnID\s*:\s*UUID\?\s*=\s*nil\b", "`var turnID: UUID? = nil` on `TurnStepGroupRow`")
    guard(step_row, TIMELINE_ROWS,
          r"\bcase\s+\.assistant:\s*"
          r"ActivityNarrationStep\s*\(\s*entry\s*:\s*entry\s*,\s*runtime\s*:\s*runtime\s*,\s*turnID\s*:\s*turnID\s*\)",
          "`ActivityNarrationStep(entry: entry, runtime: runtime, turnID: turnID)` for assistant rows")
    work_steps = block(code, TIMELINE_ROWS, r"\bstruct\s+WorkSteps\b[^{]*\{", "struct WorkSteps")
    guard(work_steps, TIMELINE_ROWS, r"\btransaction\s*\.\s*disablesAnimations\s*=\s*true\s*withTransaction\(transaction\)\s*\{\s*showsAll\s*=\s*true\b",
          "`transaction.disablesAnimations = true` when expanding earlier steps in `WorkSteps`")
    guard(work_steps, TIMELINE_ROWS,
          r"\bif\s+case\s+\.assistant\s*\(\s*let\s+message\s*\)\s*=\s*entry\s*\.\s*item\s*\.\s*content\s*\{\s*"
          r"if\s+message\s*\.\s*text\s*\.\s*contains\s*\(\s*where\s*:\s*\{\s*!\$0\s*\.\s*isWhitespace\s*\}\s*\)\s*\{",
          "blank `.assistant` rows skipped in `WorkSteps` (`message.text.contains(where: { !$0.isWhitespace })`)")
    guard(work_steps, TIMELINE_ROWS,
          r"\.\s*messageMenu\s*\(\s*text\s*:\s*message\s*\.\s*text\s*,\s*runtime\s*:\s*runtime\s*,\s*turnID\s*:\s*entry\s*\.\s*turnID\s*\)",
          "`.messageMenu(text: message.text, runtime: runtime, turnID: entry.turnID)` on live-folded narration in `WorkSteps`")

    # --- ActivityTree.swift: ActivityNarrationStep passes turnID to the message menu ---
    code = strip_comments(sources[ACTIVITY_TREE])
    narration = block(code, ACTIVITY_TREE, r"\bstruct\s+ActivityNarrationStep\b[^{]*\{", "struct ActivityNarrationStep")
    guard(narration, ACTIVITY_TREE, r"\bvar\s+turnID\s*:\s*UUID\?\s*=\s*nil\b", "`var turnID: UUID? = nil` on `ActivityNarrationStep`")
    guard(narration, ACTIVITY_TREE,
          r"\.\s*messageMenu\s*\(\s*text\s*:\s*message\s*\.\s*text\s*,\s*runtime\s*:\s*runtime\s*,\s*turnID\s*:\s*turnID\s*\)",
          "`.messageMenu(text: message.text, runtime: runtime, turnID: turnID)` passing `turnID` through")

    # --- Timeline.swift: TurnRecord persists and decodes compactReplyReminder, previous override & session ID ---
    timeline_code = strip_comments(sources[TIMELINE])
    turn_record = block(timeline_code, TIMELINE, r"\bstruct\s+TurnRecord\b[^{]*\{", "struct TurnRecord")
    for prop in ("compactReplyReminder", "compactReplyPreviousOverride", "compactReplyReminderSessionID"):
        guard(turn_record, TIMELINE, rf"\bvar\s+{prop}\s*:\s*String\?\s*=\s*nil\b",
              f"`var {prop}: String? = nil` on `TurnRecord`")
    turn_record_ext = block(timeline_code, TIMELINE, r"\bextension\s+TurnRecord\b[^{]*\{", "extension TurnRecord")
    for prop in ("compactReplyReminder", "compactReplyPreviousOverride", "compactReplyReminderSessionID"):
        guard(turn_record_ext, TIMELINE,
              rf"\b{prop}\s*=\s*container\s*\.\s*value\s*\(\s*\.{prop}\s*,\s*default\s*:\s*nil\s*\)",
              f"`{prop} = container.value(.{prop}, default: nil)` in `TurnRecord.init(from:)`")

    # --- Hydra.swift & HydraPrompts+V2.swift: compact report style rule ---
    hydra_code = strip_comments(sources[HYDRA])
    hydra_prompts = block(hydra_code, HYDRA, r"\benum\s+HydraPrompts\b[^{]*\{", "enum HydraPrompts")
    guard(hydra_prompts, HYDRA, r'\bstatic\s+let\s+compactReportStyleRule\s*=\s*"(?:[^"\\]|\\.)+"',
          "`static let compactReportStyleRule` on `HydraPrompts`")
    hydra_v2_code = strip_comments(sources[HYDRA_PROMPTS_V2])
    v2_report = block(hydra_v2_code, HYDRA_PROMPTS_V2, r"\bstatic\s+func\s+v2ReportMessage\s*\(", "v2ReportMessage")
    guard(v2_report, HYDRA_PROMPTS_V2,
          r"\bstatic\s+func\s+v2ReportMessage\s*\([^{]*\bcompact\s*:\s*Bool\s*=\s*false\s*\)",
          "`compact: Bool = false` parameter on `v2ReportMessage`")
    guard(v2_report, HYDRA_PROMPTS_V2,
          r"\bclosing\s*\.\s*append\s*\(\s*compact\s*\?\s*compactReportStyleRule\s*:\s*reportStyleRule\s*\)",
          "`closing.append(compact ? compactReportStyleRule : reportStyleRule)` in `v2ReportMessage`")

    # Layer B snapshots the native prompt only at session creation.
    runtime = strip_comments(sources[THREAD_RUNTIME])
    signature = block(runtime, THREAD_RUNTIME, r"\bstruct\s+SessionSignature\b", "session signature")
    if signature and "compactReplies" in signature:
        failures.append(f"{THREAD_RUNTIME}: compactReplies must not affect SessionSignature")

    def function(source, path, pattern):
        body = block(source, path, pattern, pattern)
        return re.sub(r"\s+", " ", body or "")

    launch = function(runtime, THREAD_RUNTIME, ENSURE)
    release = function(runtime, THREAD_RUNTIME, RELEASE)
    turn = function(runtime, THREAD_RUNTIME, START_TURN)
    revert_body = function(runtime, THREAD_RUNTIME, REVERT)
    hydra_report = function(runtime, THREAD_RUNTIME, START_HYDRA_REPORT)
    compact_ext = re.sub(r"\s+", " ", strip_comments(sources[THREAD_RUNTIME_COMPACT]))
    code_config = function(strip_comments(sources[CODE_RUNTIME]), CODE_RUNTIME, r"\bfunc\s+makeTivanoCodeConfiguration\(")

    def require_text(body, marker, path=THREAD_RUNTIME):
        if marker not in body:
            failures.append(f"{path}: missing {marker!r}")

    require_text(launch, "let compactLaunch = compactReplyLaunchPrompt(for: thread, app: app)")
    require_text(compact_ext,
                 "func usesCompactReportStyle(for thread: ChatThread?, app: AppModel) -> Bool { "
                 "thread.map { !$0.isHelper && app.settings.compactReplies } ?? false }",
                 THREAD_RUNTIME_COMPACT)
    require_text(compact_ext, "let baseline = !thread.isHelper && "
                 "CompactReplyPolicy.supportsNativeSystemPrompt(thread.provider) && app.settings.compactReplies "
                 "let appendSystemPrompt = CompactReplyPolicy.combineAppendSystemPrompt( "
                 "nil, compactReplies: baseline )", THREAD_RUNTIME_COMPACT)
    require_text(compact_ext, "let resumedOverride: CompactReplyPolicy.PendingReminder? = (resumedID != nil && !thread.isHelper) "
                 "? thread.compactReplyTranscriptOverride.flatMap(CompactReplyPolicy.PendingReminder.init(rawValue:)) : nil "
                 "compactReplyState = CompactReplySessionState( systemBaseline: baseline, resumedTranscriptOverride: resumedOverride )",
                 THREAD_RUNTIME_COMPACT)
    require_text(compact_ext, "guard !thread.isHelper && !isFinalReport && hydraHeads?.isEmpty != true "
                 "&& SlashCommand.name(in: text) == nil, "
                 "let reminder = compactReplyState.nextReminder(enabled: app.settings.compactReplies) else { return nil } "
                 "let reminderText = CompactReplyPolicy.reminderText(for: reminder) "
                 r'promptBody = promptBody.isEmpty ? reminderText : reminderText + "\n\n" + promptBody '
                 "addedContextOrPrefix = true return reminder", THREAD_RUNTIME_COMPACT)
    require_text(compact_ext,
                 "let currentThread = app.thread(threadID) "
                 "let previousOverride = currentThread?.compactReplyTranscriptOverride "
                 "let activeSessionID = currentThread?.providerSessionID ?? unsentSessionID "
                 "compactReplyState.recordSent(reminder) "
                 "app.updateThread(threadID) { $0.compactReplyTranscriptOverride = reminder.rawValue } "
                 "if let targetTurnID = turnID ?? currentTurnID { "
                 "updateTurn(targetTurnID) { "
                 "$0.compactReplyReminder = reminder.rawValue "
                 "$0.compactReplyPreviousOverride = previousOverride "
                 "$0.compactReplyReminderSessionID = activeSessionID } }",
                 THREAD_RUNTIME_COMPACT)
    require_text(compact_ext, "app.updateThread(threadID) { $0.compactReplyTranscriptOverride = nil }",
                 THREAD_RUNTIME_COMPACT)
    require_text(compact_ext,
                 "func reconcileCompactReplyOverrideAfterRevert(removed: [TurnRecord], app: AppModel) { "
                 "guard let currentSessionID = app.thread(threadID)?.providerSessionID, !turns.isEmpty else { "
                 "clearCompactReplyTranscriptOverride(app: app) return } "
                 "guard let firstRemoved = removed.first(where: { turn in "
                 "turn.compactReplyReminder != nil "
                 "&& (turn.compactReplyReminderSessionID == nil || turn.compactReplyReminderSessionID == currentSessionID) "
                 "}) else { return } "
                 "let restored = firstRemoved.compactReplyPreviousOverride "
                 "?? turns.last(where: { "
                 "$0.compactReplyReminder != nil && $0.compactReplyReminderSessionID == currentSessionID "
                 "})?.compactReplyReminder "
                 "app.updateThread(threadID) { $0.compactReplyTranscriptOverride = restored } }",
                 THREAD_RUNTIME_COMPACT)
    require_text(release, "compactReplyState = CompactReplySessionState(systemBaseline: false)")
    for body, path, name, value in (
        (launch, THREAD_RUNTIME, "makeTivanoCodeConfiguration", "compactLaunch.appendSystemPrompt"),
        (launch, THREAD_RUNTIME, "SessionConfiguration", "compactLaunch.appendSystemPrompt"),
        (code_config, CODE_RUNTIME, "SessionConfiguration", "appendSystemPrompt"),
    ):
        config = call(body, path, rf"\b{name}\(", name)
        guard(config, path, rf"\bappendSystemPrompt: {value}\s*[,)]", f"{name} forwarding {value}")
    for candidate, assignment in (
        ("let apiResumedID = thread.providerSessionID.flatMap { TivanoCodeSession.isSessionID($0) ? $0 : nil } var candidate = makeAPISession(resumeID: apiResumedID)", API_RESUMED_BASELINE),
        ("clearCompactReplyTranscriptOverride(app: app) candidate = makeAPISession(resumeID: nil)", BASELINE),
        ("var candidate = makeSession(resumeID: resumedID)", RESUMED_BASELINE),
        ("candidate = makeSession(resumeID: nil)", BASELINE),
    ):
        require_text(launch, f"{candidate} session = candidate sessionSignature = signature {assignment}")
    require_text(launch, "started = true if apiResumedID == nil { clearCompactReplyTranscriptOverride(app: app) }")
    require_text(launch, "started = true if resumedID == nil { clearCompactReplyTranscriptOverride(app: app) }")
    if launch.count("clearCompactReplyTranscriptOverride(app: app)") != 4:
        failures.append(f"{THREAD_RUNTIME}: expected fresh-session and resume-fallback clears of compactReplyTranscriptOverride in both API and CLI branches")
    if launch.count("installCompactReplyState(") != 4:
        failures.append(f"{THREAD_RUNTIME}: expected exactly four launch and retry state assignments")

    # A failed send or a replaced session cannot acknowledge a pending reminder.
    require_text(turn, "let compactEpoch = sessionEpoch let sentCompactReminder = prependCompactReplyReminder( "
                 "to: &promptBody, addedContextOrPrefix: &addedContextOrPrefix, "
                 "thread: thread, app: app, text: text, isFinalReport: isFinalReport, hydraHeads: hydraHeads )")
    send = call(turn, THREAD_RUNTIME, r"\bsession\.send\(", "session.send")
    if send:
        owned = ("try await " + send + " guard let sending, "
                 "ownsSendResult(turnID: turn.id, provider: sending.session, epoch: sending.epoch, "
                 "runtimeGeneration: sending.runtimeGeneration) else { return }")
        commit = ("if let sentCompactReminder, sessionEpoch == compactEpoch { "
                  "commitCompactReplyReminder(sentCompactReminder, turnID: turn.id, thread: thread, app: app) }")
        require_text(send, "TurnInput( text: prompt,")
        require_text(turn, owned)
        require_text(turn.partition(owned)[2].split("} catch", 1)[0], commit)
        if ("compactReplyState" in turn
                or turn.count("prependCompactReplyReminder(") != 1
                or turn.count("commitCompactReplyReminder(") != 1
                or turn.find("prependCompactReplyReminder(") > turn.index(send)
                or turn.find("commitCompactReplyReminder(") < turn.index(send)):
            failures.append(f"{THREAD_RUNTIME}: only prepend reminder before send and commit once after success")

    # Reverts reconcile persisted compact-reply override state against remaining turns.
    reconcile_call = "reconcileCompactReplyOverrideAfterRevert(removed: removed, app: app)"
    require_text(revert_body, reconcile_call)
    if ("turns.removeSubrange(index...)" in revert_body
            and reconcile_call in revert_body
            and revert_body.index(reconcile_call) < revert_body.index("turns.removeSubrange(index...)")):
        failures.append(f"{THREAD_RUNTIME}: revert must reconcile compactReplyTranscriptOverride after removing reverted turns")

    # Hydra report turns thread compact style from the lead's compact-replies setting.
    require_text(
        hydra_report,
        "HydraPrompts.v2ReportMessage(reports, stillWorking: stillWorking, compact: usesCompactReportStyle(for: app.thread(threadID), app: app))",
    )

    # The setting must never leak into either renderer or any provider session.
    for rel in sorted(sources):
        if not rel.endswith(".swift") or rel in COMPACT_REPLIES_FILES or "compactReplies" not in sources[rel]:
            continue
        count = strip_comments(sources[rel]).count("compactReplies")
        if count:
            failures.append(
                f"{rel}: {count} unexpected compactReplies reference(s) outside settings, policy and runtime"
            )

    return failures


def mutate(sources: dict, rel: str, scope, old: str, new: str, label: str) -> dict:
    """`sources` with exactly one `old` replaced by `new` in `rel` (inside `scope` when given)."""
    text = sources[rel]
    if scope is None:
        if text.count(old) != 1:
            fail(f"negative control {label!r}: expected exactly 1 occurrence of {old!r} in {rel}, found {text.count(old)}")
        return {**sources, rel: text.replace(old, new, 1)}
    code = strip_comments(text)
    try:
        scoped = find_block(code, scope, f"{rel} negative control {label!r}")
    except ValueError as error:
        fail(f"negative control {label!r}: {error}")
    if scoped.count(old) != 1:
        fail(f"negative control {label!r}: expected exactly 1 occurrence of {old!r} inside {scope!r} in {rel}, found {scoped.count(old)}")
    start = code.index(scoped)
    mutated = code[:start] + scoped.replace(old, new, 1) + code[start + len(scoped):]
    return {**sources, rel: mutated}


def run_negative_controls(sources: dict, catalog) -> None:
    """Prove the structural checker fails loudly when each guarded marker regresses."""
    caught = 0
    for rel, scope, old, new, label in NEGATIVE_CONTROLS:
        failures = check_structure(mutate(sources, rel, scope, old, new, label), catalog)
        if not any(rel in message for message in failures):
            fail(f"negative control failed: structural checker did not catch {label!r} ({len(failures)} failures)")
        caught += 1

    # Each factory installs state twice. Mutate one assignment at a time.
    runtime = sources[THREAD_RUNTIME]
    baseline_pattern = re.compile(r"installCompactReplyState\([^)]*\)")
    launch_assignments = list(baseline_pattern.finditer(runtime))
    if len(launch_assignments) != 4:
        fail(f"negative control requires four launch/retry baselines, found {len(launch_assignments)}")
    for index, match in enumerate(launch_assignments):
        changed = runtime[:match.start()] + runtime[match.end():]
        if not any(THREAD_RUNTIME in msg for msg in check_structure({**sources, THREAD_RUNTIME: changed}, catalog)):
            fail(f"negative control failed: missing baseline #{index + 1}")
        caught += 1

    blanked = copy.deepcopy(catalog)
    blanked["strings"][SETTINGS_TITLE]["localizations"]["zh-Hans"]["stringUnit"]["value"] = "   "
    if not any(CATALOG in message for message in check_structure(sources, blanked)):
        fail("negative control failed: structural checker did not catch a blank zh-Hans 'Compact replies' translation")
    caught += 1

    stale = copy.deepcopy(catalog)
    stale["strings"][SETTINGS_DETAIL]["localizations"]["zh-Hans"]["stringUnit"]["value"] = "折叠进度"
    if not any(CATALOG in message for message in check_structure(sources, stale)):
        fail("negative control failed: structural checker did not catch the stale zh-Hans description")
    caught += 1

    del stale["strings"][SETTINGS_DETAIL]
    if not any(CATALOG in message for message in check_structure(sources, stale)):
        fail("negative control failed: missing compact reply description")
    caught += 1

    print(f"PASS {caught} negative-control mutations caught")


# ---------------------------------------------------------------------------
# Part B: compiled Swift behavioral tests
# ---------------------------------------------------------------------------

SHIMS_SWIFT = r'''import Foundation

enum HydraPrompts {
    static func withoutDelegationBlock(_ text: String) -> String { text }
}
'''

MAIN_SWIFT = r'''import Foundation
import Darwin

struct CheckFailure: Error, CustomStringConvertible {
    let description: String
    init(_ message: String) { description = message }
}

func require(_ condition: @autoclosure () -> Bool, _ message: String) throws {
    if !condition() { throw CheckFailure(message) }
}

// MARK: - Fixtures

let turnID = UUID(uuidString: "11111111-2222-3333-4444-555555555555")!
let baseDate = Date(timeIntervalSince1970: 1_700_000_000)

func item(_ index: Int, _ content: TimelineItem.Content) -> TimelineItem {
    TimelineItem(id: "item-\(index)", turnID: turnID, date: baseDate.addingTimeInterval(Double(index)), content: content)
}

/// One assistant message; `a<index>` in the layouts below.
func say(_ index: Int, _ text: String, streaming: Bool = false) -> TimelineItem {
    item(index, .assistant(AssistantMessage(text: text, isStreaming: streaming)))
}

/// One finished tool call that did real work; `tool(<kind>)` below.
func work(
    _ index: Int,
    _ kind: ToolCall.Kind = .command,
    title: String = "Step",
    detail: String? = "did work",
    output: String = "ok",
    edits: [FileEdit] = [],
    exitCode: Int? = nil,
    images: [Attachment]? = nil
) -> TimelineItem {
    let call = ToolCall(kind: kind, title: title, detail: detail, output: output, status: .completed, exitCode: exitCode, edits: edits, images: images)
    return item(index, .tool(call))
}

func picture() -> Attachment {
    Attachment(name: "shot.png", path: "/tmp/shot.png", mimeType: "image/png")
}

/// The inline-image pseudo-tool: an `.other` row that only carries a picture.
func inlineImage(_ index: Int) -> TimelineItem {
    work(index, .other, title: "Image", detail: nil, output: "", edits: [], exitCode: nil, images: [picture()])
}

func plan(_ index: Int, _ markdown: String = "1. Do the thing") -> TimelineItem {
    item(index, .plan(ProposedPlan(markdown: markdown, state: .proposed)))
}

func thought(_ index: Int) -> TimelineItem {
    item(index, .reasoning(ReasoningBlock(text: "Thinking")))
}

func blankTexts() -> [String] { ["", " ", "\n", " \t\n "] }

func tag(_ entry: TimelineItem) -> String {
    switch entry.content {
    case .user: return "user"
    case .assistant(let message): return message.text.contains(where: { !$0.isWhitespace }) ? "a" : "blank"
    case .reasoning: return "think"
    case .tool(let call): return call.images?.isEmpty == false ? "tool(\(call.kind.rawValue)+img)" : "tool(\(call.kind.rawValue))"
    case .plan: return "plan"
    case .todos: return "todos"
    case .notice: return "notice"
    case .turnEnd: return "end"
    }
}

func layout(_ items: [TimelineItem]) -> String {
    "[" + items.indices.map { "\($0):\(tag(items[$0]))" }.joined(separator: " ") + "]"
}

func isPlan(_ entry: TimelineItem) -> Bool {
    if case .plan = entry.content { return true }
    return false
}

func isAssistant(_ entry: TimelineItem) -> Bool {
    if case .assistant = entry.content { return true }
    return false
}

// MARK: - Invariants every partition must hold to

func checkFoldInvariants(_ items: [TimelineItem], folded: Set<Int>) throws {
    let shown = layout(items)
    guard let lastWork = items.lastIndex(where: TurnReplyPartition.isWorkBoundary) else {
        try require(folded.isEmpty, "folded \(folded.sorted()) with no work boundary in \(shown)")
        return
    }
    for index in folded {
        try require(items.indices.contains(index), "folded index \(index) is out of range in \(shown)")
        try require(TurnReplyPartition.isSubstantiveAssistant(items[index]), "folded \(index) is not substantive narration in \(shown)")
        try require(index < lastWork, "folded \(index) sits at or after the last work boundary \(lastWork) in \(shown)")
    }
    if !folded.isEmpty {
        let visible = items.indices.contains { index in
            !folded.contains(index) && (TurnReplyPartition.isSubstantiveAssistant(items[index]) || isPlan(items[index]))
        }
        try require(visible, "folding \(folded.sorted()) would leave the turn blank in \(shown)")
    }
}

func expectFolded(_ items: [TimelineItem], _ expected: Set<Int>, _ label: String) throws {
    let folded = TurnReplyPartition.foldedNarrationIndices(in: items)
    try require(
        folded == expected,
        "foldedNarrationIndices \(label) \(layout(items)): expected \(expected.sorted()), got \(folded.sorted())"
    )
    try checkFoldInvariants(items, folded: folded)
}

func expectLive(_ items: [TimelineItem], _ expected: Set<Int>, _ label: String) throws {
    let live = TurnReplyPartition.liveSupersededNarrationIndices(in: items)
    try require(
        live == expected,
        "liveSupersededNarrationIndices \(label) \(layout(items)): expected \(expected.sorted()), got \(live.sorted())"
    )
    if let lastWork = items.lastIndex(where: TurnReplyPartition.isWorkBoundary) {
        for index in live {
            try require(
                items.indices.contains(index) && isAssistant(items[index]) && index < lastWork,
                "live \(index) must be an assistant row before the last work boundary \(lastWork) in \(layout(items))"
            )
        }
    } else {
        try require(live.isEmpty, "live \(live.sorted()) with no work boundary in \(layout(items))")
    }
}

// MARK: - Predicates

func testPredicates() throws {
    let shot = picture()
    try require(!TurnReplyPartition.isWorkBoundary(inlineImage(0)), "an inline-image pseudo-tool is not a work boundary")
    try require(TurnReplyPartition.isWorkBoundary(work(0, .other, title: "Image", detail: "rendered shot.png", output: "", images: [shot])), "an .other image tool with detail is work")
    try require(TurnReplyPartition.isWorkBoundary(work(0, .other, title: "Image", detail: nil, output: "wrote shot.png", images: [shot])), "an .other image tool with output is work")
    try require(TurnReplyPartition.isWorkBoundary(work(0, .other, title: "Image", detail: nil, output: "", edits: [FileEdit(path: "shot.png", diff: nil)], images: [shot])), "an .other image tool with edits is work")
    try require(TurnReplyPartition.isWorkBoundary(work(0, .other, title: "Image", detail: nil, output: "", exitCode: 0, images: [shot])), "an .other image tool with an exit code is work")
    try require(TurnReplyPartition.isWorkBoundary(work(0, .other, title: "Image", detail: nil, output: "", images: [])), "an .other tool with an empty picture list is work")
    try require(TurnReplyPartition.isWorkBoundary(work(0, .other, title: "Image", detail: nil, output: "")), "an .other tool without pictures is work")
    for kind in [ToolCall.Kind.command, .read, .edit, .search, .web, .mcp, .agent] {
        try require(TurnReplyPartition.isWorkBoundary(work(0, kind)), "a \(kind.rawValue) tool is work")
    }
    try require(!TurnReplyPartition.isWorkBoundary(say(0, "hi")), "an assistant row is not work")
    try require(!TurnReplyPartition.isWorkBoundary(item(0, .user(UserMessage(text: "hi")))), "a user row is not work")
    try require(!TurnReplyPartition.isWorkBoundary(plan(0)), "a plan is not work")
    try require(!TurnReplyPartition.isWorkBoundary(thought(0)), "reasoning is not work")
    try require(!TurnReplyPartition.isWorkBoundary(item(0, .notice(Notice(level: .warning, message: "careful")))), "a notice is not work")
    for blank in blankTexts() {
        try require(!TurnReplyPartition.isSubstantiveAssistant(say(0, blank, streaming: true)), "whitespace-only text \(blank.debugDescription) is not substantive")
    }
    for text in ["x", " good", ".", "Done."] {
        try require(TurnReplyPartition.isSubstantiveAssistant(say(0, text)), "text \(text.debugDescription) is substantive")
    }
    try require(!TurnReplyPartition.isSubstantiveAssistant(work(0)), "a tool row is not narration")
    try require(!TurnReplyPartition.isSubstantiveAssistant(plan(0)), "a plan is not narration")
    print("PASS predicates: only the inline-image pseudo-tool is excluded from work; narration needs non-whitespace text")
}

// MARK: - (1) Plain replies, no tool call

func testPlainReplies() throws {
    try expectFolded([say(0, "Hello")], [], "(1) single reply")
    try expectFolded([say(0, "First paragraph."), say(1, "Second paragraph."), say(2, "Third paragraph.")], [], "(1) three replies")
    try expectFolded([say(0, "Done."), say(1, " \n", streaming: true)], [], "(1) reply then a blank streaming stub")
    try expectFolded([say(0, " \n", streaming: true), say(1, "Done.")], [], "(1) blank streaming stub then reply")
    try expectFolded([item(0, .user(UserMessage(text: "hi"))), say(1, "Hello")], [], "(1) user then reply")
    try expectFolded([plan(0), say(1, "As planned.")], [], "(1) plan then reply")
    try expectFolded(
        [say(0, "Lena, take the checks; Bo, review."),
         item(1, .user(UserMessage(text: "Report", hydraHeads: [1]))),
         say(2, "Both reported back.")],
        [], "(1) Hydra dispatch narration with no tool row")
    try expectFolded([], [], "(1) empty turn")
    print("PASS (1) plain replies without tool calls never fold")
}

// MARK: - (2) Multi-step turn

func testMultiStepTurn() throws {
    let edit = FileEdit(path: "App.swift", diff: "@@ -1 +1 @@\n-old\n+new", additions: 1, deletions: 1)
    try expectFolded(
        [say(0, "Let me look."),
         work(1, .read, title: "Read App.swift", detail: "App.swift"),
         say(2, "Found it; editing now."),
         work(3, .edit, title: "Edit App.swift", detail: "App.swift", output: "applied", edits: [edit]),
         say(4, "Done: fixed.")],
        [0, 2], "(2) [a0, tool1, a2, tool3, a4]")
    try expectFolded([say(0, "Looking."), work(1), work(2, .edit), say(3, "Done.")], [0], "(2) consecutive tools count as one boundary")
    try expectFolded([work(0), say(1, "Looking."), work(2), say(3, "Done.")], [1], "(2) a turn that opens with a tool")
    print("PASS (2) a multi-step turn folds every narration before the last tool call and keeps the answer")
}

// MARK: - (3) Several replies after the last tool

func testTrailingReplies() throws {
    try expectFolded([say(0, "Checking."), work(1), say(2, "First part."), say(3, "Second part.")], [0], "(3) [a0, tool1, a2, a3]")
    try expectFolded([say(0, "Checking."), work(1), say(2, "First part."), say(3, "Second part."), say(4, "Third part.")], [0], "(3) three replies after the tool")
    try expectFolded([say(0, "Checking."), work(1), say(2, "", streaming: true), say(3, "The answer.")], [0], "(3) blank streaming stub between tool and answer")
    try expectFolded([say(0, "Checking."), work(1), say(2, "First part.", streaming: true), say(3, "Second part.")], [0], "(3) answer still flagged streaming")
    print("PASS (3) every reply after the last tool call stays as the answer; only earlier narration folds")
}

// MARK: - (4) The turn ends on a tool call

func testTrailingWorkWithoutReply() throws {
    try expectFolded([say(0, "Starting the build."), work(1)], [], "(4) [a0, tool1]")
    try expectFolded([say(0, "Starting the build."), work(1, .command, title: "Run build", output: "")], [], "(4) still-running tool")
    try expectFolded([say(0, "Starting."), work(1), thought(2)], [], "(4) tool then reasoning only")
    try expectFolded([say(0, "Starting."), work(1), plan(2), work(3)], [], "(4) plan between two tools, no reply")
    try expectFolded([work(0)], [], "(4) tool only")
    try expectFolded([item(0, .user(UserMessage(text: "go"))), work(1)], [], "(4) user then tool only")
    print("PASS (4) a turn ending on a tool call keeps its last narration; the turn never goes blank")
}

// MARK: - (5) Interrupted mid-way

func testInterruptedMidWay() throws {
    try expectFolded([say(0, "Looking."), work(1), say(2, "Found it; running the tests now."), work(3)], [0], "(5) [a0, tool1, a2, tool3]")
    try expectFolded([say(0, "Looking."), work(1), say(2, "Found it."), work(3), work(4)], [0], "(5) interrupted after two more tools")
    try expectFolded([say(0, "Looking."), work(1), say(2, "Found it."), work(3), say(4, " \t", streaming: true)], [0], "(5) blank streaming stub last")
    try expectFolded([say(0, "Looking."), work(1), say(2, "Found it."), work(3), thought(4)], [0], "(5) reasoning last")
    try expectFolded([say(0, "Looking."), work(1), say(2, "Found it."), plan(3), work(4)], [0], "(5) plan between tools, interrupted")
    print("PASS (5) an interrupted turn keeps its latest state and folds only the earlier narration")
}

// MARK: - (6) Blank streaming stub after the last tool

func testBlankStreamingAfterWork() throws {
    for blank in blankTexts() {
        try expectFolded([say(0, "Running the build."), work(1), say(2, blank, streaming: true)], [], "(6) [a0, tool1, blank] \(blank.debugDescription)")
    }
    try expectFolded([say(0, "Looking."), work(1), say(2, "Building now."), work(3), say(4, "", streaming: true)], [0], "(6) interrupted, blank stub last")
    print("PASS (6) a whitespace-only streaming stub after the last tool never folds the last real reply")
}

// MARK: - (7) A plan after the tool

func testPlanAfterWork() throws {
    try expectFolded([say(0, "Here is what I propose."), work(1, .read, title: "Read spec.md", detail: "spec.md"), plan(2)], [0], "(7) [a0, tool1, plan]")
    try expectFolded([say(0, "Here is what I propose."), work(1), plan(2), plan(3, "1. Revised plan")], [0], "(7) two plans after the tool")
    try expectFolded([say(0, "Here is what I propose."), work(1), say(2, "Details below."), plan(3)], [0], "(7) reply and plan after the tool")
    try expectFolded([say(0, "Here is what I propose."), work(1), work(2), plan(3)], [0], "(7) plan after two tools")
    try expectFolded([say(0, "Proposing."), plan(1), work(2)], [], "(7) a plan before the last tool keeps a0")
    try expectFolded([plan(0), work(1)], [], "(7) plan then tool only")
    print("PASS (7) a plan after the last tool counts as the turn's result")
}

// MARK: - (8) Inline-image pseudo-tools

func testInlineImagePseudoTool() throws {
    try expectFolded([say(0, "Here you go."), inlineImage(1)], [], "(8) [a0, inlineImage]")
    try expectFolded([say(0, "Generating"), inlineImage(1), say(2, "Here you go.")], [], "(8) [a0, inlineImage, a2]")
    try expectFolded([inlineImage(0)], [], "(8) inline image only")
    // Were the picture a boundary, a0 would fold and the turn would go blank.
    try expectFolded([say(0, "Here you go."), work(1), inlineImage(2)], [], "(8) tool, answer, then inline picture")
    try expectFolded([say(0, "Rendering"), inlineImage(1), work(2), say(3, "Here you go.")], [0], "(8) a real tool after the picture still folds earlier narration")
    try expectFolded([say(0, "Rendering"), work(1), say(2, "Here you go."), inlineImage(3)], [0], "(8) picture after the answer")
    print("PASS (8) inline-image pseudo-tools are never work boundaries")
}

// MARK: - (9) Real tools that return pictures

func testRealToolsWithImages() throws {
    let shot = picture()
    let screenshot = work(1, .mcp, title: "Screenshot", detail: nil, output: "", images: [shot])
    try expectFolded([say(0, "Taking a screenshot."), screenshot, say(2, "Here it is.")], [0], "(9) [a0, mcpImageTool, a2]")
    let rendered = work(1, .other, title: "Render", detail: "rendered chart.png", output: "", images: [shot])
    try expectFolded([say(0, "Rendering the chart."), rendered, say(2, "Here it is.")], [0], "(9) .other tool with detail and a picture")
    try expectFolded([say(0, "Taking a screenshot."), screenshot], [], "(9) picture tool with no reply keeps its narration")
    let secondScreenshot = work(3, .mcp, title: "Screenshot", detail: nil, output: "", images: [shot])
    try expectFolded([say(0, "First."), screenshot, say(2, "Second."), secondScreenshot, say(4, "Done.")], [0, 2], "(9) two picture tools")
    print("PASS (9) tools that ran and returned pictures count as work boundaries")
}

func testDeliveredPictures() throws {
    let shot = picture()
    try require(TurnReplyPartition.deliversPicture(inlineImage(0)), "an inline picture is a result")
    try require(TurnReplyPartition.deliversPicture(work(0, .other, title: "Generate image", detail: "a lighthouse", output: "", images: [shot])), "a generated picture is a result")
    try require(!TurnReplyPartition.deliversPicture(work(0, .mcp, title: "browser · run", output: "", images: [shot])), "an MCP screenshot is a step")
    try require(!TurnReplyPartition.deliversPicture(work(0, .other, title: "run", output: "saved", images: [shot])), "a picture beside tool output is a step")
    try require(!TurnReplyPartition.deliversPicture(work(0, .command, title: "render", output: "", images: [shot])), "a command's picture is a step")
    try require(!TurnReplyPartition.deliversPicture(work(0, .other, title: "Image", output: "", images: [])), "no picture, nothing delivered")
    var acpShot = ToolCall(kind: .other, title: "screenshot", images: [shot])
    acpShot.deliversImages = false
    try require(!TurnReplyPartition.deliversPicture(item(0, .tool(acpShot))), "an image-only tool result is a step")
    acpShot.deliversImages = true
    try require(TurnReplyPartition.deliversPicture(item(0, .tool(acpShot))), "a picture the provider marks as sent is a result")
    print("PASS (9b) screenshots fold with their steps; inline and generated pictures stay out")
}

// MARK: - (10) Sub-agent calls

func testSubAgentTools() throws {
    let lena = work(1, .agent, title: "Lena", detail: "write the checks")
    let bo = work(3, .agent, title: "Bo", detail: "review")
    try expectFolded([say(0, "Lena, Bo, go."), lena, say(2, "Both reported; merging.")], [0], "(10) heads then a final answer")
    try expectFolded([say(0, "Lena, Bo, go."), lena, say(2, "Working."), bo, say(4, "Done.")], [0, 2], "(10) two rounds of heads")
    try expectFolded([say(0, "Lena, Bo, go."), lena], [], "(10) heads still running: narration stays")
    try expectFolded([say(0, "Lena, Bo, go."), lena, say(2, "", streaming: true)], [], "(10) heads then a blank streaming stub")
    print("PASS (10) sub-agent calls fold earlier narration only when a final answer follows")
}

// MARK: - (11) Live partition of a running turn

func testLiveSupersededNarration() throws {
    try expectLive([say(0, "Looking."), work(1)], [0], "(11) [a0, tool1]")
    try expectLive([say(0, "Looking."), work(1), say(2, "Found it; editing.", streaming: true)], [0], "(11) [a0, tool1, a2] keeps the streaming a2")
    try expectLive([say(0, "Lena, Bo, go.")], [], "(11) [a0] Hydra dispatch with no tool after it")
    try expectLive([say(0, "Here you go."), inlineImage(1)], [], "(11) [a0, inlineImage]")
    try expectLive([], [], "(11) empty")
    try expectLive([say(0, "One."), say(1, "Two."), work(2), say(3, "Three.", streaming: true), work(4)], [0, 1, 3], "(11) two narrations, a reply, then another tool")
    try expectLive([item(0, .user(UserMessage(text: "go"))), work(1), say(2, "Working.", streaming: true)], [], "(11) user, tool, streaming reply")
    try expectLive([say(0, "Looking."), work(1), say(2, " \n", streaming: true)], [0], "(11) blank streaming stub after the tool is not superseded")
    try expectLive([say(0, "Looking."), work(1), say(2, "Answer.", streaming: true), inlineImage(3)], [0], "(11) picture after the streaming answer")

    // The live partition never reads streaming text at or after lastWorkIndex.
    let hydraSent = "Dispatching heads.\n```hydra-sent\n[{\"task\":\"fix\"}]\n```"
    let chimeraSent = "Dispatching roles.\n```chimera-sent\n[{\"role\":\"dev\"}]\n```"
    let hydraLeaving = "Handing off.\n```hydra-leaving\n[{\"task\":\"fix\"}]\n```"
    let chimeraLeaving = "Handing off.\n```chimera-leaving\n[{\"role\":\"dev\"}]\n```"
    let rawHydra = "Drafting.\n```hydra\n[{\"task\":\"fix\"}]\n```"
    let rawChimera = "Drafting.\n```chimera\n[{\"role\":\"dev\"}]\n```"
    let substantiveSummary = [
        "## Summary of changes",
        "- Checked the timeline folding path and verified that pre-tool summaries stay visible when the trailing reply is brief.",
        "- Updated session resume override clearing so fresh and fallback sessions reset persisted state cleanly.",
        "- Added per-turn reminder tracking for revert reconciliation.",
    ].joined(separator: "\n")

    try expectLive([say(0, "Checking."), say(1, hydraSent), work(2), say(3, "Working.", streaming: true)], [0], "(11) protects hydra-sent before work")
    try expectLive([say(0, chimeraSent), work(1)], [], "(11) protects chimera-sent before work")
    try expectLive([say(0, hydraLeaving), work(1)], [], "(11) protects hydra-leaving before work")
    try expectLive([say(0, chimeraLeaving), work(1), say(2, "Next.", streaming: true)], [], "(11) protects chimera-leaving before work")
    try expectLive([say(0, rawHydra), work(1)], [0], "(11) supersedes unsent hydra draft before work")
    try expectLive([say(0, rawChimera), work(1), say(2, "Working.", streaming: true)], [0], "(11) supersedes unsent chimera draft before work")
    try expectLive([say(0, substantiveSummary), work(1), say(2, "K", streaming: true)], [0], "(11) supersedes substantive pre-tool summary while live")

    var shapes: [Set<Int>] = []
    for text in ["", "P", "Partial ans", "\n", "The whole answer.", hydraSent, substantiveSummary] {
        shapes.append(TurnReplyPartition.liveSupersededNarrationIndices(
            in: [say(0, "Looking."), say(1, hydraSent), work(2), say(3, text, streaming: true)]
        ))
    }
    let stable = shapes.allSatisfy { $0 == [0] }
    let described = shapes.map { $0.sorted() }
    try require(stable, "live partition must ignore streaming text at or after lastWorkIndex; got \(described)")
    // For short single-line narration, a finished turn's fold is stable across trailing reply lengths.
    for text in ["P", "Partial ans", "The whole answer."] {
        try expectFolded([say(0, "Looking."), work(1), say(2, text, streaming: true)], [0], "(11) fold stable across streaming lengths")
    }
    print("PASS (11) live superseded narration protects sent delegation cards and ignores streaming text")
}

// MARK: - (12) Delegation block detection, visible length, structure, and substantive folding

func testDelegationBlockDetection() throws {
    let unsentBlocks = [
        "```hydra\n[]\n```",
        "```chimera\n[]\n```",
        "Intro\n```HYDRA\n[]\n```",
        "Intro\n```Chimera\n[]\n```",
        "   ```hydra  \n[]\n```",
        "\t  ```chimera\t\n[]\n```",
        "Intro\r\n```hydra\r\n[]\r\n```",
        "Intro\r\n```CHIMERA\r\n[]\r\n```",
    ]
    for block in unsentBlocks {
        try require(TurnReplyPartition.containsDelegationBlock(block), "expected containsDelegationBlock=true for \(block.debugDescription)")
        try require(!TurnReplyPartition.containsSentDelegationBlock(block), "expected containsSentDelegationBlock=false for unsent \(block.debugDescription)")
    }

    let sentBlocks = [
        "```hydra-sent\n[]\n```",
        "```chimera-sent\n[]\n```",
        "```hydra-leaving\n[]\n```",
        "```chimera-leaving\n[]\n```",
        "Intro\n```Hydra-Sent\n[]\n```",
        "Intro\n```CHIMERA-SENT\n[]\n```",
        "   ```Hydra-Leaving  \n[]\n```",
        "\t```CHIMERA-LEAVING\t\n[]\n```",
        "Intro\r\n```hydra-sent\r\n[]\r\n```",
        "Intro\r\n```chimera-leaving\r\n[]\r\n```",
    ]
    for block in sentBlocks {
        try require(TurnReplyPartition.containsDelegationBlock(block), "expected containsDelegationBlock=true for sent \(block.debugDescription)")
        try require(TurnReplyPartition.containsSentDelegationBlock(block), "expected containsSentDelegationBlock=true for sent \(block.debugDescription)")
    }

    let nonDelegations = [
        "",
        "Plain prose mentioning hydra-sent and chimera-leaving without fences.",
        "```swift\nlet x = 1\n```",
        "```json\n{}\n```",
        "```hydra-other\n[]\n```",
        "```chimera-draft\n[]\n```",
        "```\nplain fenced block\n```",
        "inline ```hydra``` fence",
        "```hydra```",
    ]
    for text in nonDelegations {
        try require(!TurnReplyPartition.containsDelegationBlock(text), "expected containsDelegationBlock=false for \(text.debugDescription)")
        try require(!TurnReplyPartition.containsSentDelegationBlock(text), "expected containsSentDelegationBlock=false for \(text.debugDescription)")
    }
    print("PASS (12a) delegation block detection distinguishes sent/leaving, unsent, and non-delegation fences")
}

func testVisibleCharacterCount() throws {
    try require(TurnReplyPartition.visibleCharacterCount("  \n\t hello world \t\n ") == 11, "trims surrounding whitespace")
    try require(TurnReplyPartition.visibleCharacterCount("   \n\t  ") == 0, "whitespace-only text has 0 visible chars")

    let withUnsent = "Summary\n\n```hydra\n[{\"task\":\"a\"}]\n```\n"
    try require(TurnReplyPartition.visibleCharacterCount(withUnsent) == "Summary".count, "strips unsent hydra block")

    let withSent = "Before\n```hydra-sent\n[{\"task\":\"a\"}]\n```\nAfter"
    try require(TurnReplyPartition.visibleCharacterCount(withSent) == "Before\nAfter".count, "strips hydra-sent block")

    let withLeaving = "Before\n  ```chimera-leaving\n[{\"role\":\"dev\"}]\n  ```\n"
    try require(TurnReplyPartition.visibleCharacterCount(withLeaving) == "Before".count, "strips indented chimera-leaving block")

    let onlySent = "```chimera-sent\n[{\"role\":\"dev\"}]\n```"
    try require(TurnReplyPartition.visibleCharacterCount(onlySent) == 0, "delegation-only message has 0 visible chars")

    let swiftCode = "```swift\nlet a = 1\n```"
    try require(TurnReplyPartition.visibleCharacterCount(swiftCode) == swiftCode.count, "keeps non-delegation code fences")

    let simpleLink = "See [App.swift](file:///Users/dev/project/App.swift) now"
    try require(TurnReplyPartition.visibleCharacterCount(simpleLink) == "See App.swift now".count, "collapses simple Markdown link")

    let multiLinks = "[A](https://example.com/1) and [B](https://example.com/2)"
    try require(TurnReplyPartition.visibleCharacterCount(multiLinks) == "A and B".count, "collapses multiple Markdown links")

    let balancedParens = "Read [Widget](https://en.wikipedia.org/wiki/Widget_(computing))!"
    try require(TurnReplyPartition.visibleCharacterCount(balancedParens) == "Read Widget!".count, "collapses Markdown link with balanced nested parentheses")

    let unclosedLink = "See [Docs](https://example.com/unclosed"
    try require(TurnReplyPartition.visibleCharacterCount(unclosedLink) == unclosedLink.count, "preserves link with unclosed parenthesis")

    let unbalancedNested = "See [Docs](https://example.com/foo(bar)"
    try require(TurnReplyPartition.visibleCharacterCount(unbalancedNested) == unbalancedNested.count, "preserves link with unbalanced nested parentheses")

    let unclosedThenValid = "See [Broken](https://example.com/a\n[Good](https://example.com/b)"
    try require(
        TurnReplyPartition.visibleCharacterCount(unclosedThenValid) == "See [Broken](https://example.com/a\nGood".count,
        "unclosed link on one line does not prevent collapsing a valid link on the next line"
    )

    let combined = "  See [notes](https://example.com/long/path)\n```hydra-sent\n[{\"task\":\"x\"}]\n```\n  "
    try require(TurnReplyPartition.visibleCharacterCount(combined) == "See notes".count, "strips delegation block, collapses link, and trims")
    print("PASS (12b) visibleCharacterCount strips delegation blocks, collapses Markdown links, and trims")
}

func testStructuredOrMultiline() throws {
    let unstructured = [
        "",
        "Single line of prose.",
        "Line one.\nLine two.",
        "Line one.\n\n   \nLine two.",
        "####### Too many hashes",
        "#NoSpace",
        "-NoSpace",
        "1.NoSpace",
        "1) Not dot-space",
    ]
    for text in unstructured {
        try require(!TurnReplyPartition.isStructuredOrMultiline(text), "expected isStructuredOrMultiline=false for \(text.debugDescription)")
    }

    var structured = [
        "Line one.\nLine two.\nLine three.",
        "Line one.\n\nLine two.\n\nLine three.",
        "- bullet",
        "  - indented bullet",
        "* star bullet",
        "\t+ plus bullet",
        "1. ordered item",
        "  23. indented ordered item",
        "```swift\nlet x = 1\n```",
        "```",
    ]
    for level in 1...6 {
        structured.append(String(repeating: "#", count: level) + " Heading \(level)")
    }
    structured.append("  ## Indented heading")

    for text in structured {
        try require(TurnReplyPartition.isStructuredOrMultiline(text), "expected isStructuredOrMultiline=true for \(text.debugDescription)")
    }
    print("PASS (12c) isStructuredOrMultiline detects 3+ non-empty lines, lists, headings #..######, and code fences")
}

func testDelegationAndSubstantiveFolding() throws {
    let hydraSent = "Dispatching.\n```hydra-sent\n[{\"task\":\"fix\"}]\n```"
    let chimeraSent = "Dispatching.\n```chimera-sent\n[{\"role\":\"dev\"}]\n```"
    let hydraLeaving = "Handing off.\n```hydra-leaving\n[{\"task\":\"fix\"}]\n```"
    let chimeraLeaving = "Handing off.\n```chimera-leaving\n[{\"role\":\"dev\"}]\n```"
    let rawHydra = "Drafting.\n```hydra\n[{\"task\":\"fix\"}]\n```"
    let rawChimera = "Drafting.\n```chimera\n[{\"role\":\"dev\"}]\n```"
    let rawBigHydra = "Drafting.\n```hydra\n" + String(repeating: "{\"task\":\"fix\"},\n", count: 30) + "```"

    // Sent/leaving delegation blocks stay unfolded in both trailing-response and fallback branches.
    for (name, sentBlock) in [
        ("hydra-sent", hydraSent),
        ("chimera-sent", chimeraSent),
        ("hydra-leaving", hydraLeaving),
        ("chimera-leaving", chimeraLeaving),
    ] {
        try expectFolded(
            [say(0, "Checking."), work(1), say(2, sentBlock), work(3), say(4, "All done.")],
            [0], "(12d) trailing response preserves \(name)"
        )
        try expectFolded(
            [say(0, "Checking."), work(1), say(2, sentBlock), work(3), plan(4)],
            [0], "(12d) trailing plan still preserves \(name)"
        )
        try expectFolded(
            [say(0, "Looking."), say(1, sentBlock), work(2), say(3, "Waiting for checks."), work(4)],
            [0], "(12d) fallback branch preserves \(name)"
        )
    }

    // Unsent raw hydra/chimera drafts still fold when superseded by later tools.
    try expectFolded(
        [say(0, rawHydra), work(1), say(2, "Finished the change directly without delegating.")],
        [0], "(12d) unsent hydra draft folds"
    )
    try expectFolded(
        [say(0, rawChimera), work(1), say(2, "Finished the change directly without delegating.")],
        [0], "(12d) unsent chimera draft folds"
    )
    try expectFolded(
        [say(0, rawBigHydra), work(1), say(2, "Done.")],
        [0], "(12d) large unsent hydra draft strips block and folds on brief reply"
    )
    try expectFolded(
        [say(0, rawHydra), work(1), say(2, "Retrying directly."), work(3)],
        [0], "(12d) unsent hydra draft folds in fallback branch"
    )

    // Substantive pre-tool summaries (>=280 visible chars, structured/multiline) stay visible on brief trailing replies.
    let substantiveSummary = [
        "## Summary of changes",
        "- Checked the timeline folding path and verified that pre-tool summaries stay visible when the trailing reply is brief.",
        "- Updated session resume override clearing so fresh and fallback sessions reset persisted state cleanly.",
        "- Added per-turn reminder tracking for revert reconciliation.",
    ].joined(separator: "\n")
    let summaryVisible = TurnReplyPartition.visibleCharacterCount(substantiveSummary)
    try require(summaryVisible >= TurnReplyPartition.substantiveNarrationMinVisibleChars, "fixture summary must be >= 280 visible chars")
    try require(TurnReplyPartition.isStructuredOrMultiline(substantiveSummary), "fixture summary must be structured")

    try expectFolded(
        [say(0, "Checking."), work(1), say(2, substantiveSummary), work(3), say(4, "Done.")],
        [0], "(12d) preserves substantive pre-tool summary when trailing reply is brief"
    )
    try expectFolded(
        [say(0, substantiveSummary), work(1), say(2, "Checks passed."), work(3)],
        [], "(12d) fallback branch preserves substantive summary before brief kept reply"
    )

    // Exact threshold checks: 280 vs 279 visible chars, structured vs single-line, and half-length boundary.
    let exact280 = "- " + String(repeating: "a", count: 278)
    let below280 = "- " + String(repeating: "a", count: 277)
    let unstructured300 = String(repeating: "a", count: 300)
    try require(TurnReplyPartition.visibleCharacterCount(exact280) == 280, "exact280 fixture count")
    try require(TurnReplyPartition.visibleCharacterCount(below280) == 279, "below280 fixture count")
    try expectFolded([say(0, exact280), work(1), say(2, String(repeating: "b", count: 139))], [], "(12d) preserves exact 280-char structured summary when trailing is 139 (< half)")
    try expectFolded([say(0, exact280), work(1), say(2, String(repeating: "b", count: 140))], [0], "(12d) folds exact 280-char structured summary when trailing is 140 (== half)")
    try expectFolded([say(0, below280), work(1), say(2, "x")], [0], "(12d) folds 279-char structured summary even with 1-char trailing reply")
    try expectFolded([say(0, unstructured300), work(1), say(2, "Done.")], [0], "(12d) folds unstructured single-line >=280 chars")

    // Substantive pre-tool summaries fold when trailing reply is full (>=280 visible chars or >= half) or a trailing plan follows.
    let hugeSummary = "- " + String(repeating: "s", count: 698)
    try expectFolded([say(0, hugeSummary), work(1), say(2, String(repeating: "r", count: 280))], [0], "(12d) folds huge summary when trailing reply reaches 280 visible chars")
    try expectFolded(
        [say(0, hugeSummary), work(1), say(2, String(repeating: "a", count: 140)), say(3, String(repeating: "b", count: 140))],
        [0], "(12d) folds huge summary when combined trailing replies reach 280 visible chars"
    )
    try expectFolded([say(0, substantiveSummary), work(1), say(2, String(repeating: "r", count: 160))], [0], "(12d) folds substantive summary when trailing reply >= half")
    try expectFolded([say(0, substantiveSummary), work(1), plan(2)], [0], "(12d) folds substantive summary when trailing plan follows")
    try expectFolded([say(0, substantiveSummary), work(1), say(2, "See plan."), plan(3)], [0], "(12d) folds substantive summary when brief reply and trailing plan follow")

    // Short narration with >300 raw chars due to long file:// links still folds even with a 1-char trailing reply.
    let longPath1 = "file:///Users/developer/workspace/project/Sources/FeatureModule/Submodule/VeryLongFileNameOne.swift"
    let longPath2 = "file:///Users/developer/workspace/project/Sources/FeatureModule/Submodule/VeryLongFileNameTwo.swift"
    let longPath3 = "file:///Users/developer/workspace/project/Sources/FeatureModule/Submodule/VeryLongFileNameThree.swift"
    let linkHeavySingleLine = "Checking [One.swift](\(longPath1)), [Two.swift](\(longPath2)), and [Three.swift](\(longPath3))."
    let linkHeavyStructured = "- [One.swift](\(longPath1))\n- [Two.swift](\(longPath2))\n- [Three.swift](\(longPath3))"
    try require(
        linkHeavySingleLine.count > 300 && TurnReplyPartition.visibleCharacterCount(linkHeavySingleLine) < 280,
        "link-heavy single-line fixture must exceed 300 raw chars with <280 visible chars"
    )
    try require(
        linkHeavyStructured.count > 300 && TurnReplyPartition.visibleCharacterCount(linkHeavyStructured) < 280,
        "link-heavy structured fixture must exceed 300 raw chars with <280 visible chars"
    )
    try expectFolded([say(0, linkHeavySingleLine), work(1), say(2, "K")], [0], "(12d) folds link-heavy single-line narration even on 1-char reply")
    try expectFolded([say(0, linkHeavyStructured), work(1), say(2, "K")], [0], "(12d) folds link-heavy structured narration with <280 visible chars on 1-char reply")
    print("PASS (12d) delegation preservation, unsent draft folding, substantive summaries, and link-collapsed folding")
}

func testTurnRecordCompactReplyReminderCodable() throws {
    let encoder = JSONEncoder.storage
    let decoder = JSONDecoder.storage
    for (value, prev, sid): (String?, String?, String?) in [("on", nil, "sess-1"), ("off", "on", "sess-2"), (nil, nil, nil)] {
        let id = UUID()
        let record = TurnRecord(
            id: id,
            index: 2,
            providerTurnID: "prov-turn-2",
            startedAt: baseDate,
            completedAt: baseDate.addingTimeInterval(5),
            status: .completed,
            baseCheckpoint: nil,
            endCheckpoint: nil,
            userItemID: "item-0",
            providerDiff: nil,
            providerAnchor: nil,
            touchedPaths: nil,
            tokenSpends: nil,
            hydraMerged: false,
            compactReplyReminder: value,
            compactReplyPreviousOverride: prev,
            compactReplyReminderSessionID: sid
        )
        let data = try encoder.encode(record)
        let decoded = try decoder.decode(TurnRecord.self, from: data)
        try require(decoded == record, "TurnRecord round-trip mismatch for compactReplyReminder=\(String(describing: value))")
        if let value {
            let json = String(decoding: data, as: UTF8.self)
            try require(
                json.contains("\"compactReplyReminder\":\"\(value)\""),
                "encoded TurnRecord JSON should contain compactReplyReminder=\(value)"
            )
        }
    }

    let legacyID = UUID(uuidString: "22222222-3333-4444-5555-666666666666")!
    let legacyJSON = #"{"hydraMerged":false,"id":"22222222-3333-4444-5555-666666666666","index":1,"startedAt":"2023-11-14T22:13:20Z","status":"completed"}"#
    let legacyDecoded = try decoder.decode(TurnRecord.self, from: Data(legacyJSON.utf8))
    try require(
        legacyDecoded.id == legacyID && legacyDecoded.index == 1 && legacyDecoded.status == .completed,
        "legacy TurnRecord fields should decode intact"
    )
    try require(
        legacyDecoded.compactReplyReminder == nil
            && legacyDecoded.compactReplyPreviousOverride == nil
            && legacyDecoded.compactReplyReminderSessionID == nil,
        "legacy TurnRecord without compact-reply metadata must default all three fields to nil"
    )
    print("PASS TurnRecord Codable round-trip (reminder/previous/session) and legacy JSON default nil")
}

// MARK: - Prompt policy and per-session delivery

func testCompactPrompts() throws {
    typealias Policy = CompactReplyPolicy
    let native: Set<ProviderKind> = [.claude, .codex, .copilot, .omp, .pi, .tivanoCode]
    let turnOnly: Set<ProviderKind> = [
        .opencode, .grok, .devin, .antigravity, .kimi, .dsh, .minimaxCode, .commandcode, .zcode
    ]
    try require(native.union(turnOnly) == Set(ProviderKind.allCases), "unclassified ProviderKind")
    for provider in ProviderKind.allCases {
        let supported = Policy.supportsNativeSystemPrompt(provider)
        try require(supported == native.contains(provider), "\(provider) native system prompt capability")
        // A turn-only provider has no system baseline even when enabled at launch.
        if turnOnly.contains(provider) {
            try checkSequence(provider.rawValue, baseline: supported, turns: [
                (true, .turnOn), (true, .turnOn), (false, .turnOff), (false, nil), (true, .turnOn)
            ])
        }
    }

    let instructions = Policy.systemInstructions
    try require(instructions.hasPrefix("[Tivano compact replies]"), "missing system instructions")
    for existing: String? in [nil, "", "  \n\t", " \nKeep this.\t "] {
        try require(Policy.combineAppendSystemPrompt(existing, compactReplies: false) == existing,
                    "disabled mode must preserve \(String(describing: existing)) verbatim")
        let expected = existing == " \nKeep this.\t " ? "Keep this.\n\n" + instructions : instructions
        try require(Policy.combineAppendSystemPrompt(existing, compactReplies: true) == expected,
                    "incorrect combined prompt for \(String(describing: existing))")
    }
    try require(Policy.reminderText(for: .turnOn).hasPrefix("[Compact replies enabled:"), "ON reminder")
    try require(Policy.reminderText(for: .turnOff).hasPrefix("[Compact replies disabled:"), "OFF reminder")
    print("PASS compact system prompts and turn-only reminders across all 15 providers")
}

func checkSequence(_ name: String, baseline: Bool, turns: [(Bool, CompactReplyPolicy.PendingReminder?)]) throws {
    var state = CompactReplySessionState(systemBaseline: baseline)
    for (index, turn) in turns.enumerated() {
        let (enabled, expected) = turn
        let reminder = state.nextReminder(enabled: enabled)
        try require(reminder == expected, "\(name) turn \(index + 1) got \(String(describing: reminder))")
        if let reminder { state.recordSent(reminder) }
    }
}

func testCompactDelivery() throws {
    try checkSequence("native initially off", baseline: false, turns: [
        (false, nil), (true, .turnOn), (true, .turnOn), (false, .turnOff), (false, nil)
    ])
    try checkSequence("native initially on", baseline: true, turns: [
        (true, nil), (false, .turnOff), (false, .turnOff), (true, .turnOn), (true, nil)
    ])
    for baseline in [false, true] {
        var state = CompactReplySessionState(systemBaseline: baseline)
        let change: CompactReplyPolicy.PendingReminder = baseline ? .turnOff : .turnOn
        let restore: CompactReplyPolicy.PendingReminder = baseline ? .turnOn : .turnOff
        // Both the override and its one-shot cancellation can fail independently.
        try require(state.nextReminder(enabled: !baseline) == change, "initial override")
        try require(state.nextReminder(enabled: baseline) == nil, "failed override must not need cancellation")
        try require(state.nextReminder(enabled: !baseline) == change, "retry failed override")
        state.recordSent(change)
        try require(state.nextReminder(enabled: baseline) == restore, "restore baseline")
        try require(state.nextReminder(enabled: baseline) == restore, "retry failed restoration")
        state.recordSent(restore)
        try require(state.nextReminder(enabled: baseline) == nil, "restoration must be sent exactly once")
    }
    // Resumed sessions preserve prior transcript overrides across restarts/evictions.
    var resumedAfterOn = CompactReplySessionState(systemBaseline: false, resumedTranscriptOverride: .turnOn)
    try require(resumedAfterOn.nextReminder(enabled: false) == .turnOff, "resumed OFF after prior ON must cancel once")
    resumedAfterOn.recordSent(.turnOff)
    try require(resumedAfterOn.nextReminder(enabled: false) == nil, "resumed OFF cancellation fires once")
    var resumedAfterOff = CompactReplySessionState(systemBaseline: true, resumedTranscriptOverride: .turnOff)
    try require(resumedAfterOff.nextReminder(enabled: true) == .turnOn, "resumed ON after prior OFF must re-enable once")
    resumedAfterOff.recordSent(.turnOn)
    try require(resumedAfterOff.nextReminder(enabled: true) == nil, "resumed ON restoration fires once")
    let resumedMatchingOff = CompactReplySessionState(systemBaseline: false, resumedTranscriptOverride: .turnOff)
    try require(resumedMatchingOff.nextReminder(enabled: false) == nil, "resumed matching OFF needs no reminder")
    let resumedMatchingOn = CompactReplySessionState(systemBaseline: true, resumedTranscriptOverride: .turnOn)
    try require(resumedMatchingOn.nextReminder(enabled: true) == nil, "resumed matching ON needs no reminder")
    print("PASS native baseline transitions, resume overrides, and retry after failed sends")
}

do {
    try testCompactPrompts()
    try testCompactDelivery()
    try testTurnRecordCompactReplyReminderCodable()
    try testPredicates()
    try testPlainReplies()
    try testMultiStepTurn()
    try testTrailingReplies()
    try testTrailingWorkWithoutReply()
    try testInterruptedMidWay()
    try testBlankStreamingAfterWork()
    try testPlanAfterWork()
    try testInlineImagePseudoTool()
    try testRealToolsWithImages()
    try testDeliveredPictures()
    try testSubAgentTools()
    try testLiveSupersededNarration()
    try testDelegationBlockDetection()
    try testVisibleCharacterCount()
    try testStructuredOrMultiline()
    try testDelegationAndSubstantiveFolding()
    print("OK: compact replies partition checks passed")
} catch {
    fputs("FAIL: \(error)\n", stderr)
    exit(1)
}
'''


def run_swift_checks() -> None:
    for rel in COMPILE_SOURCES:
        if not (ROOT / rel).is_file():
            fail(f"missing required Swift source for the harness: {rel}")
    if sys.platform != "darwin":
        fail("macOS and xcrun swiftc are required")
    try:
        swiftc = subprocess.check_output(["xcrun", "--find", "swiftc"], text=True, timeout=30).strip()
        sdk = subprocess.check_output(["xcrun", "--sdk", "macosx", "--show-sdk-path"], text=True, timeout=30).strip()
    except (OSError, subprocess.SubprocessError) as error:
        fail(f"could not locate swiftc / macOS SDK via xcrun: {error}")
    if not swiftc or not sdk:
        fail("xcrun returned an empty swiftc or macosx SDK path")

    with tempfile.TemporaryDirectory(prefix="tivano-compact-replies-checks-") as temp:
        directory = Path(temp)
        shims_path = directory / "Shims.swift"
        main_path = directory / "main.swift"
        binary = directory / "compact-replies-checks"
        shims_path.write_text(SHIMS_SWIFT, encoding="utf-8")
        main_path.write_text(MAIN_SWIFT, encoding="utf-8")

        compile_cmd = [
            swiftc,
            "-swift-version", "6",
            "-sdk", sdk,
            "-j", "4",
            "-module-cache-path", str(directory / "ModuleCache"),
            *[str(ROOT / rel) for rel in COMPILE_SOURCES],
            str(shims_path),
            str(main_path),
            "-o", str(binary),
        ]
        compiled = subprocess.run(compile_cmd, cwd=directory, capture_output=True, text=True, timeout=150)
        if compiled.returncode != 0:
            detail = (compiled.stderr or compiled.stdout).strip()
            fail(f"swiftc failed (exit {compiled.returncode}):\n{detail}")

        ran = subprocess.run([str(binary)], cwd=directory, capture_output=True, text=True, timeout=60)
        if ran.stdout:
            print(ran.stdout, end="")
        if ran.stderr:
            print(ran.stderr, end="", file=sys.stderr)
        if ran.returncode != 0:
            fail(f"compiled compact-replies-checks exited with status {ran.returncode}")


def main() -> int:
    if sys.flags.optimize:
        fail("run without -O or PYTHONOPTIMIZE; assertions must remain enabled")

    for rel in (*GUARDED_SOURCES, CATALOG):
        if not (ROOT / rel).is_file():
            fail(f"missing required source file: {rel}")

    # Scan the whole Swift tree for direct preference reads outside the allowlist.
    sources: dict = {}
    for path in sorted((ROOT / SWIFT_TREE).rglob("*.swift")):
        try:
            sources[path.relative_to(ROOT).as_posix()] = path.read_text(encoding="utf-8")
        except (OSError, UnicodeDecodeError) as error:
            fail(f"could not read {path.relative_to(ROOT).as_posix()}: {error}")
    for rel in GUARDED_SOURCES:
        if rel not in sources:
            fail(f"{rel}: not found under {SWIFT_TREE}/")

    try:
        catalog = json.loads((ROOT / CATALOG).read_text(encoding="utf-8"))
    except (OSError, ValueError) as error:
        fail(f"{CATALOG}: not a readable JSON string catalog ({error})")

    failures = check_structure(sources, catalog)
    if failures:
        for item in failures:
            print(f"FAIL: {item}", file=sys.stderr)
        return 1
    print(f"PASS static wiring guards across AppSettings, ConversationSettingsPage, ThreadTimeline, TimelineRows, "
          f"ActivityTree and {len(REQUIRED_LOCALIZATION_KEYS)} zh-Hans keys")
    print("PASS unconditional narration folding and session-scoped compact prompt wiring")

    run_negative_controls(sources, catalog)
    run_swift_checks()

    print(f"OK: compact_replies_checks passed (static wiring guards, negative controls, "
          f"TurnReplyPartition and CompactReplyPolicy Swift harness on {platform.machine() or 'arm64'})")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
