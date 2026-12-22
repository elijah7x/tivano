#!/usr/bin/env python3
"""Offline checks for rolling-24h Current Focus:
1. Part A (Swift runtime check): compiles Tivano/Core/Models/CurrentFocus.swift
   with an inline Swift test driver via xcrun swiftc in a TemporaryDirectory and
   verifies window duration, cross-midnight retention, exact 24h boundary,
   clock-skew future timestamps, excluded categories, retainedIDs exemptions,
   deterministic sorting, nextExpiry computation, hasExpired, and sleepInterval.
2. Part B (static source & localization guards): verifies SidebarView,
   FocusExpiryScheduler, AppModel, AppSettings, AppCommands, and
   Localizable.xcstrings invariants.
"""
from __future__ import annotations

import json
import os
from pathlib import Path
import platform
import re
import subprocess
import sys
import tempfile

sys.dont_write_bytecode = True

ROOT = Path(__file__).resolve().parents[1]

CURRENT_FOCUS_PATH = "Tivano/Core/Models/CurrentFocus.swift"
SCHEDULER_PATH = "Tivano/App/Views/Sidebar/FocusExpiryScheduler.swift"
SIDEBAR_VIEW_PATH = "Tivano/App/Views/Sidebar/SidebarView.swift"
APP_MODEL_PATH = "Tivano/App/AppModel.swift"
APP_SETTINGS_PATH = "Tivano/App/AppSettings.swift"
APP_COMMANDS_PATH = "Tivano/App/AppCommands.swift"
CATALOG_PATH = "Tivano/Resources/Localizable.xcstrings"

REQUIRED_RETAINED_TOKENS = (
    "activeTaskThreadIDs",
    "attentionThreadIDs",
    "parentsWithRunningHeads",
    "pendingDeletionID",
    "pendingArchiveID",
    "renaming",
    "confirmedDeletion",
)

REQUIRED_SIDEBAR_STRINGS = (
    '"Current focus"',
    '"Focus on last 24 hours"',
    '"Nothing active in the last 24 hours"',
)

FORBIDDEN_SIDEBAR_TOKENS = (
    '"Today\'s focus"',
    '"Focus on today"',
    '"Nothing active today"',
    "MinuteClock.shared.today",
)

REQUIRED_SCHEDULER_TOKENS = (
    "didResignActiveNotification",
    "didBecomeActiveNotification",
    "NSSystemClockDidChange",
    "didWakeNotification",
    "CurrentFocus.hasExpired",
    "CurrentFocus.sleepInterval",
)

REQUIRED_LOCALIZATION_KEYS = (
    "Current focus",
    "Focus on last 24 hours",
    "Nothing active in the last 24 hours",
    "Toggle current focus",
    "Shows threads active in the last 24 hours, newest first.",
)

FORBIDDEN_LOCALIZATION_KEYS = (
    "Today's focus",
    "Focus on today",
    "Nothing active today",
)

