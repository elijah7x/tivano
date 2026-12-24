#!/usr/bin/env python3
"""Offline checks for hoisted Hydra opener regexes, short per-message Chimera
delegation requests, Chimera report-note fencing, and Codex ordinary-thread copy.

Compiles the real Hydra/Chimera prompt Swift sources directly with
`xcrun swiftc -swift-version 6 -parse-as-library` inside a temporary directory;
no App launch, network, Keychain, or user data is touched.
"""
from __future__ import annotations

import os
from pathlib import Path
import re
import subprocess
import sys
import tempfile

ROOT = Path(__file__).resolve().parents[1]

HYDRA_SOURCE = ROOT / "Tivano/Core/Models/Hydra.swift"
OTHER_SWIFT_SOURCES = (
    ROOT / "Tivano/Core/Models/Hydra2.swift",
    ROOT / "Tivano/Core/Models/HydraPrompts+V2.swift",
    ROOT / "Tivano/Core/Models/HydraFileClaims.swift",
    ROOT / "Tivano/Core/Models/HydraDelegationStream.swift",
    ROOT / "Tivano/Core/Models/Chimera.swift",
    ROOT / "Tivano/Core/Support/Coding.swift",
    ROOT / "Tivano/Core/Support/JSONValue.swift",
    ROOT / "Tivano/Core/Support/Formatting.swift",
    ROOT / "Tivano/Core/Support/PathIdentity.swift",
)
HYDRA_BUTTON_SOURCE = ROOT / "Tivano/App/Views/Chat/HydraButton.swift"
RUNTIME_SOURCE = ROOT / "Tivano/App/Runtime/ThreadRuntime.swift"
CODEX_SOURCE = ROOT / "Tivano/Services/Providers/CodexSession.swift"
MARKDOWN_PARSER_SOURCE = ROOT / "Tivano/UI/Markdown/MarkdownParser.swift"
MARKDOWN_VIEW_SOURCE = ROOT / "Tivano/UI/Markdown/MarkdownView.swift"
MESSAGE_TEXT_SOURCE = ROOT / "Tivano/UI/Markdown/MessageText.swift"

ALL_REQUIRED_FILES = (
    HYDRA_SOURCE,
    *OTHER_SWIFT_SOURCES,
    HYDRA_BUTTON_SOURCE,
    RUNTIME_SOURCE,
    CODEX_SOURCE,
    MARKDOWN_PARSER_SOURCE,
    MARKDOWN_VIEW_SOURCE,
    MESSAGE_TEXT_SOURCE,
)

HYDRA_TEST_ACCESSOR_SWIFT = r'''
extension HydraPrompts {
    static func testDelegationOpener(in text: String) -> Range<String.Index>? {
        delegationOpener(in: text)
    }
}
'''

SHIMS_SWIFT = r'''import Foundation

enum ProviderKind: String, Codable, Hashable, Sendable {
    case codex
    case claude
    case grok
    case pi
    case antigravity

    init?(storedValue raw: String) { self.init(rawValue: raw) }

    var displayName: String {
        switch self {
        case .codex: "Codex"
        case .claude: "Claude"
        case .grok: "Grok"
        case .pi: "Pi"
        case .antigravity: "Antigravity"
        }
    }

    static let retiredTivanoCodeDefaults: [String: String] = [:]

    static func migratedTivanoCodeModel(
        _ model: String?,
        fromRawProvider raw: String?,
        fillDefault: Bool
    ) -> String? {
        model
    }
}

enum DshAgentMode: String, Codable, Hashable, Sendable {
    case standard
}

struct BYOKModelRef: Hashable, Sendable {
    static func parse(_ raw: String) -> BYOKModelRef? { nil }
}

struct HydraMergeRecord: Codable, Hashable, Sendable {
    enum Outcome: String, Codable, Sendable { case merged, failed, stray, held, settled }
    var at: Date
    var outcome: Outcome
    var project: String?
    var label: String?
    var url: URL?
    var files: Int
    var detail: String?
    var retryable: Bool? = nil
}

enum TextCleanup {
    static func singleLine(_ text: String, limit: Int = 120) -> String { text }
}

extension String {
    var trimmed: String { trimmingCharacters(in: .whitespacesAndNewlines) }
    var nilIfEmpty: String? { isEmpty ? nil : self }
}
'''

