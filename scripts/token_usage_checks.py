#!/usr/bin/env python3
"""Offline checks for Token Usage auto-refresh, freshness UI, and localization:
1. Static invariant checks on TokenUsageSettingsPage.swift and Localizable.xcstrings:
   - Circular iconOnly: true refresh button exists and calls model.tokenUsage.refresh()
   - Top freshnessControl / "Refresh token usage" marker exists outside dataSourceCardContent
   - dataSourceCardContent has no duplicate Button("Refresh")
   - Every TimelineView in TokenUsageSettingsPage.swift is gated by FrontMonitor.shared.isVisible
   - Required token usage keys ("Couldn't refresh", "Refresh token usage", etc.) exist in
     Localizable.xcstrings with translated non-empty zh-Hans values and matching format specifiers
2. Compiles production TokenUsage.swift, Formatting.swift, and TokenUsageModel.swift into a
   temporary directory with in-memory Swift shims (no real filesystem, NSWorkspace, or CLI) and
   exercises TokenUsageModel's auto-refresh, staleness, cooldown, missing-source, and scope logic.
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

SETTINGS_PAGE_PATH = "Tivano/App/Views/Settings/TokenUsageSettingsPage.swift"
CATALOG_PATH = "Tivano/Resources/Localizable.xcstrings"

COMPILE_SOURCES = (
    "Tivano/Core/Models/TokenUsage.swift",
    "Tivano/Core/Support/Formatting.swift",
    "Tivano/App/TokenUsage/TokenUsageModel.swift",
)

REQUIRED_LOCALIZATION_KEYS = (
    "Couldn't refresh",
    "Refresh token usage",
    "Refresh",
    "Refreshing…",
    "Retry",
    "Updated %@",
    "%@ · %@",
    "No token usage loaded",
)

FMT_LITERAL = re.compile(r"%%|%#@[^@]*@")
FMT_SPECIFIER = re.compile(
    r"%(?:(\d+)\$)?[-+ #0']*\d*(?:\.\d+)?(hh|h|ll|l|q|z|t|j|L)?([@dDiuUxXoOfFeEgGaAcCsSp])"
)


def fail(message: str) -> None:
    print(f"FAIL: {message}", file=sys.stderr)
    raise SystemExit(1)


def read_required(rel: str) -> str:
    path = ROOT / rel
    if not path.is_file():
        fail(f"missing required file: {rel}")
    return path.read_text(encoding="utf-8")


def mask_comments_and_strings(source: str) -> str:
    pattern = re.compile(r'//[^\n]*|/\*[\s\S]*?\*/|"""[\s\S]*?"""|"(?:\\.|[^"\\])*"')
    return pattern.sub(lambda m: re.sub(r"[^\n]", " ", m.group(0)), source)


def strip_comments(source: str) -> str:
    source = re.sub(r"/\*[\s\S]*?\*/", "", source)
    source = re.sub(r"//[^\n]*", "", source)
    return source


def find_matching_delim(text: str, open_index: int, open_ch: str, close_ch: str, label: str) -> int:
    if open_index < 0 or open_index >= len(text) or text[open_index] != open_ch:
        fail(f"{label}: expected {open_ch!r} at index {open_index}")
    depth = 0
    for pos in range(open_index, len(text)):
        ch = text[pos]
        if ch == open_ch:
            depth += 1
        elif ch == close_ch:
            depth -= 1
            if depth == 0:
                return pos
    fail(f"{label}: unbalanced {open_ch}{close_ch}")
    return -1


def extract_block(source: str, pattern: str, label: str) -> str:
    masked = mask_comments_and_strings(source)
    matches = list(re.finditer(pattern, masked))
    if len(matches) != 1:
        fail(f"{label}: expected 1 match for {pattern!r}, found {len(matches)}")
    open_idx = matches[0].end() - 1
    close_idx = find_matching_delim(masked, open_idx, "{", "}", label)
    return source[matches[0].start() : close_idx + 1]


def format_specifiers(text: str) -> dict[int, str]:
    positions: dict[int, str] = {}
    next_index = 1
    for match in FMT_SPECIFIER.finditer(FMT_LITERAL.sub("", text)):
        number, length, conv = match.groups()
        idx = next_index if number is None else int(number)
        if number is None:
            next_index += 1
        positions[idx] = f"{length or ''}{conv}"
    return positions


def check_static_invariants() -> None:
    failures: list[str] = []

    # 1. TokenUsageSettingsPage static UI & lifecycle checks
    page_src = read_required(SETTINGS_PAGE_PATH)
    page_clean = strip_comments(page_src)
    page_masked = mask_comments_and_strings(page_src)

    if not re.search(r"\.chromePillButton\s*\([^)]*\biconOnly\s*:\s*true\b[^)]*\)", page_clean):
        failures.append(f"{SETTINGS_PAGE_PATH}: missing circular .chromePillButton(... iconOnly: true) refresh button")
    if not re.search(r"\bmodel\.tokenUsage\.refresh\s*\(\s*\)", page_clean):
        failures.append(f"{SETTINGS_PAGE_PATH}: missing model.tokenUsage.refresh() action")

    if '"Refresh token usage"' not in page_clean:
        failures.append(f'{SETTINGS_PAGE_PATH}: missing "Refresh token usage" marker for top freshness control')
    if not re.search(r"\bfreshnessControl\b", page_clean) and '"Couldn\'t refresh"' not in page_clean:
        failures.append(f"{SETTINGS_PAGE_PATH}: missing freshnessControl / compact failure label in top freshness UI")

    data_source_block = extract_block(
        page_src,
        r"\b(?:func|var)\s+dataSourceCardContent\b[^{]*\{",
        f"{SETTINGS_PAGE_PATH} dataSourceCardContent",
    )
    data_source_clean = strip_comments(data_source_block)
    if re.search(r'\bButton\s*\(\s*"Refresh"\s*\)', data_source_clean):
        failures.append(f'{SETTINGS_PAGE_PATH}: dataSourceCardContent must not contain duplicate Button("Refresh")')
    if re.search(r"\bmodel\.tokenUsage\.refresh\s*\(", data_source_clean):
        failures.append(f"{SETTINGS_PAGE_PATH}: dataSourceCardContent must not duplicate model.tokenUsage.refresh()")
    if '"Refresh token usage"' in data_source_clean:
        failures.append(f'{SETTINGS_PAGE_PATH}: "Refresh token usage" control belongs in top freshness row, not dataSourceCardContent')

    timeline_matches = list(re.finditer(r"\bTimelineView\s*\(", page_masked))
    if not timeline_matches:
        failures.append(f"{SETTINGS_PAGE_PATH}: expected TimelineView for relative freshness updates")
    else:
        gated_spans: list[tuple[int, int]] = []
        for if_match in re.finditer(r"\bif\b[^{};]*\bFrontMonitor\.shared\.isVisible\b[^{};]*\{", page_masked):
            open_brace = if_match.end() - 1
            close_brace = find_matching_delim(
                page_masked, open_brace, "{", "}", f"{SETTINGS_PAGE_PATH} FrontMonitor.shared.isVisible"
            )
            gated_spans.append((open_brace, close_brace))
        for tv_match in timeline_matches:
            tv_pos = tv_match.start()
            open_paren = tv_match.end() - 1
            close_paren = find_matching_delim(
                page_masked, open_paren, "(", ")", f"{SETTINGS_PAGE_PATH} TimelineView"
            )
            in_gated_if = any(start < tv_pos < end for start, end in gated_spans)
            in_tv_args = "FrontMonitor.shared.isVisible" in page_masked[open_paren : close_paren + 1]
            if not (in_gated_if or in_tv_args):
                line = page_src.count("\n", 0, tv_pos) + 1
                failures.append(
                    f"{SETTINGS_PAGE_PATH}:{line}: TimelineView must be gated by FrontMonitor.shared.isVisible"
                )

    # 2. Localizable.xcstrings completeness & printf specifier agreement
    try:
        catalog = json.loads(read_required(CATALOG_PATH))
    except ValueError as error:
        fail(f"{CATALOG_PATH}: invalid JSON: {error}")
    strings = catalog.get("strings") if isinstance(catalog, dict) else None
    if not isinstance(strings, dict):
        fail(f"{CATALOG_PATH}: missing top-level 'strings' object")

    for key in REQUIRED_LOCALIZATION_KEYS:
        entry = strings.get(key)
        zh = (
            entry.get("localizations", {}).get("zh-Hans", {}).get("stringUnit", {})
            if isinstance(entry, dict)
            else {}
        )
        state = zh.get("state") if isinstance(zh, dict) else None
        value = zh.get("value") if isinstance(zh, dict) else None
        if state != "translated" or not isinstance(value, str) or not value.strip():
            failures.append(
                f"{CATALOG_PATH}: key {key!r} missing translated zh-Hans value (state={state!r}, value={value!r})"
            )
            continue
        if format_specifiers(key) != format_specifiers(value):
            failures.append(
                f"{CATALOG_PATH}: key {key!r} format specifiers {format_specifiers(key)} "
                f"do not match zh-Hans {value!r} {format_specifiers(value)}"
            )

    if failures:
        for item in failures:
            print(f"FAIL: {item}", file=sys.stderr)
        raise SystemExit(1)

    print(
        f"PASS static invariants ({SETTINGS_PAGE_PATH} freshness UI & FrontMonitor TimelineView gate, "
        f"{len(REQUIRED_LOCALIZATION_KEYS)} zh-Hans keys)"
    )


SHIMS_SWIFT = r'''import Foundation

struct CheckFailure: Error, CustomStringConvertible, Sendable {
    let description: String
    init(_ message: String) { description = message }
}

enum TokenTakenStatus: Equatable, Sendable {
    case notInstalled
    case installed(version: String?)
}

enum TokenUsageFetchError: Error, Equatable, Sendable {
    case cliMissing
    case noData
    case unsupportedSchema
    case timedOut
    case failed(status: Int32, message: String)
    case schemaChanged(missing: [String])
    case cancelled
    case other(String)
}

enum TokenWatershedMetric: Hashable, Sendable {
    case tokens, cost
}

enum TokenKind: Int, Hashable, CaseIterable, Sendable {
    case input, cacheRead, cacheWrite, output
}

enum TokenWatershedSelection: Hashable, Sendable {
    case tool(String), model(String), kind(TokenKind)
}

enum TokenTimeStrip {
    struct Data: Equatable, Sendable {
        let days: [TokenUsageDay]
        let toolOrder: [String]
    }
}

struct TokenWatershedData: Equatable, Sendable {
    let rows: [TokenUsageRow]
}

@MainActor
final class FakeTokenEnvironment {
    struct FetchCall: Equatable, Sendable {
        let lastDays: Int
        let timeZoneIdentifier: String
        let scope: TokenUsageScope
    }

    static let shared = FakeTokenEnvironment()

    var status: TokenTakenStatus = .installed(version: "1.0.0")
    var cachedSnapshot: TokenUsageSnapshot?
    var detectCount = 0
    var loadCacheCount = 0
    var saveCacheCount = 0
    var savedSnapshots: [TokenUsageSnapshot] = []
    var saveError: (any Error)?
    var fetchCalls: [FetchCall] = []
    var fetchHandler: (@MainActor (Int, TimeZone, TokenUsageScope) async throws -> TokenUsageSnapshot)?

    var holdNextFetch = false
    private var heldFetchContinuation: CheckedContinuation<Void, Never>?

    func reset() {
        releaseHeldFetch()
        status = .installed(version: "1.0.0")
        cachedSnapshot = nil
        detectCount = 0
        loadCacheCount = 0
        saveCacheCount = 0
        savedSnapshots.removeAll()
        saveError = nil
        fetchCalls.removeAll()
        fetchHandler = nil
        holdNextFetch = false
    }

    func releaseHeldFetch() {
        if let continuation = heldFetchContinuation {
            heldFetchContinuation = nil
            continuation.resume()
        }
    }

    func waitUntilFetchHeld(timeoutMilliseconds: Int = 5_000) async throws {
        if heldFetchContinuation != nil { return }
        let deadline = ContinuousClock.now + .milliseconds(timeoutMilliseconds)
        while heldFetchContinuation == nil {
            if ContinuousClock.now >= deadline {
                throw CheckFailure("timed out waiting for held fetch to enter")
            }
            await Task.yield()
            if heldFetchContinuation != nil { return }
            try? await Task.sleep(for: .milliseconds(2))
        }
    }

    func detect() async -> TokenTakenStatus {
        detectCount += 1
        await Task.yield()
        return status
    }

    func loadCache() async -> TokenUsageSnapshot? {
        loadCacheCount += 1
        await Task.yield()
        return cachedSnapshot
    }

    func saveCache(_ snapshot: TokenUsageSnapshot) async throws {
        saveCacheCount += 1
        await Task.yield()
        if let saveError {
            throw saveError
        }
        cachedSnapshot = snapshot
        savedSnapshots.append(snapshot)
    }

    func fetch(
        lastDays: Int,
        timeZone: TimeZone,
        scope: TokenUsageScope
    ) async throws -> TokenUsageSnapshot {
        fetchCalls.append(FetchCall(
            lastDays: lastDays,
            timeZoneIdentifier: timeZone.identifier,
            scope: scope
        ))
        if holdNextFetch {
            holdNextFetch = false
            await withTaskCancellationHandler {
                await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                    if Task.isCancelled {
                        continuation.resume()
                    } else {
                        self.heldFetchContinuation = continuation
                    }
                }
            } onCancel: {
                Task { @MainActor in
                    FakeTokenEnvironment.shared.releaseHeldFetch()
                }
            }
            try Task.checkCancellation()
        } else {
            await Task.yield()
        }
        guard let handler = fetchHandler else {
            throw TokenUsageFetchError.other("missing fetchHandler in offline check")
        }
        return try await handler(lastDays, timeZone, scope)
    }
}

enum TokenTakenSource {
    static let bundleIdentifier = "io.github.elijah7x.TokenTaken"
    static let sourceID = "token-taken"

    static func detect() async -> TokenTakenStatus {
        await FakeTokenEnvironment.shared.detect()
    }

    static func fetch(
        lastDays: Int,
        timeZone: TimeZone,
        scope: TokenUsageScope
    ) async throws -> TokenUsageSnapshot {
        try await FakeTokenEnvironment.shared.fetch(
            lastDays: lastDays,
            timeZone: timeZone,
            scope: scope
        )
    }
}

enum TokenUsageCache {
    static func load() async -> TokenUsageSnapshot? {
        await FakeTokenEnvironment.shared.loadCache()
    }

    static func save(_ snapshot: TokenUsageSnapshot) async throws {
        try await FakeTokenEnvironment.shared.saveCache(snapshot)
    }
}
'''


MAIN_SWIFT = r'''import Foundation

final class TestClock: @unchecked Sendable {
    private let lock = NSLock()
    private var currentDate: Date
    private var currentTimeZone: TimeZone

    init(date: Date, timeZone: TimeZone) {
        self.currentDate = date
        self.currentTimeZone = timeZone
    }

    var date: Date {
        get {
            lock.lock()
            defer { lock.unlock() }
            return currentDate
        }
        set {
            lock.lock()
            defer { lock.unlock() }
            currentDate = newValue
        }
    }

    var timeZone: TimeZone {
        get {
            lock.lock()
            defer { lock.unlock() }
            return currentTimeZone
        }
        set {
            lock.lock()
            defer { lock.unlock() }
            currentTimeZone = newValue
        }
    }
}

func require(_ condition: @autoclosure () -> Bool, _ message: String) throws {
    if !condition() { throw CheckFailure(message) }
}

func makeDate(
    _ year: Int,
    _ month: Int,
    _ day: Int,
    _ hour: Int,
    _ minute: Int,
    _ second: Int = 0,
    timeZone: TimeZone
) throws -> Date {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = timeZone
    var components = DateComponents()
    components.year = year
    components.month = month
    components.day = day
    components.hour = hour
    components.minute = minute
    components.second = second
    components.timeZone = timeZone
    guard let date = calendar.date(from: components) else {
        throw CheckFailure("could not construct date \(year)-\(month)-\(day) \(hour):\(minute):\(second)")
    }
    return date
}

func dayString(_ date: Date, timeZone: TimeZone) -> String {
    DayFormatterCache.shared.withFormatter(for: timeZone) { _, formatter in
        formatter.string(from: date)
    }
}

func makeSnapshot(
    fetchedAt: Date,
    toDay: String? = nil,
    fromDay: String? = nil,
    timeZone: TimeZone,
    scope: TokenUsageScope = .all,
    totalTokens: Int64 = 1_000,
    version: String? = "1.0.0"
) -> TokenUsageSnapshot {
    let resolvedTo = toDay ?? dayString(fetchedAt, timeZone: timeZone)
    let resolvedFrom = fromDay ?? resolvedTo
    let row = TokenUsageRow(
        day: resolvedTo,
        tool: "claude",
        model: "claude-opus-4-1",
        inputTokens: totalTokens,
        cachedInputTokens: 0,
        cacheWriteTokens: 0,
        outputTokens: 0,
        reasoningTokens: 0,
        totalTokens: totalTokens,
        costUSD: Decimal(1)
    )
    return TokenUsageSnapshot(
        schemaVersion: TokenUsageSnapshot.currentSchemaVersion,
        source: TokenUsageSourceInfo(
            id: TokenTakenSource.sourceID,
            displayName: "Token Taken",
            version: version,
            fetchedFrom: "/fake/token-taken"
        ),
        fetchedAt: fetchedAt,
        from: resolvedFrom,
        to: resolvedTo,
        timeZone: timeZone.identifier,
        scope: scope,
        rows: [row],
        warnings: []
    )
}

@MainActor
func waitUntil(
    _ description: String,
    timeoutMilliseconds: Int = 5_000,
    condition: () -> Bool
) async throws {
    if condition() { return }
    let deadline = ContinuousClock.now + .milliseconds(timeoutMilliseconds)
    while !condition() {
        if ContinuousClock.now >= deadline {
            throw CheckFailure("timed out waiting for: \(description)")
        }
        await Task.yield()
        if condition() { return }
        try? await Task.sleep(for: .milliseconds(2))
    }
}

@MainActor
func assertNoFetch(
    _ model: TokenUsageModel,
    previousFetchCount: Int,
    expectedDetectCount: Int,
    expectedLoadCount: Int? = nil,
    context: String
) async throws {
    let env = FakeTokenEnvironment.shared
    try await waitUntil("\(context): detectCount >= \(expectedDetectCount)") {
        env.detectCount >= expectedDetectCount
    }
    if let expectedLoadCount {
        try await waitUntil("\(context): loadCacheCount >= \(expectedLoadCount)") {
            env.loadCacheCount >= expectedLoadCount
        }
    }
    for _ in 0..<20 {
        await Task.yield()
    }
    try? await Task.sleep(for: .milliseconds(25))
    for _ in 0..<10 {
        await Task.yield()
    }
    try require(
        env.fetchCalls.count == previousFetchCount,
        "\(context): expected fetchCalls.count == \(previousFetchCount), got \(env.fetchCalls.count)"
    )
    try require(!model.isFetching, "\(context): expected model.isFetching == false")
}

@MainActor
func testAutoRefreshConstantsAndStaleness() throws {
    try require(
        TokenUsageModel.autoRefreshInterval == 900,
        "expected TokenUsageModel.autoRefreshInterval == 900, got \(TokenUsageModel.autoRefreshInterval)"
    )
    let _ = TokenUsageModel()

    let tzUTC = TimeZone(identifier: "UTC")!
    let tzTokyo = TimeZone(identifier: "Asia/Tokyo")!
    let tzLA = TimeZone(identifier: "America/Los_Angeles")!

    let t0 = try makeDate(2026, 12, 3, 10, 0, 0, timeZone: tzUTC)
    let snap = makeSnapshot(fetchedAt: t0, timeZone: tzUTC)

    try require(
        !TokenUsageModel.isSnapshotStale(snap, now: t0.addingTimeInterval(300), timeZone: tzUTC),
        "5-minute same-day snapshot must be fresh"
    )
    try require(
        !TokenUsageModel.isSnapshotStale(snap, now: t0.addingTimeInterval(899), timeZone: tzUTC),
        "14m59s same-day snapshot must be fresh"
    )
    try require(
        TokenUsageModel.isSnapshotStale(snap, now: t0.addingTimeInterval(900), timeZone: tzUTC),
        "15m00s same-day snapshot must be stale"
    )
    try require(
        TokenUsageModel.isSnapshotStale(snap, now: t0.addingTimeInterval(1_200), timeZone: tzUTC),
        "20-minute same-day snapshot must be stale"
    )

    // Cross-day rollover (< 15 min) must be stale.
    let beforeMidnight = try makeDate(2026, 12, 3, 23, 55, 0, timeZone: tzTokyo)
    let afterMidnight = try makeDate(2026, 12, 4, 0, 2, 0, timeZone: tzTokyo)
    let midnightSnap = makeSnapshot(fetchedAt: beforeMidnight, timeZone: tzTokyo)
    try require(
        TokenUsageModel.isSnapshotStale(midnightSnap, now: afterMidnight, timeZone: tzTokyo),
        "cross-day rollover (23:55 -> 00:02) must be stale"
    )

    // Timezone/day-window mismatch (snapshot.to != today in current timezone) must be stale even < 15 min & same day in current zone.
    let tzInstant = try makeDate(2026, 12, 4, 0, 30, 0, timeZone: tzUTC) // Dec 3 16:30 LA, Dec 4 09:30 Tokyo
    let laSnap = makeSnapshot(fetchedAt: tzInstant, timeZone: tzLA)
    try require(laSnap.to == "2026-12-03", "expected LA snapshot.to == 2026-12-03, got \(laSnap.to)")
    try require(
        TokenUsageModel.isSnapshotStale(laSnap, now: tzInstant.addingTimeInterval(120), timeZone: tzTokyo),
        "timezone/day-window mismatch (snapshot.to != today in current timezone) must be stale"
    )

    print("PASS TokenUsageModel.autoRefreshInterval & isSnapshotStale(_:now:timeZone:)")
}

@MainActor
func testCase1EmptyCacheFetchesOnce() async throws {
    let env = FakeTokenEnvironment.shared
    env.reset()

    let tz = TimeZone(identifier: "UTC")!
    let clock = TestClock(date: try makeDate(2026, 12, 3, 10, 0, 0, timeZone: tz), timeZone: tz)
    env.status = .installed(version: "1.4.0")
    env.cachedSnapshot = nil
    env.fetchHandler = { _, zone, scope in
        makeSnapshot(fetchedAt: clock.date, timeZone: zone, scope: scope, totalTokens: 4_200, version: "1.4.0")
    }

    let model = TokenUsageModel(now: { clock.date }, timeZone: { clock.timeZone })
    model.onAppear()

    try await waitUntil("case 1 initial fetch completes") {
        env.fetchCalls.count == 1 && !model.isFetching
    }
    try require(env.fetchCalls.count == 1, "case 1: expected 1 fetch, got \(env.fetchCalls.count)")
    try require(model.phase == .idle, "case 1: expected .idle phase, got \(model.phase)")
    try require(model.snapshot?.fetchedAt == clock.date, "case 1: snapshot fetchedAt mismatch")
    try require(model.summary.total == 4_200, "case 1: expected total 4200, got \(model.summary.total)")
    try require(model.isSaved, "case 1: expected isSaved == true")
    try require(env.saveCacheCount == 1, "case 1: expected 1 cache save, got \(env.saveCacheCount)")

    // Immediate second onAppear() sees fresh snapshot and does not fetch again.
    let detectsBefore = env.detectCount
    model.onAppear()
    try await assertNoFetch(
        model,
        previousFetchCount: 1,
        expectedDetectCount: detectsBefore + 1,
        context: "case 1 second onAppear"
    )
    print("PASS case 1: empty cache -> onAppear() fetches once")
}

@MainActor
func testCase2FreshSameDayCacheSkipsFetch() async throws {
    let env = FakeTokenEnvironment.shared
    env.reset()

    let tz = TimeZone(identifier: "UTC")!
    let cachedAt = try makeDate(2026, 12, 3, 10, 0, 0, timeZone: tz)
    let clock = TestClock(date: try makeDate(2026, 12, 3, 10, 10, 0, timeZone: tz), timeZone: tz)
    env.status = .installed(version: "1.4.0")
    env.cachedSnapshot = makeSnapshot(fetchedAt: cachedAt, timeZone: tz, totalTokens: 2_500)
    env.fetchHandler = { _, _, _ in
        throw CheckFailure("case 2 must not fetch for fresh same-day cache")
    }

    let model = TokenUsageModel(now: { clock.date }, timeZone: { clock.timeZone })
    model.onAppear()

    try await assertNoFetch(
        model,
        previousFetchCount: 0,
        expectedDetectCount: 1,
        expectedLoadCount: 1,
        context: "case 2 fresh same-day cache"
    )
    try require(model.phase == .idle, "case 2: expected .idle phase")
    try require(model.snapshot?.fetchedAt == cachedAt, "case 2: expected cached snapshot loaded")
    try require(model.summary.total == 2_500, "case 2: expected cached total 2500")
    try require(model.isSaved, "case 2: expected isSaved == true")
    print("PASS case 2: fresh same-day cache -> onAppear() skips fetch")
}

@MainActor
func testCase3StaleCacheKeepsSnapshotWhileFetching() async throws {
    let env = FakeTokenEnvironment.shared
    env.reset()

    let tz = TimeZone(identifier: "UTC")!
    let cachedAt = try makeDate(2026, 12, 3, 10, 0, 0, timeZone: tz)
    let nowDate = try makeDate(2026, 12, 3, 10, 15, 0, timeZone: tz) // exact 15-min boundary
    let clock = TestClock(date: nowDate, timeZone: tz)

    env.status = .installed(version: "1.4.0")
    env.cachedSnapshot = makeSnapshot(fetchedAt: cachedAt, timeZone: tz, totalTokens: 1_100)
    env.holdNextFetch = true
    env.fetchHandler = { _, zone, scope in
        makeSnapshot(fetchedAt: clock.date, timeZone: zone, scope: scope, totalTokens: 3_300)
    }

    let model = TokenUsageModel(now: { clock.date }, timeZone: { clock.timeZone })
    model.onAppear()

    try await env.waitUntilFetchHeld()
    try require(model.phase == .fetching, "case 3: expected .fetching while refresh is in flight")
    try require(
        model.snapshot?.fetchedAt == cachedAt,
        "case 3: cached snapshot must remain visible while stale auto-refresh is in flight"
    )
    try require(model.summary.total == 1_100, "case 3: cached summary must remain visible while fetching")

    env.releaseHeldFetch()
    try await waitUntil("case 3 refresh finishes") { !model.isFetching }

    try require(env.fetchCalls.count == 1, "case 3: expected 1 fetch")
    try require(model.phase == .idle, "case 3: expected .idle after success, got \(model.phase)")
    try require(model.snapshot?.fetchedAt == nowDate, "case 3: expected refreshed fetchedAt")
    try require(model.summary.total == 3_300, "case 3: expected refreshed total 3300")
    try require(model.refreshToken == 1, "case 3: expected refreshToken == 1, got \(model.refreshToken)")
    try require(env.saveCacheCount == 1, "case 3: expected cache save after refresh")
    print("PASS case 3: stale cache (>= 15 min) keeps cached snapshot while fetching and replaces on success")
}

@MainActor
func testCase4CrossDayRolloverTriggersFetch() async throws {
    let env = FakeTokenEnvironment.shared
    env.reset()

    let tz = TimeZone(identifier: "Asia/Shanghai")!
    let cachedAt = try makeDate(2026, 12, 3, 23, 55, 0, timeZone: tz)
    let nowDate = try makeDate(2026, 12, 4, 0, 2, 0, timeZone: tz) // 7 min later, next calendar day
    let clock = TestClock(date: nowDate, timeZone: tz)

    env.status = .installed(version: "1.4.0")
    env.cachedSnapshot = makeSnapshot(fetchedAt: cachedAt, timeZone: tz, totalTokens: 5_000)
    env.fetchHandler = { _, zone, scope in
        makeSnapshot(fetchedAt: clock.date, timeZone: zone, scope: scope, totalTokens: 5_200)
    }

    let model = TokenUsageModel(now: { clock.date }, timeZone: { clock.timeZone })
    model.onAppear()

    try await waitUntil("case 4 cross-day fetch completes") {
        env.fetchCalls.count == 1 && !model.isFetching
    }
    try require(model.phase == .idle, "case 4: expected .idle")
    try require(model.snapshot?.to == "2026-12-04", "case 4: expected snapshot.to == 2026-12-04")
    try require(model.summary.total == 5_200, "case 4: expected refreshed total 5200")
    print("PASS case 4: cross-day rollover (23:55 -> 00:02) triggers fetch")
}

@MainActor
func testCase5TimezoneMismatchTriggersFetch() async throws {
    let env = FakeTokenEnvironment.shared
    env.reset()

    let tzUTC = TimeZone(identifier: "UTC")!
    let tzLA = TimeZone(identifier: "America/Los_Angeles")!
    let tzTokyo = TimeZone(identifier: "Asia/Tokyo")!

    // 2026-12-04 00:30:00 UTC is 2026-12-03 16:30 in LA and 2026-12-04 09:30 in Tokyo.
    let cachedAt = try makeDate(2026, 12, 4, 0, 30, 0, timeZone: tzUTC)
    let nowDate = cachedAt.addingTimeInterval(120) // only 2 min later; same calendar day in Tokyo, but snapshot.to is 2026-12-03
    let clock = TestClock(date: nowDate, timeZone: tzTokyo)

    env.status = .installed(version: "1.4.0")
    env.cachedSnapshot = makeSnapshot(fetchedAt: cachedAt, timeZone: tzLA, totalTokens: 6_000)
    env.fetchHandler = { _, zone, scope in
        makeSnapshot(fetchedAt: clock.date, timeZone: zone, scope: scope, totalTokens: 6_400)
    }

    let model = TokenUsageModel(now: { clock.date }, timeZone: { clock.timeZone })
    model.onAppear()

    try await waitUntil("case 5 timezone mismatch fetch completes") {
        env.fetchCalls.count == 1 && !model.isFetching
    }
    try require(
        env.fetchCalls[0].timeZoneIdentifier == tzTokyo.identifier,
        "case 5: expected fetch in current timezone \(tzTokyo.identifier), got \(env.fetchCalls[0].timeZoneIdentifier)"
    )
    try require(model.snapshot?.to == "2026-12-04", "case 5: expected snapshot.to == 2026-12-04")
    try require(model.summary.total == 6_400, "case 5: expected refreshed total 6400")
    print("PASS case 5: timezone/day-window mismatch (snapshot.to != today) triggers fetch")
}

@MainActor
func testCase6FailedRefreshCooldownAndRecovery() async throws {
    let env = FakeTokenEnvironment.shared
    let tz = TimeZone(identifier: "Asia/Shanghai")!

    // 6a. Failure preserves old snapshot & fetchedAt, suppresses focus-bounce during 15-min cooldown,
    //     and allows immediate manual refresh() recovery.
    do {
        env.reset()
        let oldFetchedAt = try makeDate(2026, 12, 3, 10, 0, 0, timeZone: tz)
        let clock = TestClock(date: try makeDate(2026, 12, 3, 10, 20, 0, timeZone: tz), timeZone: tz)
        env.status = .installed(version: "1.4.0")
        env.cachedSnapshot = makeSnapshot(fetchedAt: oldFetchedAt, timeZone: tz, totalTokens: 7_000)
        env.fetchHandler = { _, _, _ in
            throw TokenUsageFetchError.timedOut
        }

        let model = TokenUsageModel(now: { clock.date }, timeZone: { clock.timeZone })
        model.onAppear()

        try await waitUntil("case 6a failed auto-refresh settles") {
            env.fetchCalls.count == 1 && !model.isFetching
        }
        try require(model.phase == .failed(.timedOut), "case 6a: expected .failed(.timedOut), got \(model.phase)")
        try require(model.snapshot?.fetchedAt == oldFetchedAt, "case 6a: old fetchedAt must be preserved on failure")
        try require(model.summary.total == 7_000, "case 6a: old snapshot rows must be preserved on failure")

        // Focus bounce 1 min later -> suppressed by cooldown.
        clock.date = try makeDate(2026, 12, 3, 10, 21, 0, timeZone: tz)
        var detectsBefore = env.detectCount
        model.onAppear()
        try await assertNoFetch(
            model,
            previousFetchCount: 1,
            expectedDetectCount: detectsBefore + 1,
            context: "case 6a focus-bounce 1 min after failure"
        )
        try require(model.phase == .failed(.timedOut), "case 6a: phase should remain .failed during cooldown")
        try require(model.snapshot?.fetchedAt == oldFetchedAt, "case 6a: old snapshot should stay visible during cooldown")

        // Focus bounce 14m59s later -> still suppressed.
        clock.date = try makeDate(2026, 12, 3, 10, 34, 59, timeZone: tz)
        detectsBefore = env.detectCount
        model.onAppear()
        try await assertNoFetch(
            model,
            previousFetchCount: 1,
            expectedDetectCount: detectsBefore + 1,
            context: "case 6a focus-bounce 14m59s after failure"
        )

        // Manual refresh() bypasses cooldown and recovers immediately.
        env.fetchHandler = { _, zone, scope in
            makeSnapshot(fetchedAt: clock.date, timeZone: zone, scope: scope, totalTokens: 7_700)
        }
        model.refresh()
        try await waitUntil("case 6a manual refresh recovery completes") {
            env.fetchCalls.count == 2 && !model.isFetching
        }
        try require(model.phase == .idle, "case 6a: manual refresh should recover to .idle, got \(model.phase)")
        try require(model.snapshot?.fetchedAt == clock.date, "case 6a: manual refresh should update fetchedAt")
        try require(model.summary.total == 7_700, "case 6a: manual refresh should update snapshot data")
    }

    // 6b. Cooldown expiry (>= 15 min) allows automatic onAppear() retry.
    do {
        env.reset()
        let oldFetchedAt = try makeDate(2026, 12, 3, 10, 0, 0, timeZone: tz)
        let clock = TestClock(date: try makeDate(2026, 12, 3, 10, 20, 0, timeZone: tz), timeZone: tz)
        env.status = .installed(version: "1.4.0")
        env.cachedSnapshot = makeSnapshot(fetchedAt: oldFetchedAt, timeZone: tz, totalTokens: 7_100)
        env.fetchHandler = { _, _, _ in
            throw TokenUsageFetchError.failed(status: 1, message: "transient error")
        }

        let model = TokenUsageModel(now: { clock.date }, timeZone: { clock.timeZone })
        model.onAppear()
        try await waitUntil("case 6b initial failure settles") {
            env.fetchCalls.count == 1 && !model.isFetching
        }
        try require(model.phase == .failed(.failed(status: 1, message: "transient error")), "case 6b: expected failure phase")

        // Advance clock by exactly 15 minutes (900s).
        clock.date = try makeDate(2026, 12, 3, 10, 35, 0, timeZone: tz)
        env.fetchHandler = { _, zone, scope in
            makeSnapshot(fetchedAt: clock.date, timeZone: zone, scope: scope, totalTokens: 8_100)
        }
        model.onAppear()
        try await waitUntil("case 6b post-cooldown auto-retry completes") {
            env.fetchCalls.count == 2 && !model.isFetching
        }
        try require(model.phase == .idle, "case 6b: expected .idle after cooldown auto-retry")
        try require(model.snapshot?.fetchedAt == clock.date, "case 6b: expected updated fetchedAt")
        try require(model.summary.total == 8_100, "case 6b: expected updated total 8100")
    }

    // 6c. Crossing midnight expires cooldown even when < 15 min elapsed since failure.
    do {
        env.reset()
        let oldFetchedAt = try makeDate(2026, 12, 3, 23, 0, 0, timeZone: tz)
        let clock = TestClock(date: try makeDate(2026, 12, 3, 23, 55, 0, timeZone: tz), timeZone: tz)
        env.status = .installed(version: "1.4.0")
        env.cachedSnapshot = makeSnapshot(fetchedAt: oldFetchedAt, timeZone: tz, totalTokens: 7_200)
        env.fetchHandler = { _, _, _ in
            throw TokenUsageFetchError.timedOut
        }

        let model = TokenUsageModel(now: { clock.date }, timeZone: { clock.timeZone })
        model.onAppear()
        try await waitUntil("case 6c initial failure settles") {
            env.fetchCalls.count == 1 && !model.isFetching
        }

        // Same day 2 min later -> still suppressed.
        clock.date = try makeDate(2026, 12, 3, 23, 57, 0, timeZone: tz)
        let detectsBefore = env.detectCount
        model.onAppear()
        try await assertNoFetch(
            model,
            previousFetchCount: 1,
            expectedDetectCount: detectsBefore + 1,
            context: "case 6c same-day cooldown"
        )

        // Cross midnight (only 7 min after 23:55 failure) -> retries automatically.
        clock.date = try makeDate(2026, 12, 4, 0, 2, 0, timeZone: tz)
        env.fetchHandler = { _, zone, scope in
            makeSnapshot(fetchedAt: clock.date, timeZone: zone, scope: scope, totalTokens: 8_500)
        }
        model.onAppear()
        try await waitUntil("case 6c post-midnight auto-retry completes") {
            env.fetchCalls.count == 2 && !model.isFetching
        }
        try require(model.phase == .idle, "case 6c: expected .idle after midnight auto-retry")
        try require(model.snapshot?.to == "2026-12-04", "case 6c: expected snapshot.to == 2026-12-04")
        try require(model.summary.total == 8_500, "case 6c: expected updated total 8500")
    }

    print("PASS case 6: failed auto-refresh preserves snapshot, enforces 15-min cooldown, allows manual refresh, retries after cooldown or midnight")
}

@MainActor
func testCase7LoadCacheIfNeededNeverFetches() async throws {
    let env = FakeTokenEnvironment.shared
    env.reset()

    let tz = TimeZone(identifier: "UTC")!
    let twoWeeksAgo = try makeDate(2026, 11, 19, 10, 0, 0, timeZone: tz)
    let clock = TestClock(date: try makeDate(2026, 12, 3, 10, 0, 0, timeZone: tz), timeZone: tz)
    env.status = .installed(version: "1.4.0")
    env.cachedSnapshot = makeSnapshot(fetchedAt: twoWeeksAgo, timeZone: tz, totalTokens: 9_000)
    env.fetchHandler = { _, _, _ in
        throw CheckFailure("case 7 loadCacheIfNeeded() must never fetch")
    }

    let model = TokenUsageModel(now: { clock.date }, timeZone: { clock.timeZone })
    model.loadCacheIfNeeded()

    try await assertNoFetch(
        model,
        previousFetchCount: 0,
        expectedDetectCount: 1,
        expectedLoadCount: 1,
        context: "case 7 loadCacheIfNeeded with 2-week-old cache"
    )
    try require(model.phase == .idle, "case 7: expected .idle")
    try require(model.snapshot?.fetchedAt == twoWeeksAgo, "case 7: expected 2-week-old cache loaded")
    try require(model.summary.total == 9_000, "case 7: expected cached total 9000")

    // Empty cache also never fetches in loadCacheIfNeeded().
    env.reset()
    env.status = .installed(version: "1.4.0")
    env.cachedSnapshot = nil
    env.fetchHandler = { _, _, _ in
        throw CheckFailure("case 7 empty loadCacheIfNeeded() must never fetch")
    }
    let emptyModel = TokenUsageModel(now: { clock.date }, timeZone: { clock.timeZone })
    emptyModel.loadCacheIfNeeded()
    try await assertNoFetch(
        emptyModel,
        previousFetchCount: 0,
        expectedDetectCount: 1,
        expectedLoadCount: 1,
        context: "case 7 loadCacheIfNeeded with empty cache"
    )
    try require(emptyModel.snapshot == nil, "case 7: expected nil snapshot for empty cache")
    print("PASS case 7: loadCacheIfNeeded() never fetches even when cache is 2 weeks old")
}

@MainActor
func testCase8NotInstalledClearsAndReinstallClearsCooldown() async throws {
    let env = FakeTokenEnvironment.shared
    env.reset()

    let tz = TimeZone(identifier: "UTC")!
    let staleAt = try makeDate(2026, 12, 3, 9, 0, 0, timeZone: tz)
    let clock = TestClock(date: try makeDate(2026, 12, 3, 10, 0, 0, timeZone: tz), timeZone: tz)
    let staleSnapshot = makeSnapshot(fetchedAt: staleAt, timeZone: tz, totalTokens: 4_000)

    env.status = .installed(version: "1.5.0")
    env.cachedSnapshot = staleSnapshot
    env.fetchHandler = { _, _, _ in
        throw TokenUsageFetchError.timedOut
    }

    // Trigger a failing stale auto-refresh to arm the 15-min cooldown at 10:00.
    let model = TokenUsageModel(now: { clock.date }, timeZone: { clock.timeZone })
    model.onAppear()
    try await waitUntil("case 8 initial failure arms cooldown") {
        env.fetchCalls.count == 1 && !model.isFetching
    }
    try require(model.phase == .failed(.timedOut), "case 8: expected .failed(.timedOut)")
    try require(model.snapshot != nil, "case 8: expected snapshot present before uninstall")

    // Uninstall -> onAppear() clears state and suppresses fetch.
    env.status = .notInstalled
    clock.date = try makeDate(2026, 12, 3, 10, 1, 0, timeZone: tz)
    var detectsBefore = env.detectCount
    model.onAppear()
    try await assertNoFetch(
        model,
        previousFetchCount: 1,
        expectedDetectCount: detectsBefore + 1,
        context: "case 8 .notInstalled onAppear"
    )
    try require(model.status == .notInstalled, "case 8: expected .notInstalled status")
    try require(model.snapshot == nil, "case 8: snapshot must be cleared when .notInstalled")
    try require(model.phase == .idle, "case 8: phase must reset to .idle when .notInstalled")
    try require(!model.isSaved, "case 8: isSaved must be false when .notInstalled")
    try require(model.days.isEmpty && model.toolOrder.isEmpty && model.rangeRows.isEmpty, "case 8: derived state must clear")

    // Manual refresh() while .notInstalled must also suppress fetch.
    detectsBefore = env.detectCount
    model.refresh()
    try await assertNoFetch(
        model,
        previousFetchCount: 1,
        expectedDetectCount: detectsBefore + 1,
        context: "case 8 .notInstalled refresh"
    )

    // Reinstall at 10:02 (still only 2 min after 10:00 failure) with stale cache still on disk:
    // clearForMissingSource must have cleared cooldown so next onAppear() fetches immediately.
    env.status = .installed(version: "1.6.0")
    env.cachedSnapshot = staleSnapshot
    clock.date = try makeDate(2026, 12, 3, 10, 2, 0, timeZone: tz)
    env.fetchHandler = { _, zone, scope in
        makeSnapshot(fetchedAt: clock.date, timeZone: zone, scope: scope, totalTokens: 4_500, version: "1.6.0")
    }
    model.onAppear()
    try await waitUntil("case 8 post-reinstall onAppear fetches") {
        env.fetchCalls.count == 2 && !model.isFetching
    }
    try require(model.status == .installed(version: "1.6.0"), "case 8: expected reinstalled version")
    try require(model.phase == .idle, "case 8: expected .idle after reinstall fetch")
    try require(model.snapshot?.fetchedAt == clock.date, "case 8: expected fresh snapshot after reinstall")
    try require(model.summary.total == 4_500, "case 8: expected total 4500 after reinstall")
    print("PASS case 8: .notInstalled clears state and suppresses fetch; reinstalling clears cooldown")
}

@MainActor
func testCase9ScopeChangeCancelsInFlightFetch() async throws {
    let env = FakeTokenEnvironment.shared
    env.reset()

    let tz = TimeZone(identifier: "UTC")!
    let clock = TestClock(date: try makeDate(2026, 12, 3, 10, 0, 0, timeZone: tz), timeZone: tz)
    env.status = .installed(version: "1.5.0")
    env.cachedSnapshot = nil
    env.holdNextFetch = true
    env.fetchHandler = { _, zone, scope in
        let tokens: Int64 = scope == .personal ? 2_200 : 9_900
        return makeSnapshot(fetchedAt: clock.date, timeZone: zone, scope: scope, totalTokens: tokens)
    }

    let model = TokenUsageModel(now: { clock.date }, timeZone: { clock.timeZone })
    model.refresh()

    try await env.waitUntilFetchHeld()
    try require(model.phase == .fetching, "case 9: expected .fetching before scope change")
    try require(env.fetchCalls.count == 1 && env.fetchCalls[0].scope == .all, "case 9: expected initial .all fetch")

    // Changing scope cancels the in-flight request without starting another.
    model.scope = .personal
    try require(model.phase == .idle, "case 9: scope change must reset phase to .idle")
    try require(!model.isFetching, "case 9: scope change must stop fetching")

    for _ in 0..<20 {
        await Task.yield()
    }
    try? await Task.sleep(for: .milliseconds(25))
    try require(env.fetchCalls.count == 1, "case 9: scope change must not auto-start a second fetch")
    try require(model.snapshot == nil, "case 9: cancelled in-flight fetch must not populate snapshot")
    try require(model.phase == .idle, "case 9: cancelled in-flight fetch must not transition to .failed")

    // Subsequent explicit refresh() fetches with the new scope.
    model.refresh()
    try await waitUntil("case 9 personal scope refresh completes") {
        env.fetchCalls.count == 2 && !model.isFetching
    }
    try require(env.fetchCalls[1].scope == .personal, "case 9: expected second fetch with .personal scope")
    try require(model.snapshot?.scope == .personal, "case 9: expected snapshot.scope == .personal")
    try require(model.summary.total == 2_200, "case 9: expected personal total 2200")
    print("PASS case 9: scope change cancels in-flight fetch without auto-starting another")
}

@MainActor
func runAllTests() async throws {
    try testAutoRefreshConstantsAndStaleness()
    try await testCase1EmptyCacheFetchesOnce()
    try await testCase2FreshSameDayCacheSkipsFetch()
    try await testCase3StaleCacheKeepsSnapshotWhileFetching()
    try await testCase4CrossDayRolloverTriggersFetch()
    try await testCase5TimezoneMismatchTriggersFetch()
    try await testCase6FailedRefreshCooldownAndRecovery()
    try await testCase7LoadCacheIfNeededNeverFetches()
    try await testCase8NotInstalledClearsAndReinstallClearsCooldown()
    try await testCase9ScopeChangeCancelsInFlightFetch()
}

@main
struct TokenUsageChecksMain {
    static func main() async {
        do {
            try await runAllTests()
            print("OK: token_usage_checks passed")
        } catch {
            fputs("FAIL: \(error)\n", stderr)
            exit(1)
        }
    }
}
'''


def run_swift_checks() -> None:
    for rel in COMPILE_SOURCES:
        if not (ROOT / rel).is_file():
            fail(f"missing required Swift source: {rel}")

    try:
        sdk = subprocess.check_output(
            ["xcrun", "--sdk", "macosx", "--show-sdk-path"],
            text=True,
            timeout=30,
        ).strip()
    except (OSError, subprocess.SubprocessError) as error:
        fail(f"could not locate macOS SDK via xcrun: {error}")

    arch = platform.machine().strip()
    with tempfile.TemporaryDirectory(prefix="tivano-token-usage-checks-") as temp:
        directory = Path(temp)
        shims_path = directory / "Shims.swift"
        main_path = directory / "Main.swift"
        binary = directory / "token-usage-checks"
        module_cache = directory / "ModuleCache"
        isolated_home = directory / "isolated-home"
        module_cache.mkdir()
        isolated_home.mkdir(mode=0o700)

        shims_path.write_text(SHIMS_SWIFT, encoding="utf-8")
        main_path.write_text(MAIN_SWIFT, encoding="utf-8")

        compile_cmd = [
            "xcrun",
            "swiftc",
            "-swift-version", "6",
            "-enable-upcoming-feature", "InferIsolatedConformances",
            "-enable-upcoming-feature", "NonisolatedNonsendingByDefault",
            "-parse-as-library",
            "-sdk", sdk,
            "-target", f"{arch}-apple-macosx15.0",
            "-module-cache-path", str(module_cache),
            "-j", "4",
            *[str(ROOT / path) for path in COMPILE_SOURCES],
            str(shims_path),
            str(main_path),
            "-o", str(binary),
        ]
        compiled = subprocess.run(compile_cmd, cwd=ROOT, capture_output=True, text=True, timeout=120)
        if compiled.returncode != 0:
            detail = (compiled.stderr or compiled.stdout).strip()
            fail(f"swiftc failed (exit {compiled.returncode}):\n{detail}")

        run_env = dict(os.environ, HOME=str(isolated_home))
        run = subprocess.run(
            [str(binary)],
            cwd=directory,
            env=run_env,
            capture_output=True,
            text=True,
            timeout=60,
        )
        if run.stdout:
            print(run.stdout, end="")
        if run.stderr:
            print(run.stderr, end="", file=sys.stderr)
        if run.returncode != 0:
            fail(f"compiled token-usage-checks exited with status {run.returncode}")


def main() -> int:
    if sys.flags.optimize:
        fail("run without -O or PYTHONOPTIMIZE; assertions must remain enabled")
    check_static_invariants()
    run_swift_checks()
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