CHECKS_MAIN_SWIFT = r'''import Darwin
import Foundation

struct CheckFailure: Error, CustomStringConvertible {
    let description: String
    init(_ message: String) { description = message }
}

func check(
    _ condition: @autoclosure () -> Bool,
    _ message: @autoclosure () -> String,
    count: inout Int
) throws {
    guard condition() else { throw CheckFailure(message()) }
    count += 1
}

func expectEqual<T: Equatable>(
    _ actual: T,
    _ expected: T,
    _ label: String,
    count: inout Int
) throws {
    guard actual == expected else {
        throw CheckFailure("\(label): expected \(String(describing: expected)), got \(String(describing: actual))")
    }
    count += 1
}

struct MockThread: Sendable {
    let id: UUID
    let isArchived: Bool
    let isHelper: Bool
    let isInPanel: Bool
    let isHydraHead: Bool
    let updatedAt: Date
    let createdAt: Date

    init(
        id: UUID = UUID(),
        isArchived: Bool = false,
        isHelper: Bool = false,
        isInPanel: Bool = false,
        isHydraHead: Bool = false,
        updatedAt: Date,
        createdAt: Date? = nil
    ) {
        self.id = id
        self.isArchived = isArchived
        self.isHelper = isHelper
        self.isInPanel = isInPanel
        self.isHydraHead = isHydraHead
        self.updatedAt = updatedAt
        self.createdAt = createdAt ?? updatedAt
    }

    var entry: CurrentFocus.Entry {
        CurrentFocus.Entry(
            id: id,
            isArchived: isArchived,
            isHelper: isHelper,
            isInPanel: isInPanel,
            isHydraHead: isHydraHead,
            updatedAt: updatedAt,
            createdAt: createdAt
        )
    }
}

func utcDate(_ year: Int, _ month: Int, _ day: Int, _ hour: Int, _ minute: Int, _ second: Int = 0) throws -> Date {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = TimeZone(secondsFromGMT: 0)!
    var components = DateComponents()
    components.year = year
    components.month = month
    components.day = day
    components.hour = hour
    components.minute = minute
    components.second = second
    guard let date = calendar.date(from: components) else {
        throw CheckFailure("failed to construct UTC date \(year)-\(month)-\(day) \(hour):\(minute):\(second)")
    }
    return date
}

@main
enum CurrentFocusChecks {
    static func main() {
        do {
            var count = 0
            try runAll(count: &count)
            print("PASS: current focus runtime checks (\(count) assertions)")
        } catch {
            fputs("FAIL: \(error)\n", stderr)
            exit(1)
        }
    }

    static func runAll(count: inout Int) throws {
        // (a) Rolling 24h window duration
        try expectEqual(CurrentFocus.window, 86_400, "CurrentFocus.window == 86_400", count: &count)

        // (b) Cross-midnight retention: at 00:05 the next day, threads updated at
        // 23:55, 18:00, and 00:05 the prior day remain included while 00:04 is excluded.
        let nextDay0005 = try utcDate(2026, 12, 7, 0, 5, 0)
        let prior2355 = try utcDate(2026, 12, 6, 23, 55, 0)
        let prior1800 = try utcDate(2026, 12, 6, 18, 0, 0)
        let prior0005 = try utcDate(2026, 12, 6, 0, 5, 0)
        let prior0004 = try utcDate(2026, 12, 6, 0, 4, 0)

        let t2355 = MockThread(updatedAt: prior2355)
        let t1800 = MockThread(updatedAt: prior1800)
        let t0005 = MockThread(updatedAt: prior0005)
        let t0004 = MockThread(updatedAt: prior0004)

        try check(
            CurrentFocus.isWithinWindow(updatedAt: prior2355, now: nextDay0005),
            "prior 23:55 stays within 24h at next-day 00:05",
            count: &count
        )
        try check(
            CurrentFocus.isWithinWindow(updatedAt: prior1800, now: nextDay0005),
            "prior 18:00 stays within 24h at next-day 00:05",
            count: &count
        )
        try check(
            CurrentFocus.isWithinWindow(updatedAt: prior0005, now: nextDay0005),
            "prior 00:05 stays within 24h at next-day 00:05",
            count: &count
        )
        try check(
            !CurrentFocus.isWithinWindow(updatedAt: prior0004, now: nextDay0005),
            "prior 00:04 is excluded at next-day 00:05",
            count: &count
        )

        let midnightSelection = CurrentFocus.select(
            from: [t0004, t1800, t0005, t2355],
            now: nextDay0005,
            retainedIDs: [],
            entry: { $0.entry }
        )
        try expectEqual(
            midnightSelection.items.map(\.id),
            [t2355.id, t1800.id, t0005.id],
            "cross-midnight selection keeps 23:55, 18:00, 00:05 and excludes 00:04",
            count: &count
        )
        try expectEqual(
            midnightSelection.nextExpiry,
            prior0005.addingTimeInterval(CurrentFocus.window),
            "cross-midnight nextExpiry equals prior 00:05 + 86_400",
            count: &count
        )

        // (c) Exact 24h boundary: age == 86_400 is included, age == 86_400.01 is excluded.
        let baseNow = Date(timeIntervalSinceReferenceDate: 800_000_000)
        let atExact24h = baseNow.addingTimeInterval(-86_400)
        let pastExact24h = baseNow.addingTimeInterval(-86_400.01)

        try check(
            CurrentFocus.isWithinWindow(updatedAt: atExact24h, now: baseNow),
            "exact age == 86_400 is included",
            count: &count
        )
        try check(
            !CurrentFocus.isWithinWindow(updatedAt: pastExact24h, now: baseNow),
            "age == 86_400.01 is excluded",
            count: &count
        )

        let tAtBoundary = MockThread(updatedAt: atExact24h)
        let tPastBoundary = MockThread(updatedAt: pastExact24h)
        let boundarySelection = CurrentFocus.select(
            from: [tPastBoundary, tAtBoundary],
            now: baseNow,
            retainedIDs: [],
            entry: { $0.entry }
        )
        try expectEqual(
            boundarySelection.items.map(\.id),
            [tAtBoundary.id],
            "select includes age == 86_400 and excludes age == 86_400.01",
            count: &count
        )
        try expectEqual(
            boundarySelection.nextExpiry,
            atExact24h.addingTimeInterval(86_400),
            "boundary thread nextExpiry equals updatedAt + 86_400",
            count: &count
        )

        // (d) Clock-skew / slightly future updatedAt (now + 30s) is included and
        // produces nextExpiry == updatedAt + 86_400.
        let futureUpdatedAt = baseNow.addingTimeInterval(30)
        try check(
            CurrentFocus.isWithinWindow(updatedAt: futureUpdatedAt, now: baseNow),
            "future updatedAt (now + 30s) is within window",
            count: &count
        )
        let tFuture = MockThread(updatedAt: futureUpdatedAt)
        let futureOnly = CurrentFocus.select(
            from: [tFuture],
            now: baseNow,
            retainedIDs: [],
            entry: { $0.entry }
        )
        try expectEqual(
            futureOnly.items.map(\.id),
            [tFuture.id],
            "clock-skew future thread is included",
            count: &count
        )
        try expectEqual(
            futureOnly.nextExpiry,
            futureUpdatedAt.addingTimeInterval(86_400),
            "clock-skew future thread nextExpiry equals updatedAt + 86_400",
            count: &count
        )

        // (e) Excluded categories: isArchived, isHelper, isInPanel, and orphan isHydraHead
        // (isHelper == false, isHydraHead == true) stay excluded even when 1s old or retained.
        let oneSecondAgo = baseNow.addingTimeInterval(-1)
        let tArchived = MockThread(isArchived: true, updatedAt: oneSecondAgo)
        let tHelper = MockThread(isHelper: true, updatedAt: oneSecondAgo)
        let tInPanel = MockThread(isInPanel: true, updatedAt: oneSecondAgo)
        let tOrphanHead = MockThread(isHelper: false, isHydraHead: true, updatedAt: oneSecondAgo)
        let tEligible = MockThread(updatedAt: baseNow.addingTimeInterval(-60))

        try check(!CurrentFocus.isEligible(tArchived.entry), "archived thread is ineligible", count: &count)
        try check(!CurrentFocus.isEligible(tHelper.entry), "helper thread is ineligible", count: &count)
        try check(!CurrentFocus.isEligible(tInPanel.entry), "in-panel thread is ineligible", count: &count)
        try check(
            !CurrentFocus.isEligible(tOrphanHead.entry),
            "orphan hydra head (isHelper == false, isHydraHead == true) is ineligible",
            count: &count
        )
        try check(CurrentFocus.isEligible(tEligible.entry), "ordinary thread is eligible", count: &count)

        let excludedIDs: Set<UUID> = [tArchived.id, tHelper.id, tInPanel.id, tOrphanHead.id]
        let excludedOnly = CurrentFocus.select(
            from: [tArchived, tHelper, tInPanel, tOrphanHead],
            now: baseNow,
            retainedIDs: excludedIDs,
            entry: { $0.entry }
        )
        try check(
            excludedOnly.items.isEmpty,
            "excluded categories stay excluded even when updated 1s ago and listed in retainedIDs",
            count: &count
        )
        try expectEqual(
            excludedOnly.nextExpiry,
            nil,
            "excluded-only selection yields nil nextExpiry",
            count: &count
        )

        let mixedExcluded = CurrentFocus.select(
            from: [tArchived, tHelper, tInPanel, tOrphanHead, tEligible],
            now: baseNow,
            retainedIDs: excludedIDs,
            entry: { $0.entry }
        )
        try expectEqual(
            mixedExcluded.items.map(\.id),
            [tEligible.id],
            "only eligible thread survives alongside excluded retained threads",
            count: &count
        )

        // (f) retainedIDs exemption: eligible thread older than 24h stays included when retained,
        // does not pull nextExpiry earlier than non-retained threads, and when ONLY retained
        // threads exist nextExpiry is nil.
        let tOldRetained = MockThread(updatedAt: baseNow.addingTimeInterval(-200_000))
        let tOldUnretained = MockThread(updatedAt: baseNow.addingTimeInterval(-100_000))
        let tRetainedInWindowOlder = MockThread(updatedAt: baseNow.addingTimeInterval(-80_000))
        let tFreshNonRetained = MockThread(updatedAt: baseNow.addingTimeInterval(-3_600))

        let retainedWithFresh = CurrentFocus.select(
            from: [tOldRetained, tOldUnretained, tRetainedInWindowOlder, tFreshNonRetained],
            now: baseNow,
            retainedIDs: [tOldRetained.id, tRetainedInWindowOlder.id],
            entry: { $0.entry }
        )
        try expectEqual(
            retainedWithFresh.items.map(\.id),
            [tFreshNonRetained.id, tRetainedInWindowOlder.id, tOldRetained.id],
            "retained eligible threads stay included while unretained old threads drop",
            count: &count
        )
        try expectEqual(
            retainedWithFresh.nextExpiry,
            tFreshNonRetained.updatedAt.addingTimeInterval(86_400),
            "retained threads do not pull nextExpiry earlier than non-retained threads",
            count: &count
        )

        let retainedOnly = CurrentFocus.select(
            from: [tOldRetained, tRetainedInWindowOlder, tOldUnretained],
            now: baseNow,
            retainedIDs: [tOldRetained.id, tRetainedInWindowOlder.id],
            entry: { $0.entry }
        )
        try expectEqual(
            retainedOnly.items.map(\.id),
            [tRetainedInWindowOlder.id, tOldRetained.id],
            "retained-only selection keeps retained eligible threads",
            count: &count
        )
        try expectEqual(
            retainedOnly.nextExpiry,
            nil,
            "when only retained threads exist nextExpiry is nil",
            count: &count
        )

        // (g) Deterministic sorting: updatedAt desc, then createdAt desc, then id.uuidString asc.
        let uNew = baseNow.addingTimeInterval(-100)
        let uMid = baseNow.addingTimeInterval(-200)
        let uOld = baseNow.addingTimeInterval(-300)
        let cNew = baseNow.addingTimeInterval(-1_000)
        let cOld = baseNow.addingTimeInterval(-2_000)

        let id1 = UUID(uuidString: "00000000-0000-0000-0000-000000000001")!
        let id2 = UUID(uuidString: "00000000-0000-0000-0000-000000000002")!
        let id3 = UUID(uuidString: "00000000-0000-0000-0000-000000000003")!
        let id4 = UUID(uuidString: "00000000-0000-0000-0000-000000000004")!
        let id5 = UUID(uuidString: "00000000-0000-0000-0000-000000000005")!

        let sTop = MockThread(id: id5, updatedAt: uNew, createdAt: cOld)
        let sMidNewCreated = MockThread(id: id4, updatedAt: uMid, createdAt: cNew)
        let sMidTieLow = MockThread(id: id1, updatedAt: uMid, createdAt: cOld)
        let sMidTieHigh = MockThread(id: id2, updatedAt: uMid, createdAt: cOld)
        let sBottom = MockThread(id: id3, updatedAt: uOld, createdAt: cNew)

        let sortedSelection = CurrentFocus.select(
            from: [sBottom, sMidTieHigh, sMidNewCreated, sMidTieLow, sTop],
            now: baseNow,
            retainedIDs: [],
            entry: { $0.entry }
        )
        try expectEqual(
            sortedSelection.items.map(\.id),
            [id5, id4, id1, id2, id3],
            "deterministic sort: updatedAt desc, createdAt desc, id.uuidString asc",
            count: &count
        )

        // (h) nextExpiry equals earliest non-retained included thread's updatedAt + 86_400,
        // and nil when result is empty.
        let emptyInput = CurrentFocus.select(
            from: [MockThread](),
            now: baseNow,
            retainedIDs: [],
            entry: { $0.entry }
        )
        try check(emptyInput.items.isEmpty, "empty input produces empty items", count: &count)
        try expectEqual(emptyInput.nextExpiry, nil, "empty input produces nil nextExpiry", count: &count)

        let allExpired = CurrentFocus.select(
            from: [tOldUnretained],
            now: baseNow,
            retainedIDs: [],
            entry: { $0.entry }
        )
        try check(allExpired.items.isEmpty, "all-expired input produces empty items", count: &count)
        try expectEqual(allExpired.nextExpiry, nil, "all-expired result produces nil nextExpiry", count: &count)

        let tRecent = MockThread(updatedAt: baseNow.addingTimeInterval(-100))
        let tMiddle = MockThread(updatedAt: baseNow.addingTimeInterval(-5_000))
        let tEarliest = MockThread(updatedAt: baseNow.addingTimeInterval(-40_000))
        let multiSelection = CurrentFocus.select(
            from: [tRecent, tMiddle, tEarliest],
            now: baseNow,
            retainedIDs: [],
            entry: { $0.entry }
        )
        try expectEqual(
            multiSelection.nextExpiry,
            tEarliest.updatedAt.addingTimeInterval(86_400),
            "nextExpiry equals earliest non-retained included thread's updatedAt + 86_400",
            count: &count
        )

        // (i) hasExpired(_:at:): false for nil and exact equality now == nextExpiry, true for now > nextExpiry.
        try check(!CurrentFocus.hasExpired(nil, at: baseNow), "hasExpired(nil, at:) is false", count: &count)
        try check(
            !CurrentFocus.hasExpired(baseNow.addingTimeInterval(10), at: baseNow),
            "hasExpired before expiry is false",
            count: &count
        )
        try check(
            !CurrentFocus.hasExpired(baseNow, at: baseNow),
            "hasExpired for exact equality now == nextExpiry is false",
            count: &count
        )
        try check(
            CurrentFocus.hasExpired(baseNow.addingTimeInterval(-0.001), at: baseNow),
            "hasExpired for now > nextExpiry (1ms) is true",
            count: &count
        )
        try check(
            CurrentFocus.hasExpired(baseNow.addingTimeInterval(-10), at: baseNow),
            "hasExpired for now > nextExpiry (10s) is true",
            count: &count
        )

        // (j) sleepInterval(until:now:leeway:): nil for nil, >= leeway when nextExpiry <= now,
        // and exact remaining + leeway when nextExpiry > now.
        try expectEqual(
            CurrentFocus.sleepInterval(until: nil, now: baseNow, leeway: 0.25),
            nil,
            "sleepInterval(until: nil) returns nil",
            count: &count
        )
        if let atEqual = CurrentFocus.sleepInterval(until: baseNow, now: baseNow, leeway: 0.25) {
            try check(
                atEqual >= 0.25,
                "sleepInterval when nextExpiry == now must be >= leeway (got \(atEqual))",
                count: &count
            )
        } else {
            throw CheckFailure("sleepInterval when nextExpiry == now returned nil")
        }
        if let inPast = CurrentFocus.sleepInterval(until: baseNow.addingTimeInterval(-120), now: baseNow, leeway: 0.25) {
            try check(
                inPast >= 0.25,
                "sleepInterval when nextExpiry < now must be >= leeway (got \(inPast))",
                count: &count
            )
        } else {
            throw CheckFailure("sleepInterval when nextExpiry < now returned nil")
        }
        try expectEqual(
            CurrentFocus.sleepInterval(until: baseNow.addingTimeInterval(3_600), now: baseNow, leeway: 0.5),
            3_600.5,
            "sleepInterval when nextExpiry > now returns exact remaining + leeway (3600 + 0.5)",
            count: &count
        )
        try expectEqual(
            CurrentFocus.sleepInterval(until: baseNow.addingTimeInterval(10), now: baseNow, leeway: 0.25),
            10.25,
            "sleepInterval when nextExpiry > now returns exact remaining + leeway (10 + 0.25)",
            count: &count
        )

        // (k) Large input (> 64 eligible + expired) keeps exact ordering and nextExpiry with capped reserveCapacity.
        let largeEligible: [MockThread] = (0..<80).map { offset in
            MockThread(updatedAt: baseNow.addingTimeInterval(Double(-(offset + 1) * 60)))
        }
        let largeExpired: [MockThread] = (0..<80).map { offset in
            MockThread(updatedAt: baseNow.addingTimeInterval(-90_000 - Double(offset * 60)))
        }
        let largeSelection = CurrentFocus.select(
            from: largeExpired + largeEligible.reversed(),
            now: baseNow,
            retainedIDs: [],
            entry: { $0.entry }
        )
        try expectEqual(
            largeSelection.items.map(\.id),
            largeEligible.map(\.id),
            "large selection (> 64 eligible) preserves all eligible items in newest-first order",
            count: &count
        )
        try expectEqual(
            largeSelection.nextExpiry,
            largeEligible.last!.updatedAt.addingTimeInterval(86_400),
            "large selection (> 64 eligible) computes earliest nextExpiry accurately",
            count: &count
        )
    }
}
'''