CHECKS_MAIN_SWIFT = r'''import Foundation
import Darwin

struct CheckFailure: Error, CustomStringConvertible {
    let description: String
    init(_ message: String) { description = message }
}

func require(_ condition: @autoclosure () -> Bool, _ message: @autoclosure () -> String) throws {
    if !condition() { throw CheckFailure(message()) }
}

func testHydraDelegationRequests() throws {
    let expected: [(HydraTilt, String)] = [
        (
            .restrained,
            "[Hydra 2, restrained] Before you start, decide which parts go to heads: send heads only the parts that would crowd your context: audits, broad research, several parallel pieces. Every new-head entry needs \"files\" ([] for read-only).\n\n---\n\n"
        ),
        (
            .active,
            "[Hydra 2, proactive] Before you start, decide which parts go to heads: send heads any part you can brief that would take more than a few tool calls; keep short work and work you must judge while reading. Every new-head entry needs \"files\" ([] for read-only).\n\n---\n\n"
        ),
        (
            .aggressive,
            "[Hydra 2, aggressive] Before you start, decide which parts go to heads: send heads nearly everything you can brief; keep only quick answers, one-step edits and work you cannot brief. Every new-head entry needs \"files\" ([] for read-only).\n\n---\n\n"
        ),
    ]
    try require(HydraTilt.allCases.count == expected.count, "HydraTilt case count changed; update expected Hydra delegation requests")
    for (tilt, want) in expected {
        var launch = HydraLaunch(headsProvider: .codex)
        launch.tilt = tilt
        launch.isChimera = false
        let actual = HydraPrompts.v2DelegationRequest(launch)
        try require(
            actual == want,
            "Hydra v2DelegationRequest mismatch for \(tilt).\nExpected:\n\(want)\nActual:\n\(actual)"
        )
    }
    print("PASS Hydra v2DelegationRequest stays byte-identical across all tilts")
}

func testChimeraDelegationRequests() throws {
    let separator = "\n\n---\n\n"
    let expected: [(HydraTilt, String)] = [
        (
            .restrained,
            "[Chimera, restrained] Before you start, decide which parts go to heads: send heads only the parts that would crowd your context: audits, broad research, several parallel pieces. Every new entry needs \"role\" and \"files\" ([] for read-only).\n\n---\n\n"
        ),
        (
            .active,
            "[Chimera, proactive] Before you start, decide which parts go to heads: send heads any part you can brief that would take more than a few tool calls; keep short work and work you must judge while reading. Every new entry needs \"role\" and \"files\" ([] for read-only).\n\n---\n\n"
        ),
        (
            .aggressive,
            "[Chimera, aggressive] Before you start, decide which parts go to heads: send heads nearly everything you can brief; keep only quick answers, one-step edits and work you cannot brief. Every new entry needs \"role\" and \"files\" ([] for read-only).\n\n---\n\n"
        ),
    ]
    try require(HydraTilt.allCases.count == expected.count, "HydraTilt case count changed; update expected Chimera delegation requests")
    for (tilt, want) in expected {
        var launch = HydraLaunch(headsProvider: .codex)
        launch.tilt = tilt
        launch.isChimera = true
        launch.chimeraPresets = ["1. Scout: Fast codebase exploration, Haiku on Claude"]
        let actual = HydraPrompts.v2DelegationRequest(launch)
        let policy = ChimeraPrompts.policy(launch)

        try require(actual.hasPrefix("[Chimera, "), "Chimera v2DelegationRequest(\(tilt)) must start with [Chimera, ")
        try require(actual.hasSuffix(separator), "Chimera v2DelegationRequest(\(tilt)) must end with the standard separator")
        let body = String(actual.dropLast(separator.count))
        try require(!body.isEmpty && !body.contains("\n") && !body.contains("\r"), "Chimera v2DelegationRequest(\(tilt)) must be a single line before the separator")
        try require(!actual.contains(policy), "Chimera v2DelegationRequest(\(tilt)) must not repeat ChimeraPrompts.policy")
        try require(!actual.contains("This Chimera policy replaces"), "Chimera v2DelegationRequest(\(tilt)) must not contain Chimera policy footer")
        try require(!actual.contains("To delegate, end your reply"), "Chimera v2DelegationRequest(\(tilt)) must not contain delegation block instructions from policy")
        try require(!actual.contains("The user's sub-agent identities"), "Chimera v2DelegationRequest(\(tilt)) must not repeat Chimera preset list")
        try require(
            actual == want,
            "Chimera v2DelegationRequest mismatch for \(tilt).\nExpected:\n\(want)\nActual:\n\(actual)"
        )
    }
    print("PASS Chimera v2DelegationRequest is one line plus separator without policy text across all tilts")
}

func testReportNote() throws {
    let team = "Your heads on this request: Hank (done)."
    let merge = "Merge state: 1 file changed in this chat is not merged yet."

    let expectedDefault =
        "[Hydra] Your heads reported back below."
        + " Your heads on this request: Hank (done)."
        + " Merge state: 1 file changed in this chat is not merged yet."
        + " If the reports open up the next stage of the work, or a head failed, or a piece of the user's request is still undone, send heads out again for exactly that, with the same ```hydra block at the end of your reply; to rework the own part of a head of this request, prefer an entry with \"continue\": \"<head name>\" and the instruction in \"prompt\", which continues in its own session and copy."
        + " (2 rounds of heads remain for this request; plan to wrap up.)"
        + " (The last 2 rounds produced no file changes; one more round without file changes or lead edits/builds will close delegation for this request.)"
        + "\n\n---\n\n"

    let defaultNote = HydraPrompts.v2ReportNote(
        team: team,
        merge: merge,
        canDelegate: true,
        remainingRounds: 2,
        stalledByIdleRounds: false,
        nearIdleStall: true
    )
    try require(
        defaultNote == expectedDefault,
        "v2ReportNote default output changed.\nExpected:\n\(expectedDefault)\nActual:\n\(defaultNote)"
    )

    let expectedChimera = expectedDefault.replacingOccurrences(
        of: "with the same ```hydra block",
        with: "with the same ```chimera block"
    )
    let chimeraNote = HydraPrompts.v2ReportNote(
        team: team,
        merge: merge,
        canDelegate: true,
        remainingRounds: 2,
        stalledByIdleRounds: false,
        nearIdleStall: true,
        isChimera: true
    )
    try require(chimeraNote.contains("```chimera"), "v2ReportNote(isChimera: true) must name the ```chimera fence")
    try require(!chimeraNote.contains("```hydra"), "v2ReportNote(isChimera: true) must not name the ```hydra fence")
    try require(
        chimeraNote == expectedChimera,
        "v2ReportNote(isChimera: true) must change only the fence name.\nExpected:\n\(expectedChimera)\nActual:\n\(chimeraNote)"
    )

    let closedDefault = HydraPrompts.v2ReportNote(team: team, merge: nil, canDelegate: false, remainingRounds: 0, stalledByIdleRounds: true, nearIdleStall: false)
    let closedChimera = HydraPrompts.v2ReportNote(team: team, merge: nil, canDelegate: false, remainingRounds: 0, stalledByIdleRounds: true, nearIdleStall: false, isChimera: true)
    try require(closedChimera == closedDefault, "v2ReportNote(canDelegate: false) must stay unchanged when isChimera is true")

    print("PASS v2ReportNote keeps default text exact and switches only the fence name for Chimera")
}

func testReportMessageCompactStyle() throws {
    let reports = [
        HydraReport(
            headIndex: 0,
            task: "Update parser",
            origin: .delegated,
            status: .completed,
            stopReason: nil,
            text: "Updated the parser cleanly.",
            landing: nil,
            copyPath: nil,
            elapsed: 12,
            toolCalls: 3,
            provider: "Codex",
            notes: HydraReportNotes(deviations: nil, unfinished: nil, uncertain: nil),
            expectsNotes: true
        ),
        HydraReport(
            headIndex: 1,
            task: "Add checks",
            origin: .delegated,
            status: .completed,
            stopReason: nil,
            text: "Added regression checks.",
            landing: nil,
            copyPath: nil,
            elapsed: 8,
            toolCalls: 2,
            provider: "Codex",
            notes: HydraReportNotes(deviations: nil, unfinished: nil, uncertain: nil),
            expectsNotes: true
        ),
    ]

    let defaultMessage = HydraPrompts.v2ReportMessage(reports)
    let nonCompactMessage = HydraPrompts.v2ReportMessage(reports, compact: false)
    let compactMessage = HydraPrompts.v2ReportMessage(reports, compact: true)

    try require(
        defaultMessage == nonCompactMessage,
        "v2ReportMessage default (compact omitted) must equal compact: false"
    )
    try require(
        defaultMessage.contains(HydraPrompts.reportStyleRule),
        "v2ReportMessage default must include HydraPrompts.reportStyleRule"
    )
    try require(
        !defaultMessage.contains(HydraPrompts.compactReportStyleRule),
        "v2ReportMessage default must omit HydraPrompts.compactReportStyleRule"
    )
    try require(
        nonCompactMessage.contains(HydraPrompts.reportStyleRule),
        "v2ReportMessage(compact: false) must include HydraPrompts.reportStyleRule"
    )
    try require(
        !nonCompactMessage.contains(HydraPrompts.compactReportStyleRule),
        "v2ReportMessage(compact: false) must omit HydraPrompts.compactReportStyleRule"
    )

    try require(
        compactMessage.contains(HydraPrompts.compactReportStyleRule),
        "v2ReportMessage(compact: true) must include HydraPrompts.compactReportStyleRule"
    )
    try require(
        !compactMessage.contains(HydraPrompts.reportStyleRule),
        "v2ReportMessage(compact: true) must omit HydraPrompts.reportStyleRule"
    )
    try require(
        !compactMessage.contains("For each head, give one plain sentence")
            && !compactMessage.contains("a line or two per head"),
        "v2ReportMessage(compact: true) must not tell the lead to write one sentence per head"
    )

    let compactStillWorking = HydraPrompts.v2ReportMessage(reports, stillWorking: ["Ada"], compact: true)
    try require(
        compactStillWorking.contains(HydraPrompts.compactReportStyleRule)
            && !compactStillWorking.contains(HydraPrompts.reportStyleRule)
            && compactStillWorking.contains("Ada is still at work"),
        "v2ReportMessage(stillWorking:compact: true) must keep compactReportStyleRule alongside still-working notice"
    )

    print("PASS v2ReportMessage switches cleanly between reportStyleRule and compactReportStyleRule")
}

struct OpenerSample {
    let label: String
    let text: String
    let hydraMatch: (offset: Int, matched: String)?
    let chimeraMatch: (offset: Int, matched: String)?
}

func assertOpener(_ sample: OpenerSample, acceptsChimera: Bool, expected: (offset: Int, matched: String)?) throws {
    HydraPrompts.acceptsChimeraFence = acceptsChimera
    let mode = acceptsChimera ? "acceptsChimeraFence=true" : "acceptsChimeraFence=false"
    let opener = HydraPrompts.testDelegationOpener(in: sample.text)
    let hasOpener = HydraPrompts.hasDelegationOpener(in: sample.text[...])

    if let expected {
        guard let opener else {
            throw CheckFailure("\(sample.label) (\(mode)): expected delegationOpener match \(expected.matched.debugDescription), got nil")
        }
        let actualOffset = sample.text.distance(from: sample.text.startIndex, to: opener.lowerBound)
        let actualMatched = String(sample.text[opener])
        try require(
            actualOffset == expected.offset && actualMatched == expected.matched,
            "\(sample.label) (\(mode)): expected offset \(expected.offset) matched \(expected.matched.debugDescription), got offset \(actualOffset) matched \(actualMatched.debugDescription)"
        )
        try require(hasOpener, "\(sample.label) (\(mode)): expected hasDelegationOpener == true")
    } else {
        if let opener {
            throw CheckFailure("\(sample.label) (\(mode)): expected delegationOpener == nil, got \(String(sample.text[opener]).debugDescription)")
        }
        try require(!hasOpener, "\(sample.label) (\(mode)): expected hasDelegationOpener == false")
    }
}

func testDelegationOpenerMatching() throws {
    let original = HydraPrompts.acceptsChimeraFence
    defer { HydraPrompts.acceptsChimeraFence = original }

    let samples: [OpenerSample] = [
        OpenerSample(
            label: "hydra fence at line start",
            text: "```hydra\n[{\"task\":\"t\",\"prompt\":\"p\"}]\n```\n",
            hydraMatch: (0, "```hydra\n"),
            chimeraMatch: (0, "```hydra\n")
        ),
        OpenerSample(
            label: "case-insensitive hydra-sent fence with spaces",
            text: "```  HYDRA-sent \n[]\n",
            hydraMatch: (0, "```  HYDRA-sent \n"),
            chimeraMatch: (0, "```  HYDRA-sent \n")
        ),
        // Unchanged from the per-call literals: a String keeps "\r\n" as one Character, which
        // `\r?\n` does not match, so a CRLF-terminated fence was never an opener.
        OpenerSample(
            label: "hydra-sent fence ending in CRLF",
            text: "```  HYDRA-sent \r\n[]\r\n",
            hydraMatch: nil,
            chimeraMatch: nil
        ),
        OpenerSample(
            label: "chimera fence at line start",
            text: "```chimera\n[{\"role\":\"Scout\",\"task\":\"t\",\"prompt\":\"p\"}]\n```\n",
            hydraMatch: nil,
            chimeraMatch: (0, "```chimera\n")
        ),
        OpenerSample(
            label: "hydra fence at line start after prose",
            text: "Intro.\n```hydra\n[]\n```\n",
            hydraMatch: (7, "```hydra\n"),
            chimeraMatch: (7, "```hydra\n")
        ),
        OpenerSample(
            label: "chimera fence at line start after prose",
            text: "Intro.\n```chimera\n[]\n```\n",
            hydraMatch: nil,
            chimeraMatch: (7, "```chimera\n")
        ),
        OpenerSample(
            label: "indented hydra fence",
            text: "    ```hydra\n[]\n    ```\n",
            hydraMatch: nil,
            chimeraMatch: nil
        ),
        OpenerSample(
            label: "indented chimera fence",
            text: "\t```chimera\n[]\n",
            hydraMatch: nil,
            chimeraMatch: nil
        ),
        OpenerSample(
            label: "hydra fence inline inside prose",
            text: "Send heads with a ```hydra block at the end of your reply.\n",
            hydraMatch: nil,
            chimeraMatch: nil
        ),
        OpenerSample(
            label: "chimera fence inline inside prose",
            text: "Send heads with a ```chimera block at the end of your reply.\n",
            hydraMatch: nil,
            chimeraMatch: nil
        ),
        OpenerSample(
            label: "prose preceding non-line-start hydra opener at end of line",
            text: "Prefix text ```hydra\n[]\n```\n",
            hydraMatch: nil,
            chimeraMatch: nil
        ),
        OpenerSample(
            label: "no fence",
            text: "Here is a normal reply with no delegation block at all.\n",
            hydraMatch: nil,
            chimeraMatch: nil
        ),
    ]

    for sample in samples {
        try assertOpener(sample, acceptsChimera: false, expected: sample.hydraMatch)
        try assertOpener(sample, acceptsChimera: true, expected: sample.chimeraMatch)
    }

    print("PASS delegationOpener(in:) and hasDelegationOpener(in:) require line-start fences and match hoisted regexes")
}

func testDelegationBlockRemoval() throws {
    let original = HydraPrompts.acceptsChimeraFence
    defer { HydraPrompts.acceptsChimeraFence = original }
    HydraPrompts.acceptsChimeraFence = false

    // 1. Valid block followed by trailing prose and a fenced bash snippet:
    //    withoutDelegationBlock keeps both the paragraph and the snippet, and delegations(in:) parses the same.
    let trailingParagraph = "While that runs, you can inspect the workspace with:"
    let trailingBash = "```bash\ngit status --short\n```"
    let replyWithTrailing =
        "Sending a helper to check the config.\n\n"
        + "```hydra\n"
        + "[{\"task\":\"Inspect config\",\"prompt\":\"Read config.json and report.\",\"files\":[]}]\n"
        + "```\n\n"
        + trailingParagraph + "\n\n"
        + trailingBash + "\n"

    let trailingDelegations = HydraPrompts.delegations(in: replyWithTrailing)
    try require(
        trailingDelegations?.count == 1
            && trailingDelegations?[0].task == "Inspect config"
            && trailingDelegations?[0].prompt == "Read config.json and report."
            && trailingDelegations?[0].filesGiven == true
            && trailingDelegations?[0].files == [],
        "reply with trailing snippet must still parse the delegation: got \(String(describing: trailingDelegations))"
    )
    try require(
        HydraPrompts.hasDelegationBlock(in: replyWithTrailing),
        "hasDelegationBlock must be true for reply with trailing snippet"
    )
    let strippedTrailing = HydraPrompts.withoutDelegationBlock(replyWithTrailing)
    try require(
        strippedTrailing.contains("Sending a helper to check the config."),
        "withoutDelegationBlock must keep leading prose: \(strippedTrailing.debugDescription)"
    )
    try require(
        strippedTrailing.contains(trailingParagraph),
        "withoutDelegationBlock must keep trailing paragraph after delegation block: \(strippedTrailing.debugDescription)"
    )
    try require(
        strippedTrailing.contains(trailingBash),
        "withoutDelegationBlock must keep trailing bash fenced snippet after delegation block: \(strippedTrailing.debugDescription)"
    )
    try require(
        !strippedTrailing.contains("```hydra") && !strippedTrailing.contains("Inspect config"),
        "withoutDelegationBlock must remove the delegation block itself: \(strippedTrailing.debugDescription)"
    )

    // 2a. Prompt quoting a fenced snippet (escaped newlines in JSON) still parses and is removed whole.
    let quotedSnippetReply =
        "Sending a helper to update the snippet.\n\n"
        + "```hydra\n"
        + "[{\"task\":\"Update snippet\",\"prompt\":\"Replace:\\n```swift\\nlet x = 1\\n```\\nwith let x = 2.\",\"files\":[\"a.swift\"]}]\n"
        + "```\n"

    let quotedDelegations = HydraPrompts.delegations(in: quotedSnippetReply)
    try require(
        quotedDelegations?.count == 1
            && quotedDelegations?[0].task == "Update snippet"
            && quotedDelegations?[0].prompt == "Replace:\n```swift\nlet x = 1\n```\nwith let x = 2.",
        "prompt quoting a fenced snippet must still parse: got \(String(describing: quotedDelegations))"
    )
    let strippedQuoted = HydraPrompts.withoutDelegationBlock(quotedSnippetReply)
    try require(
        strippedQuoted == "Sending a helper to update the snippet.",
        "block whose prompt quotes a fenced snippet must be removed whole: got \(strippedQuoted.debugDescription)"
    )

    // 2b. Prompt quoting a fenced snippet with line-start fences (U+2028 line separator, valid in JSON)
    //     exercises multiple line-start fences inside the block; it still parses and is removed whole.
    let lineStartQuotedReply =
        "Sending a helper with a quoted block.\n\n"
        + "```hydra\n"
        + "[{\"task\":\"Quoted fences\",\"prompt\":\"Keep:\u{2028}```swift\u{2028}let a = 1\u{2028}```\",\"files\":[\"a.swift\"]}]\n"
        + "```\n"

    let lineStartQuotedDelegations = HydraPrompts.delegations(in: lineStartQuotedReply)
    try require(
        lineStartQuotedDelegations?.count == 1
            && lineStartQuotedDelegations?[0].task == "Quoted fences"
            && lineStartQuotedDelegations?[0].prompt == "Keep:\u{2028}```swift\u{2028}let a = 1\u{2028}```",
        "prompt with line-start fences inside JSON must still parse: got \(String(describing: lineStartQuotedDelegations))"
    )
    let strippedLineStartQuoted = HydraPrompts.withoutDelegationBlock(lineStartQuotedReply)
    try require(
        strippedLineStartQuoted == "Sending a helper with a quoted block.",
        "block with line-start fences inside prompt must be removed whole: got \(strippedLineStartQuoted.debugDescription)"
    )

    // 3. Valid block with no closing fence uses text.endIndex and is removed through the end.
    let unclosedValidReply =
        "Starting the helper now.\n\n"
        + "```hydra\n"
        + "[{\"task\":\"No closer\",\"prompt\":\"Do the work.\",\"files\":[\"a.swift\"]}]"

    let unclosedDelegations = HydraPrompts.delegations(in: unclosedValidReply)
    try require(
        unclosedDelegations?.count == 1 && unclosedDelegations?[0].task == "No closer",
        "unclosed valid block must still parse: got \(String(describing: unclosedDelegations))"
    )
    let strippedUnclosed = HydraPrompts.withoutDelegationBlock(unclosedValidReply)
    try require(
        strippedUnclosed == "Starting the helper now.",
        "unclosed valid block must be removed to text.endIndex: got \(strippedUnclosed.debugDescription)"
    )

    let fence = String(repeating: "`", count: 3)

    // 4. Unreadable block closed by a bare fence at depth 0 stops at its own closer,
    //    so trailing prose ('Between fences.') and the later bash snippet survive.
    let unreadableWithMultipleFences =
        "Before broken block.\n\n"
        + "\(fence)hydra\n"
        + "[{\"task\":\"Broken\", not valid json\n"
        + "\(fence)\n\n"
        + "Between fences.\n\n"
        + "\(fence)bash\n"
        + "echo ignored\n"
        + "\(fence)\n\n"
        + "After last fence.\n"

    try require(
        HydraPrompts.hasDelegationBlock(in: unreadableWithMultipleFences),
        "hasDelegationBlock must be true for unreadable block"
    )
    try require(
        HydraPrompts.delegations(in: unreadableWithMultipleFences) == nil,
        "unreadable block must return nil from delegations(in:)"
    )
    let strippedUnreadable = HydraPrompts.withoutDelegationBlock(unreadableWithMultipleFences)
    let expectedStrippedUnreadable =
        "Before broken block.\n\n\n\n"
        + "Between fences.\n\n"
        + "\(fence)bash\n"
        + "echo ignored\n"
        + "\(fence)\n\n"
        + "After last fence."
    try require(
        strippedUnreadable == expectedStrippedUnreadable,
        "unreadable block must end at its own bare closer so trailing text and bash snippet survive: got \(strippedUnreadable.debugDescription)"
    )

    // 4a. Unreadable block whose body quotes a snippet fenced with an info string (swift)
    //     before the block's own bare closer, followed by prose: only the block goes and
    //     the prose survives.
    let unreadableWithQuotedSnippet =
        "Before broken quoted block.\n\n"
        + "\(fence)hydra\n"
        + "[{\"task\":\"Broken\", \"prompt\":\"Example:\n"
        + "\(fence)swift\n"
        + "let x = 1\n"
        + "\(fence)\n"
        + "still broken json\n"
        + "\(fence)\n\n"
        + "Prose after broken quoted block.\n"

    try require(
        HydraPrompts.hasDelegationBlock(in: unreadableWithQuotedSnippet),
        "hasDelegationBlock must be true for unreadable block with quoted snippet"
    )
    try require(
        HydraPrompts.delegations(in: unreadableWithQuotedSnippet) == nil,
        "unreadable block with quoted snippet must return nil from delegations(in:)"
    )
    let strippedUnreadableQuoted = HydraPrompts.withoutDelegationBlock(unreadableWithQuotedSnippet)
    try require(
        strippedUnreadableQuoted == "Before broken quoted block.\n\n\n\nProse after broken quoted block.",
        "unreadable block quoting a swift snippet must remove the whole block and keep trailing prose: got \(strippedUnreadableQuoted.debugDescription)"
    )

    // 4b. Unreadable block that is never closed, with an info-string fenced snippet later:
    //     removed to the end of the text (documented fallback behavior).
    let unclosedUnreadableWithLaterSnippet =
        "Before unclosed broken block.\n\n"
        + "\(fence)hydra\n"
        + "[{\"task\":\"Unclosed\", not valid json\n\n"
        + "Later note.\n\n"
        + "\(fence)bash\n"
        + "echo hi\n"
        + "\(fence)\n\n"
        + "After later snippet.\n"

    try require(
        HydraPrompts.hasDelegationBlock(in: unclosedUnreadableWithLaterSnippet),
        "hasDelegationBlock must be true for unclosed unreadable block with later snippet"
    )
    try require(
        HydraPrompts.delegations(in: unclosedUnreadableWithLaterSnippet) == nil,
        "unclosed unreadable block with later snippet must return nil from delegations(in:)"
    )
    try require(
        HydraPrompts.delegationBlockRange(in: unclosedUnreadableWithLaterSnippet)?.upperBound == unclosedUnreadableWithLaterSnippet.endIndex,
        "unclosed unreadable block with later snippet must extend to text.endIndex"
    )
    let strippedUnclosedWithLaterSnippet = HydraPrompts.withoutDelegationBlock(unclosedUnreadableWithLaterSnippet)
    try require(
        strippedUnclosedWithLaterSnippet == "Before unclosed broken block.",
        "unclosed unreadable block with later snippet must be removed to text.endIndex: got \(strippedUnclosedWithLaterSnippet.debugDescription)"
    )

    // 4c. Readable block followed by a bare-fenced snippet: parsed end is unchanged,
    //     so the bare-fenced snippet survives.
    let trailingBareSnippet = "\(fence)\nplain text snippet\n\(fence)"
    let readableWithTrailingBareSnippet =
        "Sending a helper.\n\n"
        + "\(fence)hydra\n"
        + "[{\"task\":\"Check files\",\"prompt\":\"Inspect the repo.\",\"files\":[]}]\n"
        + "\(fence)\n\n"
        + trailingBareSnippet + "\n"

    let bareTrailingDelegations = HydraPrompts.delegations(in: readableWithTrailingBareSnippet)
    try require(
        bareTrailingDelegations?.count == 1
            && bareTrailingDelegations?[0].task == "Check files"
            && bareTrailingDelegations?[0].prompt == "Inspect the repo."
            && bareTrailingDelegations?[0].filesGiven == true
            && bareTrailingDelegations?[0].files == [],
        "readable block followed by bare-fenced snippet must still parse: got \(String(describing: bareTrailingDelegations))"
    )
    let strippedReadableBareTrailing = HydraPrompts.withoutDelegationBlock(readableWithTrailingBareSnippet)
    try require(
        strippedReadableBareTrailing == "Sending a helper.\n\n\n\n\(trailingBareSnippet)",
        "readable block followed by bare-fenced snippet must keep the bare-fenced snippet: got \(strippedReadableBareTrailing.debugDescription)"
    )

    let unreadableNoCloser =
        "Before truncated block.\n\n"
        + "```hydra\n"
        + "[{\"task\":\"Truncated"

    try require(
        HydraPrompts.hasDelegationBlock(in: unreadableNoCloser),
        "hasDelegationBlock must be true for unclosed unreadable block"
    )
    try require(
        HydraPrompts.delegations(in: unreadableNoCloser) == nil,
        "unclosed unreadable block must return nil from delegations(in:)"
    )
    let strippedUnreadableNoCloser = HydraPrompts.withoutDelegationBlock(unreadableNoCloser)
    try require(
        strippedUnreadableNoCloser == "Before truncated block.",
        "unclosed unreadable block must be removed to text.endIndex: got \(strippedUnreadableNoCloser.debugDescription)"
    )

    try require(
        !HydraPrompts.hasDelegationBlock(in: "Plain reply with ```bash\necho hi\n```"),
        "hasDelegationBlock must be false when no delegation opener is present"
    )

    print("PASS delegation block removal keeps trailing text/snippets and preserves quoted-snippet and unreadable fallbacks")
}

func testMultiBlockAndDirtyFenceDelegationHardening() throws {
    let original = HydraPrompts.acceptsChimeraFence
    defer { HydraPrompts.acceptsChimeraFence = original }

    let fence = String(repeating: "`", count: 3)

    // 1a. Multiple chimera blocks in one reply (acceptsChimeraFence = true):
    //     delegations(in:) picks the LAST valid block, withoutDelegationBlock strips ALL blocks,
    //     and markingDelegationBlockSent / markingDelegationBlockLeaving rewrite every opener cleanly.
    HydraPrompts.acceptsChimeraFence = true
    let multiChimeraReply =
        "Initial plan.\n\n"
        + "\(fence)chimera\n"
        + "[{\"role\":\"Scout\",\"task\":\"Draft check\",\"prompt\":\"Check old file.\",\"files\":[]}]\n"
        + "\(fence)\n\n"
        + "Wait, let me correct the file ownership and dispatch again.\n\n"
        + "\(fence)chimera\n"
        + "[{\"role\":\"Builder\",\"task\":\"Final patch\",\"prompt\":\"Edit Hydra.swift cleanly.\",\"files\":[\"Tivano/Core/Models/Hydra.swift\"]}]\n"
        + "\(fence)\n"

    try require(
        HydraPrompts.hasDelegationBlock(in: multiChimeraReply),
        "hasDelegationBlock must be true for multi-block chimera reply when acceptsChimeraFence=true"
    )
    let multiChimeraDelegations = HydraPrompts.delegations(in: multiChimeraReply)
    try require(
        multiChimeraDelegations?.count == 1
            && multiChimeraDelegations?[0].role == "Builder"
            && multiChimeraDelegations?[0].task == "Final patch"
            && multiChimeraDelegations?[0].prompt == "Edit Hydra.swift cleanly."
            && multiChimeraDelegations?[0].filesGiven == true
            && multiChimeraDelegations?[0].files == ["Tivano/Core/Models/Hydra.swift"],
        "delegations(in:) must return the LAST valid chimera block: got \(String(describing: multiChimeraDelegations))"
    )
    let strippedMultiChimera = HydraPrompts.withoutDelegationBlock(multiChimeraReply)
    try require(
        strippedMultiChimera.contains("Initial plan.")
            && strippedMultiChimera.contains("Wait, let me correct the file ownership and dispatch again."),
        "withoutDelegationBlock must preserve prose around multiple chimera blocks: got \(strippedMultiChimera.debugDescription)"
    )
    try require(
        !strippedMultiChimera.contains(fence)
            && !strippedMultiChimera.contains("chimera")
            && !strippedMultiChimera.contains("hydra")
            && !strippedMultiChimera.contains("Draft check")
            && !strippedMultiChimera.contains("Final patch")
            && !strippedMultiChimera.contains("\"prompt\""),
        "withoutDelegationBlock must strip all chimera blocks leaving no raw JSON or fences: got \(strippedMultiChimera.debugDescription)"
    )
    try require(
        !HydraPrompts.hasDelegationBlock(in: strippedMultiChimera),
        "stripped multi-block chimera reply must no longer have a delegation block"
    )

    try require(
        !HydraPrompts.hasSentDelegationBlock(in: multiChimeraReply)
            && !HydraPrompts.hasLeavingDelegationBlock(in: multiChimeraReply),
        "unsent multi-block chimera reply must not report sent or leaving state"
    )
    try require(
        HydraPrompts.markingDelegationBlockLeaving(multiChimeraReply) == multiChimeraReply,
        "markingDelegationBlockLeaving must leave unsent multi-block reply unchanged"
    )
    let sentMultiChimera = HydraPrompts.markingDelegationBlockSent(multiChimeraReply)
    try require(
        HydraPrompts.hasSentDelegationBlock(in: sentMultiChimera)
            && !HydraPrompts.hasLeavingDelegationBlock(in: sentMultiChimera)
            && !sentMultiChimera.contains("\(fence)chimera")
            && sentMultiChimera.components(separatedBy: "\(fence)hydra-sent\n").count - 1 == 2,
        "markingDelegationBlockSent must rewrite all chimera openers to hydra-sent: got \(sentMultiChimera.debugDescription)"
    )
    try require(
        HydraPrompts.markingDelegationBlockSent(sentMultiChimera) == sentMultiChimera,
        "markingDelegationBlockSent must be idempotent across multiple openers"
    )
    let leavingMultiChimera = HydraPrompts.markingDelegationBlockLeaving(sentMultiChimera)
    try require(
        HydraPrompts.hasLeavingDelegationBlock(in: leavingMultiChimera)
            && HydraPrompts.hasSentDelegationBlock(in: leavingMultiChimera)
            && !leavingMultiChimera.contains("\(fence)hydra-sent")
            && !leavingMultiChimera.contains("\(fence)chimera")
            && leavingMultiChimera.components(separatedBy: "\(fence)hydra-leaving\n").count - 1 == 2,
        "markingDelegationBlockLeaving must rewrite all sent openers to hydra-leaving: got \(leavingMultiChimera.debugDescription)"
    )
    try require(
        HydraPrompts.markingDelegationBlockLeaving(leavingMultiChimera) == leavingMultiChimera,
        "markingDelegationBlockLeaving must be idempotent across multiple openers"
    )
    try require(
        HydraPrompts.withoutDelegationBlock(leavingMultiChimera) == strippedMultiChimera,
        "withoutDelegationBlock must strip all leaving blocks cleanly"
    )

    // 1b. Multiple hydra blocks in one reply (acceptsChimeraFence = false), and chimera blocks ignored when off.
    HydraPrompts.acceptsChimeraFence = false
    try require(
        !HydraPrompts.hasDelegationBlock(in: multiChimeraReply)
            && HydraPrompts.delegations(in: multiChimeraReply) == nil
            && HydraPrompts.withoutDelegationBlock(multiChimeraReply) == multiChimeraReply.trimmed,
        "chimera multi-block reply must be ignored when acceptsChimeraFence=false"
    )

    let multiHydraReply =
        "First draft.\n\n"
        + "\(fence)hydra\n"
        + "[{\"task\":\"Draft head\",\"prompt\":\"Read A.swift\",\"files\":[]}]\n"
        + "\(fence)\n\n"
        + "Actually send the revised brief instead.\n\n"
        + "\(fence)hydra\n"
        + "[{\"task\":\"Revised head\",\"prompt\":\"Edit B.swift\",\"files\":[\"B.swift\"]}]\n"
        + "\(fence)\n"

    let multiHydraDelegations = HydraPrompts.delegations(in: multiHydraReply)
    try require(
        multiHydraDelegations?.count == 1
            && multiHydraDelegations?[0].task == "Revised head"
            && multiHydraDelegations?[0].prompt == "Edit B.swift"
            && multiHydraDelegations?[0].files == ["B.swift"],
        "delegations(in:) must return the LAST valid hydra block when acceptsChimeraFence=false: got \(String(describing: multiHydraDelegations))"
    )
    let strippedMultiHydra = HydraPrompts.withoutDelegationBlock(multiHydraReply)
    try require(
        strippedMultiHydra.contains("First draft.")
            && strippedMultiHydra.contains("Actually send the revised brief instead.")
            && !strippedMultiHydra.contains(fence)
            && !strippedMultiHydra.contains("Draft head")
            && !strippedMultiHydra.contains("Revised head"),
        "withoutDelegationBlock must strip all hydra blocks cleanly: got \(strippedMultiHydra.debugDescription)"
    )
    let sentMultiHydra = HydraPrompts.markingDelegationBlockSent(multiHydraReply)
    try require(
        sentMultiHydra.components(separatedBy: "\(fence)hydra-sent\n").count - 1 == 2
            && !sentMultiHydra.contains("\(fence)hydra\n"),
        "markingDelegationBlockSent must rewrite all hydra openers when acceptsChimeraFence=false: got \(sentMultiHydra.debugDescription)"
    )
    let leavingMultiHydra = HydraPrompts.markingDelegationBlockLeaving(sentMultiHydra)
    try require(
        leavingMultiHydra.components(separatedBy: "\(fence)hydra-leaving\n").count - 1 == 2
            && !leavingMultiHydra.contains("\(fence)hydra-sent\n"),
        "markingDelegationBlockLeaving must rewrite all sent hydra openers when acceptsChimeraFence=false: got \(leavingMultiHydra.debugDescription)"
    )

    // 2a. Dirty closing fence line followed immediately by an orphan bare fence line (acceptsChimeraFence = true):
    //     trailing CJK/ASCII text on the closing fence line, a single newline, and a bare ``` line,
    //     followed by prose and a second valid chimera block.
    HydraPrompts.acceptsChimeraFence = true
    let dirtyClosingChimeraReply =
        "先派发第一版任务。\n\n"
        + "\(fence)chimera\n"
        + "[{\"role\":\"Scout\",\"task\":\"Draft audit\",\"prompt\":\"Read old paths.\",\"files\":[]}]\n"
        + "\(fence)oops 先等等，重新确认一下文件范围\n"
        + "\(fence)\n\n"
        + "已修正分工，按下面的任务执行：\n\n"
        + "\(fence)chimera\n"
        + "[{\"role\":\"Builder\",\"task\":\"Final audit\",\"prompt\":\"Update the parser.\",\"files\":[\"Tivano/Core/Models/Hydra.swift\"]}]\n"
        + "\(fence)\n"

    let dirtyChimeraDelegations = HydraPrompts.delegations(in: dirtyClosingChimeraReply)
    try require(
        dirtyChimeraDelegations?.count == 1
            && dirtyChimeraDelegations?[0].role == "Builder"
            && dirtyChimeraDelegations?[0].task == "Final audit"
            && dirtyChimeraDelegations?[0].prompt == "Update the parser."
            && dirtyChimeraDelegations?[0].files == ["Tivano/Core/Models/Hydra.swift"],
        "delegations(in:) must parse the final valid chimera block after a dirty closer + orphan bare fence: got \(String(describing: dirtyChimeraDelegations))"
    )
    let strippedDirtyChimera = HydraPrompts.withoutDelegationBlock(dirtyClosingChimeraReply)
    try require(
        strippedDirtyChimera.contains("先派发第一版任务。")
            && strippedDirtyChimera.contains("已修正分工，按下面的任务执行："),
        "withoutDelegationBlock must preserve surrounding prose on dirty closing fence reply: got \(strippedDirtyChimera.debugDescription)"
    )
    try require(
        !strippedDirtyChimera.contains(fence)
            && !strippedDirtyChimera.contains("oops")
            && !strippedDirtyChimera.contains("先等等")
            && !strippedDirtyChimera.contains("Draft audit")
            && !strippedDirtyChimera.contains("Final audit")
            && !strippedDirtyChimera.contains("chimera"),
        "withoutDelegationBlock must strip both blocks, dirty tail, and immediately following orphan bare fence: got \(strippedDirtyChimera.debugDescription)"
    )

    // 2b. Dirty closing fence + padded orphan bare fence with hydra blocks (acceptsChimeraFence = false).
    HydraPrompts.acceptsChimeraFence = false
    let dirtyClosingHydraReply =
        "Starting first try.\n\n"
        + "\(fence)hydra\n"
        + "[{\"task\":\"Stale pass\",\"prompt\":\"Check stale file.\",\"files\":[]}]\n"
        + "\(fence)wait, let me revise that\n"
        + "  \(fence)  \n\n"
        + "Dispatching corrected pass now.\n\n"
        + "\(fence)hydra\n"
        + "[{\"task\":\"Clean pass\",\"prompt\":\"Apply final change.\",\"files\":[\"Clean.swift\"]}]\n"
        + "\(fence)\n"

    let dirtyHydraDelegations = HydraPrompts.delegations(in: dirtyClosingHydraReply)
    try require(
        dirtyHydraDelegations?.count == 1
            && dirtyHydraDelegations?[0].task == "Clean pass"
            && dirtyHydraDelegations?[0].files == ["Clean.swift"],
        "delegations(in:) must parse final valid hydra block after dirty closer + orphan fence: got \(String(describing: dirtyHydraDelegations))"
    )
    let strippedDirtyHydra = HydraPrompts.withoutDelegationBlock(dirtyClosingHydraReply)
    try require(
        strippedDirtyHydra.contains("Starting first try.")
            && strippedDirtyHydra.contains("Dispatching corrected pass now.")
            && !strippedDirtyHydra.contains(fence)
            && !strippedDirtyHydra.contains("wait, let me revise that")
            && !strippedDirtyHydra.contains("Stale pass")
            && !strippedDirtyHydra.contains("Clean pass"),
        "withoutDelegationBlock must strip dirty closer tail and padded orphan bare fence for hydra: got \(strippedDirtyHydra.debugDescription)"
    )

    // 3. Inline non-line-start opener mention is ignored across all delegation helpers
    //    (both chimera with acceptsChimeraFence=true and hydra with acceptsChimeraFence=false).
    HydraPrompts.acceptsChimeraFence = true
    let inlineChimeraMention =
        "To delegate, end your reply with \(fence)chimera\n"
        + "[{\"role\":\"Scout\",\"task\":\"Not a block\",\"prompt\":\"Example only.\",\"files\":[]}]\n"
        + "\(fence)\n"
    let inlineChimeraSliceStart = inlineChimeraMention.range(of: "\(fence)chimera")!.lowerBound
    try require(
        !HydraPrompts.hasDelegationBlock(in: inlineChimeraMention),
        "hasDelegationBlock must ignore inline non-line-start ```chimera mention"
    )
    try require(
        !HydraPrompts.hasDelegationOpener(in: inlineChimeraMention[...])
            && !HydraPrompts.hasDelegationOpener(in: inlineChimeraMention[inlineChimeraSliceStart...]),
        "hasDelegationOpener must ignore inline non-line-start ```chimera mention (whole text and mid-line slice)"
    )
    try require(
        HydraPrompts.delegations(in: inlineChimeraMention) == nil,
        "delegations(in:) must ignore inline non-line-start ```chimera mention"
    )
    try require(
        HydraPrompts.withoutDelegationBlock(inlineChimeraMention) == inlineChimeraMention.trimmed,
        "withoutDelegationBlock must leave inline non-line-start ```chimera mention intact"
    )
    try require(
        HydraPrompts.markingDelegationBlockSent(inlineChimeraMention) == inlineChimeraMention,
        "markingDelegationBlockSent must ignore inline non-line-start ```chimera mention"
    )

    HydraPrompts.acceptsChimeraFence = false
    let inlineHydraMention =
        "Do not emit an inline \(fence)hydra\n"
        + "[{\"task\":\"Not a block\",\"prompt\":\"Example only.\",\"files\":[]}]\n"
        + "\(fence)\n"
    let inlineHydraSliceStart = inlineHydraMention.range(of: "\(fence)hydra")!.lowerBound
    try require(
        !HydraPrompts.hasDelegationBlock(in: inlineHydraMention)
            && !HydraPrompts.hasDelegationOpener(in: inlineHydraMention[...])
            && !HydraPrompts.hasDelegationOpener(in: inlineHydraMention[inlineHydraSliceStart...])
            && HydraPrompts.delegations(in: inlineHydraMention) == nil
            && HydraPrompts.withoutDelegationBlock(inlineHydraMention) == inlineHydraMention.trimmed,
        "inline non-line-start ```hydra mention must be ignored across all delegation helpers"
    )

    // 4. Unreadable earlier delegation block before a later valid delegation block:
    //    delegations(in:) parses the later valid block, and withoutDelegationBlock strips both
    //    while preserving prose between them.
    HydraPrompts.acceptsChimeraFence = true
    let unreadableBeforeValidChimera =
        "Opening note.\n\n"
        + "\(fence)chimera\n"
        + "[{\"role\":\"Scout\",\"task\":\"Broken draft\", invalid json\n"
        + "\(fence)\n\n"
        + "Middle prose that must survive.\n\n"
        + "\(fence)chimera\n"
        + "[{\"role\":\"Builder\",\"task\":\"Valid follow-up\",\"prompt\":\"Complete the fix.\",\"files\":[\"Hydra.swift\"]}]\n"
        + "\(fence)\n"

    let recoveredChimera = HydraPrompts.delegations(in: unreadableBeforeValidChimera)
    try require(
        recoveredChimera?.count == 1
            && recoveredChimera?[0].role == "Builder"
            && recoveredChimera?[0].task == "Valid follow-up"
            && recoveredChimera?[0].prompt == "Complete the fix."
            && recoveredChimera?[0].files == ["Hydra.swift"],
        "delegations(in:) must parse later valid chimera block after unreadable earlier block: got \(String(describing: recoveredChimera))"
    )
    let strippedRecoveredChimera = HydraPrompts.withoutDelegationBlock(unreadableBeforeValidChimera)
    try require(
        strippedRecoveredChimera.contains("Opening note.")
            && strippedRecoveredChimera.contains("Middle prose that must survive.")
            && !strippedRecoveredChimera.contains(fence)
            && !strippedRecoveredChimera.contains("Broken draft")
            && !strippedRecoveredChimera.contains("Valid follow-up")
            && !strippedRecoveredChimera.contains("chimera"),
        "withoutDelegationBlock must strip unreadable + valid chimera blocks while preserving prose between them: got \(strippedRecoveredChimera.debugDescription)"
    )

    HydraPrompts.acceptsChimeraFence = false
    let unreadableBeforeValidHydra =
        "Lead start.\n\n"
        + "\(fence)hydra\n"
        + "[{\"task\":\"Broken hydra\", not json\n"
        + "\(fence)\n\n"
        + "Between broken and valid hydra blocks.\n\n"
        + "\(fence)hydra\n"
        + "[{\"task\":\"Valid hydra\",\"prompt\":\"Finish the change.\",\"files\":[\"b.swift\"]}]\n"
        + "\(fence)\n"

    let recoveredHydra = HydraPrompts.delegations(in: unreadableBeforeValidHydra)
    try require(
        recoveredHydra?.count == 1
            && recoveredHydra?[0].task == "Valid hydra"
            && recoveredHydra?[0].prompt == "Finish the change."
            && recoveredHydra?[0].files == ["b.swift"],
        "delegations(in:) must parse later valid hydra block after unreadable earlier block: got \(String(describing: recoveredHydra))"
    )
    let strippedRecoveredHydra = HydraPrompts.withoutDelegationBlock(unreadableBeforeValidHydra)
    try require(
        strippedRecoveredHydra.contains("Lead start.")
            && strippedRecoveredHydra.contains("Between broken and valid hydra blocks.")
            && !strippedRecoveredHydra.contains(fence)
            && !strippedRecoveredHydra.contains("Broken hydra")
            && !strippedRecoveredHydra.contains("Valid hydra"),
        "withoutDelegationBlock must strip unreadable + valid hydra blocks while preserving prose between them: got \(strippedRecoveredHydra.debugDescription)"
    )

    // Unclosed unreadable earlier block still capped before the later valid block.
    let unclosedUnreadableBeforeValidHydra =
        "Before broken.\n\n"
        + "\(fence)hydra\n"
        + "[{\"task\":\"Truncated draft\", broken\n\n"
        + "\(fence)hydra\n"
        + "[{\"task\":\"Recovered head\",\"prompt\":\"Do the real work.\",\"files\":[\"a.swift\"]}]\n"
        + "\(fence)\n"

    let recoveredAfterUnclosed = HydraPrompts.delegations(in: unclosedUnreadableBeforeValidHydra)
    try require(
        recoveredAfterUnclosed?.count == 1
            && recoveredAfterUnclosed?[0].task == "Recovered head"
            && recoveredAfterUnclosed?[0].files == ["a.swift"],
        "delegations(in:) must still parse later valid block after unclosed unreadable earlier block: got \(String(describing: recoveredAfterUnclosed))"
    )
    let strippedAfterUnclosed = HydraPrompts.withoutDelegationBlock(unclosedUnreadableBeforeValidHydra)
    try require(
        strippedAfterUnclosed == "Before broken.",
        "withoutDelegationBlock must strip unclosed unreadable block and following valid block cleanly: got \(strippedAfterUnclosed.debugDescription)"
    )

    // 5. Valid earlier delegation block followed by a malformed final delegation block:
    //    must return nil (error) instead of falling back to the obsolete earlier block.
    HydraPrompts.acceptsChimeraFence = true
    let validThenMalformedChimera =
        "Draft plan.\n\n"
        + "\(fence)chimera\n"
        + "[{\"role\":\"Scout\",\"task\":\"Obsolete task\",\"prompt\":\"Old work.\",\"files\":[]}]\n"
        + "\(fence)\n\n"
        + "Wait, let me redo that with different tasks:\n\n"
        + "\(fence)chimera\n"
        + "[{\"role\":\"Builder\",\"task\":\"Broken corrected block\", invalid json\n"
        + "\(fence)\n"

    try require(
        HydraPrompts.hasDelegationBlock(in: validThenMalformedChimera),
        "hasDelegationBlock must be true when final delegation block is malformed"
    )
    try require(
        HydraPrompts.delegations(in: validThenMalformedChimera) == nil,
        "delegations(in:) must NOT fall back to an earlier valid block when the final block is malformed"
    )
    let strippedValidThenMalformed = HydraPrompts.withoutDelegationBlock(validThenMalformedChimera)
    try require(
        !strippedValidThenMalformed.contains("Obsolete task")
            && !strippedValidThenMalformed.contains("Broken corrected block")
            && strippedValidThenMalformed.contains("Draft plan."),
        "withoutDelegationBlock must still strip both blocks when final block is malformed: got \(strippedValidThenMalformed.debugDescription)"
    )

    // 6. A hydra/chimera example nested inside an ordinary fenced code block (4-backtick,
    //    tilde, or 3-backtick markdown fence) must be ignored as a delegation opener and
    //    must not replace a real earlier delegation or get stripped.
    let fourTicks = String(repeating: "`", count: 4)
    let tildes = String(repeating: "~", count: 3)
    for (label, openOuter, closeOuter) in [
        ("four-backtick markdown fence", "\(fourTicks)markdown", fourTicks),
        ("tilde markdown fence", "\(tildes)markdown", tildes),
    ] {
        HydraPrompts.acceptsChimeraFence = true
        let realFollowedByExample =
            "Sending a real scout.\n\n"
            + "\(fence)chimera\n"
            + "[{\"role\":\"Scout\",\"task\":\"Real task\",\"prompt\":\"Inspect repo.\",\"files\":[]}]\n"
            + "\(fence)\n\n"
            + "Syntax example:\n\n"
            + "\(openOuter)\n"
            + "\(fence)chimera\n"
            + "[{\"role\":\"Builder\",\"task\":\"Example task\",\"prompt\":\"Never dispatch.\",\"files\":[]}]\n"
            + "\(fence)\n"
            + "\(closeOuter)\n"

        let chosen = HydraPrompts.delegations(in: realFollowedByExample)
        try require(
            chosen?.count == 1 && chosen?[0].task == "Real task",
            "\(label): nested example must not replace real delegation; got \(String(describing: chosen))"
        )
        let strippedExampleReply = HydraPrompts.withoutDelegationBlock(realFollowedByExample)
        try require(
            !strippedExampleReply.contains("Real task")
                && strippedExampleReply.contains("Example task")
                && strippedExampleReply.contains(openOuter),
            "\(label): withoutDelegationBlock must remove only the real delegation and keep fenced example: got \(strippedExampleReply.debugDescription)"
        )

        let exampleOnly =
            "Here is the format:\n\n"
            + "\(openOuter)\n"
            + "\(fence)hydra\n"
            + "[{\"task\":\"Doc example\",\"prompt\":\"Never run.\",\"files\":[]}]\n"
            + "\(fence)\n"
            + "\(closeOuter)\n"
        try require(
            !HydraPrompts.hasDelegationBlock(in: exampleOnly)
                && !HydraPrompts.hasDelegationOpener(in: exampleOnly[...])
                && HydraPrompts.delegations(in: exampleOnly) == nil
                && HydraPrompts.withoutDelegationBlock(exampleOnly) == exampleOnly.trimmed,
            "\(label): nested example alone must not trigger delegation detection or stripping"
        )
    }

    HydraPrompts.acceptsChimeraFence = false
    let threeTickNested =
        "Doc snippet:\n\n"
        + "\(fence)markdown\n"
        + "\(fence)hydra\n"
        + "[{\"task\":\"Nested in 3-tick\",\"prompt\":\"Ignore.\",\"files\":[]}]\n"
        + "\(fence)\n"
    try require(
        !HydraPrompts.hasDelegationBlock(in: threeTickNested)
            && !HydraPrompts.hasDelegationOpener(in: threeTickNested[...])
            && HydraPrompts.delegations(in: threeTickNested) == nil,
        "3-backtick markdown fence containing a hydra line must not count as a delegation opener"
    )

    print("PASS multi-block, dirty-closing-fence, inline-mention, malformed-final, and fenced-example delegation hardening checks")
}

@MainActor
func testMarkdownDelegationRoutingAndClipboard() throws {
    for active in ["hydra", "chimera"] {
        try require(MarkdownView.isDelegationInfo(active), "isDelegationInfo must accept \(active)")
        try require(!MarkdownView.isSentDelegationInfo(active), "isSentDelegationInfo must be false while \(active) is streaming")
        try require(!MarkdownView.isLeavingDelegationInfo(active), "isLeavingDelegationInfo must be false for \(active)")
    }
    for sent in ["hydra-sent", "chimera-sent"] {
        try require(MarkdownView.isDelegationInfo(sent), "isDelegationInfo must accept \(sent)")
        try require(MarkdownView.isSentDelegationInfo(sent), "isSentDelegationInfo must be true for \(sent)")
        try require(!MarkdownView.isLeavingDelegationInfo(sent), "isLeavingDelegationInfo must be false for \(sent)")
    }
    for leaving in ["hydra-leaving", "chimera-leaving"] {
        try require(MarkdownView.isDelegationInfo(leaving), "isDelegationInfo must accept \(leaving)")
        try require(MarkdownView.isSentDelegationInfo(leaving), "isSentDelegationInfo must be true for \(leaving)")
        try require(MarkdownView.isLeavingDelegationInfo(leaving), "isLeavingDelegationInfo must be true for \(leaving)")
    }
    for nonDelegation in ["", "json", "swift", "chimera-roles", "hydra2", "chimeras"] {
        try require(!MarkdownView.isDelegationInfo(nonDelegation), "isDelegationInfo must reject \(nonDelegation.debugDescription)")
        try require(!MarkdownView.isSentDelegationInfo(nonDelegation), "isSentDelegationInfo must reject \(nonDelegation.debugDescription)")
        try require(!MarkdownView.isLeavingDelegationInfo(nonDelegation), "isLeavingDelegationInfo must reject \(nonDelegation.debugDescription)")
    }
    try require(MarkdownView.isDelegationFence(info: "chimera", fence: "```"), "triple-backtick chimera must match isDelegationFence")
    try require(MarkdownView.isDelegationFence(info: "hydra", fence: "```"), "triple-backtick hydra must match isDelegationFence")
    try require(!MarkdownView.isDelegationFence(info: "chimera", fence: "~~~"), "tilde chimera example must not match isDelegationFence")
    try require(!MarkdownView.isDelegationFence(info: "hydra", fence: "~~~"), "tilde hydra example must not match isDelegationFence")
    try require(!MarkdownView.isDelegationFence(info: "chimera", fence: "````"), "four-backtick chimera example must not match isDelegationFence")

    // Verify MarkdownParser preserves the fence marker so ~~~chimera and ````chimera stay ordinary code blocks.
    let parsedTilde = MarkdownParser.parse("~~~chimera\n[{\"role\":\"Scout\",\"task\":\"t\",\"prompt\":\"p\",\"files\":[]}]\n~~~")
    if case .code(let lang, _, let fence)? = parsedTilde.first {
        try require(lang == "chimera" && fence == "~~~", "MarkdownParser must preserve tilde fence: lang=\(String(describing: lang)) fence=\(fence)")
        try require(!MarkdownView.isDelegationFence(info: lang!.lowercased(), fence: fence), "parsed tilde chimera must not render as delegation card")
    } else {
        throw CheckFailure("MarkdownParser failed to parse ~~~chimera block")
    }
    let parsedBacktick = MarkdownParser.parse("```chimera\n[{\"role\":\"Scout\",\"task\":\"t\",\"prompt\":\"p\",\"files\":[]}]\n```")
    if case .code(let lang, _, let fence)? = parsedBacktick.first {
        try require(lang == "chimera" && fence == "```", "MarkdownParser must preserve backtick fence: lang=\(String(describing: lang)) fence=\(fence)")
        try require(MarkdownView.isDelegationFence(info: lang!.lowercased(), fence: fence), "parsed triple-backtick chimera must render as delegation card")
    } else {
        throw CheckFailure("MarkdownParser failed to parse ```chimera block")
    }

    let chimeraReply = """
    Working on the fix now.

    ```chimera
    [{"role": "Builder", "identity": 6, "task": "Fix fence", "prompt": "Update MarkdownView", "files": ["MarkdownView.swift"]}]
    ```
    """
    let copiedChimera = MessageText.markdown(chimeraReply)
    try require(copiedChimera == "Working on the fix now.", "MessageText.markdown must strip chimera delegation fence: got \(copiedChimera.debugDescription)")

    let crlfChimera = "Before.\r\n\r\n``` CHIMERA \r\n[{\"role\":\"Scout\",\"task\":\"Check\",\"prompt\":\"Read\",\"files\":[]}]\r\n```\r\n\r\n```json\n{\"keep\":true}\n```"
    let copiedCRLF = MessageText.markdown(crlfChimera)
    try require(!copiedCRLF.contains("\"role\":\"Scout\""), "MessageText.markdown must strip CRLF/spaced CHIMERA fence: got \(copiedCRLF.debugDescription)")
    try require(copiedCRLF.contains("{\"keep\":true}"), "MessageText.markdown must keep ordinary json code blocks: got \(copiedCRLF.debugDescription)")

    // Nested chimera examples inside 4-backtick or tilde fences must be preserved on copy,
    // while a following top-level triple-backtick chimera block is still stripped.
    let nestedFourBacktick = "Example:\n````markdown\n```chimera\n[{\"role\":\"Scout\",\"task\":\"Keep\",\"prompt\":\"Inner\",\"files\":[]}]\n```\n````\n\n```chimera\n[{\"role\":\"Builder\",\"task\":\"Strip\",\"prompt\":\"Top\",\"files\":[]}]\n```"
    let copiedNestedFour = MessageText.markdown(nestedFourBacktick)
    try require(copiedNestedFour.contains("\"task\":\"Keep\""), "MessageText.markdown must preserve chimera example inside 4-backtick fence: got \(copiedNestedFour.debugDescription)")
    try require(!copiedNestedFour.contains("\"task\":\"Strip\""), "MessageText.markdown must still strip top-level chimera block after 4-backtick fence: got \(copiedNestedFour.debugDescription)")

    let nestedTilde = "Tilde example:\n~~~\n```chimera\n[{\"role\":\"Scout\",\"task\":\"KeepTilde\",\"prompt\":\"Inner\",\"files\":[]}]\n```\n~~~\n\n~~~chimera\n[{\"role\":\"Scout\",\"task\":\"KeepTildeDirect\",\"prompt\":\"Direct\",\"files\":[]}]\n~~~"
    let copiedNestedTilde = MessageText.markdown(nestedTilde)
    try require(copiedNestedTilde.contains("\"task\":\"KeepTilde\""), "MessageText.markdown must preserve chimera example inside tilde fence: got \(copiedNestedTilde.debugDescription)")
    try require(copiedNestedTilde.contains("\"task\":\"KeepTildeDirect\""), "MessageText.markdown must preserve top-level ~~~chimera block: got \(copiedNestedTilde.debugDescription)")

    print("PASS MarkdownView delegation predicates, fence matching, and MessageText clipboard stripping cover both hydra and chimera")
}

func testHydraDisabledNoticeAndRefusal() throws {
    let notice = HydraPrompts.v2DisabledNotice
    try require(
        notice.hasPrefix("[Hydra]"),
        "v2DisabledNotice must start with [Hydra]: got \(notice.debugDescription)"
    )
    try require(
        notice.contains("Sub-agents are turned off"),
        "v2DisabledNotice must mention sub-agents are turned off: got \(notice.debugDescription)"
    )
    let noticeBody = String(notice.dropFirst("[Hydra]".count)).lowercased()
    try require(
        noticeBody.contains("```hydra") || (noticeBody.contains("hydra") && (noticeBody.contains("block") || noticeBody.contains("fence"))),
        "v2DisabledNotice must mention hydra fences/blocks: got \(notice.debugDescription)"
    )
    try require(
        noticeBody.contains("```chimera") || (noticeBody.contains("chimera") && (noticeBody.contains("block") || noticeBody.contains("fence"))),
        "v2DisabledNotice must mention chimera fences/blocks: got \(notice.debugDescription)"
    )
    try require(
        notice.hasSuffix("\n\n---\n\n"),
        "v2DisabledNotice must end with \\n\\n---\\n\\n: got \(notice.debugDescription)"
    )

    let refusal = HydraPrompts.v2DisabledRefusal
    let expectedRefusalFirstLine = "[Hydra] No heads went out: sub-agents are turned off for this chat."
    try require(
        refusal.hasPrefix(expectedRefusalFirstLine),
        "v2DisabledRefusal must start with \(expectedRefusalFirstLine.debugDescription): got \(refusal.debugDescription)"
    )
    let refusalLines = refusal
        .split(separator: "\n", omittingEmptySubsequences: true)
        .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
    try require(
        refusalLines.count >= 2,
        "v2DisabledRefusal must include a second line of guidance: got \(refusal.debugDescription)"
    )
    let refusalSecond = refusalLines[1].lowercased()
    let mentionsDelegationBlock =
        (refusalSecond.contains("hydra") && refusalSecond.contains("chimera") && (refusalSecond.contains("block") || refusalSecond.contains("fence")))
        || refusalSecond.contains("delegation block")
    let mentionsNegation =
        refusalSecond.contains("do not")
        || refusalSecond.contains("don't")
        || refusalSecond.contains("never")
        || refusalSecond.contains("without")
        || refusalSecond.contains("no ")
    let mentionsSelf =
        refusalSecond.contains("yourself")
        || refusalSecond.contains("itself")
        || refusalSecond.contains("directly")
    try require(
        mentionsDelegationBlock && mentionsNegation && mentionsSelf,
        "v2DisabledRefusal second line must tell the lead to do the work itself without outputting a hydra or chimera block: got \(refusalLines[1].debugDescription)"
    )

    // Fresh chat with Hydra off.
    var state = HydraDisabledNoticeState()
    state.sessionInstalled(hasPriorTranscript: false, threadHasHydraHistory: false)
    try require(!state.transcriptHasPolicy, "fresh chat without prior transcript must not set transcriptHasPolicy")
    try require(!state.noticeSent, "fresh chat must not start with noticeSent")
    try require(!state.shouldPrependNotice(hydraOn: false), "fresh chat with Hydra off must not prepend disabled notice")
    try require(!state.shouldPrependNotice(hydraOn: true), "fresh chat with Hydra on must not prepend disabled notice")

    // Turn sent with Hydra on.
    state.recordHydraTurnSent()
    try require(state.transcriptHasPolicy, "recordHydraTurnSent must set transcriptHasPolicy")
    try require(!state.noticeSent, "recordHydraTurnSent must clear noticeSent")
    try require(!state.shouldPrependNotice(hydraOn: true), "shouldPrependNotice must be false while Hydra is on")
    try require(state.shouldPrependNotice(hydraOn: false), "shouldPrependNotice must be true once Hydra is turned off")

    // Session restart with prior transcript while Hydra is off.
    state.sessionInstalled(hasPriorTranscript: true, threadHasHydraHistory: true)
    try require(state.transcriptHasPolicy, "session restart with prior transcript must keep transcriptHasPolicy")
    try require(state.shouldPrependNotice(hydraOn: false), "session restart with prior transcript while off must still prepend notice")

    // Notice sent; subsequent restart with prior transcript must not re-arm it.
    state.recordDisabledNoticeSent()
    try require(state.noticeSent, "recordDisabledNoticeSent must set noticeSent")
    try require(!state.shouldPrependNotice(hydraOn: false), "shouldPrependNotice must be false after notice is sent")
    state.sessionInstalled(hasPriorTranscript: true, threadHasHydraHistory: true)
    try require(!state.shouldPrependNotice(hydraOn: false), "session restart with prior transcript must not re-arm notice after it was sent")

    // Re-enabling Hydra and sending a turn re-arms the notice when turned off again.
    state.recordHydraTurnSent()
    try require(state.transcriptHasPolicy && !state.noticeSent, "recordHydraTurnSent must re-arm disabled notice state")
    try require(!state.shouldPrependNotice(hydraOn: true), "shouldPrependNotice must remain false while Hydra is re-enabled")
    try require(state.shouldPrependNotice(hydraOn: false), "turning Hydra off after another Hydra turn must re-arm notice")

    // Fresh state simulating app restart + resumed session with prior Hydra history.
    var resumedState = HydraDisabledNoticeState()
    resumedState.sessionInstalled(hasPriorTranscript: true, threadHasHydraHistory: true)
    try require(resumedState.transcriptHasPolicy, "resumed session with prior Hydra history must set transcriptHasPolicy")
    try require(!resumedState.noticeSent, "resumed session must start with noticeSent == false")
    try require(resumedState.shouldPrependNotice(hydraOn: false), "resumed session with prior Hydra history while off must prepend notice")

    // Fresh session with no prior transcript (even when thread has prior Hydra history).
    var freshWithHistory = HydraDisabledNoticeState()
    freshWithHistory.sessionInstalled(hasPriorTranscript: false, threadHasHydraHistory: true)
    try require(!freshWithHistory.transcriptHasPolicy, "fresh session with no prior transcript must not set transcriptHasPolicy")
    try require(!freshWithHistory.shouldPrependNotice(hydraOn: false), "fresh session with no prior transcript must not prepend notice")

    // Rewinding via revert/edit clears noticeSent so resumed session with Hydra history re-arms.
    var revertedState = HydraDisabledNoticeState()
    revertedState.recordHydraTurnSent()
    revertedState.recordDisabledNoticeSent()
    try require(!revertedState.shouldPrependNotice(hydraOn: false), "delivered notice must not repeat before revert")
    revertedState.resetForRevert()
    try require(!revertedState.noticeSent && !revertedState.transcriptHasPolicy, "resetForRevert must clear noticeSent and transcriptHasPolicy")
    revertedState.sessionInstalled(hasPriorTranscript: true, threadHasHydraHistory: true)
    try require(revertedState.shouldPrependNotice(hydraOn: false), "resumed session after revert with Hydra history must re-arm disabled notice")

    // Failed turn rollback re-arms disabled notice for retry.
    var failedDeliveryState = HydraDisabledNoticeState()
    failedDeliveryState.recordHydraTurnSent()
    failedDeliveryState.recordDisabledNoticeSent()
    failedDeliveryState.revertFailedDisabledNotice()
    try require(failedDeliveryState.shouldPrependNotice(hydraOn: false), "revertFailedDisabledNotice must re-arm disabled notice for retry")

    print("PASS v2DisabledNotice, v2DisabledRefusal, and HydraDisabledNoticeState state machine checks")
}

@MainActor
@main
enum HydraPromptChecks {
    static func main() {
        do {
            try testHydraDelegationRequests()
            try testChimeraDelegationRequests()
            try testReportNote()
            try testReportMessageCompactStyle()
            try testDelegationOpenerMatching()
            try testDelegationBlockRemoval()
            try testMultiBlockAndDirtyFenceDelegationHardening()
            try testMarkdownDelegationRoutingAndClipboard()
            try testHydraDisabledNoticeAndRefusal()
            print("OK: hydra prompt checks passed")
        } catch {
            fputs("FAIL: \(error)\n", stderr)
            exit(1)
        }
    }
}
'''