def read_required(rel: str, failures: list[str]) -> str | None:
    path = ROOT / rel
    if not path.is_file():
        failures.append(f"missing required file: {rel}")
        return None
    return path.read_text(encoding="utf-8")


def strip_comments_and_mask_strings(source: str) -> tuple[str, str]:
    """Return (code, masked) of identical length to source.

    `code` replaces // and nested /* ... */ comments with spaces (preserving newlines)
    while keeping string literals intact. `masked` also replaces string and regex
    literal interiors with spaces so delimiter matching ignores literal contents.
    """
    code_chars: list[str] = []
    mask_chars: list[str] = []
    interp_stack: list[list[object]] = []
    in_string: str | None = None
    i = 0
    n = len(source)

    while i < n:
        if in_string is None:
            two = source[i : i + 2]
            if two == "//":
                while i < n and source[i] != "\n":
                    code_chars.append(" ")
                    mask_chars.append(" ")
                    i += 1
                continue
            if two == "/*":
                depth = 1
                code_chars.extend((" ", " "))
                mask_chars.extend((" ", " "))
                i += 2
                while i < n and depth > 0:
                    pair = source[i : i + 2]
                    if pair == "/*":
                        depth += 1
                        code_chars.extend((" ", " "))
                        mask_chars.extend((" ", " "))
                        i += 2
                    elif pair == "*/":
                        depth -= 1
                        code_chars.extend((" ", " "))
                        mask_chars.extend((" ", " "))
                        i += 2
                    else:
                        ch = "\n" if source[i] == "\n" else " "
                        code_chars.append(ch)
                        mask_chars.append(ch)
                        i += 1
                continue
            if two == "#/":
                code_chars.extend(("#", "/"))
                mask_chars.extend((" ", " "))
                i += 2
                while i < n:
                    if source[i : i + 2] == "/#":
                        code_chars.extend(("/", "#"))
                        mask_chars.extend((" ", " "))
                        i += 2
                        break
                    ch = source[i]
                    code_chars.append(ch)
                    mask_chars.append("\n" if ch == "\n" else " ")
                    i += 1
                continue
            if source[i] == "#":
                hashes = 0
                while i + hashes < n and source[i + hashes] == "#":
                    hashes += 1
                if i + hashes < n and source[i + hashes] == '"':
                    quote_len = 3 if source[i + hashes : i + hashes + 3] == '"""' else 1
                    open_len = hashes + quote_len
                    closer = ('"' * quote_len) + ("#" * hashes)
                    esc = "\\" + ("#" * hashes)
                    code_chars.extend(source[i : i + open_len])
                    mask_chars.extend(" " * open_len)
                    i += open_len
                    while i < n:
                        if source.startswith(esc, i) and i + len(esc) < n:
                            nxt = source[i + len(esc)]
                            code_chars.extend(source[i : i + len(esc) + 1])
                            mask_chars.extend(" " * len(esc))
                            mask_chars.append("\n" if nxt == "\n" else " ")
                            i += len(esc) + 1
                            continue
                        if source.startswith(closer, i):
                            code_chars.extend(closer)
                            mask_chars.extend(" " * len(closer))
                            i += len(closer)
                            break
                        ch = source[i]
                        code_chars.append(ch)
                        mask_chars.append("\n" if ch == "\n" else " ")
                        i += 1
                    continue
            if source[i : i + 3] == '"""':
                code_chars.extend(('"', '"', '"'))
                mask_chars.extend((" ", " ", " "))
                i += 3
                in_string = "multi"
                continue
            if source[i] == '"':
                code_chars.append('"')
                mask_chars.append(" ")
                i += 1
                in_string = "single"
                continue
            ch = source[i]
            if interp_stack:
                top = interp_stack[-1]
                depth_val = int(top[1])  # type: ignore[arg-type]
                if ch == "(":
                    top[1] = depth_val + 1
                elif ch == ")":
                    depth_val -= 1
                    top[1] = depth_val
                    if depth_val == 0:
                        in_string = str(interp_stack.pop()[0])
                        code_chars.append(")")
                        mask_chars.append(" ")
                        i += 1
                        continue
            code_chars.append(ch)
            mask_chars.append(ch)
            i += 1
        else:
            if in_string == "multi" and source[i : i + 3] == '"""':
                code_chars.extend(('"', '"', '"'))
                mask_chars.extend((" ", " ", " "))
                i += 3
                in_string = None
                continue
            if in_string == "single" and source[i] == '"':
                code_chars.append('"')
                mask_chars.append(" ")
                i += 1
                in_string = None
                continue
            if source[i] == "\\" and i + 1 < n:
                nxt = source[i + 1]
                if nxt == "(":
                    code_chars.extend(("\\", "("))
                    mask_chars.extend((" ", " "))
                    i += 2
                    interp_stack.append([in_string, 1])
                    in_string = None
                    continue
                code_chars.extend(("\\", nxt))
                mask_chars.extend((" ", "\n" if nxt == "\n" else " "))
                i += 2
                continue
            ch = source[i]
            if in_string == "single" and ch == "\n":
                in_string = None
                code_chars.append(ch)
                mask_chars.append(ch)
            else:
                code_chars.append(ch)
                mask_chars.append("\n" if ch == "\n" else " ")
            i += 1

    code = "".join(code_chars)
    masked = "".join(mask_chars)
    if len(code) != n or len(masked) != n:
        raise RuntimeError(f"scanner length mismatch: source={n}, code={len(code)}, masked={len(masked)}")
    return code, masked


def find_matching_delim(masked: str, open_index: int, open_ch: str, close_ch: str) -> int | None:
    if open_index < 0 or open_index >= len(masked) or masked[open_index] != open_ch:
        return None
    depth = 0
    for pos in range(open_index, len(masked)):
        ch = masked[pos]
        if ch == open_ch:
            depth += 1
        elif ch == close_ch:
            depth -= 1
            if depth == 0:
                return pos
    return None


def extract_blocks(source: str, code: str, masked: str, pattern: str) -> list[tuple[str, str, str]]:
    """Return [(source_slice, code_slice, masked_slice)] for every `{ ... }` block matching `pattern`."""
    blocks: list[tuple[str, str, str]] = []
    for match in re.finditer(pattern, masked):
        open_idx = match.end() - 1
        close_idx = find_matching_delim(masked, open_idx, "{", "}")
        if close_idx is None:
            continue
        start = match.start()
        end = close_idx + 1
        blocks.append((source[start:end], code[start:end], masked[start:end]))
    return blocks


def extract_call_args(code: str, masked: str, pattern: str) -> list[str]:
    """Return argument slices inside `(...)` for every call matching `pattern` (ending with `(`)."""
    args_list: list[str] = []
    for match in re.finditer(pattern, masked):
        open_idx = match.end() - 1
        close_idx = find_matching_delim(masked, open_idx, "(", ")")
        if close_idx is None:
            continue
        args_list.append(code[open_idx + 1 : close_idx])
    return args_list