def function_body(text: str, marker: str) -> str | None:
    start = text.find(marker)
    if start < 0:
        return None
    opening = text.find("{", start + len(marker))
    if opening < 0:
        return None
    depth = 0
    for index in range(opening, len(text)):
        char = text[index]
        if char == "{":
            depth += 1
        elif char == "}":
            depth -= 1
            if depth == 0:
                return text[start:index + 1]
    return None


def call_expression(text: str, marker: str) -> str | None:
    start = text.find(marker)
    if start < 0:
        return None
    opening = text.find("(", start)
    if opening < 0:
        return None
    depth = 0
    for index in range(opening, len(text)):
        char = text[index]
        if char == "(":
            depth += 1
        elif char == ")":
            depth -= 1
            if depth == 0:
                return text[start:index + 1]
    return None


def all_call_expressions(text: str, marker: str) -> list[str]:
    calls: list[str] = []
    pos = 0
    while True:
        start = text.find(marker, pos)
        if start < 0:
            break
        expr = call_expression(text[start:], marker)
        if expr is None:
            break
        calls.append(expr)
        pos = start + len(expr)
    return calls


def strip_line_comments(code: str) -> str:
    return re.sub(r"//[^\n]*", "", code)


def contains_regex_literal(fn_text: str) -> bool:
    opening = fn_text.find("{")
    if opening < 0:
        return False
    body = strip_line_comments(fn_text[opening:])
    if "#/" in body or "Regex(" in body:
        return True
    return re.search(r"(?<!/)/(?![/*])[^\n/]+/", body) is not None