def run_swift_checks(failures: list[str]) -> None:
    current_focus_source = ROOT / CURRENT_FOCUS_PATH
    if not current_focus_source.is_file():
        failures.append(f"missing required Swift source: {CURRENT_FOCUS_PATH}")
        return

    try:
        swiftc = subprocess.check_output(["xcrun", "--find", "swiftc"], text=True, timeout=30).strip()
        sdk = subprocess.check_output(["xcrun", "--sdk", "macosx", "--show-sdk-path"], text=True, timeout=30).strip()
    except (OSError, subprocess.SubprocessError) as error:
        failures.append(f"could not locate swiftc / macOS SDK via xcrun: {error}")
        return

    arch = platform.machine().strip()
    with tempfile.TemporaryDirectory(prefix="tivano-current-focus-checks-") as temp:
        directory = Path(temp)
        home_dir = directory / "home"
        tmp_dir = directory / "tmp"
        home_dir.mkdir(mode=0o700)
        tmp_dir.mkdir(mode=0o700)

        main_path = directory / "ChecksMain.swift"
        binary = directory / "current-focus-checks"
        module_cache = directory / "ModuleCache"

        main_path.write_text(CHECKS_MAIN_SWIFT, encoding="utf-8")

        compile_cmd = [
            swiftc,
            "-parse-as-library",
            "-swift-version", "6",
            "-sdk", sdk,
            "-target", f"{arch}-apple-macosx15.0",
            "-module-cache-path", str(module_cache),
            "-j", "4",
            str(current_focus_source),
            str(main_path),
            "-o", str(binary),
        ]
        try:
            compiled = subprocess.run(
                compile_cmd,
                cwd=ROOT,
                capture_output=True,
                text=True,
                timeout=90,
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
                timeout=30,
            )
        except (OSError, subprocess.TimeoutExpired) as exc:
            failures.append(f"failed to execute compiled current-focus-checks: {exc}")
            return
        if run.stdout:
            print(run.stdout, end="")
        if run.stderr:
            print(run.stderr, end="", file=sys.stderr)
        if run.returncode != 0:
            failures.append(f"compiled current-focus-checks exited with status {run.returncode}")


def check_sidebar_view(failures: list[str]) -> None:
    src = read_required(SIDEBAR_VIEW_PATH, failures)
    if src is None:
        return
    code, masked = strip_comments_and_mask_strings(src)

    if "CurrentFocus.select(" not in code:
        failures.append(f"{SIDEBAR_VIEW_PATH}: must delegate focus filtering to CurrentFocus.select")

    if not re.search(r"\bFocusExpiryScheduler\b", code):
        failures.append(f"{SIDEBAR_VIEW_PATH}: must own a FocusExpiryScheduler")

    update_calls = extract_call_args(code, masked, r"\bfocusExpiry\.update\s*\(")
    if not any(
        re.search(r"\benabled\s*:", args) and re.search(r"\bnextExpiry\s*:", args)
        for args in update_calls
    ):
        failures.append(f"{SIDEBAR_VIEW_PATH}: missing focusExpiry.update(enabled:..., nextExpiry:...) call")

    list_items_blocks = extract_blocks(src, code, masked, r"\bfunc\s+listItems\s*\([^{}]*\{")
    list_items_code = ""
    if len(list_items_blocks) != 1:
        failures.append(f"{SIDEBAR_VIEW_PATH}: expected 1 listItems definition, found {len(list_items_blocks)}")
    else:
        li_src, list_items_code, li_masked = list_items_blocks[0]
        focus_branches = extract_blocks(
            li_src,
            list_items_code,
            li_masked,
            r"\bif\s+(?:[A-Za-z_][A-Za-z0-9_]*\.)?currentFocus\b[^{}]*\{",
        )
        if not focus_branches:
            failures.append(f"{SIDEBAR_VIEW_PATH}: listItems missing currentFocus branch")
        else:
            for _, branch_code, _ in focus_branches:
                if re.search(r"\bstartOfDay\b", branch_code):
                    failures.append(f"{SIDEBAR_VIEW_PATH}: currentFocus branch of listItems must not call startOfDay")
                    break

    retained_blocks = extract_blocks(
        src,
        code,
        masked,
        r"\bvar\s+retainedFocusIDs\s*:\s*[^={}\n]+\{"
        r"|\bfunc\s+retainedFocusIDs\s*\([^)]*\)(?:\s*->\s*[^{}\n]+)?\s*\{"
        r"|\blet\s+retainedFocusIDs\b[^={}\n]*=\s*\{",
    )
    if retained_blocks:
        retained_scope = "\n".join(block_code for _, block_code, _ in retained_blocks)
    elif list_items_code and re.search(r"\bretainedFocusIDs\b", list_items_code):
        retained_scope = list_items_code
    else:
        failures.append(f"{SIDEBAR_VIEW_PATH}: missing retainedFocusIDs definition")
        retained_scope = ""

    if retained_scope:
        for token in REQUIRED_RETAINED_TOKENS:
            if not re.search(rf"\b{re.escape(token)}\b", retained_scope):
                failures.append(f"{SIDEBAR_VIEW_PATH}: retainedFocusIDs must include {token!r}")

    for literal in REQUIRED_SIDEBAR_STRINGS:
        if literal not in code:
            failures.append(f"{SIDEBAR_VIEW_PATH}: missing required string {literal}")

    for forbidden in FORBIDDEN_SIDEBAR_TOKENS:
        if forbidden in code:
            failures.append(f"{SIDEBAR_VIEW_PATH}: must not contain {forbidden}")