def check_static_markers(failures: list[str]) -> None:
    hydra_text = HYDRA_SOURCE.read_text(encoding="utf-8")
    prompts_enum = function_body(hydra_text, "enum HydraPrompts")
    if prompts_enum is None:
        failures.append("Tivano/Core/Models/Hydra.swift: missing marker 'enum HydraPrompts'")
    else:
        for label, marker in (
            ("delegationOpener(in:)", "private static func delegationOpener("),
            ("hasDelegationOpener(in:)", "static func hasDelegationOpener("),
        ):
            fn = function_body(prompts_enum, marker)
            if fn is None:
                failures.append(f"Tivano/Core/Models/Hydra.swift: missing marker {marker!r} for {label}")
            elif contains_regex_literal(fn):
                failures.append(f"Tivano/Core/Models/Hydra.swift: {label} must use hoisted regex constants, not a per-call regex literal")

        if "nonisolated(unsafe) private static let sentBlockOpener" not in prompts_enum:
            failures.append("Tivano/Core/Models/Hydra.swift: missing marker 'nonisolated(unsafe) private static let sentBlockOpener'")

        hoisted_hydra_re = re.compile(
            r"nonisolated\(unsafe\)\s+private\s+static\s+let\s+\w+\s*=\s*"
            + re.escape(r"#/```[ \t]*hydra(?:-sent|-leaving)?[ \t]*\r?\n/#.ignoresCase()")
        )
        hoisted_chimera_re = re.compile(
            r"nonisolated\(unsafe\)\s+private\s+static\s+let\s+\w+\s*=\s*"
            + re.escape(r"#/```[ \t]*(?:hydra|chimera)(?:-sent|-leaving)?[ \t]*\r?\n/#.ignoresCase()")
        )
        if hoisted_hydra_re.search(prompts_enum) is None:
            failures.append("Tivano/Core/Models/Hydra.swift: missing hoisted nonisolated(unsafe) private static let hydra opener regex")
        if hoisted_chimera_re.search(prompts_enum) is None:
            failures.append("Tivano/Core/Models/Hydra.swift: missing hoisted nonisolated(unsafe) private static let hydra-or-chimera opener regex")

    button_text = HYDRA_BUTTON_SOURCE.read_text(encoding="utf-8")
    for label, marker in (
        ("isLeadDelegating", "static func isLeadDelegating("),
        ("hasDelegationBlock", "private static func hasDelegationBlock("),
        ("hasDelegationBlockWhileStreaming", "private static func hasDelegationBlockWhileStreaming("),
    ):
        fn = function_body(button_text, marker)
        if fn is None:
            failures.append(f"Tivano/App/Views/Chat/HydraButton.swift: missing marker {marker!r} for {label}")
        elif contains_regex_literal(fn):
            failures.append(f"Tivano/App/Views/Chat/HydraButton.swift: {label} must not build a per-call regex literal")

    runtime_text = RUNTIME_SOURCE.read_text(encoding="utf-8")
    start_turn = function_body(runtime_text, "private func startTurn(")
    if start_turn is None:
        failures.append("Tivano/App/Runtime/ThreadRuntime.swift: missing marker 'private func startTurn('")
    else:
        report_note_calls = all_call_expressions(start_turn, "HydraPrompts.v2ReportNote(")
        if len(report_note_calls) < 2:
            failures.append(f"Tivano/App/Runtime/ThreadRuntime.swift: expected at least 2 HydraPrompts.v2ReportNote( calls in startTurn(), found {len(report_note_calls)}")
        for call in report_note_calls:
            if "isChimera: launch.isChimera" not in call:
                failures.append(f"Tivano/App/Runtime/ThreadRuntime.swift: startTurn() v2ReportNote call must pass isChimera: launch.isChimera: {call}")

    codex_text = CODEX_SOURCE.read_text(encoding="utf-8")
    codex_marker = "private static let ordinaryThreadInstructions ="
    if codex_marker not in codex_text:
        failures.append(f"Tivano/Services/Providers/CodexSession.swift: missing marker {codex_marker!r}")
    else:
        line_start = codex_text.index(codex_marker)
        line_end = codex_text.find("\n", line_start)
        line = codex_text[line_start:] if line_end < 0 else codex_text[line_start:line_end]
        if "with a hydra or chimera block" not in line:
            failures.append("Tivano/Services/Providers/CodexSession.swift: ordinaryThreadInstructions must say 'with a hydra or chimera block'")
        if "with a hydra block;" in line:
            failures.append("Tivano/Services/Providers/CodexSession.swift: ordinaryThreadInstructions still says 'with a hydra block;'")

    markdown_text = MARKDOWN_VIEW_SOURCE.read_text(encoding="utf-8")
    for helper_marker in (
        "static func isDelegationInfo(_ info: String) -> Bool",
        "static func isDelegationFence(info: String, fence: String) -> Bool",
        "static func isSentDelegationInfo(_ info: String) -> Bool",
        "static func isLeavingDelegationInfo(_ info: String) -> Bool",
    ):
        if function_body(markdown_text, helper_marker) is None:
            failures.append(f"Tivano/UI/Markdown/MarkdownView.swift: missing helper {helper_marker!r}")
    code_case_marker = "case .code(let language, let code, let fence):"
    if code_case_marker not in markdown_text:
        failures.append(f"Tivano/UI/Markdown/MarkdownView.swift: missing marker {code_case_marker!r}")
    else:
        case_start = markdown_text.index(code_case_marker)
        next_case = markdown_text.find("case .list(", case_start)
        case_slice = markdown_text[case_start:] if next_case < 0 else markdown_text[case_start:next_case]
        if "MarkdownView.isDelegationFence(info: info, fence: fence)" not in case_slice:
            failures.append("Tivano/UI/Markdown/MarkdownView.swift: .code renderer must gate cards via MarkdownView.isDelegationFence(info: info, fence: fence)")
        if "MarkdownView.isSentDelegationInfo(info)" not in case_slice:
            failures.append("Tivano/UI/Markdown/MarkdownView.swift: .code renderer must derive sent state via MarkdownView.isSentDelegationInfo(info)")
        if "MarkdownView.isLeavingDelegationInfo(info)" not in case_slice:
            failures.append("Tivano/UI/Markdown/MarkdownView.swift: .code renderer must derive leaving state via MarkdownView.isLeavingDelegationInfo(info)")
        if 'info != "hydra"' in case_slice:
            failures.append("Tivano/UI/Markdown/MarkdownView.swift: .code renderer must not hardcode info != \"hydra\" (treats streaming chimera as sent)")