def check_focus_expiry_scheduler(failures: list[str]) -> None:
    src = read_required(SCHEDULER_PATH, failures)
    if src is None:
        return
    code, masked = strip_comments_and_mask_strings(src)

    for token in REQUIRED_SCHEDULER_TOKENS:
        if token not in code:
            failures.append(f"{SCHEDULER_PATH}: missing required symbol {token!r}")

    deinit_blocks = extract_blocks(src, code, masked, r"\bdeinit\s*\{")
    if not deinit_blocks:
        failures.append(f"{SCHEDULER_PATH}: missing deinit block")
        return

    deinit_code = "\n".join(block_code for _, block_code, _ in deinit_blocks)
    removes_observers = "removeObserver" in deinit_code
    if not removes_observers:
        called = set(re.findall(r"\b([A-Za-z_][A-Za-z0-9_]*)\s*\(", deinit_code))
        for name in called:
            for _, fn_code, _ in extract_blocks(src, code, masked, rf"\bfunc\s+{re.escape(name)}\s*\([^{{}}]*\{{"):
                if "removeObserver" in fn_code:
                    removes_observers = True
                    break
            if removes_observers:
                break
    if not removes_observers:
        failures.append(f"{SCHEDULER_PATH}: deinit must remove notification observers")


def check_app_model(failures: list[str]) -> None:
    src = read_required(APP_MODEL_PATH, failures)
    if src is None:
        return
    code, masked = strip_comments_and_mask_strings(src)

    if not re.search(r"\bvar\s+activeTaskThreadIDs\b", code):
        failures.append(f"{APP_MODEL_PATH}: missing activeTaskThreadIDs property definition")

    update_blocks = extract_blocks(src, code, masked, r"\bfunc\s+updateTaskSleepPrevention\s*\([^{}]*\{")
    if len(update_blocks) != 1:
        failures.append(
            f"{APP_MODEL_PATH}: expected 1 updateTaskSleepPrevention definition, found {len(update_blocks)}"
        )
        return

    update_code = update_blocks[0][1]
    if not re.search(
        r"\bactiveTaskThreadIDs\s*=(?!=)|\bactiveTaskThreadIDs\.(?:insert|remove|formUnion|subtract|update)\b",
        update_code,
    ):
        failures.append(f"{APP_MODEL_PATH}: updateTaskSleepPrevention must update activeTaskThreadIDs")


def check_settings_shortcuts_commands(failures: list[str]) -> None:
    settings_src = read_required(APP_SETTINGS_PATH, failures)
    if settings_src is not None:
        settings_code, _ = strip_comments_and_mask_strings(settings_src)
        if '"sidebarActivityView"' not in settings_code:
            failures.append(f'{APP_SETTINGS_PATH}: must keep "sidebarActivityView" defaults key')
        if not re.search(r"\bvar\s+sidebarActivityView\s*:\s*Bool\b", settings_code):
            failures.append(f"{APP_SETTINGS_PATH}: must keep sidebarActivityView property")

    commands_src = read_required(APP_COMMANDS_PATH, failures)
    if commands_src is not None:
        commands_code, commands_masked = strip_comments_and_mask_strings(commands_src)
        if '"Toggle current focus"' not in commands_code:
            failures.append(f'{APP_COMMANDS_PATH}: must use "Toggle current focus"')
        if re.search(r"\bShortcutStore\b", commands_masked):
            failures.append(f"{APP_COMMANDS_PATH}: must not reference removed ShortcutStore")


def check_localization(failures: list[str]) -> None:
    raw = read_required(CATALOG_PATH, failures)
    if raw is None:
        return
    try:
        catalog = json.loads(raw)
    except ValueError as error:
        failures.append(f"{CATALOG_PATH}: invalid JSON: {error}")
        return
    strings = catalog.get("strings") if isinstance(catalog, dict) else None
    if not isinstance(strings, dict):
        failures.append(f"{CATALOG_PATH}: missing top-level 'strings' object")
        return

    for key in REQUIRED_LOCALIZATION_KEYS:
        entry = strings.get(key)
        localizations = entry.get("localizations") if isinstance(entry, dict) else None
        zh_entry = localizations.get("zh-Hans") if isinstance(localizations, dict) else None
        zh = zh_entry.get("stringUnit") if isinstance(zh_entry, dict) else None
        state = zh.get("state") if isinstance(zh, dict) else None
        value = zh.get("value") if isinstance(zh, dict) else None
        if state != "translated" or not isinstance(value, str) or not value.strip():
            failures.append(
                f"{CATALOG_PATH}: key {key!r} missing translated zh-Hans stringUnit "
                f"(state={state!r}, value={value!r})"
            )
            continue
        if key == "Current focus" and value != "当前聚焦":
            failures.append(
                f"{CATALOG_PATH}: key 'Current focus' zh-Hans value must be '当前聚焦', got {value!r}"
            )

    for forbidden in FORBIDDEN_LOCALIZATION_KEYS:
        if forbidden in strings:
            failures.append(f"{CATALOG_PATH}: obsolete key {forbidden!r} must be removed")


def check_current_focus_reserve(src: str) -> list[str]:
    failures: list[str] = []
    code, _ = strip_comments_and_mask_strings(src)
    if "matched.reserveCapacity(min(items.count, 64))" not in code:
        failures.append(f"{CURRENT_FOCUS_PATH}: CurrentFocus.select must call matched.reserveCapacity(min(items.count, 64))")
    if "matched.reserveCapacity(items.count)" in code:
        failures.append(f"{CURRENT_FOCUS_PATH}: CurrentFocus.select must not call uncapped matched.reserveCapacity(items.count)")
    return failures


def check_dual_mode_focus_cache(src: str) -> list[str]:
    failures: list[str] = []
    code, masked = strip_comments_and_mask_strings(src)
    cache_blocks = extract_blocks(src, code, masked, r"\bfinal\s+class\s+SidebarItemCache\b[^{]*\{")
    if len(cache_blocks) != 1:
        return [f"{SIDEBAR_VIEW_PATH}: expected 1 SidebarItemCache definition, found {len(cache_blocks)}"]
    _, cache_code, cache_masked = cache_blocks[0]
    for required in ("normalKey", "normalItems", "focusKey", "focusItems"):
        if not re.search(rf"\bprivate var {required}\b", cache_masked):
            failures.append(f"{SIDEBAR_VIEW_PATH}: SidebarItemCache missing dual-mode slot {required!r}")
    if "CurrentFocus.hasExpired(nextFocusExpiry, at:" not in cache_code:
        failures.append(f"{SIDEBAR_VIEW_PATH}: SidebarItemCache must rebuild cached focus list when CurrentFocus.hasExpired(nextFocusExpiry, at:) is true")
    return failures


def check_static_guards(failures: list[str]) -> None:
    before = len(failures)
    check_sidebar_view(failures)
    check_focus_expiry_scheduler(failures)
    check_app_model(failures)
    check_settings_shortcuts_commands(failures)
    check_localization(failures)

    cf_src = read_required(CURRENT_FOCUS_PATH, failures)
    if cf_src is not None:
        cf_failures = check_current_focus_reserve(cf_src)
        failures.extend(cf_failures)
        if not cf_failures:
            old = "matched.reserveCapacity(min(items.count, 64))"
            if cf_src.count(old) != 1 or not check_current_focus_reserve(cf_src.replace(old, "matched.reserveCapacity(items.count)", 1)):
                failures.append(f"{CURRENT_FOCUS_PATH}: negative control failed for reserveCapacity cap")

    sv_src = read_required(SIDEBAR_VIEW_PATH, failures)
    if sv_src is not None:
        cache_failures = check_dual_mode_focus_cache(sv_src)
        failures.extend(cache_failures)
        if not cache_failures:
            for label, old, new in (
                ("missing focus expiry check", "if wanted == focusKey, !CurrentFocus.hasExpired(nextFocusExpiry, at: now) {", "if wanted == focusKey {"),
                ("single-slot cache", "private var focusKey: Key?", "private var singleKey: Key?"),
            ):
                if sv_src.count(old) != 1 or not check_dual_mode_focus_cache(sv_src.replace(old, new, 1)):
                    failures.append(f"{SIDEBAR_VIEW_PATH}: negative control failed for {label}")

    if len(failures) == before:
        print(
            f"PASS: static source & localization guards "
            f"(SidebarView, FocusExpiryScheduler, AppModel, AppSettings, AppCommands, "
            f"CurrentFocus reserve cap, dual-mode focus cache, "
            f"{len(REQUIRED_LOCALIZATION_KEYS)} zh-Hans keys)"
        )


def main() -> int:
    if sys.flags.optimize:
        print("FAIL: run without -O or PYTHONOPTIMIZE; assertions must remain enabled", file=sys.stderr)
        return 1

    failures: list[str] = []
    run_swift_checks(failures)
    check_static_guards(failures)

    if failures:
        for failure in failures:
            print(f"FAIL: {failure}", file=sys.stderr)
        return 1

    print("PASS: current_focus_checks (runtime + static + localization)")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