def extract_markdown_delegation_helpers(failures: list[str]) -> str | None:
    markdown_text = MARKDOWN_VIEW_SOURCE.read_text(encoding="utf-8")
    helpers = []
    for marker in (
        "static func isDelegationInfo(_ info: String) -> Bool",
        "static func isDelegationFence(info: String, fence: String) -> Bool",
        "static func isSentDelegationInfo(_ info: String) -> Bool",
        "static func isLeavingDelegationInfo(_ info: String) -> Bool",
    ):
        body = function_body(markdown_text, marker)
        if body is None:
            failures.append(f"Tivano/UI/Markdown/MarkdownView.swift: could not extract {marker!r}")
            return None
        helpers.append(body)
    return "enum MarkdownView {\n" + "\n\n".join(helpers) + "\n}\n"


def run_swift_checks(failures: list[str]) -> None:
    try:
        swiftc = subprocess.check_output(["xcrun", "--find", "swiftc"], text=True, timeout=30).strip()
        sdk = subprocess.check_output(["xcrun", "--sdk", "macosx", "--show-sdk-path"], text=True, timeout=30).strip()
    except (OSError, subprocess.SubprocessError) as error:
        failures.append(f"could not locate swiftc / macOS SDK via xcrun: {error}")
        return

    with tempfile.TemporaryDirectory(prefix="tivano-hydra-prompt-checks-") as temp:
        directory = Path(temp)
        home_dir = directory / "home"
        tmp_dir = directory / "tmp"
        home_dir.mkdir(mode=0o700)
        tmp_dir.mkdir(mode=0o700)

        hydra_copy_path = directory / "Hydra.swift"
        markdown_helpers_path = directory / "MarkdownViewHelpers.swift"
        shims_path = directory / "Shims.swift"
        main_path = directory / "ChecksMain.swift"
        binary = directory / "hydra-prompt-checks"

        markdown_helpers = extract_markdown_delegation_helpers(failures)
        if markdown_helpers is None:
            return

        hydra_copy_path.write_text(
            HYDRA_SOURCE.read_text(encoding="utf-8") + "\n" + HYDRA_TEST_ACCESSOR_SWIFT,
            encoding="utf-8",
        )
        markdown_helpers_path.write_text(markdown_helpers, encoding="utf-8")
        shims_path.write_text(SHIMS_SWIFT, encoding="utf-8")
        main_path.write_text(CHECKS_MAIN_SWIFT, encoding="utf-8")

        compile_cmd = [
            swiftc,
            "-swift-version", "6",
            "-parse-as-library",
            "-sdk", sdk,
            "-j", "4",
            "-module-cache-path", str(directory / "ModuleCache"),
            str(hydra_copy_path),
            str(MARKDOWN_PARSER_SOURCE),
            str(markdown_helpers_path),
            str(MESSAGE_TEXT_SOURCE),
            *[str(path) for path in OTHER_SWIFT_SOURCES],
            str(shims_path),
            str(main_path),
            "-o", str(binary),
        ]
        try:
            compiled = subprocess.run(
                compile_cmd,
                cwd=ROOT,
                capture_output=True,
                text=True,
                timeout=120,
            )
        except (OSError, subprocess.TimeoutExpired) as exc:
            failures.append(f"failed to invoke swiftc: {exc}")
            return
        if compiled.returncode != 0:
            detail = (compiled.stderr or compiled.stdout).strip()
            failures.append(f"swiftc failed (exit {compiled.returncode}):\n{detail}")
            return

        env = os.environ.copy()
        env["HOME"] = str(home_dir)
        env["TMPDIR"] = str(tmp_dir)
        try:
            run = subprocess.run(
                [str(binary)],
                cwd=directory,
                env=env,
                capture_output=True,
                text=True,
                timeout=60,
            )
        except (OSError, subprocess.TimeoutExpired) as exc:
            failures.append(f"failed to execute compiled hydra-prompt-checks: {exc}")
            return
        if run.stdout:
            print(run.stdout, end="")
        if run.stderr:
            print(run.stderr, end="", file=sys.stderr)
        if run.returncode != 0:
            failures.append(f"compiled hydra-prompt-checks exited with status {run.returncode}")


def main() -> int:
    if sys.flags.optimize:
        print("FAIL: run without -O or PYTHONOPTIMIZE; assertions must remain enabled", file=sys.stderr)
        return 1

    failures: list[str] = []
    missing = [path for path in ALL_REQUIRED_FILES if not path.is_file()]
    if missing:
        for path in missing:
            print(f"FAIL: missing required source file: {path.relative_to(ROOT)}", file=sys.stderr)
        return 1

    check_static_markers(failures)
    run_swift_checks(failures)

    if failures:
        for failure in failures:
            print(f"FAIL: {failure}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
